// Measures the long-running chat memory on the real model:
// 1. listing facts from the chat's warm cache vs a fresh prompt of the
//    user's messages (the previous method);
// 2. compacting between turns vs on the turn that no longer fits;
// 3. recall of a dropped exchange.
//
// Skipped unless BITNET_MODEL points at the BitNet 2B-4T GGUF. Linux:
//
//   BITNET_MODEL=~/.local/share/<app>/bitnet_flutter_ai/ggml-model-i2_s.gguf \
//   LD_LIBRARY_PATH=linux flutter test test/session_memory_real_test.dart -r expanded
@TestOn('vm')
@Tags(['real-model'])
library;

import 'dart:io';

import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
import 'package:bitnet_flutter_ai/src/engine/engine_native.dart';
import 'package:bitnet_flutter_ai/src/session/chat_templates.dart';
import 'package:flutter_test/flutter_test.dart';

final _modelPath = Platform.environment['BITNET_MODEL'];
final _skip = _modelPath == null ? 'set BITNET_MODEL to run' : null;

const _system = 'You are a friendly finance assistant. Answer briefly.';
const _opts = GenerationOptions(maxNewTokens: 48, temperature: 0);

Future<NativeEngine> _engine() async {
  final e = NativeEngine.fromFile(BitNetCatalog.defaultModel, _modelPath!);
  await e.load();
  return e;
}

/// Log lines of the session while [fn] runs.
Future<List<String>> _logged(Future<void> Function() fn) async {
  final lines = <String>[];
  BitNetLog.enabled = true;
  BitNetLog.sink = lines.add;
  try {
    await fn();
  } finally {
    BitNetLog.enabled = false;
    BitNetLog.sink = null;
  }
  return lines;
}

const _conversations = {
  'Sara': [
    'Hi! My name is Sara and I earn 4,200 dollars a month after tax.',
    'How can I save more money each month?',
    'My rent is 1,300 dollars. Is that too much?',
    'I want to buy a car in two years.',
    'What is an emergency fund?',
    'How big should it be?',
  ],
  'Omar': [
    "Hi, I'm Omar.",
    'I live in Cairo with my wife and two kids.',
    'I want to buy a car next year. My budget is 300,000 pounds.',
    'What kind of car suits a family?',
    'Should I pay cash or take a loan?',
    'How much should I save each month?',
  ],
};

const _checks = {
  'Sara': ['What is my name, and how much do I earn?', 'How much is my rent?'],
  'Omar': ['Where do I live?', 'What is my budget for the car?'],
};

void main() {
  test(
    'facts: from the warm chat cache vs a fresh prompt',
    skip: _skip,
    () async {
      for (final MapEntry(key: who, value: questions)
          in _conversations.entries) {
        final engine = await _engine();
        final s = BitNetSession(
          engine: engine,
          systemPrompt: _system,
          trimHistoryTo: 4,
          compactAtFraction: null,
          options: _opts,
        );
        for (final q in questions) {
          await s.chat(q).join();
        }
        // The first four exchanges are dropped; their facts listed.
        final dropped = questions.take(4).toList();
        final log = await _logged(s.compact);
        stdout.writeln(
          '--- $who, new (chat cache): '
          '${log.firstWhere((l) => l.contains('memory:'))}',
        );
        for (final f in s.facts) {
          stdout.writeln('    $f');
        }
        // The facts are all the model has of those turns now.
        for (final q in _checks[who]!) {
          stdout.writeln('    $q → ${await s.chat(q).join()}');
        }

        // The previous method: the user's messages in a fresh prompt.
        final prompt = chatTemplateFor(engine.model.chatTemplate).format([
          ChatTurn(
            ChatRole.user,
            'Messages from the user:\n'
            '${dropped.map((m) => '- $m').join('\n')}\n\n'
            'List every fact the user stated about themselves (name, '
            'numbers, goals, decisions), one short line each. If there are '
            'none, write: None',
          ),
        ], null);
        final sw = Stopwatch()..start();
        PromptStats? stats;
        final out = StringBuffer();
        var generated = 0;
        await for (final e in engine.generateTokens(
          prompt,
          options: const GenerationOptions.precise(
            maxNewTokens: 96,
            cacheSlot: 7,
          ),
        )) {
          stats ??= e.prompt;
          generated += e.logprobs.length;
          out.write(e.text);
        }
        stdout.writeln(
          '--- $who, old (fresh prompt): '
          '${sw.elapsedMilliseconds} ms, $generated tokens generated, $stats',
        );
        for (final l in out.toString().trim().split('\n')) {
          stdout.writeln('    $l');
        }
        await engine.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test('compacting between turns vs on the turn that does not fit', skip: _skip, () async {
    // About 205 tokens a turn with the reply: the window passes 80% of the
    // 4,048-token budget after message 16, and the budget at message 20.
    final messages = [
      for (var i = 1; i <= 22; i++)
        'Week $i spending: rent share 310, groceries ${80 + i}, transport '
            '${20 + i}, eating out ${45 + i}, coffee ${12 + i}, phone 25, '
            'internet 30, gym 40, streaming 15, books ${10 + i}, gifts '
            '${i * 3}, clothes ${30 + i}, pharmacy ${8 + i}, taxi ${14 + i}, '
            'parking ${6 + i}, snacks ${9 + i}, cleaning supplies 11, laundry '
            '7, haircut ${i.isEven ? 20 : 0}, charity 10, savings transfer '
            '${100 + i * 5}. Last week was similar: rent share 310, groceries '
            '${78 + i}, transport ${19 + i}, eating out ${41 + i}, coffee '
            '${11 + i}, books ${9 + i}, clothes ${28 + i}, taxi ${13 + i}, '
            'snacks ${8 + i}. Which one item should I cut first this week?',
    ];
    for (final at in [0.8, null]) {
      final engine = await _engine();
      final s = BitNetSession(
        engine: engine,
        systemPrompt: _system,
        compactAtFraction: at,
        options: _opts,
      );
      stdout.writeln('--- compactAtFraction: $at');
      var slowest = 0;
      for (final (i, m) in messages.indexed) {
        final sw = Stopwatch()..start();
        int? first;
        final log = await _logged(() async {
          await for (final _ in s.chat(m)) {
            first ??= sw.elapsedMilliseconds;
          }
        });
        // The user reads the reply: whatever runs between turns.
        final idle = Stopwatch()..start();
        final between = await _logged(s.whenIdle);
        final idleMs = idle.elapsedMilliseconds;
        if (first! > slowest) slowest = first!;
        final compacted = [
          ...log,
          ...between,
        ].any((l) => l.contains('compacted'));
        stdout.writeln(
          '${'${i + 1}'.padLeft(3)}'
          '  first text ${first.toString().padLeft(6)} ms'
          '  ${s.lastPromptStats}'
          '  between turns ${idleMs.toString().padLeft(6)} ms'
          '  ${s.contextUsage}${compacted ? '  COMPACTED' : ''}',
        );
      }
      stdout.writeln('slowest first text: $slowest ms; facts: ${s.facts}');
      await engine.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('recall of a dropped exchange', skip: _skip, () async {
    const questions = [
      'My dog is called Biscuit and he is four years old.',
      'How can I save more money each month?',
      'What should I track first?',
      'Is a spreadsheet good enough for that?',
      'How often should I review it?',
      'What is an emergency fund?',
    ];
    const ask = 'How old is my dog?';
    for (final recall in [0, 2]) {
      final engine = await _engine();
      final s = BitNetSession(
        engine: engine,
        systemPrompt: _system,
        maxHistoryTurns: 8,
        trimHistoryTo: 4,
        summarizeDroppedTurns: false,
        recallExchanges: recall,
        options: _opts,
      );
      for (final q in questions) {
        await s.chat(q).join();
      }
      expect(s.history.any((t) => t.content.contains('Biscuit')), isFalse);
      final sw = Stopwatch()..start();
      final answer = await s.chat(ask).join();
      stdout.writeln(
        '--- recallExchanges: $recall '
        '(${sw.elapsedMilliseconds} ms, ${s.lastPromptStats})\n'
        '    recalled: ${s.lastRecalled.map((m) => m.text).toList()}\n'
        '    $ask → $answer',
      );
      if (recall > 0) expect(s.lastRecalled, isNotEmpty);
      await engine.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 15)));
}
