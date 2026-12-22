// Measures how much of each chat prompt the native KV cache reuses.
//
// Skipped unless BITNET_MODEL points at a GGUF. Linux example:
//
//   BITNET_MODEL=~/.local/share/<app>/bitnet_flutter_ai/ggml-model-i2_s.gguf \
//   LD_LIBRARY_PATH=native/build-linux:../bitnet.cpp/stage/lib:\
//   ../bitnet.cpp/build-linux/3rdparty/llama.cpp/ggml/src \
//     flutter test test/session_reuse_test.dart -r expanded
//
// Plays a fixed script: 10 turns of chat A (past the 12-entry history cap at
// turn 7), one turn of chat B on the same engine, then one more turn of A.
// Greedy decoding with a 48-token cap, so runs repeat exactly.
@TestOn('vm')
@Tags(['real-model'])
library;

import 'dart:io';

import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
import 'package:bitnet_flutter_ai/src/engine/engine_native.dart';
import 'package:bitnet_flutter_ai/src/ffi/native_library.dart';
import 'package:flutter_test/flutter_test.dart';

final _modelPath = Platform.environment['BITNET_MODEL'];

const _questions = [
  'How can I save more money each month?',
  'What should I track first?',
  'Is a spreadsheet good enough for that?',
  'How often should I review it?',
  'What is an emergency fund?',
  'How big should it be?',
  'Where should I keep it?',
  'Should I pay off debt first?',
  'What about credit card debt?',
  'Give me one tip for groceries.',
];

void main() {
  test(
    'chat prompt KV reuse',
    () async {
      final engine = NativeEngine.withBackend(
        BitNetCatalog.defaultModel,
        backendFactory: NativeLibrary.factory,
        resolveModelPath: (_, _) async => _modelPath!,
      );
      await engine.load();
      final done = <String>[];
      BitNetLog.enabled = true;
      BitNetLog.sink = (l) {
        if (l.contains(' done ')) done.add(l);
      };
      const opts = GenerationOptions(maxNewTokens: 48, temperature: 0);

      Future<void> turn(BitNetSession s, String label, String q) async {
        final sw = Stopwatch()..start();
        final reply = await s.chat(q, options: opts).join();
        final ms = sw.elapsedMilliseconds;
        final p = s.lastPromptStats!;
        final gen = RegExp(r'tokens=(\d+)').firstMatch(done.last)![1]!;
        stdout.writeln(
          '$label | history ${s.history.length.toString().padLeft(2)} | '
          'prompt ${p.tokens.toString().padLeft(4)} tok | '
          'reused ${p.reused.toString().padLeft(4)} | '
          'new ${p.prefilled.toString().padLeft(4)} | '
          'gen ${gen.padLeft(2)} | ${ms.toString().padLeft(5)} ms | '
          '${reply.replaceAll('\n', ' ').substring(0, reply.length.clamp(0, 50))}',
        );
      }

      // The 0.3 defaults, so the measurements stay comparable.
      final a = BitNetSession(
        engine: engine,
        systemPrompt: 'You are a friendly finance assistant. Answer briefly.',
        maxHistoryTurns: 12,
        summarizeDroppedTurns: false,
      );
      for (var i = 0; i < _questions.length; i++) {
        await turn(a, 'A t${(i + 1).toString().padLeft(2)}', _questions[i]);
      }
      // A second session on the same engine, then back to A.
      final b = BitNetSession(
        engine: engine,
        systemPrompt: 'You are a cooking helper. Answer briefly.',
        summarizeDroppedTurns: false,
      );
      await turn(b, 'B t01', 'How do I boil an egg?');
      await turn(a, 'A t11', 'Thanks. Any last advice?');
      await engine.dispose();
    },
    skip: _modelPath == null ? 'set BITNET_MODEL to a GGUF path' : false,
    timeout: const Timeout(Duration(minutes: 30)),
  );

  test(
    'summary of dropped turns keeps facts',
    () async {
      final engine = NativeEngine.withBackend(
        BitNetCatalog.defaultModel,
        backendFactory: NativeLibrary.factory,
        resolveModelPath: (_, _) async => _modelPath!,
      );
      await engine.load();
      var generations = 0;
      BitNetLog.enabled = true;
      BitNetLog.sink = (l) {
        if (l.contains(' done ')) generations++;
      };
      const opts = GenerationOptions(maxNewTokens: 48, temperature: 0);
      const script = [
        'Hi! My name is Sara and I earn 4,200 dollars a month after tax.',
        'What is an emergency fund?',
        'Where should I keep it?',
        'Should I pay off debt first?',
        'What is my monthly income?',
        'And what is my name?',
      ];

      final answers = <bool, List<String>>{};
      for (final summarize in [false, true]) {
        final s = BitNetSession(
          engine: engine,
          systemPrompt: 'You are a friendly finance assistant. Answer briefly.',
          maxHistoryTurns: 6,
          summarizeDroppedTurns: summarize,
        );
        final out = answers[summarize] = [];
        for (var i = 0; i < script.length; i++) {
          final before = generations;
          final sw = Stopwatch()..start();
          final reply = await s.chat(script[i], options: opts).join();
          final extra = generations - before - 1;
          out.add(reply);
          stdout.writeln(
            '${summarize ? 'SUM' : 'OFF'} t${i + 1} | '
            'history ${s.history.length} | extra gens $extra | '
            '${sw.elapsedMilliseconds.toString().padLeft(5)} ms | '
            '${reply.replaceAll('\n', ' ')}',
          );
        }
        if (summarize) stdout.writeln('memory: ${s.memory}');
      }
      final income = answers[true]![4];
      final name = answers[true]![5];
      expect(income, matches(RegExp(r'4,?200')));
      expect(name, contains('Sara'));
      await engine.dispose();
    },
    skip: _modelPath == null ? 'set BITNET_MODEL to a GGUF path' : false,
    timeout: const Timeout(Duration(minutes: 30)),
  );

  test(
    'cache slots: numerics, LRU replacement, eviction when full',
    () async {
      Future<NativeEngine> load(int ctx) async {
        final e = NativeEngine.withBackend(
          ctx == 4096
              ? BitNetCatalog.defaultModel
              : BitNetModelInfo.forTest(
                  id: 'small-ctx',
                  displayName: 'BitNet 2B-4T, $ctx ctx',
                  ggufFileName: 'ggml-model-i2_s.gguf',
                  ggufSizeBytes: 0,
                  ggufSha256: '',
                  ggufDownloadUrl: '',
                  minimumRamBytes: 0,
                  contextLength: ctx,
                ),
          backendFactory: NativeLibrary.factory,
          resolveModelPath: (_, _) async => _modelPath!,
        );
        await e.load();
        return e;
      }

      Future<(String, PromptStats?)> gen(
        BitNetEngine e,
        String prompt,
        int slot,
      ) async {
        final events = await e
            .generateTokens(
              prompt,
              options: GenerationOptions(
                maxNewTokens: 24,
                temperature: 0,
                cacheSlot: slot,
              ),
            )
            .toList();
        return (
          events.map((x) => x.text).join(),
          events.isEmpty ? null : events.first.prompt,
        );
      }

      // 1. Another slot starts empty and leaves slot 0's cache alone.
      //
      // (Its output is not always bit-identical to the same prompt alone: a
      // sequence whose cells start at an offset that is not a multiple of 8
      // sums attention in another float order. Measured: with a different
      // prompt filling slot 0 to 40 cells, the result is bit-identical; at
      // 30 cells, logprobs move by a few hundredths.)
      var engine = await load(4096);
      const p = 'Human: Name three primary colors.<|eot_id|>BITNETAssistant:';
      final (_, s0) = await gen(engine, p, 0);
      final (_, s1) = await gen(engine, p, 1);
      final (_, s2) = await gen(engine, p, 0);
      stdout.writeln('slot0: $s0, slot1: $s1, slot0 again: $s2');
      expect(s1!.reused, 0, reason: 'a new slot starts empty');
      expect(s2!.reused, s2.tokens - 1, reason: 'slot 0 kept its cache');

      // 2. Nine slots: the ninth takes the least recently used one's place.
      for (var slot = 10; slot < 19; slot++) {
        await gen(
          engine,
          'Human: Count to $slot.<|eot_id|>BITNETAssistant:',
          slot,
        );
      }
      final (_, back10) = await gen(
        engine,
        'Human: Count to 10.<|eot_id|>BITNETAssistant:',
        10,
      );
      final (_, back18) = await gen(
        engine,
        'Human: Count to 18.<|eot_id|>BITNETAssistant:',
        18,
      );
      stdout.writeln('slot 10 after 9 slots: $back10; slot 18: $back18');
      expect(back10!.reused, lessThan(5), reason: 'slot 10 was replaced');
      expect(back18!.reused, back18.tokens - 1);
      await engine.dispose();

      // 3. A 512-token context shared by three chats of ~250 tokens: other
      //    slots are emptied to make room, never an error.
      engine = await load(512);
      final sessions = [
        for (final topic in ['saving', 'cooking', 'travel'])
          BitNetSession(
            engine: engine,
            systemPrompt: 'You help with $topic. Answer briefly.',
            maxHistoryTurns: 100,
            summarizeDroppedTurns: false,
          ),
      ];
      const opts = GenerationOptions(maxNewTokens: 40, temperature: 0);
      var evictions = 0;
      for (var round = 0; round < 5; round++) {
        for (var i = 0; i < sessions.length; i++) {
          final reply = await sessions[i]
              .chat('Give me tip number ${round + 1}.', options: opts)
              .join();
          final st = sessions[i].lastPromptStats;
          stdout.writeln(
            'ctx512 r$round s$i $st | '
            '${reply.replaceAll('\n', ' ').substring(0, reply.length.clamp(0, 40))}',
          );
          expect(reply.trim(), isNotEmpty);
          if (round > 0 && st!.reused < st.tokens ~/ 2) evictions++;
        }
      }
      expect(
        evictions,
        greaterThan(0),
        reason: 'the script should overflow 512 cells and empty some slots',
      );
      await engine.dispose();
    },
    skip: _modelPath == null ? 'set BITNET_MODEL to a GGUF path' : false,
    timeout: const Timeout(Duration(minutes: 30)),
  );
}
