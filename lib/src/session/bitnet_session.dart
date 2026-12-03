import 'dart:async';
import 'dart:convert';

import '../diagnostics/bitnet_log.dart';
import '../engine/bitnet_engine.dart';
import '../engine/generation_options.dart';
import '../exceptions/bitnet_exception.dart';
import '../model/bitnet_model_info.dart';
import 'chat_store.dart';
import 'chat_templates.dart';
import 'json_shape.dart';

/// Role of a participant in a chat conversation.
enum ChatRole { system, user, assistant }

/// Single turn (one role + one body) in a [BitNetSession] history.
class ChatTurn {
  final ChatRole role;
  final String content;
  const ChatTurn(this.role, this.content);

  @override
  String toString() => '${role.name}: $content';
}

/// One message of the whole conversation, as the user saw it
/// ([BitNetSession.transcript]).
final class ChatMessage {
  final ChatRole role;
  final String text;

  /// When the message was sent (user) or finished (assistant).
  final DateTime at;

  const ChatMessage(this.role, this.text, this.at);

  Map<String, Object?> toJson() =>
      {'role': role.name, 'text': text, 'at': at.toUtc().toIso8601String()};

  factory ChatMessage.fromJson(Map<String, Object?> json) => ChatMessage(
        ChatRole.values.byName(json['role'] as String),
        json['text'] as String,
        DateTime.parse(json['at'] as String).toLocal(),
      );

  @override
  String toString() => '${role.name}: $text';
}

/// How full the model's context window was on the last chat turn
/// ([BitNetSession.contextUsage]).
final class ContextUsage {
  /// Tokens of the last chat prompt (system prompt, facts and window).
  final int promptTokens;

  /// Tokens a prompt may use: the context length minus room for the reply.
  /// Past it, the oldest turns are compacted away.
  final int budget;

  const ContextUsage({required this.promptTokens, required this.budget});

  /// [promptTokens] / [budget]: 1.0 means the next turn compacts.
  double get fraction => budget <= 0 ? 1 : promptTokens / budget;

  @override
  String toString() => 'ContextUsage($promptTokens / $budget tokens)';
}

/// Output style for [BitNetSession.summarize].
enum SummaryStyle {
  /// One short paragraph.
  paragraph,

  /// 3–7 concise bullets.
  bullets,

  /// A single sentence.
  tldr,
}

/// The exact text the model generated for an assistant turn, and which model
/// generated it (see [generatedText]).
final class _Generated {
  final String text;
  final String modelId;
  const _Generated(this.text, this.modelId);
}

/// High-level, prompt-template-aware API over a [BitNetEngine].
///
/// * [chat] — a long-running conversation that can outlive the app process
///   and the engine (see "Persistence" below).
/// * [extract] — structured JSON extraction with per-field confidence
///   (grammar-constrained, so the output always parses).
/// * [summarize] / [assist] — stateless one-shot helpers.
///
/// ```dart
/// final engine = BitNetEngine(model: BitNetCatalog.defaultModel);
/// await engine.load();
/// final session = await BitNetSession.open(engine: engine,
///     systemPrompt: 'You are a friendly finance assistant.');
/// await for (final text in session.chat('How can I save more?')) {
///   stdout.write(text);
/// }
/// ```
///
/// ## What the model sees
///
/// [transcript] is the whole conversation, for the UI. The model sees less:
/// the system prompt, the [facts] remembered from older turns, and a window
/// of recent turns ([history]). When the window passes [maxHistoryTurns]
/// entries, or its prompt would not leave room for the reply, the oldest
/// turns are dropped in one block ("compaction") and, with
/// [summarizeDroppedTurns], the facts the user stated in them are kept.
///
/// Each turn sends the window again, and the engine reuses the part it has
/// already processed (its KV cache), so a turn costs about the new message
/// plus the reply. Compaction changes the start of the prompt, so the turn
/// after it processes the whole window again: compacting in blocks pays
/// that once per block. [lastPromptStats] shows how much was reused.
///
/// ## Persistence
///
/// [toJson] / [BitNetSession.fromJson] save and restore the conversation
/// (transcript, window, facts, system prompt). Give the session a
/// [ChatStore] and `autoSave: true` to have it saved after every change;
/// [BitNetSession.open] does both with the platform's default store.
///
/// The model's KV cache can be saved too ([saveSnapshot]), so the first
/// reply after a restart does not re-read the whole window. It is large
/// (tens of KB per token), so it is written only when asked: call
/// [persist] when the app goes to the background, or use
/// `watchAppLifecycle()` (Flutter), which does that for you. [attachEngine]
/// restores it.
///
/// ## Engines
///
/// The session does not own its engine: dispose the engine yourself. The
/// conversation outlives it: [detachEngine], load another model,
/// [attachEngine]. The window is then rendered in the new model's template
/// and re-fitted to its context. Several sessions may share one engine;
/// their generations are queued, never interleaved, and each keeps its own
/// cache slots (one for [chat], one for the helpers).
class BitNetSession {
  BitNetEngine? _engine;

  /// Where [save] writes, and [persist] / [saveSnapshot] keep the KV cache.
  /// `null`: the app saves [toJson] itself, and there are no snapshots.
  final ChatStore? store;

  /// Whether every change to the conversation (a finished turn, [clear],
  /// [undoLastExchange], a fact or system-prompt edit, a compaction) is
  /// written to [store] right away. Writes are small (text only); the KV
  /// snapshot is never written automatically.
  final bool autoSave;

  /// Most entries (user + assistant messages) the window keeps. Past it the
  /// oldest are dropped, down to [trimHistoryTo]. The token budget usually
  /// compacts first: see [compactToFraction].
  final int maxHistoryTurns;

  /// How many entries are left when the window goes over [maxHistoryTurns]:
  /// the oldest turns are dropped in one block, not one turn at a time.
  /// Defaults to half of [maxHistoryTurns].
  final int trimHistoryTo;

  /// When the prompt would not leave room for the reply in the context
  /// window, the oldest whole exchanges are dropped until the prompt is at
  /// most this fraction of the budget. Lower values compact less often (and
  /// so process the whole window again less often) but keep fewer turns.
  final double compactToFraction;

  /// Whether the facts the user stated in turns dropped from the window are
  /// kept in [facts], so the model still knows them (a name, an income, a
  /// goal).
  ///
  /// The turn after a compaction first asks the model to list the facts the
  /// user stated in the dropped messages, which costs one extra generation
  /// then and none on the other turns. The assistant's own replies are not
  /// summarised.
  final bool summarizeDroppedTurns;

  /// At most this many [facts] are kept; the oldest go first.
  final int maxFacts;

  /// At most this many [transcript] messages are kept (and saved); the
  /// oldest go first. `null`: no limit. Only the UI reads the transcript, so
  /// this bounds storage, not what the model knows.
  final int? maxTranscriptEntries;

  /// Decoding defaults for [chat], [summarize] and [assist]. ([extract]
  /// always decodes greedily.)
  final GenerationOptions options;

  final List<ChatTurn> _history = <ChatTurn>[];
  final List<ChatMessage> _transcript = <ChatMessage>[];
  String? _systemPrompt;

  /// The generated text of the assistant turns in [_history].
  final Expando<_Generated> _generated = Expando<_Generated>('generated');

  /// Turns dropped since the last summary (only with summarizeDroppedTurns).
  final List<ChatTurn> _dropped = <ChatTurn>[];

  /// Facts the user stated in dropped turns, oldest first.
  final List<String> _facts = <String>[];

  /// Chat turns, and every operation that reads or changes the conversation
  /// or the chat's cache, run strictly in order: a turn's prompt is built
  /// only once the previous turn has settled, so its reply is part of the
  /// history.
  Future<void> _chain = Future<void>.value();

  /// Store writes run in order, each with the state of when it was asked.
  Future<void> _saves = Future<void>.value();

  /// Whether the chat's KV cache changed since the last snapshot.
  bool _snapshotDirty = false;

  /// KV cache slots (see [GenerationOptions.cacheSlot]): one for the chat,
  /// one for the one-shot helpers, unique to this session. Slot 0 is left to
  /// direct engine calls.
  static int _nextSlot = 1;
  final int _chatSlot = _nextSlot++;
  final int _taskSlot = _nextSlot++;

  PromptStats? _lastPromptStats;
  ContextUsage? _contextUsage;

  /// How the last [chat] turn's prompt used the engine's KV cache: its size
  /// and how many tokens were reused instead of processed again. `null`
  /// before the first turn, or when the engine does not report it.
  PromptStats? get lastPromptStats => _lastPromptStats;

  /// How full the context window was on the last [chat] turn, e.g. for a
  /// "memory almost full" hint. `null` before the first turn on the engine.
  ContextUsage? get contextUsage => _contextUsage;

  /// A session over [engine] (which may be attached later with
  /// [attachEngine]). Starts an empty conversation: use [open] or
  /// [BitNetSession.fromJson] to continue a saved one.
  BitNetSession({
    BitNetEngine? engine,
    String? systemPrompt,
    this.store,
    this.autoSave = false,
    this.maxHistoryTurns = 40,
    int? trimHistoryTo,
    this.compactToFraction = 0.5,
    this.summarizeDroppedTurns = true,
    this.maxFacts = 24,
    this.maxTranscriptEntries,
    this.options = const GenerationOptions(),
  })  : assert(maxHistoryTurns > 0),
        assert(trimHistoryTo == null ||
            (trimHistoryTo >= 0 && trimHistoryTo < maxHistoryTurns)),
        assert(compactToFraction > 0 && compactToFraction <= 1),
        assert(maxFacts >= 0),
        assert(maxTranscriptEntries == null || maxTranscriptEntries > 0),
        assert(!autoSave || store != null, 'autoSave needs a store'),
        trimHistoryTo = trimHistoryTo ?? maxHistoryTurns ~/ 2,
        _engine = engine, // ignore: prefer_initializing_formals
        _systemPrompt = systemPrompt; // ignore: prefer_initializing_formals

  /// Restores a conversation saved with [toJson].
  ///
  /// The saved system prompt is kept unless [systemPrompt] is given. Throws
  /// [FormatException] when [json] is not a saved conversation, or was saved
  /// by a newer version of this package.
  factory BitNetSession.fromJson(
    Map<String, Object?> json, {
    BitNetEngine? engine,
    String? systemPrompt,
    ChatStore? store,
    bool autoSave = false,
    int maxHistoryTurns = 40,
    int? trimHistoryTo,
    double compactToFraction = 0.5,
    bool summarizeDroppedTurns = true,
    int maxFacts = 24,
    int? maxTranscriptEntries,
    GenerationOptions options = const GenerationOptions(),
  }) {
    final session = BitNetSession(
      engine: engine,
      store: store,
      autoSave: autoSave,
      maxHistoryTurns: maxHistoryTurns,
      trimHistoryTo: trimHistoryTo,
      compactToFraction: compactToFraction,
      summarizeDroppedTurns: summarizeDroppedTurns,
      maxFacts: maxFacts,
      maxTranscriptEntries: maxTranscriptEntries,
      options: options,
    );
    session._restore(json);
    if (systemPrompt != null) session._systemPrompt = systemPrompt;
    return session;
  }

  /// The app's one long-running chat: reads it from [store] (default:
  /// [ChatStore.platformDefault]) and saves every change back
  /// ([autoSave]). Starts an empty one when nothing is saved yet.
  ///
  /// With an [engine], it is attached ([attachEngine]), which also restores
  /// the KV snapshot when one fits it. A saved system prompt is replaced by
  /// [systemPrompt] when that is given.
  static Future<BitNetSession> open({
    BitNetEngine? engine,
    String? systemPrompt,
    ChatStore? store,
    bool autoSave = true,
    int maxHistoryTurns = 40,
    int? trimHistoryTo,
    double compactToFraction = 0.5,
    bool summarizeDroppedTurns = true,
    int maxFacts = 24,
    int? maxTranscriptEntries,
    GenerationOptions options = const GenerationOptions(),
  }) async {
    final s = store ?? await ChatStore.platformDefault();
    final json = await s.read();
    final session = json == null
        ? BitNetSession(
            systemPrompt: systemPrompt,
            store: s,
            autoSave: autoSave,
            maxHistoryTurns: maxHistoryTurns,
            trimHistoryTo: trimHistoryTo,
            compactToFraction: compactToFraction,
            summarizeDroppedTurns: summarizeDroppedTurns,
            maxFacts: maxFacts,
            maxTranscriptEntries: maxTranscriptEntries,
            options: options,
          )
        : BitNetSession.fromJson(
            json,
            systemPrompt: systemPrompt,
            store: s,
            autoSave: autoSave,
            maxHistoryTurns: maxHistoryTurns,
            trimHistoryTo: trimHistoryTo,
            compactToFraction: compactToFraction,
            summarizeDroppedTurns: summarizeDroppedTurns,
            maxFacts: maxFacts,
            maxTranscriptEntries: maxTranscriptEntries,
            options: options,
          );
    BitNetLog.log('session',
        'opened: ${session._transcript.length} messages, ${session._facts.length} facts');
    if (engine != null) await session.attachEngine(engine);
    return session;
  }

  // ------------------------------------------------------------------ engine

  /// The engine generating for this session, or `null` when none is
  /// attached.
  BitNetEngine? get engine => _engine;

  /// The model this session formats prompts for (`engine.model`), or `null`
  /// when no engine is attached.
  BitNetModelInfo? get model => _engine?.model;

  /// Makes [engine] generate for this session from now on (e.g. after the
  /// user switched models). Waits for the running turn to finish first.
  ///
  /// The conversation is kept: the window is rendered in the new model's
  /// template and re-fitted to its context on the next turn. With
  /// [restoreSnapshot], a saved KV snapshot of this same model is loaded,
  /// so the next turn does not re-read the window. [engine] must be loaded
  /// for that.
  Future<void> attachEngine(BitNetEngine engine,
      {bool restoreSnapshot = true}) async {
    await _enqueue(() async {
      _engine = engine;
      _lastPromptStats = null;
      _contextUsage = null;
      _snapshotDirty = false;
      _applyGeneratedText();
      BitNetLog.log('session', 'engine attached: ${engine.model.id}');
    });
    if (restoreSnapshot) await this.restoreSnapshot();
  }

  /// Stops the running turn, waits for it to settle, and detaches the
  /// engine. Returns it (not disposed: that is the caller's job), or `null`
  /// when none was attached. The conversation is kept.
  Future<BitNetEngine?> detachEngine() async {
    await _engine?.cancelGeneration();
    return _enqueue(() async {
      final e = _engine;
      _engine = null;
      return e;
    });
  }

  BitNetEngine _requireEngine() {
    final e = _engine;
    if (e == null || !e.isLoaded) throw const BitNetNotLoadedException();
    return e;
  }

  ChatTemplateSpec _templateFor(BitNetEngine e) =>
      chatTemplateFor(e.model.chatTemplate);

  /// Renders past replies exactly as generated when the attached model
  /// generated them (so the KV cache matches the prompt), and trimmed
  /// otherwise (another model's spacing would be out of place in this
  /// model's template).
  void _applyGeneratedText() {
    final id = _engine?.model.id;
    for (final t in _history) {
      final g = _generated[t];
      generatedText[t] = (g != null && g.modelId == id) ? g.text : null;
    }
  }

  // ----------------------------------------------------------- conversation

  /// The whole conversation, oldest first, for display. Unlike [history] it
  /// is never compacted (see [maxTranscriptEntries]).
  List<ChatMessage> get transcript => List.unmodifiable(_transcript);

  /// The window of recent turns the model sees.
  List<ChatTurn> get history => List.unmodifiable(_history);

  /// The system prompt prepended to every [chat] turn.
  String? get systemPrompt => _systemPrompt;

  /// Replaces the system prompt. Pass `null` to remove it. The next turn
  /// processes the whole window again (the prompt starts differently).
  void setSystemPrompt(String? prompt) {
    _systemPrompt = prompt;
    _autoSave();
  }

  /// Facts the user stated in turns dropped from the window, oldest first.
  /// The model sees them after the system prompt.
  List<String> get facts => List.unmodifiable(_facts);

  /// [facts], one per line, or `null` when there are none.
  String? get memory => _facts.isEmpty ? null : _facts.join('\n');

  /// Adds a fact for the model to remember (e.g. from a settings screen).
  /// Like any change to the start of the prompt, the next turn processes the
  /// whole window again.
  void addFact(String fact) {
    final f = fact.trim();
    if (f.isEmpty) return;
    _facts
      ..remove(f)
      ..add(f);
    _capFacts();
    _autoSave();
  }

  /// Removes [fact] from [facts]. Returns whether it was there.
  bool removeFact(String fact) {
    final removed = _facts.remove(fact.trim());
    if (removed) _autoSave();
    return removed;
  }

  /// Starts the conversation over: empties [transcript], [history] and
  /// [facts] (kept with [keepFacts]), the chat's KV cache, and what [store]
  /// holds (the saved chat and the snapshot). The system prompt is kept.
  /// Waits for the running turn to finish first.
  Future<void> clear({bool keepFacts = false}) => _enqueue(() async {
        _history.clear();
        _transcript.clear();
        _dropped.clear();
        if (!keepFacts) _facts.clear();
        _lastPromptStats = null;
        _contextUsage = null;
        _snapshotDirty = false;
        final e = _engine;
        if (e != null && e.isLoaded) {
          try {
            await e.clearCache(_chatSlot);
          } catch (err) {
            BitNetLog.log('session', 'clearing the chat cache failed: $err');
          }
        }
        final s = store;
        if (s != null) {
          await _saves;
          await s.delete();
          if (autoSave) await _write();
        }
        BitNetLog.log('session', 'cleared');
      });

  /// Wipes the window and [facts] at once (keeps the system prompt and the
  /// stored copy). Prefer [clear], which also empties the transcript, the KV
  /// cache and the store, after the running turn.
  @Deprecated('Use clear(), which also clears the transcript, cache and store')
  void clearHistory() {
    _history.clear();
    _transcript.clear();
    _dropped.clear();
    _facts.clear();
    _autoSave();
  }

  /// Removes the last user message and the reply to it, from [transcript]
  /// and [history]. Returns the user message, or `null` when there is none.
  Future<String?> undoLastExchange() => _enqueue(() async {
        final text = _removeLastExchange();
        if (text != null) _autoSave();
        return text;
      });

  /// Asks the last user message again: removes its reply and streams a new
  /// one (as [chat] does). Emits a [StateError] when there is no message.
  Stream<String> regenerate({GenerationOptions? options}) async* {
    final text = await _enqueue(() async => _removeLastExchange());
    if (text == null) throw StateError('There is no message to regenerate.');
    yield* chat(text, options: options);
  }

  String? _removeLastExchange() {
    final u = _transcript.lastIndexWhere((m) => m.role == ChatRole.user);
    if (u == -1) return null;
    final text = _transcript[u].text;
    _transcript.removeRange(u, _transcript.length);
    final h = _history.lastIndexWhere((t) => t.role == ChatRole.user);
    if (h != -1) _history.removeRange(h, _history.length);
    return text;
  }

  /// Compacts now (e.g. while the app is idle) instead of on the turn that
  /// needs room: drops the oldest turns down to [trimHistoryTo] entries and,
  /// with [summarizeDroppedTurns], adds the facts they state to [facts]
  /// (when an engine is attached; otherwise on the next turn).
  Future<void> compact() => _enqueue(() async {
        _dropOldest(trimHistoryTo);
        _dropLeadingAssistant();
        final e = _engine;
        if (_dropped.isNotEmpty && e != null && e.isLoaded) {
          await _summarizeDropped();
        }
        _autoSave();
      });

  // -------------------------------------------------------------------- chat

  /// Streams the assistant's reply to [message].
  ///
  /// Both turns are appended to [history] and [transcript] once the reply
  /// completes. If the stream is cancelled mid-reply, the partial reply is
  /// kept; if it fails (or produced nothing), the user message is rolled
  /// back so the conversation never holds an unanswered message.
  ///
  /// Throws [BitNetNotLoadedException] synchronously if no loaded engine is
  /// attached; emits [BitNetPromptTooLongException] if [message] alone does
  /// not fit in the context window.
  Stream<String> chat(String message, {GenerationOptions? options}) {
    final engine = _requireEngine();
    final o = (options ?? this.options).copyWith(cacheSlot: _chatSlot);
    final out = StreamController<String>();
    final reply = StringBuffer();
    StreamSubscription<TokenEvent>? sub;
    var consumerGone = false;
    var settled = false;
    final finished = Completer<void>();

    void settle({required bool keepReply}) {
      if (settled) return;
      settled = true;
      final generated = _cutAtStopMarker(reply.toString(), engine);
      final text = generated.trim();
      if (keepReply && text.isNotEmpty) {
        BitNetLog.log('session', 'chat reply ${text.length}ch');
        final turn = ChatTurn(ChatRole.assistant, text);
        // Rendered verbatim in later prompts, so they match the KV cache.
        _generated[turn] = _Generated(generated, engine.model.id);
        generatedText[turn] = generated;
        _history.add(turn);
        _addMessage(ChatMessage(ChatRole.assistant, text, DateTime.now()));
        _trimToCap();
      } else {
        if (_history.isNotEmpty && _history.last.role == ChatRole.user) {
          _history.removeLast();
        }
        if (_transcript.isNotEmpty && _transcript.last.role == ChatRole.user) {
          _transcript.removeLast();
        }
      }
      _autoSave();
      if (!finished.isCompleted) finished.complete();
    }

    out.onCancel = () async {
      consumerGone = true;
      // Cancelling the engine subscription stops the model (native: at once).
      await sub?.cancel();
      settle(keepReply: true);
    };

    _chain = _chain.then((_) async {
      if (consumerGone) return;
      // Detached or swapped while this turn waited.
      if (!identical(_engine, engine) || !engine.isLoaded) {
        if (!consumerGone) out.addError(const BitNetNotLoadedException());
        await out.close();
        return;
      }
      _history.add(ChatTurn(ChatRole.user, message));
      _addMessage(ChatMessage(ChatRole.user, message, DateTime.now()));
      try {
        final prompt = await _fitChatPrompt(engine, o);
        if (consumerGone) {
          settle(keepReply: false);
          return;
        }
        _snapshotDirty = true;
        // The model writes the space before its first word itself (the cue
        // ends on the role label); don't show leading whitespace.
        var leading = true;
        sub = engine.generateTokens(prompt, options: o).listen(
          (e) {
            if (e.prompt != null) _lastPromptStats = e.prompt;
            reply.write(e.text);
            var text = e.text;
            if (leading) {
              text = text.trimLeft();
              if (text.isEmpty) return;
              leading = false;
            }
            if (!consumerGone) out.add(text);
          },
          onError: (Object e, StackTrace st) {
            settle(keepReply: false);
            if (!consumerGone) out.addError(e, st);
          },
          onDone: () => settle(keepReply: true),
          cancelOnError: true,
        );
        await finished.future;
      } catch (e, st) {
        settle(keepReply: false);
        if (!consumerGone) out.addError(e, st);
      } finally {
        await out.close();
      }
    });
    return out.stream;
  }

  void _addMessage(ChatMessage m) {
    _transcript.add(m);
    final cap = maxTranscriptEntries;
    if (cap != null && _transcript.length > cap) {
      _transcript.removeRange(0, _transcript.length - cap);
    }
  }

  /// Formats the window into a prompt that leaves room for the reply,
  /// compacting the oldest turns as needed.
  Future<String> _fitChatPrompt(BitNetEngine engine, GenerationOptions o) async {
    _trimToCap();
    final template = _templateFor(engine);
    final reserve = o.maxNewTokens == 0 ? 256 : o.maxNewTokens;
    final budget = engine.model.contextLength - reserve;
    while (true) {
      final prompt = template.format(_history, _chatSystemPrompt);
      final n = await engine.countTokens(prompt, addBos: o.addBos);
      _contextUsage = ContextUsage(promptTokens: n, budget: budget);
      if (n <= budget) {
        if (_dropped.isEmpty) return prompt;
        // Facts from the turns just dropped; they lengthen the prompt, so
        // it is measured again.
        await _summarizeDropped();
        continue;
      }
      if (_history.length <= 1) {
        throw BitNetPromptTooLongException(
            'message needs $n tokens; ${budget < 0 ? 0 : budget} available '
            '(context ${engine.model.contextLength} minus $reserve reserved '
            'for the reply)');
      }
      await _compactTo((budget * compactToFraction).floor(), engine, o);
    }
  }

  /// Drops the oldest whole exchanges until the prompt is at most [target]
  /// tokens, or only the newest user message is left.
  Future<void> _compactTo(
      int target, BitNetEngine engine, GenerationOptions o) async {
    final template = _templateFor(engine);
    final before = _history.length;
    while (_history.length > 1) {
      // The first exchange: a user turn and the replies up to the next one.
      var end = 1;
      while (end < _history.length - 1 &&
          _history[end].role != ChatRole.user) {
        end++;
      }
      _forget(0, end);
      _dropLeadingAssistant();
      final n = await engine.countTokens(
          template.format(_history, _chatSystemPrompt),
          addBos: o.addBos);
      if (n <= target) break;
    }
    BitNetLog.log('session',
        'compacted: ${before - _history.length} entries dropped, ${_history.length} left');
  }

  void _trimToCap() {
    if (_history.length > maxHistoryTurns) _dropOldest(trimHistoryTo);
    _dropLeadingAssistant();
  }

  /// Drops the oldest turns in one block, leaving about [keep] entries. The
  /// cut is rounded down to a user turn, so whole user/assistant pairs go
  /// and the window still opens on a user turn; when that would drop
  /// nothing, it is rounded up instead, so the history always shrinks.
  void _dropOldest(int keep) {
    final over = _history.length - keep;
    if (over <= 0) return;
    var cut = over;
    while (cut > 0 &&
        cut < _history.length &&
        _history[cut].role == ChatRole.assistant) {
      cut--;
    }
    if (cut == 0) {
      cut = over;
      while (cut < _history.length && _history[cut].role == ChatRole.assistant) {
        cut++;
      }
    }
    _forget(0, cut);
  }

  /// A window must open on a user turn: every template renders a leading bare
  /// assistant reply as out-of-distribution text.
  void _dropLeadingAssistant() {
    while (_history.isNotEmpty && _history.first.role == ChatRole.assistant) {
      _forget(0, 1);
    }
  }

  /// Removes history entries [start, end), keeping them for the summary.
  void _forget(int start, int end) {
    if (summarizeDroppedTurns) _dropped.addAll(_history.getRange(start, end));
    _history.removeRange(start, end);
  }

  void _capFacts() {
    if (_facts.length > maxFacts) {
      _facts.removeRange(0, _facts.length - maxFacts);
    }
  }

  /// The system prompt for [chat], followed by the [facts].
  String? get _chatSystemPrompt {
    if (_facts.isEmpty) return _systemPrompt;
    final sys = _systemPrompt?.trim();
    final facts = 'Facts the user shared earlier in this conversation:\n'
        '${_facts.map((f) => '- $f').join('\n')}';
    return sys == null || sys.isEmpty ? facts : '$sys\n\n$facts';
  }

  /// Adds the facts the user stated in the dropped turns to [facts].
  ///
  /// Only the user's messages are given to the model, the instruction comes
  /// after them, and facts are appended rather than re-summarised: with a
  /// small model, a transcript ending on an assistant line gets continued
  /// instead of summarised, and folding the old note into a new one loses
  /// facts.
  Future<void> _summarizeDropped() async {
    final said = [
      for (final t in _dropped)
        if (t.role == ChatRole.user && t.content.trim().isNotEmpty)
          t.content.trim(),
    ];
    _dropped.clear();
    if (said.isEmpty) return;
    final prompt = 'Messages from the user:\n'
        '${said.map((m) => '- $m').join('\n')}\n\n'
        'List every fact the user stated about themselves (name, numbers, '
        'goals, decisions), one short line each. If there are none, write: '
        'None';
    try {
      final reply = await _oneShot(prompt, _kMemoryOptions,
          withSystemPrompt: false);
      for (final f in _parseFacts(reply)) {
        _facts
          ..remove(f)
          ..add(f);
      }
      _capFacts();
      BitNetLog.log('session', 'memory: ${_facts.length} facts');
    } catch (e) {
      // Missing facts are better than a failed turn: carry on without them.
      BitNetLog.log('session', 'summary of dropped turns failed: $e');
    }
  }

  /// Splits the model's fact list into facts, dropping bullets and the
  /// "None" / "Not provided" lines a small model writes for empty fields.
  static List<String> _parseFacts(String reply) {
    const empty = {
      'none', 'not provided', 'not mentioned', 'not stated', 'n/a',
      'unknown', 'not specified',
    };
    final facts = <String>[];
    for (var line in reply.split('\n')) {
      line = line.trim().replaceFirst(RegExp(r'^([-*•]|\d+[.)])\s*'), '').trim();
      if (line.isEmpty) continue;
      final colon = line.indexOf(':');
      final value = (colon == -1 ? line : line.substring(colon + 1))
          .trim()
          .replaceAll(RegExp(r'[.!]+$'), '')
          .toLowerCase();
      if (value.isEmpty || empty.contains(value)) continue;
      if (!facts.contains(line)) facts.add(line);
    }
    return facts;
  }

  static const _kMemoryOptions = GenerationOptions.precise(maxNewTokens: 96);

  /// Cuts [reply] at the first end-of-turn / hallucinated turn-opener marker
  /// (belt and braces over the streaming detector) and trims it.
  String _sanitizeReply(String reply, BitNetEngine engine) =>
      _cutAtStopMarker(reply, engine).trim();

  String _cutAtStopMarker(String reply, BitNetEngine engine) {
    var cut = -1;
    for (final m in _templateFor(engine).stopMarkers) {
      final idx = reply.indexOf(m);
      if (idx != -1 && (cut == -1 || idx < cut)) cut = idx;
    }
    return cut == -1 ? reply : reply.substring(0, cut);
  }

  // ------------------------------------------------------------ persistence

  /// Version of the [toJson] format.
  static const int jsonFormat = 1;

  /// The conversation as JSON-encodable data: system prompt, [transcript],
  /// the window the model sees (with each reply exactly as generated, and
  /// by which model), [facts], and turns dropped but not yet summarised.
  /// Restore it with [BitNetSession.fromJson].
  Map<String, Object?> toJson() => {
        'format': jsonFormat,
        'systemPrompt': _systemPrompt,
        'transcript': [for (final m in _transcript) m.toJson()],
        'window': [
          for (final t in _history)
            {
              'role': t.role.name,
              'text': t.content,
              if (_generated[t] case final g?) ...{
                'raw': g.text,
                'model': g.modelId,
              },
            },
        ],
        'facts': List<String>.of(_facts),
        'pendingDropped': [
          for (final t in _dropped) {'role': t.role.name, 'text': t.content},
        ],
      };

  void _restore(Map<String, Object?> json) {
    final format = json['format'];
    if (format is! int || format > jsonFormat) {
      throw FormatException(
          'Not a saved BitNetSession, or saved by a newer version '
          '(format $format; this version reads up to $jsonFormat).');
    }
    try {
      _systemPrompt = json['systemPrompt'] as String?;
      for (final m in json['transcript'] as List? ?? const []) {
        _transcript.add(ChatMessage.fromJson((m as Map).cast<String, Object?>()));
      }
      for (final w in json['window'] as List? ?? const []) {
        final m = (w as Map).cast<String, Object?>();
        final turn = ChatTurn(
            ChatRole.values.byName(m['role'] as String), m['text'] as String);
        final raw = m['raw'] as String?;
        final model = m['model'] as String?;
        if (raw != null && model != null) _generated[turn] = _Generated(raw, model);
        _history.add(turn);
      }
      _facts.addAll((json['facts'] as List? ?? const []).cast<String>());
      for (final d in json['pendingDropped'] as List? ?? const []) {
        final m = (d as Map).cast<String, Object?>();
        _dropped.add(ChatTurn(
            ChatRole.values.byName(m['role'] as String), m['text'] as String));
      }
    } on TypeError catch (e) {
      throw FormatException('Malformed saved BitNetSession: $e');
    } on ArgumentError catch (e) {
      throw FormatException('Malformed saved BitNetSession: $e');
    }
    _capFacts();
    _applyGeneratedText();
  }

  /// Writes [toJson] to [store] now (also when [autoSave] is off). Throws
  /// [StateError] when the session has no store.
  Future<void> save() {
    if (store == null) {
      return Future.error(StateError('This BitNetSession has no ChatStore.'));
    }
    return _write();
  }

  /// Saves [toJson] (as [save]) and the KV snapshot (as [saveSnapshot]).
  /// Call it when the app goes to the background or is closed; Flutter apps
  /// can use `watchAppLifecycle()` instead. Never throws: a failed write is
  /// logged, and costs only a slower first reply next time.
  Future<void> persist({bool snapshot = true}) async {
    if (store == null) return;
    try {
      await save();
    } catch (e) {
      BitNetLog.log('session', 'saving the chat failed: $e');
    }
    if (snapshot) await saveSnapshot();
  }

  void _autoSave() {
    if (autoSave && store != null) _write().ignore();
  }

  /// Queues a write of the current state. Errors are logged, never thrown
  /// into a chat turn.
  Future<void> _write() {
    final s = store!;
    final json = toJson();
    final done = _saves.then((_) => s.write(json));
    _saves = done.catchError((Object e) {
      BitNetLog.log('session', 'saving the chat failed: $e');
    });
    return done;
  }

  /// Saves the chat's KV cache to [store], once the running turn has
  /// finished, so the first reply after a restart can reuse it.
  ///
  /// Writes nothing when the cache did not change since the last snapshot.
  /// Returns whether a snapshot of the current cache is stored. `false`
  /// when there is no store, no snapshot support (web), no loaded engine,
  /// or the write failed (logged).
  ///
  /// The file is large: roughly 75–115 KB per token in the window,
  /// hundreds of MB for a full 4K-token context.
  Future<bool> saveSnapshot() => _enqueue(() async {
        final e = _engine;
        final s = store;
        if (e == null || !e.isLoaded || s == null || !e.supportsCacheFiles) {
          return false;
        }
        if (!_snapshotDirty) {
          final snap = await s.readSnapshot();
          return snap != null && _snapshotFits(snap.meta, e.model);
        }
        try {
          final path = await s.snapshotWritePath();
          if (path == null) return false;
          final sw = Stopwatch()..start();
          final n = await e.saveCache(_chatSlot, path);
          if (n <= 0) {
            await s.deleteSnapshot();
            _snapshotDirty = false;
            return false;
          }
          await s.commitSnapshot(_snapshotMeta(e.model, n));
          _snapshotDirty = false;
          BitNetLog.log('session',
              'snapshot saved: $n tokens in ${sw.elapsedMilliseconds} ms');
          return true;
        } catch (err) {
          BitNetLog.log('session', 'saving the snapshot failed: $err');
          return false;
        }
      });

  /// Loads the KV snapshot from [store] into the chat's cache slot, when it
  /// was saved for the attached engine's model. [attachEngine] calls this.
  /// Returns whether it was loaded.
  Future<bool> restoreSnapshot() => _enqueue(() async {
        final e = _engine;
        final s = store;
        if (e == null || !e.isLoaded || s == null || !e.supportsCacheFiles) {
          return false;
        }
        final snap = await s.readSnapshot();
        if (snap == null) return false;
        if (!_snapshotFits(snap.meta, e.model)) {
          BitNetLog.log('session',
              'snapshot is for ${snap.meta['modelId']}, not ${e.model.id}: not loaded');
          return false;
        }
        try {
          final sw = Stopwatch()..start();
          final n = await e.loadCache(_chatSlot, snap.path);
          BitNetLog.log('session',
              'snapshot restored: $n tokens in ${sw.elapsedMilliseconds} ms');
          return n > 0;
        } catch (err) {
          // Unusable (corrupt, or written by another native build): drop it.
          BitNetLog.log('session', 'restoring the snapshot failed: $err');
          await s.deleteSnapshot();
          return false;
        }
      });

  static Map<String, Object?> _snapshotMeta(BitNetModelInfo m, int tokens) => {
        'format': 1,
        'modelId': m.id,
        'ggufSha256': m.ggufSha256,
        'engineBackend': m.engineBackend.name,
        'contextLength': m.contextLength,
        'tokens': tokens,
        'savedAt': DateTime.now().toUtc().toIso8601String(),
      };

  static bool _snapshotFits(Map<String, Object?> meta, BitNetModelInfo m) =>
      meta['format'] == 1 &&
      meta['modelId'] == m.id &&
      meta['ggufSha256'] == m.ggufSha256 &&
      meta['engineBackend'] == m.engineBackend.name &&
      meta['contextLength'] == m.contextLength;

  /// Runs [fn] after every turn and operation queued before it.
  Future<T> _enqueue<T>(Future<T> Function() fn) {
    final done = Completer<T>();
    _chain = _chain.then((_) async {
      try {
        done.complete(await fn());
      } catch (e, st) {
        done.completeError(e, st);
      }
    });
    return done.future;
  }

  // ----------------------------------------------------------------- extract

  /// Extracts a JSON object of the given [shape] from [text].
  ///
  /// Decoding is greedy and grammar-constrained, so the result always has
  /// exactly [shape]'s keys and types. [ExtractResult.confidence] tells you
  /// how sure the model was — e.g. ask the user to confirm below 0.5.
  ///
  /// * [instructions] — what the task is ("Extract the expense from the
  ///   user's sentence"). The field list is appended automatically.
  /// * [examples] — 2–3 worked examples; the biggest accuracy lever.
  /// * [today] — adds today's date so relative dates ("yesterday") resolve.
  ///
  /// Everything except [text] forms a stable prompt prefix that the native
  /// engine keeps in its KV cache, so repeated extractions with the same
  /// shape/instructions/examples only process the new text.
  ///
  /// Throws [BitNetExtractionException] if generation stopped before the
  /// object was complete (e.g. [maxNewTokens] too small, or cancelled).
  Future<ExtractResult> extract(
    String text, {
    required JsonShape shape,
    String? instructions,
    List<ExtractExample> examples = const [],
    DateTime? today,
    int maxNewTokens = 192,
  }) async {
    final engine = _requireEngine();
    final system = StringBuffer()
      ..writeln((instructions ?? 'Extract structured data from the text.').trim())
      ..writeln()
      ..writeln('Reply with only a JSON object with these fields:')
      ..writeln(shape.describe())
      ..writeln('Use null for anything the text does not state.');
    if (examples.isNotEmpty) {
      system
        ..writeln()
        ..writeln('Examples:');
      for (final ex in examples) {
        system
          ..writeln('Text: ${ex.text.trim()}')
          ..writeln('JSON: ${jsonEncode(ex.output)}');
      }
    }
    if (today != null) {
      system
        ..writeln()
        ..write("Today's date: ${_isoDate(today)}.");
    }
    final prompt = _templateFor(engine).format(
      [ChatTurn(ChatRole.user, text.trim())],
      system.toString().trim(),
    );

    final events = <TokenEvent>[];
    await for (final e in engine.generateTokens(
      prompt,
      options: GenerationOptions.precise(
          maxNewTokens: maxNewTokens,
          grammar: shape.toGbnf(),
          cacheSlot: _taskSlot),
    )) {
      events.add(e);
    }
    final raw = events.map((e) => e.text).join().trim();
    final result = shape.parse(raw, events);
    BitNetLog.log('session', 'extract → $result');
    return result;
  }

  static String _isoDate(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}'
      '-${d.day.toString().padLeft(2, '0')}';

  // --------------------------------------------------------- one-shot helpers

  /// Summarises [text] (does not touch [history]).
  Future<String> summarize(
    String text, {
    SummaryStyle style = SummaryStyle.paragraph,
    GenerationOptions? options,
  }) {
    final instruction = switch (style) {
      SummaryStyle.bullets =>
        'Summarise the following text as a concise bullet list (3-7 bullets):',
      SummaryStyle.tldr => 'Write a one-sentence TL;DR of the following text:',
      SummaryStyle.paragraph =>
        'Summarise the following text in a single short paragraph:',
    };
    return _oneShot('$instruction\n\n${text.trim()}', options);
  }

  /// Answers [question], optionally grounded in [context] (e.g. retrieved
  /// RAG snippets). Does not touch [history].
  Future<String> assist(
    String question, {
    String? context,
    GenerationOptions? options,
  }) {
    final body = StringBuffer();
    if (context != null && context.trim().isNotEmpty) {
      body
        ..writeln('Use the following context to answer the question. '
            'If the answer is not in the context, say you do not know.')
        ..writeln()
        ..writeln('### Context')
        ..writeln(context.trim())
        ..writeln()
        ..writeln('### Question')
        ..write(question.trim());
    } else {
      body
        ..writeln('Answer the following question concisely and accurately.')
        ..writeln()
        ..writeln('### Question')
        ..write(question.trim());
    }
    return _oneShot(body.toString(), options);
  }

  Future<String> _oneShot(String userText, GenerationOptions? options,
      {bool withSystemPrompt = true}) async {
    final engine = _requireEngine();
    final prompt = _templateFor(engine).format([ChatTurn(ChatRole.user, userText)],
        withSystemPrompt ? _systemPrompt : null);
    final buf = StringBuffer();
    final o = (options ?? this.options).copyWith(cacheSlot: _taskSlot);
    await for (final e in engine.generateTokens(prompt, options: o)) {
      buf.write(e.text);
    }
    return _sanitizeReply(buf.toString(), engine);
  }

  /// Stops the running generation (chat, extract, summarize or assist). Its
  /// stream / Future completes with what was produced so far. No-op if idle.
  Future<void> stop() =>
      _engine?.cancelGeneration() ?? Future<void>.value();
}
