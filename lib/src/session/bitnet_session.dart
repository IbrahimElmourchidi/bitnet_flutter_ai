import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random;

import '../diagnostics/bitnet_log.dart';
import '../engine/bitnet_engine.dart';
import '../engine/generation_options.dart';
import '../exceptions/bitnet_exception.dart';
import '../model/bitnet_model_info.dart';
import 'chat_store.dart';
import 'chat_templates.dart';
import 'json_shape.dart';
import '../rag/bm25.dart';
import '../rag/knowledge_source.dart';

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
  /// Unique id, kept across [toJson] / [ChatMessage.fromJson]: a stable key
  /// for a list item, or for acting on one message.
  final String id;

  final ChatRole role;
  final String text;

  /// When the message was sent (user) or finished (assistant).
  final DateTime at;

  /// The message did not get a complete reply:
  /// * an assistant message was cut off before the model finished it (the
  ///   user stopped it, or the app closed mid-reply);
  /// * a user message was never answered (the app closed before the reply
  ///   started). [BitNetSession.regenerate] asks it again.
  final bool interrupted;

  /// A message; [id] defaults to a new unique one.
  ChatMessage(
    this.role,
    this.text,
    this.at, {
    String? id,
    this.interrupted = false,
  }) : id = id ?? _newMessageId();

  Map<String, Object?> toJson() => {
    'id': id,
    'role': role.name,
    'text': text,
    'at': at.toUtc().toIso8601String(),
    if (interrupted) 'interrupted': true,
  };

  factory ChatMessage.fromJson(Map<String, Object?> json) => ChatMessage(
    ChatRole.values.byName(json['role'] as String),
    json['text'] as String,
    DateTime.parse(json['at'] as String).toLocal(),
    id: json['id'] as String?,
    interrupted: json['interrupted'] == true,
  );

  ChatMessage _asInterrupted() =>
      ChatMessage(role, text, at, id: id, interrupted: true);

  @override
  String toString() => '${role.name}: $text';
}

final Random _idRandom = Random();
int _idCount = 0;

/// Time, a per-process counter and a random part: unique across restarts.
String _newMessageId() =>
    '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-'
    '${(_idCount++ & 0xfffff).toRadixString(36)}'
    '${_idRandom.nextInt(1 << 24).toRadixString(36).padLeft(5, '0')}';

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

/// The chat turn being generated: what [BitNetSession.toJson] saves when the
/// app is closed mid-reply.
final class _InFlight {
  final ChatTurn user;
  final ChatMessage userMessage;
  final BitNetEngine engine;
  final StringBuffer reply = StringBuffer();
  final String replyId = _newMessageId();

  /// [BitNetSession.stop] was called.
  bool stopped = false;

  _InFlight(this.user, this.userMessage, this.engine);
}

/// Earlier exchanges shown to the model with a user turn (see
/// [BitNetSession.recallExchanges]).
final class _Recall {
  /// The text put before the user's message.
  final String text;

  /// The [ChatMessage.id]s it quotes.
  final List<String> ids;

  const _Recall(this.text, this.ids);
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
/// plus the reply. Compaction changes the start of the prompt, so the whole
/// window has to be processed again: compacting in blocks pays that once
/// per block, and by default it happens right after a reply, while the user
/// reads it ([compactAtFraction]), not when the next message arrives.
/// [lastPromptStats] shows how much was reused.
///
/// With [recallExchanges], each new message also brings back the earlier
/// exchanges about the same thing, from turns no longer in the window.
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
  /// oldest go first. `null`: no limit. The UI reads the transcript, and
  /// [recallExchanges] searches it; the model's window is bounded anyway.
  final int? maxTranscriptEntries;

  /// After each reply (and when an engine is attached), a window that fills
  /// more than this fraction of the prompt budget is compacted at once,
  /// down to [compactToFraction], and the shorter window is read into the
  /// KV cache. That is done while the user reads the reply, so the next
  /// message does not wait for it. `null`: compact only when a message
  /// does not fit. Has no effect unless greater than [compactToFraction].
  final double? compactAtFraction;

  /// For each new message, up to this many earlier exchanges (a user
  /// message and its reply) that are no longer in the window are looked up
  /// in [transcript] by keyword (BM25) and given to the model with the
  /// message. The model can then answer about things said long ago,
  /// including its own replies, which [facts] do not keep. `0` (default):
  /// off.
  ///
  /// The recalled text becomes part of that turn in the window, so later
  /// turns reuse it from the KV cache; it costs window space until
  /// compacted. [lastRecalled] shows what the last turn recalled.
  final int recallExchanges;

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

  /// The [ChatMessage.id] of each turn in [_history].
  final Expando<String> _turnIds = Expando<String>('messageId');

  /// Earlier exchanges recalled for a user turn in [_history].
  final Expando<_Recall> _recalls = Expando<_Recall>('recall');

  /// The chat turn being generated, if any.
  _InFlight? _inFlight;

  /// The engine [detachEngine] is detaching: work between turns on it stops.
  BitNetEngine? _detaching;

  List<ChatMessage> _lastRecalled = const [];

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

  /// How full the context window is: measured after each reply and
  /// compaction, e.g. for a "memory almost full" hint. `null` until it has
  /// been measured with the attached engine.
  ContextUsage? get contextUsage => _contextUsage;

  /// The earlier messages recalled for the last [chat] turn (see
  /// [recallExchanges]), oldest first. Empty when nothing was recalled.
  List<ChatMessage> get lastRecalled => _lastRecalled;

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
    this.compactAtFraction = 0.8,
    this.recallExchanges = 0,
    this.options = const GenerationOptions(),
  }) : assert(maxHistoryTurns > 0),
       assert(
         trimHistoryTo == null ||
             (trimHistoryTo >= 0 && trimHistoryTo < maxHistoryTurns),
       ),
       assert(compactToFraction > 0 && compactToFraction <= 1),
       assert(maxFacts >= 0),
       assert(maxTranscriptEntries == null || maxTranscriptEntries > 0),
       assert(
         compactAtFraction == null ||
             (compactAtFraction > 0 && compactAtFraction <= 1),
       ),
       assert(recallExchanges >= 0),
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
    double? compactAtFraction = 0.8,
    int recallExchanges = 0,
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
      compactAtFraction: compactAtFraction,
      recallExchanges: recallExchanges,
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
    double? compactAtFraction = 0.8,
    int recallExchanges = 0,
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
            compactAtFraction: compactAtFraction,
            recallExchanges: recallExchanges,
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
            compactAtFraction: compactAtFraction,
            recallExchanges: recallExchanges,
            options: options,
          );
    BitNetLog.log(
      'session',
      'opened: ${session._transcript.length} messages, ${session._facts.length} facts',
    );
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
  /// template and re-fitted to its context. With [restoreSnapshot], a saved
  /// KV snapshot of this same model is loaded, so the next turn does not
  /// re-read the window. [engine] must be loaded for that.
  ///
  /// Then, in the background (a message sent meanwhile waits for it), the
  /// window is measured ([contextUsage]) and, when it is over
  /// [compactAtFraction] of this model's budget (e.g. a model with a
  /// smaller context), compacted and read into the KV cache. With
  /// [prewarm], the window is read into the cache even when it was not
  /// compacted (a no-op when the snapshot was restored), so the first reply
  /// starts without re-reading it.
  ///
  /// Returns whether a KV snapshot was restored.
  Future<bool> attachEngine(
    BitNetEngine engine, {
    bool restoreSnapshot = true,
    bool prewarm = false,
  }) async {
    await _enqueue(() async {
      _engine = engine;
      _lastPromptStats = null;
      _contextUsage = null;
      _snapshotDirty = false;
      _applyGeneratedText();
      BitNetLog.log('session', 'engine attached: ${engine.model.id}');
    });
    final restored = restoreSnapshot && await this.restoreSnapshot();
    _enqueue(() => _maintain(engine, warm: prewarm)).ignore();
    return restored;
  }

  /// Stops the running turn (and any compaction between turns), waits for
  /// it to settle, and detaches the engine. Returns it (not disposed: that is the caller's job), or `null`
  /// when none was attached. The conversation is kept.
  Future<BitNetEngine?> detachEngine() async {
    final e = _engine;
    _detaching = e; // skips the rest of any compaction between turns
    await e?.cancelGeneration();
    return _enqueue(() async {
      final e = _engine;
      _engine = null;
      _detaching = null;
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
    _lastRecalled = const [];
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
    final message = _transcript[u];
    _transcript.removeRange(u, _transcript.length);
    // The same message in the window. It is not there when it was never
    // answered (the app closed first) or was compacted away.
    var h = _history.indexWhere((t) => _turnIds[t] == message.id);
    if (h == -1) {
      // A window saved without ids: its last user turn, if it is this one.
      final last = _history.lastIndexWhere((t) => t.role == ChatRole.user);
      if (last != -1 &&
          _turnIds[_history[last]] == null &&
          _history[last].content == message.text) {
        h = last;
      }
    }
    if (h != -1) _history.removeRange(h, _history.length);
    return message.text;
  }

  /// Compacts now instead of when the window fills up: drops the oldest
  /// turns down to [trimHistoryTo] entries and, with
  /// [summarizeDroppedTurns], adds the facts they state to [facts]. With a
  /// loaded engine, the shorter window is then read into the KV cache, so
  /// the next turn does not wait for it; without one, the facts are listed
  /// on the next turn.
  Future<void> compact() => _enqueue(() async {
    _dropOldest(trimHistoryTo);
    _dropLeadingAssistant();
    _autoSave();
    final e = _engine;
    if (e != null && e.isLoaded) await _maintain(e, warm: true);
  });

  // -------------------------------------------------------------------- chat

  /// Streams the assistant's reply to [message].
  ///
  /// Both turns are appended to [history] and [transcript]: the message at
  /// once, the reply when it completes. If the stream is cancelled
  /// mid-reply, the partial reply is kept (marked
  /// [ChatMessage.interrupted]); if it fails (or produced nothing), the
  /// message is rolled back so the conversation never holds an unanswered
  /// message. A save while the reply is being generated stores the partial
  /// reply the same way.
  ///
  /// Throws [BitNetNotLoadedException] synchronously if no loaded engine is
  /// attached; emits [BitNetPromptTooLongException] if [message] alone does
  /// not fit in the context window.
  Stream<String> chat(String message, {GenerationOptions? options}) {
    final engine = _requireEngine();
    final o = (options ?? this.options).copyWith(cacheSlot: _chatSlot);
    final out = StreamController<String>();
    _InFlight? flight;
    StreamSubscription<TokenEvent>? sub;
    var consumerGone = false;
    var settled = false;
    final finished = Completer<void>();

    void settle({required bool keepReply}) {
      if (settled) return;
      settled = true;
      final f = flight;
      if (identical(_inFlight, f)) _inFlight = null;
      if (f != null) {
        final generated = _cutAtStopMarker(f.reply.toString(), engine);
        final text = generated.trim();
        if (keepReply && text.isNotEmpty) {
          BitNetLog.log('session', 'chat reply ${text.length}ch');
          final turn = ChatTurn(ChatRole.assistant, text);
          // Rendered verbatim in later prompts, so they match the KV cache.
          _generated[turn] = _Generated(generated, engine.model.id);
          generatedText[turn] = generated;
          _turnIds[turn] = f.replyId;
          _history.add(turn);
          _addMessage(
            ChatMessage(
              ChatRole.assistant,
              text,
              DateTime.now(),
              id: f.replyId,
              interrupted: consumerGone || f.stopped,
            ),
          );
          _trimToCap();
          // Compact (if needed) while the user reads the reply.
          _enqueue(() => _maintain(engine)).ignore();
        } else {
          if (_history.isNotEmpty && identical(_history.last, f.user)) {
            _history.removeLast();
          }
          if (_transcript.isNotEmpty &&
              _transcript.last.id == f.userMessage.id) {
            _transcript.removeLast();
          }
        }
        _autoSave();
      }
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
      final userMessage = ChatMessage(ChatRole.user, message, DateTime.now());
      final userTurn = ChatTurn(ChatRole.user, message);
      _turnIds[userTurn] = userMessage.id;
      _history.add(userTurn);
      _addMessage(userMessage);
      final f = flight = _inFlight = _InFlight(userTurn, userMessage, engine);
      try {
        _recall(userTurn);
        final prompt = await _fitChatPrompt(engine, o);
        if (consumerGone) {
          settle(keepReply: false);
          return;
        }
        _snapshotDirty = true;
        // The model writes the space before its first word itself (the cue
        // ends on the role label); don't show leading whitespace.
        var leading = true;
        sub = engine
            .generateTokens(prompt, options: o)
            .listen(
              (e) {
                if (e.prompt != null) _lastPromptStats = e.prompt;
                f.reply.write(e.text);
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

  /// Tokens a chat prompt may use: the context minus room for the reply.
  static int _budget(BitNetEngine engine, GenerationOptions o) =>
      engine.model.contextLength - (o.maxNewTokens == 0 ? 256 : o.maxNewTokens);

  /// [turns] as the model sees them: a user turn with recalled exchanges
  /// carries them before its text.
  List<ChatTurn> _promptTurns(List<ChatTurn> turns) => [
    for (final t in turns)
      if (_recalls[t] case final r?)
        ChatTurn(t.role, '${r.text}\n\n${t.content.trim()}')
      else
        t,
  ];

  /// The chat prompt for the current window.
  String _windowPrompt(BitNetEngine engine) =>
      _templateFor(engine).format(_promptTurns(_history), _chatSystemPrompt);

  Future<int> _countWindow(BitNetEngine engine, GenerationOptions o) =>
      engine.countTokens(_windowPrompt(engine), addBos: o.addBos);

  /// Formats the window into a prompt that leaves room for the reply,
  /// compacting the oldest turns as needed.
  Future<String> _fitChatPrompt(
    BitNetEngine engine,
    GenerationOptions o,
  ) async {
    _trimToCap();
    final reserve = o.maxNewTokens == 0 ? 256 : o.maxNewTokens;
    final budget = _budget(engine, o);
    while (true) {
      final prompt = _windowPrompt(engine);
      final n = await engine.countTokens(prompt, addBos: o.addBos);
      _contextUsage = ContextUsage(promptTokens: n, budget: budget);
      if (n <= budget) {
        if (_dropped.isEmpty) return prompt;
        // Facts from the turns just dropped; they lengthen the prompt, so
        // it is measured again.
        await _summarizeDropped(engine, o);
        continue;
      }
      if (!_canDropFirstExchange) {
        // Only the new message is left. Without what it recalled it may fit.
        final last = _history.last;
        if (_recalls[last] != null) {
          _recalls[last] = null;
          _lastRecalled = const [];
          continue;
        }
        throw BitNetPromptTooLongException(
          'message needs $n tokens; ${budget < 0 ? 0 : budget} available '
          '(context ${engine.model.contextLength} minus $reserve reserved '
          'for the reply)',
        );
      }
      await _compactTo((budget * compactToFraction).floor(), engine, o);
    }
  }

  /// Whether the window holds more than its last exchange, so its first
  /// exchange can be dropped.
  bool get _canDropFirstExchange {
    for (var i = 1; i < _history.length; i++) {
      if (_history[i].role == ChatRole.user) return true;
    }
    return false;
  }

  /// Drops the oldest whole exchanges until the prompt is at most [target]
  /// tokens, or only the last exchange is left.
  Future<void> _compactTo(
    int target,
    BitNetEngine engine,
    GenerationOptions o,
  ) async {
    final before = _history.length;
    while (_canDropFirstExchange) {
      // The first exchange: a user turn and the replies up to the next one.
      var end = 1;
      while (_history[end].role != ChatRole.user) {
        end++;
      }
      _forget(0, end);
      _dropLeadingAssistant();
      if (await _countWindow(engine, o) <= target) break;
    }
    BitNetLog.log(
      'session',
      'compacted: ${before - _history.length} entries dropped, ${_history.length} left',
    );
  }

  /// Between turns: measures the window ([contextUsage]), compacts it when
  /// it is over [compactAtFraction], lists the facts of dropped turns, and
  /// then reads the new window into the chat's KV cache (also with [warm]),
  /// so the next turn reuses it instead of waiting for it.
  ///
  /// Runs on [_chain]: a message sent meanwhile waits, as it would have
  /// waited for the same work on its own turn. Never throws.
  Future<void> _maintain(BitNetEngine engine, {bool warm = false}) async {
    bool gone() =>
        !identical(_engine, engine) ||
        identical(_detaching, engine) ||
        !engine.isLoaded;
    if (gone()) return;
    final o = options.copyWith(cacheSlot: _chatSlot);
    try {
      final budget = _budget(engine, o);
      var n = await _countWindow(engine, o);
      _contextUsage = ContextUsage(promptTokens: n, budget: budget);
      var changed = false;
      final at = compactAtFraction;
      if (at != null &&
          at > compactToFraction &&
          n > budget * at &&
          _canDropFirstExchange) {
        BitNetLog.log('session', 'window at $n of $budget tokens: compacting');
        await _compactTo((budget * compactToFraction).floor(), engine, o);
        changed = true;
      }
      if (_dropped.isNotEmpty && !gone()) {
        await _summarizeDropped(engine, o);
        changed = true;
      }
      if (gone()) return;
      if (changed) {
        n = await _countWindow(engine, o);
        _contextUsage = ContextUsage(promptTokens: n, budget: budget);
        _autoSave();
      }
      if ((changed || warm) && _history.isNotEmpty && !gone()) {
        await _prewarm(engine, o);
      }
    } catch (e) {
      // The next turn compacts and re-reads as needed.
      BitNetLog.log('session', 'compacting between turns failed: $e');
    }
  }

  /// Reads the window into the chat's KV cache: generates one token after
  /// it, which the next turn's prompt does not reuse (it diverges there).
  Future<void> _prewarm(BitNetEngine engine, GenerationOptions o) async {
    final sw = Stopwatch()..start();
    PromptStats? stats;
    await for (final e in engine.generateTokens(
      _windowPrompt(engine),
      options: GenerationOptions.precise(
        maxNewTokens: 1,
        cacheSlot: _chatSlot,
        addBos: o.addBos,
      ),
    )) {
      stats ??= e.prompt;
    }
    _snapshotDirty = true;
    BitNetLog.log(
      'session',
      'window read into the cache in ${sw.elapsedMilliseconds} ms${stats == null ? '' : ': $stats'}',
    );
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
      while (cut < _history.length &&
          _history[cut].role == ChatRole.assistant) {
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
    final facts =
        'Facts the user shared earlier in this conversation '
        '("I" and "my" mean the user):\n'
        '${_facts.map((f) => '- $f').join('\n')}';
    return sys == null || sys.isEmpty ? facts : '$sys\n\n$facts';
  }

  // Measured on BitNet 2B-4T: asked for "Topic: fact" lines, the model
  // copied the headings ("Topic: Name: Sara") and mixed in its advice; this
  // wording kept every fact. It answers in the first person ("My name is
  // Sara."), which the facts header in the system prompt accounts for.
  static const _kFactsRequest =
      'List every fact I told you about myself in this conversation (my '
      'name, numbers, goals, decisions), one short line each. Only what I '
      'said, not your advice. If there are none, write: None';

  /// Adds the facts the user stated in the dropped turns to [facts].
  ///
  /// The dropped turns open the prompt the chat's KV cache holds (they were
  /// the start of the window), so the request is asked as the next turn
  /// after them, in the chat's cache slot: the model reads only the request
  /// itself, not the dropped turns again. The request is the last turn, so
  /// a small model answers it rather than continuing the conversation.
  /// Facts are appended rather than re-summarised: folding the old list
  /// into a new one loses facts with a small model.
  ///
  /// When the dropped turns are too long for one prompt (dropped by several
  /// compactions without an engine), only the user's messages are given,
  /// as a fresh prompt.
  Future<void> _summarizeDropped(
    BitNetEngine engine,
    GenerationOptions o,
  ) async {
    final dropped = List<ChatTurn>.of(_dropped);
    _dropped.clear();
    final said = [
      for (final t in dropped)
        if (t.role == ChatRole.user && t.content.trim().isNotEmpty)
          t.content.trim(),
    ];
    if (said.isEmpty) return;
    final template = _templateFor(engine);
    var prompt = template.format([
      ..._promptTurns(dropped),
      const ChatTurn(ChatRole.user, _kFactsRequest),
    ], _chatSystemPrompt);
    var slot = _chatSlot;
    if (await engine.countTokens(prompt, addBos: o.addBos) >
        _budget(engine, _kMemoryOptions)) {
      prompt = template.format([
        ChatTurn(
          ChatRole.user,
          'Messages from the user:\n'
          '${said.map((m) => '- $m').join('\n')}\n\n'
          'List every fact the user stated about themselves (name, '
          'numbers, goals, decisions), one short line each. If there are '
          'none, write: None',
        ),
      ], null);
      slot = _taskSlot;
    }
    try {
      final sw = Stopwatch()..start();
      final buf = StringBuffer();
      PromptStats? stats;
      var generated = 0;
      await for (final e in engine.generateTokens(
        prompt,
        options: _kMemoryOptions.copyWith(cacheSlot: slot, addBos: o.addBos),
      )) {
        stats ??= e.prompt;
        generated += e.logprobs.isEmpty ? 1 : e.logprobs.length;
        buf.write(e.text);
      }
      if (slot == _chatSlot) _snapshotDirty = true;
      final before = _facts.length;
      for (final f in _parseFacts(_sanitizeReply(buf.toString(), engine))) {
        if (!_isUsefulFact(f)) continue;
        _facts
          ..remove(f)
          ..add(f);
      }
      _capFacts();
      BitNetLog.log(
        'session',
        'memory: ${_facts.length} facts (${_facts.length - before} new) in '
            '${sw.elapsedMilliseconds} ms, $generated tokens generated'
            '${stats == null ? '' : ', $stats'}',
      );
    } catch (e) {
      // Missing facts are better than a failed turn: carry on without them.
      BitNetLog.log('session', 'summary of dropped turns failed: $e');
    }
  }

  // ------------------------------------------------------------------ recall

  /// Puts the earlier exchanges that match [turn]'s text, among those no
  /// longer in the window, before it (see [recallExchanges]).
  void _recall(ChatTurn turn) {
    _lastRecalled = const [];
    if (recallExchanges <= 0) return;
    final currentId = _turnIds[turn];
    final shown = <String>{
      for (final t in _history) ...[?_turnIds[t], ...?_recalls[t]?.ids],
    };
    // An exchange: a user message and the replies after it.
    final exchanges = <List<ChatMessage>>[];
    for (final m in _transcript) {
      if (m.id == currentId) continue;
      if (m.role == ChatRole.user) {
        exchanges.add([m]);
      } else if (exchanges.isNotEmpty) {
        exchanges.last.add(m);
      }
    }
    if (!exchanges.any((x) => !x.any((m) => shown.contains(m.id)))) return;
    // Every exchange is indexed, so a word's weight says how rare it is in
    // the whole conversation; only those out of the window are recalled.
    final retriever = Bm25Retriever([
      for (var i = 0; i < exchanges.length; i++)
        KnowledgeChunk(
          id: exchanges[i].first.id,
          text: exchanges[i].map((m) => m.text).join('\n'),
          source: 'transcript',
          chunkIndex: i,
        ),
    ], tokenize: _recallTokens);
    final hits = [
      for (final h in retriever.query(turn.content, k: exchanges.length))
        if (h.score >= _kMinRecallScore &&
            !exchanges[h.chunk.chunkIndex].any((m) => shown.contains(m.id)))
          h.chunk.chunkIndex,
    ].take(recallExchanges).toList()..sort(); // oldest first
    if (hits.isEmpty) return;
    final picked = [for (final i in hits) ...exchanges[i]];
    final text = StringBuffer('Earlier in this conversation:');
    for (final m in picked) {
      text.write(
        '\n${m.role == ChatRole.user ? 'I said' : 'You said'}: '
        '${_clip(m.text)}',
      );
    }
    _recalls[turn] = _Recall(text.toString(), [for (final m in picked) m.id]);
    _lastRecalled = List.unmodifiable(picked);
    BitNetLog.log('session', 'recalled ${hits.length} earlier exchanges');
  }

  /// Lowest BM25 score worth recalling: about one word that is rare in the
  /// conversation. Words that most exchanges use score lower.
  static const double _kMinRecallScore = 0.8;

  static const int _kRecallChars = 300;

  static String _clip(String text) {
    final t = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return t.length <= _kRecallChars
        ? t
        : '${t.substring(0, _kRecallChars).trimRight()}…';
  }

  static final RegExp _kWord = RegExp(r'[\p{L}\p{N}]+', unicode: true);

  /// Words of [text] that say what it is about: any script, lowercased,
  /// without the words every chat message uses.
  static List<String> _recallTokens(String text) => [
    for (final m in _kWord.allMatches(text.toLowerCase()))
      if (m[0]!.length > 1 && !_kChatStopwords.contains(m[0])) m[0]!,
  ];

  static const Set<String> _kChatStopwords = {
    'about',
    'after',
    'again',
    'all',
    'also',
    'am',
    'an',
    'and',
    'any',
    'are',
    'as',
    'at',
    'be',
    'been',
    'but',
    'by',
    'can',
    'could',
    'did',
    'do',
    'does',
    'for',
    'from',
    'get',
    'got',
    'had',
    'has',
    'have',
    'he',
    'her',
    'here',
    'him',
    'his',
    'how',
    'if',
    'in',
    'into',
    'is',
    'it',
    'its',
    'just',
    'know',
    'let',
    'like',
    'me',
    'mine',
    'more',
    'much',
    'my',
    'no',
    'not',
    'now',
    'of',
    'ok',
    'okay',
    'on',
    'one',
    'or',
    'our',
    'please',
    'remind',
    'said',
    'say',
    'she',
    'should',
    'so',
    'some',
    'tell',
    'than',
    'thank',
    'thanks',
    'that',
    'the',
    'their',
    'them',
    'then',
    'there',
    'these',
    'they',
    'this',
    'to',
    'too',
    'told',
    'us',
    'very',
    'want',
    'was',
    'we',
    'were',
    'what',
    'when',
    'where',
    'which',
    'who',
    'why',
    'will',
    'with',
    'would',
    'yes',
    'you',
    'your',
    'yours',
  };

  /// Longest fact kept: "one short line each". A longer line is a message
  /// copied whole (e.g. a list of 20 expenses), not a fact.
  static const int _kMaxFactChars = 160;

  /// Whether [fact] is worth keeping. Measured on BitNet 2B-4T, the model
  /// also lists lines that are not facts about the user: a long message
  /// copied whole, and the system prompt in the first person ("I am a
  /// friendly finance assistant."), since some templates put the system
  /// prompt in the first user turn.
  bool _isUsefulFact(String fact) {
    if (fact.length > _kMaxFactChars) return false;
    final sys = _systemPrompt;
    if (sys == null) return true;
    final words = _recallTokens(fact);
    if (words.isEmpty) return true;
    final sysWords = _recallTokens(sys).toSet();
    final shared = words.where(sysWords.contains).length;
    return shared / words.length < 0.75;
  }

  /// Splits the model's fact list into facts, dropping bullets and the
  /// "None" / "Not provided" lines a small model writes for empty fields.
  static List<String> _parseFacts(String reply) {
    const empty = {
      'none',
      'not provided',
      'not mentioned',
      'not stated',
      'n/a',
      'unknown',
      'not specified',
    };
    final facts = <String>[];
    for (var line in reply.split('\n')) {
      line = line
          .trim()
          .replaceFirst(RegExp(r'^([-*•]|\d+[.)])\s*'), '')
          .trim();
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
  ///
  /// Called while a reply is being generated (e.g. the app is going to the
  /// background), it saves the reply so far, marked
  /// [ChatMessage.interrupted]; before the first word, the message itself is
  /// marked, and left out of the window. Restored, the conversation is then
  /// valid for the model either way.
  Map<String, Object?> toJson() {
    final window = [for (final t in _history) _windowEntry(t)];
    var transcript = [for (final m in _transcript) m.toJson()];
    final f = _inFlight;
    if (f != null) {
      final generated = _cutAtStopMarker(f.reply.toString(), f.engine);
      final text = generated.trim();
      if (text.isNotEmpty) {
        window.add({
          'id': f.replyId,
          'role': ChatRole.assistant.name,
          'text': text,
          'raw': generated,
          'model': f.engine.model.id,
        });
        transcript.add(
          ChatMessage(
            ChatRole.assistant,
            text,
            DateTime.now(),
            id: f.replyId,
            interrupted: true,
          ).toJson(),
        );
      } else {
        window.removeWhere((w) => w['id'] == f.userMessage.id);
        transcript = [
          for (final m in _transcript)
            (m.id == f.userMessage.id ? m._asInterrupted() : m).toJson(),
        ];
      }
    }
    return {
      'format': jsonFormat,
      'systemPrompt': _systemPrompt,
      'transcript': transcript,
      'window': window,
      'facts': List<String>.of(_facts),
      'pendingDropped': [
        for (final t in _dropped) {'role': t.role.name, 'text': t.content},
      ],
    };
  }

  Map<String, Object?> _windowEntry(ChatTurn t) => {
    'id': ?_turnIds[t],
    'role': t.role.name,
    'text': t.content,
    if (_generated[t] case final g?) ...{'raw': g.text, 'model': g.modelId},
    if (_recalls[t] case final r?) 'recall': {'text': r.text, 'ids': r.ids},
  };

  void _restore(Map<String, Object?> json) {
    final format = json['format'];
    if (format is! int || format > jsonFormat) {
      throw FormatException(
        'Not a saved BitNetSession, or saved by a newer version '
        '(format $format; this version reads up to $jsonFormat).',
      );
    }
    try {
      _systemPrompt = json['systemPrompt'] as String?;
      for (final m in json['transcript'] as List? ?? const []) {
        _transcript.add(
          ChatMessage.fromJson((m as Map).cast<String, Object?>()),
        );
      }
      for (final w in json['window'] as List? ?? const []) {
        final m = (w as Map).cast<String, Object?>();
        final turn = ChatTurn(
          ChatRole.values.byName(m['role'] as String),
          m['text'] as String,
        );
        _turnIds[turn] = m['id'] as String?;
        final raw = m['raw'] as String?;
        final model = m['model'] as String?;
        if (raw != null && model != null) {
          _generated[turn] = _Generated(raw, model);
        }
        if (m['recall'] case final Map r) {
          _recalls[turn] = _Recall(
            r['text'] as String,
            (r['ids'] as List).cast<String>().toList(),
          );
        }
        _history.add(turn);
      }
      _facts.addAll((json['facts'] as List? ?? const []).cast<String>());
      for (final d in json['pendingDropped'] as List? ?? const []) {
        final m = (d as Map).cast<String, Object?>();
        _dropped.add(
          ChatTurn(
            ChatRole.values.byName(m['role'] as String),
            m['text'] as String,
          ),
        );
      }
    } on TypeError catch (e) {
      throw FormatException('Malformed saved BitNetSession: $e');
    } on ArgumentError catch (e) {
      throw FormatException('Malformed saved BitNetSession: $e');
    }
    _closeUnansweredTurn();
    _capFacts();
    _applyGeneratedText();
  }

  /// A window saved by an earlier version while a reply was being generated
  /// ends on the unanswered user message: the next message would follow it
  /// directly. It is taken out of the window and marked interrupted.
  void _closeUnansweredTurn() {
    if (_history.isEmpty || _history.last.role != ChatRole.user) return;
    final turn = _history.removeLast();
    final id = _turnIds[turn];
    final i = id != null
        ? _transcript.lastIndexWhere((m) => m.id == id)
        : _transcript.lastIndexWhere(
            (m) => m.role == ChatRole.user && m.text == turn.content,
          );
    if (i != -1) _transcript[i] = _transcript[i]._asInterrupted();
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
      BitNetLog.log(
        'session',
        'snapshot saved: $n tokens in ${sw.elapsedMilliseconds} ms',
      );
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
      BitNetLog.log(
        'session',
        'snapshot is for ${snap.meta['modelId']}, not ${e.model.id}: not loaded',
      );
      return false;
    }
    try {
      final sw = Stopwatch()..start();
      final n = await e.loadCache(_chatSlot, snap.path);
      BitNetLog.log(
        'session',
        'snapshot restored: $n tokens in ${sw.elapsedMilliseconds} ms',
      );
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

  /// Completes once every turn and operation queued so far has finished,
  /// including the compaction that may follow a reply
  /// ([compactAtFraction]).
  Future<void> whenIdle() => _enqueue(() async {});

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
      ..writeln(
        (instructions ?? 'Extract structured data from the text.').trim(),
      )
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
    final prompt = _templateFor(
      engine,
    ).format([ChatTurn(ChatRole.user, text.trim())], system.toString().trim());

    final events = <TokenEvent>[];
    await for (final e in engine.generateTokens(
      prompt,
      options: GenerationOptions.precise(
        maxNewTokens: maxNewTokens,
        grammar: shape.toGbnf(),
        cacheSlot: _taskSlot,
      ),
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
        ..writeln(
          'Use the following context to answer the question. '
          'If the answer is not in the context, say you do not know.',
        )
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

  Future<String> _oneShot(
    String userText,
    GenerationOptions? options, {
    bool withSystemPrompt = true,
  }) async {
    final engine = _requireEngine();
    final prompt = _templateFor(engine).format([
      ChatTurn(ChatRole.user, userText),
    ], withSystemPrompt ? _systemPrompt : null);
    final buf = StringBuffer();
    final o = (options ?? this.options).copyWith(cacheSlot: _taskSlot);
    await for (final e in engine.generateTokens(prompt, options: o)) {
      buf.write(e.text);
    }
    return _sanitizeReply(buf.toString(), engine);
  }

  /// Stops the running generation (chat, extract, summarize or assist). Its
  /// stream / Future completes with what was produced so far; a chat reply
  /// is kept, marked [ChatMessage.interrupted]. No-op if idle.
  Future<void> stop() {
    _inFlight?.stopped = true;
    return _engine?.cancelGeneration() ?? Future<void>.value();
  }
}
