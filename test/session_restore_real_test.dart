// Measures a chat restored after a "restart" (new engine, new session), with
// and without the KV snapshot.
//
// Skipped unless BITNET_MODEL points at the BitNet 2B-4T GGUF. Linux:
//
//   BITNET_MODEL=~/.local/share/<app>/bitnet_flutter_ai/ggml-model-i2_s.gguf \
//   LD_LIBRARY_PATH=linux flutter test test/session_restore_real_test.dart -r expanded
@TestOn('vm')
@Tags(['real-model'])
library;

import 'dart:io';

import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
import 'package:bitnet_flutter_ai/src/engine/engine_native.dart';
import 'package:flutter_test/flutter_test.dart';

final _modelPath = Platform.environment['BITNET_MODEL'];

const _system = 'You are a friendly finance assistant. Answer briefly.';
const _opts = GenerationOptions(maxNewTokens: 48, temperature: 0);
const _questions = [
  'Hi! My name is Sara and I earn 4,200 dollars a month after tax.',
  'How can I save more money each month?',
  'What should I track first?',
  'Is a spreadsheet good enough for that?',
  'How often should I review it?',
  'What is an emergency fund?',
  'How big should it be?',
  'Where should I keep it?',
];
const _last = 'Remind me: what is my name?';

void main() {
  test(
    'restored chat: with and without the KV snapshot',
    () async {
      final dir = await Directory.systemTemp.createTemp('bitnet_restore');
      addTearDown(() => dir.delete(recursive: true));
      final store = FileChatStore(dir);

      // 1. The first "app run": chat, then persist (chat + snapshot).
      var engine = NativeEngine.fromFile(
        BitNetCatalog.defaultModel,
        _modelPath!,
      );
      await engine.load();
      final a = await BitNetSession.open(
        engine: engine,
        store: store,
        systemPrompt: _system,
      );
      for (final q in _questions) {
        await a.chat(q, options: _opts).join();
      }
      final sw = Stopwatch()..start();
      await a.persist();
      final saveMs = sw.elapsedMilliseconds;
      final snap = (await store.readSnapshot())!;
      final bytes = await File(snap.path).length();
      final tokens = snap.meta['tokens'] as int;
      stdout.writeln(
        'saved $tokens tokens: ${(bytes / 1e6).toStringAsFixed(1)} MB '
        '(${bytes ~/ tokens} B/token) in $saveMs ms',
      );
      await engine.dispose();
      final saved = (await store.read())!;

      Future<(PromptStats, int, String)> lastTurn(BitNetSession s) async {
        final sw = Stopwatch()..start();
        int? first;
        final buf = StringBuffer();
        await for (final t in s.chat(_last, options: _opts)) {
          first ??= sw.elapsedMilliseconds;
          buf.write(t);
        }
        return (s.lastPromptStats!, first!, buf.toString());
      }

      // 2. Second run with the snapshot.
      engine = NativeEngine.fromFile(BitNetCatalog.defaultModel, _modelPath!);
      await engine.load();
      sw.reset();
      final b = await BitNetSession.open(engine: engine, store: store);
      final openMs = sw.elapsedMilliseconds;
      final (withSnap, withMs, withReply) = await lastTurn(b);
      stdout.writeln(
        'with snapshot:    open $openMs ms, $withSnap, '
        'first text after $withMs ms | $withReply',
      );
      await engine.dispose();

      // 3. Same saved chat, without the snapshot.
      engine = NativeEngine.fromFile(BitNetCatalog.defaultModel, _modelPath!);
      await engine.load();
      final c = BitNetSession.fromJson(
        saved,
        engine: engine,
        store: MemoryChatStore(snapshots: false),
      );
      final (without, withoutMs, withoutReply) = await lastTurn(c);
      stdout.writeln(
        'without snapshot: $without, '
        'first text after $withoutMs ms | $withoutReply',
      );
      await engine.dispose();

      // The restored cache covers everything but the new message. (Its prompt
      // counts fewer tokens than a fresh one: the cache keeps the model's own
      // token splits of its replies, which re-tokenizing the text does not
      // reproduce; the text is the same.)
      expect(withSnap.reused, tokens);
      expect(withSnap.prefilled, lessThan(40));
      expect(without.reused, lessThan(5));
      expect(withMs, lessThan(withoutMs));
      // Same cache contents, so the same greedy reply.
      expect(withReply, withoutReply);
      expect(withReply, contains('Sara'));
    },
    skip: _modelPath == null ? 'set BITNET_MODEL to a GGUF path' : false,
    timeout: const Timeout(Duration(minutes: 30)),
  );
}
