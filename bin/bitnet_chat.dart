// Command-line chat over bitnet_flutter_ai, for testing the long-running
// session without the Flutter app: the chat is saved after every turn, the
// KV snapshot on exit, and both are restored on the next run.
//
// Run through tool/chat_cli.sh, which puts the native libraries on the
// loader path:
//
//   ./tool/chat_cli.sh                         # interactive
//   ./tool/chat_cli.sh --say "My name is Sam"  # one turn, then exit
//   ./tool/chat_cli.sh --say "What is my name?"
//   ./tool/chat_cli.sh --help
//
// Pure Dart: it imports bitnet_core.dart, never Flutter.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bitnet_flutter_ai/bitnet_core.dart';
import 'package:bitnet_flutter_ai/src/engine/engine_native.dart'
    show NativeEngine;

final _usage =
    '''
bitnet_chat — a persistent on-device chat in the terminal.

Options:
  --model <id>         catalog model id (default: ${BitNetCatalog.defaultModel.id})
  --model-file <path>  the GGUF to load (default: looked up, see below)
  --store <dir>        where the chat is kept
                       (default: \$BITNET_CHAT_DIR or ~/.local/share/bitnet_flutter_ai/chat)
  --system <text>      system prompt (replaces the saved one)
  --say <message>      send one message, print the reply, save and exit
  --show               print the saved conversation and exit
  --no-snapshot        do not save / restore the KV cache
  --max-tokens <n>     reply length cap (default 512)
  --recall <n>         earlier exchanges to bring back per message (default 0)
  --compact-at <f>     compact between turns past this fraction of the
                       context (default 0.8; "off": only when a message
                       does not fit)
  --verbose            print the package's log to stderr
  --help               this text

The GGUF is looked up as <ggufFileName> in \$BITNET_MODEL_DIR,
~/.local/share/bitnet_flutter_ai and ~/.local/share/*/bitnet_flutter_ai
(where the Flutter example app downloads it).

Commands in the chat:
  /help                this list
  /history             the whole transcript
  /window              what the model sees (system prompt, facts, window)
  /facts               remembered facts
  /fact <text>         add a fact        /unfact <text>   remove one
  /undo                remove the last message and its reply
  /retry               ask the last message again
  /compact             compact the window now
  /clear               start over (/clear keep  keeps the facts)
  /save                save the chat and the KV snapshot now
  /stats               context use and cache reuse of the last turn
  /recalled            what the last message brought back (--recall)
  /models              list catalog models
  /model <id>          switch model, keeping the conversation
  /quit                save and exit (also Ctrl-D; Ctrl-C stops a reply)
''';

Future<void> main(List<String> argv) async {
  final Map<String, String?> args;
  try {
    args = _parse(argv);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n\n$_usage');
    exitCode = 64;
    return;
  }
  if (args.containsKey('help')) {
    stdout.write(_usage);
    return;
  }
  if (args.containsKey('verbose')) {
    BitNetLog.enabled = true;
    BitNetLog.sink = (line) => stderr.writeln(line);
  }

  final store = args['store'] != null
      ? FileChatStore(Directory(args['store']!))
      : await ChatStore.platformDefault();
  final snapshots = !args.containsKey('no-snapshot');
  final maxTokens = int.tryParse(args['max-tokens'] ?? '') ?? 512;
  final options = GenerationOptions(maxNewTokens: maxTokens);
  final recall = int.tryParse(args['recall'] ?? '0') ?? 0;
  final compactAt = switch (args['compact-at']) {
    null => 0.8,
    'off' => null,
    final f => double.tryParse(f) ?? 0.8,
  };

  final session = await BitNetSession.open(
    store: store,
    systemPrompt: args['system'],
    recallExchanges: recall,
    compactAtFraction: compactAt,
    options: options,
  );

  if (args.containsKey('show')) {
    _printTranscript(session);
    return;
  }

  var model = _modelById(args['model'] ?? BitNetCatalog.defaultModel.id);
  if (model == null) {
    stderr.writeln(
      'Unknown model "${args['model']}". Try /models ids: '
      '${BitNetCatalog.all.map((m) => m.id).join(', ')}',
    );
    exitCode = 64;
    return;
  }

  var engine = await _loadEngine(
    model,
    args['model-file'],
    session,
    restoreSnapshot: snapshots,
  );
  if (engine == null) {
    exitCode = 1;
    return;
  }

  Future<void> shutdown() async {
    stderr.writeln(snapshots ? 'Saving chat and KV snapshot…' : 'Saving chat…');
    final sw = Stopwatch()..start();
    await session.persist(snapshot: snapshots);
    stderr.writeln(
      'Saved in ${sw.elapsedMilliseconds} ms (${store is FileChatStore ? store.directory.path : 'store'}).',
    );
    await engine?.dispose();
  }

  // One-shot mode.
  if (args['say'] case final message?) {
    await _turn(session, session.chat(message));
    await shutdown();
    return;
  }

  // Interactive mode.
  stderr.writeln(
    session.transcript.isEmpty
        ? 'New chat with ${model.displayName}. /help for commands.'
        : 'Continuing a chat of ${session.transcript.length} messages '
              'with ${model.displayName}. /history to see it, /help for commands.',
  );

  var replying = false;
  final sigint = ProcessSignal.sigint.watch().listen((_) {
    if (replying) {
      session.stop();
    } else {
      stderr.writeln(
        '\n(Ctrl-C again while idle does nothing; /quit or Ctrl-D to exit)',
      );
    }
  });

  final lines = StreamIterator(
    stdin.transform(utf8.decoder).transform(const LineSplitter()),
  );
  while (true) {
    stdout.write('\nyou> ');
    if (!await lines.moveNext()) break; // Ctrl-D
    final line = lines.current.trim();
    if (line.isEmpty) continue;

    if (!line.startsWith('/')) {
      replying = true;
      await _turn(session, session.chat(line));
      replying = false;
      continue;
    }

    final space = line.indexOf(' ');
    final cmd = space == -1 ? line : line.substring(0, space);
    final rest = space == -1 ? '' : line.substring(space + 1).trim();
    switch (cmd) {
      case '/quit' || '/exit':
        await sigint.cancel();
        await shutdown();
        return;
      case '/help':
        stdout.write(_usage.substring(_usage.indexOf('Commands in the chat:')));
      case '/history':
        _printTranscript(session);
      case '/window':
        stdout.writeln('system: ${session.systemPrompt ?? '(none)'}');
        stdout.writeln(
          'facts:  ${session.facts.isEmpty ? '(none)' : session.facts.join(' | ')}',
        );
        for (final t in session.history) {
          stdout.writeln('${t.role.name.padRight(9)} ${_oneLine(t.content)}');
        }
      case '/facts':
        stdout.writeln(
          session.facts.isEmpty
              ? '(no facts yet)'
              : session.facts.map((f) => '- $f').join('\n'),
        );
      case '/fact':
        session.addFact(rest);
        stdout.writeln('Remembered: $rest');
      case '/unfact':
        stdout.writeln(
          session.removeFact(rest) ? 'Forgotten.' : 'No such fact.',
        );
      case '/undo':
        final undone = await session.undoLastExchange();
        stdout.writeln(
          undone == null ? 'Nothing to undo.' : 'Removed: ${_oneLine(undone)}',
        );
      case '/retry':
        replying = true;
        await _turn(session, session.regenerate());
        replying = false;
      case '/compact':
        await session.compact();
        stdout.writeln(
          'Window: ${session.history.length} entries, '
          '${session.facts.length} facts.',
        );
      case '/clear':
        await session.clear(keepFacts: rest == 'keep');
        stdout.writeln('Started over.');
      case '/save':
        final sw = Stopwatch()..start();
        await session.save();
        final snap = snapshots && await session.saveSnapshot();
        stdout.writeln(
          'Saved${snap ? ' with KV snapshot' : ''} '
          'in ${sw.elapsedMilliseconds} ms.',
        );
      case '/stats':
        _printStats(session);
      case '/recalled':
        final r = session.lastRecalled;
        stdout.writeln(
          r.isEmpty
              ? '(nothing recalled for the last message)'
              : r
                    .map(
                      (m) =>
                          '${m.role == ChatRole.user ? 'you' : 'ai '}: '
                          '${_oneLine(m.text)}',
                    )
                    .join('\n'),
        );
      case '/models':
        for (final m in BitNetCatalog.all) {
          stdout.writeln(
            '${m.id == model!.id ? '*' : ' '} ${m.id.padRight(44)} '
            '${m.displayName} (${m.engineBackend.name})',
          );
        }
      case '/model':
        final next = _modelById(rest);
        if (next == null) {
          stdout.writeln('Unknown model. /models lists them.');
          continue;
        }
        if (snapshots) await session.saveSnapshot();
        final old = await session.detachEngine();
        await old?.dispose();
        engine = await _loadEngine(
          next,
          null,
          session,
          restoreSnapshot: snapshots,
        );
        if (engine == null) {
          stdout.writeln('Back to ${model!.displayName}.');
          engine = await _loadEngine(
            model,
            args['model-file'],
            session,
            restoreSnapshot: snapshots,
          );
          if (engine == null) {
            await sigint.cancel();
            exitCode = 1;
            return;
          }
        } else {
          model = next;
        }
      default:
        stdout.writeln('Unknown command $cmd. /help lists them.');
    }
  }
  await sigint.cancel();
  stdout.writeln();
  await shutdown();
}

/// Streams one reply and prints how the prompt used the cache.
Future<void> _turn(BitNetSession session, Stream<String> reply) async {
  stdout.write('ai> ');
  final sw = Stopwatch()..start();
  int? firstMs;
  var chunks = 0;
  try {
    await for (final text in reply) {
      firstMs ??= sw.elapsedMilliseconds;
      chunks++;
      stdout.write(text);
    }
  } on BitNetException catch (e) {
    stdout.write('[error: ${e.message}]');
  } on StateError catch (e) {
    stdout.write('[${e.message}]');
  }
  stdout.writeln();
  final p = session.lastPromptStats;
  final u = session.contextUsage;
  final secs = sw.elapsedMilliseconds / 1000;
  final recalled = session.lastRecalled.length;
  stderr.writeln(
    '  [${p == null ? '' : 'prompt ${p.tokens} tok, ${p.reused} reused, '
              '${p.prefilled} processed · '}'
    'first text after ${firstMs ?? '-'} ms · ${secs.toStringAsFixed(1)} s total, '
    '$chunks chunks'
    '${u == null ? '' : ' · context ${(u.fraction * 100).round()}% of budget'}'
    '${recalled == 0 ? '' : ' · $recalled earlier messages recalled'}]',
  );
  // Compaction runs after the reply, while you read it; say when it did.
  final between = Stopwatch()..start();
  unawaited(
    session.whenIdle().then((_) {
      if (between.elapsedMilliseconds < 200) return;
      final u = session.contextUsage;
      stderr.writeln(
        '  [compacted between turns in '
        '${(between.elapsedMilliseconds / 1000).toStringAsFixed(1)} s'
        '${u == null ? '' : ' · context now ${(u.fraction * 100).round()}%'}]',
      );
    }),
  );
}

void _printStats(BitNetSession session) {
  final p = session.lastPromptStats;
  final u = session.contextUsage;
  stdout
    ..writeln('model:      ${session.model?.displayName ?? '(none)'}')
    ..writeln('transcript: ${session.transcript.length} messages')
    ..writeln(
      'window:     ${session.history.length} entries '
      '(max ${session.maxHistoryTurns}), ${session.facts.length} facts',
    )
    ..writeln(
      u == null
          ? 'context:    (no turn yet)'
          : 'context:    ${u.promptTokens} / ${u.budget} tokens '
                '(${(u.fraction * 100).round()}%)',
    )
    ..writeln(
      p == null
          ? 'cache:      (no turn yet)'
          : 'cache:      ${p.reused} of ${p.tokens} prompt tokens reused',
    );
}

void _printTranscript(BitNetSession session) {
  if (session.transcript.isEmpty) {
    stdout.writeln('(empty chat)');
    return;
  }
  for (final m in session.transcript) {
    final at = m.at.toIso8601String().substring(0, 19).replaceFirst('T', ' ');
    stdout.writeln(
      '[$at] ${m.role == ChatRole.user ? 'you' : 'ai '}: ${m.text}'
      '${m.interrupted ? ' [interrupted]' : ''}',
    );
  }
}

String _oneLine(String s) {
  final one = s.replaceAll('\n', ' ');
  return one.length > 100 ? '${one.substring(0, 97)}...' : one;
}

BitNetModelInfo? _modelById(String id) {
  for (final m in BitNetCatalog.all) {
    if (m.id == id) return m;
  }
  return null;
}

/// Loads [model] and attaches it to [session]; `null` (after printing why)
/// when it cannot be loaded.
Future<BitNetEngine?> _loadEngine(
  BitNetModelInfo model,
  String? file,
  BitNetSession session, {
  required bool restoreSnapshot,
}) async {
  final path = file ?? _findModel(model);
  if (path == null) {
    stderr.writeln(
      '${model.ggufFileName} not found. Download it from\n'
      '  ${model.ggufDownloadUrl}\n'
      'into ~/.local/share/bitnet_flutter_ai, or pass --model-file.',
    );
    return null;
  }
  stderr.writeln('Loading ${model.displayName} from $path…');
  final engine = NativeEngine.fromFile(model, path);
  final sw = Stopwatch()..start();
  try {
    await engine.load();
  } on BitNetException catch (e) {
    stderr.writeln('Could not load it: ${e.message}');
    await engine.dispose();
    return null;
  }
  stderr.writeln('Loaded in ${sw.elapsedMilliseconds} ms.');
  sw.reset();
  final restored = await session.attachEngine(
    engine,
    restoreSnapshot: restoreSnapshot,
  );
  if (restored) {
    stderr.writeln('KV snapshot restored in ${sw.elapsedMilliseconds} ms.');
  } else if (restoreSnapshot && session.transcript.isNotEmpty) {
    stderr.writeln(
      'No KV snapshot for this model: the first reply re-reads the window.',
    );
  }
  return engine;
}

String? _findModel(BitNetModelInfo model) {
  final env = Platform.environment;
  final home = env['HOME'] ?? env['USERPROFILE'] ?? '.';
  final candidates = <String>[
    if (env['BITNET_MODEL_DIR'] case final dir?) '$dir/${model.ggufFileName}',
    '$home/.local/share/bitnet_flutter_ai/${model.ggufFileName}',
  ];
  final share = Directory('$home/.local/share');
  if (share.existsSync()) {
    for (final app in share.listSync().whereType<Directory>()) {
      candidates.add('${app.path}/bitnet_flutter_ai/${model.ggufFileName}');
    }
  }
  for (final c in candidates) {
    if (File(c).existsSync()) return c;
  }
  return null;
}

/// `--flag` and `--option value` arguments.
Map<String, String?> _parse(List<String> argv) {
  const flags = {'help', 'show', 'no-snapshot', 'verbose'};
  const options = {
    'model',
    'model-file',
    'store',
    'system',
    'say',
    'max-tokens',
    'recall',
    'compact-at',
  };
  final out = <String, String?>{};
  for (var i = 0; i < argv.length; i++) {
    final a = argv[i];
    if (!a.startsWith('--')) throw FormatException('Unexpected argument: $a');
    final name = a.substring(2);
    if (flags.contains(name)) {
      out[name] = null;
    } else if (options.contains(name)) {
      if (i + 1 >= argv.length) throw FormatException('$a needs a value');
      out[name] = argv[++i];
    } else {
      throw FormatException('Unknown option: $a');
    }
  }
  return out;
}
