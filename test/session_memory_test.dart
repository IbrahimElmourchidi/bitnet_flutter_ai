// Long-running chat memory: message ids, a reply cut off by a save,
// compaction between turns, recall of dropped exchanges, and listing facts
// from the chat's warm KV cache.
import 'dart:async';
import 'dart:convert';

import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine.dart';

Future<void> _say(BitNetSession s, String text) => s.chat(text).drain<void>();

Map<String, Object?> _viaJson(Map<String, Object?> json) =>
    jsonDecode(jsonEncode(json)) as Map<String, Object?>;

List<String> _roles(BitNetSession s) => [
  for (final t in s.history) t.role.name,
];

void main() {
  group('message ids', () {
    test('are unique, and survive toJson / fromJson', () async {
      final a = BitNetSession(
        engine: FakeEngine(),
        summarizeDroppedTurns: false,
      );
      await _say(a, 'one');
      await _say(a, 'two');
      final ids = [for (final m in a.transcript) m.id];
      expect(ids.toSet(), hasLength(4));
      expect(ids.every((id) => id.isNotEmpty), isTrue);

      final b = BitNetSession.fromJson(
        _viaJson(a.toJson()),
        engine: FakeEngine(),
        summarizeDroppedTurns: false,
      );
      expect([for (final m in b.transcript) m.id], ids);
      final window = a.toJson()['window']! as List;
      expect([for (final w in window) (w as Map)['id']], ids);
    });

    test('a message saved without an id gets one', () {
      final m = ChatMessage.fromJson({
        'role': 'user',
        'text': 'hi',
        'at': '2026-01-01T00:00:00Z',
      });
      expect(m.id, isNotEmpty);
      expect(m.interrupted, isFalse);
      expect(m.toJson()['id'], m.id);
    });
  });

  group('a save while the reply is generated', () {
    test('keeps the reply so far, marked interrupted', () async {
      final engine = FakeEngine(
        tokens: [' Hel', 'lo', ' there'],
        perToken: const Duration(milliseconds: 20),
      );
      final store = MemoryChatStore();
      final s = BitNetSession(
        engine: engine,
        store: store,
        summarizeDroppedTurns: false,
      );
      await _say(s, 'first');

      final firstToken = Completer<void>();
      s.chat('second').listen((_) {
        if (!firstToken.isCompleted) firstToken.complete();
      });
      await firstToken.future;
      await s.save(); // what watchAppLifecycle does when the app is paused
      final saved = (await store.read())!;
      await s.whenIdle();

      // Restored as if the app had been killed after that save.
      final r = BitNetSession.fromJson(
        _viaJson(saved),
        engine: FakeEngine(reply: 'x'),
        summarizeDroppedTurns: false,
      );
      expect(
        [for (final m in r.transcript) m.text],
        ['first', 'Hello there', 'second', 'Hel'],
      );
      expect(
        [for (final m in r.transcript) m.interrupted],
        [false, false, false, true],
      );
      expect(_roles(r), ['user', 'assistant', 'user', 'assistant']);
      await _say(r, 'third');
      expect(_roles(r), [
        'user',
        'assistant',
        'user',
        'assistant',
        'user',
        'assistant',
      ]);
    });

    test(
      'before the first word: the message is marked, out of the window',
      () async {
        final engine = FakeEngine(
          tokens: [' ok'],
          perToken: const Duration(milliseconds: 80),
        );
        final store = MemoryChatStore();
        final s = BitNetSession(
          engine: engine,
          store: store,
          summarizeDroppedTurns: false,
        );
        await _say(s, 'first');

        s.chat('second').listen((_) {});
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await s.save();
        final saved = (await store.read())!;
        await s.whenIdle();

        final restoredEngine = FakeEngine(reply: 'x');
        final r = BitNetSession.fromJson(
          _viaJson(saved),
          engine: restoredEngine,
          summarizeDroppedTurns: false,
        );
        expect(
          [for (final m in r.transcript) m.text],
          ['first', 'ok', 'second'],
        );
        expect(r.transcript.last.interrupted, isTrue);
        expect(_roles(r), ['user', 'assistant']);

        // Asking it again replaces it, and leaves the earlier exchange alone.
        await r.regenerate().drain<void>();
        expect(
          [for (final m in r.transcript) m.text],
          ['first', 'ok', 'second', 'x'],
        );
        expect(r.transcript[2].interrupted, isFalse);
        expect(
          [for (final t in r.history) t.content],
          ['first', 'ok', 'second', 'x'],
        );
      },
    );

    test('a window saved ending on a user turn (older version) is closed', () {
      final r = BitNetSession.fromJson({
        'format': 1,
        'transcript': [
          {'role': 'user', 'text': 'a', 'at': '2026-01-01T00:00:00Z'},
          {'role': 'assistant', 'text': 'b', 'at': '2026-01-01T00:00:01Z'},
          {'role': 'user', 'text': 'c', 'at': '2026-01-01T00:00:02Z'},
        ],
        'window': [
          {'role': 'user', 'text': 'a'},
          {'role': 'assistant', 'text': 'b'},
          {'role': 'user', 'text': 'c'},
        ],
      });
      expect([for (final t in r.history) t.content], ['a', 'b']);
      expect(r.transcript.last.text, 'c');
      expect(r.transcript.last.interrupted, isTrue);
    });

    test('stop() keeps the reply, marked interrupted', () async {
      final engine = FakeEngine(
        tokens: [' a', ' b', ' c', ' d'],
        perToken: const Duration(milliseconds: 20),
      );
      final s = BitNetSession(engine: engine, summarizeDroppedTurns: false);
      final firstToken = Completer<void>();
      final done = s.chat('hi').listen((_) {
        if (!firstToken.isCompleted) firstToken.complete();
      }).asFuture<void>();
      await firstToken.future;
      await s.stop();
      await done;
      expect(s.transcript.last.role, ChatRole.assistant);
      expect(s.transcript.last.interrupted, isTrue);
    });
  });

  group('compaction between turns', () {
    // 1 token per character; context 4096, reply reserve 512 → 3584 budget.
    // compactAtFraction 0.8 → over 2867 tokens; compactToFraction 0.5 →
    // down to 1792.
    final big = 'x' * 1000;

    test('a reply that fills the window past 80% compacts it right away, '
        'and the next turn reuses the cache that was read', () async {
      final engine = FakeEngine(reply: 'ok', tokenCounter: (t) => t.length);
      final s = BitNetSession(engine: engine, summarizeDroppedTurns: false);
      await _say(s, '$big 1');
      await _say(s, '$big 2');
      await s.whenIdle();
      expect(engine.prompts, hasLength(2), reason: 'under 80%: nothing extra');
      expect(s.contextUsage!.promptTokens, greaterThan(2000));

      await _say(s, '$big 3');
      // The reply is out before compaction starts.
      expect(s.history, hasLength(6));
      await s.whenIdle();
      expect([for (final t in s.history) t.content], ['$big 3', 'ok']);
      expect(s.contextUsage!.promptTokens, lessThanOrEqualTo(1792));
      // The compacted window was read into the chat's cache slot.
      expect(engine.prompts, hasLength(4));
      expect(engine.optionsSeen[3].maxNewTokens, 1);
      expect(engine.optionsSeen[3].cacheSlot, engine.optionsSeen[2].cacheSlot);
      final warm = engine.prompts[3];

      await _say(s, 'next');
      expect(engine.prompts.last, startsWith(warm));
      expect(s.transcript, hasLength(8));
    });

    test(
      'compactAtFraction: null compacts only on the turn that needs it',
      () async {
        final engine = FakeEngine(reply: 'ok', tokenCounter: (t) => t.length);
        final s = BitNetSession(
          engine: engine,
          summarizeDroppedTurns: false,
          compactAtFraction: null,
        );
        for (var i = 1; i <= 3; i++) {
          await _say(s, '$big $i');
        }
        await s.whenIdle();
        expect(engine.prompts, hasLength(3));
        expect(s.history, hasLength(6));
      },
    );

    test(
      'the facts of compacted turns are listed then, not on the next turn',
      () async {
        final engine = FakeEngine(reply: 'ok', tokenCounter: (t) => t.length);
        final s = BitNetSession(engine: engine);
        await _say(s, 'My name is Sara. $big');
        await _say(s, '$big 2');
        engine.reply = 'Name: Sara';
        await _say(s, '$big 3');
        await s.whenIdle();
        expect(s.facts, ['Name: Sara']);
        // chat, chat, chat, facts, read the window.
        expect(engine.prompts, hasLength(5));
        expect(engine.prompts[4], contains('- Name: Sara'));
      },
    );

    test('attaching a model the window is too big for compacts it', () async {
      final a = FakeEngine(reply: 'ok', tokenCounter: (t) => t.length);
      final s = BitNetSession(engine: a, summarizeDroppedTurns: false);
      await _say(s, '$big 1');
      await _say(s, '$big 2');
      await s.whenIdle();
      expect(s.history, hasLength(4));

      // Twice the tokens for the same text: like a smaller context.
      final b = FakeEngine(reply: 'ok', tokenCounter: (t) => t.length * 2);
      await s.detachEngine();
      await s.attachEngine(b);
      await s.whenIdle();
      expect([for (final t in s.history) t.content], ['$big 2', 'ok']);
      expect(b.prompts, hasLength(1));
      expect(b.optionsSeen.single.maxNewTokens, 1);
    });

    test(
      'detachEngine() skips the rest of a compaction between turns',
      () async {
        final engine = FakeEngine(
          reply: 'ok',
          tokenCounter: (t) => t.length,
          perToken: const Duration(milliseconds: 30),
        );
        final s = BitNetSession(engine: engine);
        await _say(s, 'My name is Sara. $big');
        await _say(s, '$big 2');
        engine.reply = 'Name: Sara, and a long list of more facts';
        await _say(s, '$big 3');
        // Compaction starts listing facts; the model is switched meanwhile.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        final sw = Stopwatch()..start();
        expect(await s.detachEngine(), same(engine));
        expect(sw.elapsedMilliseconds, lessThan(500));
        // The facts were cut off, and the window was not read into the cache.
        expect(engine.prompts, hasLength(4));
        expect(engine.optionsSeen.last.maxNewTokens, isNot(1));
      },
    );

    test(
      'attachEngine(prewarm: true) reads the window into the cache',
      () async {
        final s = BitNetSession(
          engine: FakeEngine(),
          summarizeDroppedTurns: false,
        );
        await _say(s, 'hello');
        final quiet = FakeEngine();
        await s.attachEngine(quiet);
        await s.whenIdle();
        expect(quiet.prompts, isEmpty);
        expect(s.contextUsage, isNotNull);

        final warm = FakeEngine();
        await s.attachEngine(warm, prewarm: true);
        await s.whenIdle();
        expect(warm.prompts, hasLength(1));
        expect(warm.optionsSeen.single.maxNewTokens, 1);
      },
    );

    test('compact() reads the shorter window into the cache', () async {
      final engine = FakeEngine();
      final s = BitNetSession(
        engine: engine,
        summarizeDroppedTurns: false,
        maxHistoryTurns: 8,
      );
      for (var i = 1; i <= 3; i++) {
        await _say(s, 'turn $i');
      }
      await s.compact(); // down to trimHistoryTo (4) entries
      expect(
        [for (final t in s.history) t.content],
        ['turn 2', 'ok', 'turn 3', 'ok'],
      );
      expect(engine.prompts, hasLength(4));
      expect(engine.optionsSeen.last.maxNewTokens, 1);
    });
  });

  group('recall', () {
    Future<(BitNetSession, FakeEngine)> chatAboutTheCat({
      int recall = 1,
    }) async {
      final engine = FakeEngine(reply: 'Miso is a lovely name.');
      final s = BitNetSession(
        engine: engine,
        maxHistoryTurns: 4,
        trimHistoryTo: 2,
        summarizeDroppedTurns: false,
        recallExchanges: recall,
      );
      await _say(s, 'My cat is called Miso.');
      engine.reply = 'ok';
      await _say(s, 'I like green tea in the morning.');
      await _say(s, 'The weather is nice today.');
      await s.whenIdle();
      // The cat exchange is no longer in the window.
      expect(s.history.any((t) => t.content.contains('Miso')), isFalse);
      return (s, engine);
    }

    test('brings back a dropped exchange that matches the message', () async {
      final (s, engine) = await chatAboutTheCat();
      await _say(s, 'What is my cat called?');
      expect(
        engine.lastPrompt,
        contains(
          'Human: Earlier in this conversation:\n'
          'I said: My cat is called Miso.\n'
          'You said: Miso is a lovely name.\n\n'
          'What is my cat called?<|eot_id|>',
        ),
      );
      expect(
        [for (final m in s.lastRecalled) m.text],
        ['My cat is called Miso.', 'Miso is a lovely name.'],
      );
      // The window and transcript keep the message as typed.
      expect(s.history[s.history.length - 2].content, 'What is my cat called?');
      expect(
        s.transcript[s.transcript.length - 2].text,
        'What is my cat called?',
      );

      // Recalled text stays in the window with its message, and the same
      // exchange is not recalled twice.
      await _say(s, 'Is Miso a good name for a cat?');
      expect(s.lastRecalled, isEmpty);
      expect(
        'Earlier in this conversation'.allMatches(engine.lastPrompt!),
        hasLength(1),
      );
      expect(
        engine.lastPrompt,
        contains('Miso is a lovely name.\n\nWhat is my cat called?'),
      );
    });

    test('is kept by toJson / fromJson', () async {
      final (s, _) = await chatAboutTheCat();
      await _say(s, 'What is my cat called?');
      final r = BitNetSession.fromJson(
        _viaJson(s.toJson()),
        engine: FakeEngine(reply: 'ok'),
        maxHistoryTurns: 4,
        trimHistoryTo: 2,
        summarizeDroppedTurns: false,
      );
      await _say(s, 'thanks');
      await _say(r, 'thanks');
      expect(
        (r.engine! as FakeEngine).lastPrompt,
        (s.engine! as FakeEngine).lastPrompt,
      );
      expect(
        (r.engine! as FakeEngine).lastPrompt,
        contains('I said: My cat is called Miso.'),
      );
    });

    test('recalls nothing for a message with no rare word in common', () async {
      final (s, engine) = await chatAboutTheCat();
      await _say(s, 'Thanks, that is all for now!');
      expect(s.lastRecalled, isEmpty);
      expect(
        engine.lastPrompt,
        isNot(contains('Earlier in this conversation')),
      );
    });

    test('is off by default', () async {
      final (s, engine) = await chatAboutTheCat(recall: 0);
      await _say(s, 'What is my cat called?');
      expect(s.lastRecalled, isEmpty);
      expect(engine.lastPrompt, isNot(contains('Miso')));
    });
  });

  group('listing facts', () {
    test('drops the system prompt restated, and long copied lines', () async {
      final engine = FakeEngine(reply: 'ok');
      final s = BitNetSession(
        engine: engine,
        systemPrompt: 'You are a friendly finance assistant. Answer briefly.',
        maxHistoryTurns: 4,
        trimHistoryTo: 2,
      );
      await _say(s, 'My name is Sara.');
      await _say(s, 'I spend a lot.');
      engine.reply =
          'I am a friendly finance assistant.\n'
          'My name is Sara.\n'
          'Week 1 spending: ${List.filled(30, 'item 12').join(', ')}';
      await _say(s, 'turn 3');
      await s.whenIdle();
      expect(s.facts, ['My name is Sara.']);
    });

    test('dropped turns too long for one prompt: only the user messages, '
        'in a fresh prompt', () async {
      final engine = FakeEngine(reply: 'None', tokenCounter: (t) => t.length);
      final long = 'y' * 2500;
      final s = BitNetSession.fromJson({
        'format': 1,
        'pendingDropped': [
          {'role': 'user', 'text': 'My name is Sara. $long'},
          {'role': 'assistant', 'text': long},
        ],
      }, engine: engine);
      await _say(s, 'hi');
      expect(engine.prompts, hasLength(2));
      expect(engine.prompts[0], startsWith('Human: Messages from the user:'));
      expect(engine.prompts[0], isNot(contains('$long<|eot_id|>BITNET')));
      expect(
        engine.optionsSeen[0].cacheSlot,
        isNot(engine.optionsSeen[1].cacheSlot),
      );
    });
  });
}
