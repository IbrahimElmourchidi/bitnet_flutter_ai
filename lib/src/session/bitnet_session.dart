import 'dart:async';
import 'dart:convert';

import '../diagnostics/bitnet_log.dart';
import '../engine/bitnet_engine.dart';
import '../engine/generation_options.dart';
import '../exceptions/bitnet_exception.dart';
import '../model/bitnet_model_info.dart';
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

/// Output style for [BitNetSession.summarize].
enum SummaryStyle {
  /// One short paragraph.
  paragraph,

  /// 3–7 concise bullets.
  bullets,

  /// A single sentence.
  tldr,
}

/// High-level, prompt-template-aware API over a [BitNetEngine].
///
/// * [chat] — multi-turn conversation with automatic history management.
/// * [extract] — structured JSON extraction with per-field confidence
///   (grammar-constrained, so the output always parses).
/// * [summarize] / [assist] — stateless one-shot helpers.
///
/// ```dart
/// final engine = BitNetEngine(model: BitNetCatalog.defaultModel);
/// await engine.load();
/// final session = BitNetSession(engine: engine,
///     systemPrompt: 'You are a friendly finance assistant.');
/// await for (final text in session.chat('How can I save more?')) {
///   stdout.write(text);
/// }
/// ```
///
/// The prompt template comes from `engine.model`, so it always matches the
/// loaded weights. Several sessions may share one engine (e.g. an extractor
/// and an advisor chat); their generations are queued, never interleaved. A
/// session does not own its engine — dispose the engine yourself.
///
/// Each turn sends the whole conversation, and the engine reuses the part it
/// has already processed (its KV cache), so a turn costs about the new
/// message plus the reply. Every session keeps its own cache slots — one for
/// [chat], one for [extract] / [summarize] / [assist] — so sessions sharing
/// an engine, and a session's one-shot helpers, don't make the chat start
/// over. [lastPromptStats] shows how much was reused.
class BitNetSession {
  final BitNetEngine engine;

  /// Hard cap on remembered turns (user + assistant entries). Within the cap,
  /// [chat] also drops the oldest turns whenever the prompt would not leave
  /// room for the reply in the model's context window.
  final int maxHistoryTurns;

  /// How many entries are left when the history goes over [maxHistoryTurns]
  /// (or out of context budget): the oldest turns are dropped in one block
  /// down to this many, not one turn at a time.
  ///
  /// Each turn re-sends the whole history, and the native engine reuses the
  /// part of the prompt it has already processed. Dropping the oldest turn
  /// changes the start of the prompt, so the whole history is processed
  /// again. Dropping a block pays that cost once per block instead of on
  /// every turn after the cap. Defaults to half of [maxHistoryTurns].
  final int trimHistoryTo;

  /// Whether the facts the user stated in turns dropped from the history are
  /// kept, so the model still knows them (a name, an income, a goal).
  ///
  /// When a block of turns is dropped, the next [chat] call first asks the
  /// model to list the facts the user stated in the dropped messages. They
  /// are added to [memory], and every later prompt carries them after the
  /// system prompt. This costs one extra generation on the turns where a
  /// block is dropped, and none on the others. The assistant's own replies
  /// are not summarised.
  final bool summarizeDroppedTurns;

  /// Decoding defaults for [chat], [summarize] and [assist]. ([extract]
  /// always decodes greedily.)
  final GenerationOptions options;

  final List<ChatTurn> _history = <ChatTurn>[];
  String? _systemPrompt;

  /// Turns dropped since the last summary (only with summarizeDroppedTurns).
  final List<ChatTurn> _dropped = <ChatTurn>[];

  /// Facts the user stated in dropped turns, oldest first.
  final List<String> _facts = <String>[];

  /// At most this many facts are kept in [memory]; the oldest go first.
  static const int _kMaxFacts = 12;

  /// Chat turns run strictly in order: a turn's prompt is built only once the
  /// previous turn has settled, so its reply is part of the history.
  Future<void> _chatChain = Future<void>.value();

  /// KV cache slots (see [GenerationOptions.cacheSlot]): one for the chat,
  /// one for the one-shot helpers, unique to this session. Slot 0 is left to
  /// direct engine calls.
  static int _nextSlot = 1;
  final int _chatSlot = _nextSlot++;
  final int _taskSlot = _nextSlot++;

  PromptStats? _lastPromptStats;

  /// How the last [chat] turn's prompt used the engine's KV cache: its size
  /// and how many tokens were reused instead of processed again. `null`
  /// before the first turn, or when the engine does not report it.
  PromptStats? get lastPromptStats => _lastPromptStats;

  BitNetSession({
    required this.engine,
    String? systemPrompt,
    this.maxHistoryTurns = 12,
    int? trimHistoryTo,
    this.summarizeDroppedTurns = false,
    this.options = const GenerationOptions(),
  })  : assert(maxHistoryTurns > 0),
        assert(trimHistoryTo == null ||
            (trimHistoryTo >= 0 && trimHistoryTo < maxHistoryTurns)),
        trimHistoryTo = trimHistoryTo ?? maxHistoryTurns ~/ 2,
        _systemPrompt = systemPrompt; // ignore: prefer_initializing_formals

  /// The model this session formats prompts for (always `engine.model`).
  BitNetModelInfo get model => engine.model;

  ChatTemplateSpec get _template => chatTemplateFor(model.chatTemplate);

  /// Read-only view of the running conversation.
  List<ChatTurn> get history => List.unmodifiable(_history);

  /// The system prompt prepended to every [chat] turn.
  String? get systemPrompt => _systemPrompt;

  /// Replaces the system prompt. Pass `null` to remove it.
  void setSystemPrompt(String? prompt) => _systemPrompt = prompt;

  /// Facts the user stated in turns that were dropped from [history], one
  /// per line, or `null` when there are none. Only kept with
  /// [summarizeDroppedTurns].
  String? get memory => _facts.isEmpty ? null : _facts.join('\n');

  /// Wipes the conversation history and [memory] (keeps the system prompt).
  void clearHistory() {
    _history.clear();
    _dropped.clear();
    _facts.clear();
  }

  // -------------------------------------------------------------------- chat

  /// Streams the assistant's reply to [message].
  ///
  /// Both turns are appended to [history] once the reply completes. If the
  /// stream is cancelled mid-reply, the partial reply is kept; if it fails
  /// (or produced nothing), the user turn is rolled back so the history never
  /// holds an unanswered message.
  ///
  /// Throws [BitNetNotLoadedException] synchronously if the engine is not
  /// loaded; emits [BitNetPromptTooLongException] if [message] alone does not
  /// fit in the context window.
  Stream<String> chat(String message, {GenerationOptions? options}) {
    if (!engine.isLoaded) throw const BitNetNotLoadedException();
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
      final generated = _cutAtStopMarker(reply.toString());
      final text = generated.trim();
      if (keepReply && text.isNotEmpty) {
        BitNetLog.log('session', 'chat reply ${text.length}ch');
        final turn = ChatTurn(ChatRole.assistant, text);
        // Rendered verbatim in later prompts, so they match the KV cache.
        generatedText[turn] = generated;
        _history.add(turn);
        _trimToCap();
      } else if (_history.isNotEmpty && _history.last.role == ChatRole.user) {
        _history.removeLast();
      }
      if (!finished.isCompleted) finished.complete();
    }

    out.onCancel = () async {
      consumerGone = true;
      // Cancelling the engine subscription stops the model (native: at once).
      await sub?.cancel();
      settle(keepReply: true);
    };

    _chatChain = _chatChain.then((_) async {
      if (consumerGone) return;
      _history.add(ChatTurn(ChatRole.user, message));
      try {
        final prompt = await _fitChatPrompt(o);
        if (consumerGone) {
          settle(keepReply: false);
          return;
        }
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

  /// Formats the history into a prompt that leaves room for the reply,
  /// dropping the oldest turns as needed.
  Future<String> _fitChatPrompt(GenerationOptions o) async {
    _trimToCap();
    final reserve = o.maxNewTokens == 0 ? 256 : o.maxNewTokens;
    final budget = model.contextLength - reserve;
    while (true) {
      if (_dropped.isNotEmpty) await _summarizeDropped();
      final prompt = _template.format(_history, _chatSystemPrompt);
      final n = await engine.countTokens(prompt, addBos: o.addBos);
      if (n <= budget) return prompt;
      if (_history.length <= 1) {
        throw BitNetPromptTooLongException(
            'message needs $n tokens; ${budget < 0 ? 0 : budget} available '
            '(context ${model.contextLength} minus $reserve reserved for the reply)');
      }
      final keep = _history.length ~/ 2 < trimHistoryTo
          ? _history.length ~/ 2
          : trimHistoryTo;
      BitNetLog.log('session',
          'prompt $n tokens > budget $budget — dropping oldest turns to $keep');
      _dropOldest(keep);
    }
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

  /// The system prompt for [chat], followed by the [memory] facts.
  String? get _chatSystemPrompt {
    if (_facts.isEmpty) return _systemPrompt;
    final sys = _systemPrompt?.trim();
    final facts = 'Facts the user shared earlier in this conversation:\n'
        '${_facts.map((f) => '- $f').join('\n')}';
    return sys == null || sys.isEmpty ? facts : '$sys\n\n$facts';
  }

  /// Adds the facts the user stated in the dropped turns to [memory].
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
      if (_facts.length > _kMaxFacts) {
        _facts.removeRange(0, _facts.length - _kMaxFacts);
      }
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
  String _sanitizeReply(String reply) => _cutAtStopMarker(reply).trim();

  String _cutAtStopMarker(String reply) {
    var cut = -1;
    for (final m in _template.stopMarkers) {
      final idx = reply.indexOf(m);
      if (idx != -1 && (cut == -1 || idx < cut)) cut = idx;
    }
    return cut == -1 ? reply : reply.substring(0, cut);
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
    if (!engine.isLoaded) throw const BitNetNotLoadedException();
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
    final prompt = _template.format(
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
    if (!engine.isLoaded) throw const BitNetNotLoadedException();
    final prompt = _template.format([ChatTurn(ChatRole.user, userText)],
        withSystemPrompt ? _systemPrompt : null);
    final buf = StringBuffer();
    final o = (options ?? this.options).copyWith(cacheSlot: _taskSlot);
    await for (final e in engine.generateTokens(prompt, options: o)) {
      buf.write(e.text);
    }
    return _sanitizeReply(buf.toString());
  }

  /// Stops the running generation (chat, extract, summarize or assist). Its
  /// stream / Future completes with what was produced so far. No-op if idle.
  Future<void> stop() => engine.cancelGeneration();
}
