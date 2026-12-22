import 'dart:async';

import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine.dart';

void main() {
  group('BitNetSession history is always settled', () {
    test('cancelling mid-stream commits the partial reply, not a dangling user '
        'turn', () async {
      final engine = FakeEngine(
        tokens: ['He', 'llo', ' wor', 'ld'],
        perToken: const Duration(milliseconds: 20),
      );
      final session = BitNetSession(engine: engine);

      final seen = StringBuffer();
      final first = Completer<void>();
      final sub = session.chat('Hi').listen((t) {
        seen.write(t);
        if (!first.isCompleted) first.complete();
      });
      // Let a token through, then walk away like a disposed widget.
      await first.future;
      await sub.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(
        engine.generatorTornDown,
        isTrue,
        reason: 'cancelling the stream must tear the engine generator down',
      );
      expect(
        engine.ranToCompletion,
        isFalse,
        reason: 'the engine should have stopped early, not decoded on',
      );
      expect(
        session.history,
        hasLength(2),
        reason:
            'a user turn with no assistant turn corrupts every later '
            'prompt',
      );
      expect(session.history[0].role, ChatRole.user);
      expect(session.history[1].role, ChatRole.assistant);
      expect(session.history[1].content, isNotEmpty);
      expect(session.history[1].content, seen.toString().trim());
      expect(session.transcript.last.interrupted, isTrue);
    });

    test('cancelling before any token rolls the user turn back', () async {
      final engine = FakeEngine(
        tokens: ['a', 'b', 'c'],
        perToken: const Duration(milliseconds: 20),
      );
      final session = BitNetSession(engine: engine);

      final sub = session.chat('Hi').listen((_) {});
      await sub.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 5));

      expect(
        session.history,
        isEmpty,
        reason: 'an empty reply should leave no half-turn behind',
      );
    });

    test('an engine error mid-reply surfaces on the stream and rolls the '
        'user turn back', () async {
      final session = BitNetSession(
        engine: FakeEngine(tokens: ['a', 'b', 'c'], failAfter: 1),
      );

      await expectLater(
        session.chat('Hi').toList(),
        throwsA(isA<BitNetInferenceException>()),
      );
      expect(session.history, isEmpty);
    });

    test('completing normally after a cancelled turn keeps the history '
        'alternating', () async {
      final engine = FakeEngine(
        tokens: ['x', 'y', 'z'],
        perToken: const Duration(milliseconds: 20),
      );
      final session = BitNetSession(engine: engine);

      final sub = session.chat('first').listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await sub.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 5));

      await session.chat('second').toList();

      for (var i = 0; i < session.history.length; i++) {
        expect(
          session.history[i].role,
          i.isEven ? ChatRole.user : ChatRole.assistant,
          reason: 'history must strictly alternate user/assistant',
        );
      }
    });
  });

  group('BitNetSession history trimming', () {
    test('never leaves the window opening on an assistant turn', () async {
      // maxHistoryTurns is odd, so a naive count-based trim lands mid-pair and
      // leaves a leading assistant turn.
      final engine = FakeEngine(tokens: ['ok']);
      final session = BitNetSession(engine: engine, maxHistoryTurns: 3);

      for (var i = 0; i < 5; i++) {
        await session.chat('turn $i').toList();
        expect(
          session.history.first.role,
          ChatRole.user,
          reason:
              'a prompt starting with a bare assistant reply is out of '
              'distribution for every template',
        );
      }
      expect(session.history.length, lessThanOrEqualTo(3));
    });

    test(
      'drops a block of turns at the cap, not one turn per message',
      () async {
        // A dropped turn changes the start of the prompt, so the native KV
        // cache is lost. Dropping a block means that happens once per block.
        final engine = FakeEngine(tokens: ['ok']);
        final session = BitNetSession(engine: engine, maxHistoryTurns: 8);
        expect(session.trimHistoryTo, 4);

        final firstUserTurn = <String>[];
        for (var i = 1; i <= 12; i++) {
          await session.chat('turn $i').toList();
          firstUserTurn.add(session.history.first.content);
          expect(session.history.first.role, ChatRole.user);
          expect(session.history.length, lessThanOrEqualTo(8));
        }
        // The window start moves only when a block is dropped: turn 5's
        // message makes 9 entries, so the oldest go down to 4 (two whole
        // pairs) plus the new message.
        expect(firstUserTurn, [
          'turn 1', 'turn 1', 'turn 1', 'turn 1', //
          'turn 3', 'turn 3', //
          'turn 5', 'turn 5', //
          'turn 7', 'turn 7', //
          'turn 9', 'turn 9',
        ]);
      },
    );

    test('a context-budget overflow also drops a block', () async {
      // 1 token per character; a 4096-token context minus 512 reserved.
      final engine = FakeEngine(
        tokens: ['x' * 400],
        tokenCounter: (t) => t.length,
      );
      final session = BitNetSession(engine: engine, maxHistoryTurns: 100);
      final sizes = <int>[];
      for (var i = 0; i < 12; i++) {
        await session.chat('q' * 400).toList();
        sizes.add(session.history.length);
      }
      // Grows to the budget, then falls to half in one go — never a
      // one-turn-per-message slide.
      for (var i = 1; i < sizes.length; i++) {
        expect(
          sizes[i] == sizes[i - 1] + 2 || sizes[i] <= sizes[i - 1] ~/ 2 + 2,
          isTrue,
          reason: 'history sizes $sizes',
        );
      }
      expect(
        sizes.reduce((a, b) => a < b ? a : b),
        lessThan(sizes.reduce((a, b) => a > b ? a : b)),
      );
    });

    test('summarizeDroppedTurns keeps the facts from dropped turns', () async {
      final engine = FakeEngine(tokens: ['ok']);
      final session = BitNetSession(
        engine: engine,
        systemPrompt: 'Be brief.',
        maxHistoryTurns: 6,
        summarizeDroppedTurns: true,
      );
      await session.chat('My name is Sara.').toList();
      await session.chat('turn 2').toList();
      await session.chat('turn 3').toList();
      expect(engine.prompts, hasLength(3));
      expect(session.memory, isNull);

      // turn 4's message makes 7 entries > 6: the first two pairs are
      // dropped, so this turn first lists their facts (one extra
      // generation), then chats with the facts in the prompt.
      engine.reply = '- Name: Sara\n- Income: None\n- Goals: Not provided\n';
      await session.chat('turn 4').toList();
      expect(engine.prompts, hasLength(5));
      // The request is asked after the dropped turns, as they opened the
      // last chat prompt, in the chat's cache slot: the KV cache already
      // holds everything before the request.
      expect(
        engine.prompts[3],
        startsWith(
          'Human: Be brief.\n\nMy name is Sara.<|eot_id|>'
          'BITNETAssistant:ok<|eot_id|>Human: turn 2<|eot_id|>'
          'BITNETAssistant:ok<|eot_id|>Human: List every fact I told you',
        ),
      );
      expect(
        engine.prompts[2],
        startsWith(
          engine.prompts[3].substring(
            0,
            engine.prompts[3].indexOf('Human: List'),
          ),
        ),
      );
      expect(
        engine.prompts[3],
        isNot(contains('turn 3')),
        reason: 'only the dropped turns are summarised',
      );
      expect(engine.optionsSeen[3].cacheSlot, engine.optionsSeen[2].cacheSlot);
      expect(session.memory, 'Name: Sara');
      expect(
        engine.prompts[4],
        contains(
          'Be brief.\n\n'
          'Facts the user shared earlier in this conversation '
          '("I" and "my" mean the user):\n'
          '- Name: Sara',
        ),
      );

      // No drop on the next turn: no extra generation, same facts.
      engine.reply = 'ok';
      await session.chat('turn 5').toList();
      expect(engine.prompts, hasLength(6));
      expect(engine.prompts[5], contains('- Name: Sara'));

      // The next drop appends new facts; a model answer of "None" adds none.
      engine.reply = 'None';
      await session.chat('turn 6').toList();
      expect(engine.prompts, hasLength(8));
      expect(session.memory, 'Name: Sara');

      session.clearHistory();
      expect(session.memory, isNull);
    });

    test('without summarizeDroppedTurns nothing extra is generated', () async {
      final engine = FakeEngine(tokens: ['ok']);
      final session = BitNetSession(
        engine: engine,
        maxHistoryTurns: 4,
        summarizeDroppedTurns: false,
      );
      for (var i = 0; i < 6; i++) {
        await session.chat('turn $i').toList();
      }
      expect(engine.prompts, hasLength(6));
      expect(session.memory, isNull);
    });

    test('trimHistoryTo can be set explicitly', () async {
      final engine = FakeEngine(tokens: ['ok']);
      final session = BitNetSession(
        engine: engine,
        maxHistoryTurns: 6,
        trimHistoryTo: 2,
      );
      for (var i = 1; i <= 4; i++) {
        await session.chat('turn $i').toList();
      }
      // turn 4's user message made 7 entries > 6: down to 2 (+ the message).
      expect(session.history.map((t) => t.content).toList(), [
        'turn 3',
        'ok',
        'turn 4',
        'ok',
      ]);
    });
  });
}
