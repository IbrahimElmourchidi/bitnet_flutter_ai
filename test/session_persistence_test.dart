// Persistence of a long-running BitNetSession: toJson / fromJson, autoSave,
// KV snapshots, engine switching, clear, lifecycle, undo / regenerate.
import 'dart:convert';
import 'dart:io';

import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine.dart';

/// A model with another chat template than the default one.
final _otherModel = BitNetCatalog.all.firstWhere(
  (m) => m.chatTemplate != BitNetCatalog.defaultModel.chatTemplate,
);

Future<void> _say(BitNetSession s, String text) => s.chat(text).drain<void>();

void main() {
  group('toJson / fromJson', () {
    test(
      'round trip restores everything, and the next prompt is identical',
      () async {
        // The reply ends in a newline that the displayed text trims: the
        // restored prompt must still render it as generated.
        final engine = FakeEngine(tokens: [' Hi', ' there', '\n']);
        final a = BitNetSession(
          engine: engine,
          systemPrompt: 'Be brief.',
          summarizeDroppedTurns: false,
        )..addFact('Name: Sam');
        await _say(a, 'hello');
        await _say(a, 'again');

        // Through real JSON text, as a store would keep it.
        final json = jsonDecode(jsonEncode(a.toJson())) as Map<String, Object?>;
        final b = BitNetSession.fromJson(
          json,
          engine: FakeEngine(tokens: [' Hi', ' there', '\n']),
          summarizeDroppedTurns: false,
        );

        expect(b.systemPrompt, 'Be brief.');
        expect(b.facts, ['Name: Sam']);
        expect(b.transcript.map((m) => m.text).toList(), [
          'hello',
          'Hi there',
          'again',
          'Hi there',
        ]);
        expect(
          b.transcript.map((m) => m.at).toList(),
          a.transcript.map((m) => m.at).toList(),
        );
        expect(
          b.history.map((t) => t.content).toList(),
          a.history.map((t) => t.content).toList(),
        );

        await _say(a, 'third');
        await _say(b, 'third');
        expect((b.engine! as FakeEngine).lastPrompt, engine.lastPrompt);
        expect(
          engine.lastPrompt,
          contains('BITNETAssistant: Hi there\n<|eot_id|>'),
        );
      },
    );

    test('a newer format, or a malformed one, is a FormatException', () {
      expect(
        () => BitNetSession.fromJson({'format': 99}),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => BitNetSession.fromJson({'format': 1, 'window': 'nope'}),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => BitNetSession.fromJson({'nothing': true}),
        throwsA(isA<FormatException>()),
      );
    });

    test('turns dropped but not yet summarised survive a restart', () async {
      final engine = FakeEngine(tokens: ['ok']);
      final a = BitNetSession(engine: engine, maxHistoryTurns: 4);
      for (var i = 0; i < 3; i++) {
        await _say(a, 'turn $i');
      }
      await a.detachEngine();
      await a.compact(); // no engine: the summary waits
      final b = BitNetSession.fromJson(a.toJson(), engine: FakeEngine());
      expect(b.toJson()['pendingDropped'], isNotEmpty);
      await _say(b, 'next');
      expect(b.toJson()['pendingDropped'], isEmpty);
    });

    test('maxTranscriptEntries keeps the newest messages', () async {
      final s = BitNetSession(engine: FakeEngine(), maxTranscriptEntries: 3);
      for (var i = 0; i < 3; i++) {
        await _say(s, 'm$i');
      }
      expect(s.transcript.map((m) => m.text).toList(), ['ok', 'm2', 'ok']);
    });
  });

  group('store', () {
    test('autoSave writes after every turn and change', () async {
      final store = MemoryChatStore();
      final s = BitNetSession(
        engine: FakeEngine(),
        store: store,
        autoSave: true,
      );
      await _say(s, 'one');
      await _say(s, 'two');
      await s.undoLastExchange();
      s.addFact('Likes tea');
      await s.save(); // waits for the queued writes too
      final saved = await store.read();
      expect((saved!['transcript'] as List), hasLength(2));
      expect(saved['facts'], ['Likes tea']);
      expect(store.writes, greaterThanOrEqualTo(4));
    });

    test('without autoSave nothing is written until save()', () async {
      final store = MemoryChatStore();
      final s = BitNetSession(engine: FakeEngine(), store: store);
      await _say(s, 'one');
      expect(store.writes, 0);
      await s.save();
      expect(store.writes, 1);
      expect(() => BitNetSession().save(), throwsA(isA<StateError>()));
    });

    test('open() continues the saved chat and restores the snapshot', () async {
      final store = MemoryChatStore();
      final engine = FakeEngine();
      final a = await BitNetSession.open(engine: engine, store: store);
      await _say(a, 'remember me');
      await a.persist();
      expect(engine.cacheOps.where((o) => o.startsWith('save')), hasLength(1));

      // "Restart": a new session (new cache slot) on the same engine model.
      final b = await BitNetSession.open(engine: engine, store: store);
      expect(b.transcript.first.text, 'remember me');
      expect(engine.cacheOps.last, startsWith('load '));
    });

    test('FileChatStore keeps the chat and the snapshot on disk', () async {
      final dir = await Directory.systemTemp.createTemp('bitnet_store');
      addTearDown(() => dir.delete(recursive: true));
      final store = FileChatStore(dir);
      expect(await store.read(), isNull);
      await store.write({'format': 1, 'x': 'y'});
      expect(await FileChatStore(dir).read(), {'format': 1, 'x': 'y'});

      final path = (await store.snapshotWritePath())!;
      await File(path).writeAsString('kv');
      expect(await store.readSnapshot(), isNull); // not committed yet
      await store.commitSnapshot({'tokens': 2});
      final snap = (await store.readSnapshot())!;
      expect(await File(snap.path).readAsString(), 'kv');
      expect(snap.meta, {'tokens': 2});

      await store.delete();
      expect(await store.read(), isNull);
      expect(await store.readSnapshot(), isNull);
      expect(dir.listSync(), isEmpty);
    });

    test('FileChatStore can keep the snapshot in another folder', () async {
      final dir = await Directory.systemTemp.createTemp('bitnet_store');
      addTearDown(() => dir.delete(recursive: true));
      final chatDir = Directory('${dir.path}/chat');
      final kvDir = Directory('${dir.path}/nobackup');
      final store = FileChatStore(chatDir, snapshotDirectory: kvDir);
      await store.write({'format': 1});
      await File((await store.snapshotWritePath())!).writeAsString('kv');
      await store.commitSnapshot({'tokens': 2});
      expect(chatDir.listSync().map((e) => e.uri.pathSegments.last), [
        'chat.json',
      ]);
      expect(kvDir.listSync().map((e) => e.uri.pathSegments.last).toSet(), {
        'chat.kv',
        'chat.kv.json',
      });
      expect((await store.readSnapshot())!.path, startsWith(kvDir.path));
    });
  });

  group('snapshots', () {
    test('written only when the chat changed', () async {
      final store = MemoryChatStore();
      final engine = FakeEngine();
      final s = BitNetSession(engine: engine, store: store);
      expect(await s.saveSnapshot(), isFalse); // nothing generated yet
      await _say(s, 'hi');
      expect(await s.saveSnapshot(), isTrue);
      expect(await s.saveSnapshot(), isTrue); // unchanged: no second write
      expect(engine.cacheOps.where((o) => o.startsWith('save')), hasLength(1));
    });

    test('a snapshot of another model is not loaded', () async {
      final store = MemoryChatStore();
      final a = BitNetSession(engine: FakeEngine(), store: store);
      await _say(a, 'hi');
      await a.persist();

      final other = FakeEngine(model: _otherModel);
      final b = BitNetSession.fromJson((await store.read())!, store: store);
      await b.attachEngine(other);
      expect(other.cacheOps, isEmpty);
      // The old model's snapshot stays for when the user switches back.
      expect(await store.readSnapshot(), isNotNull);
    });

    test('an unreadable snapshot is deleted', () async {
      final store = MemoryChatStore();
      final engine = FakeEngine();
      final a = BitNetSession(engine: engine, store: store);
      await _say(a, 'hi');
      await a.persist();
      engine.failLoad = true;
      expect(await a.restoreSnapshot(), isFalse);
      expect(await store.readSnapshot(), isNull);
    });

    test('no snapshot support (web) is not an error', () async {
      final engine = FakeEngine()..supportsCacheFiles = false;
      final s = BitNetSession(engine: engine, store: MemoryChatStore());
      await _say(s, 'hi');
      expect(await s.saveSnapshot(), isFalse);
      await s.persist();
      expect(engine.cacheOps, isEmpty);
    });
  });

  group('engine switching', () {
    test('the chat continues on another model, in its template', () async {
      final first = FakeEngine(tokens: [' Hi', '\n']);
      final s = BitNetSession(engine: first);
      await _say(s, 'hello');

      final old = await s.detachEngine();
      expect(old, same(first));
      expect(s.engine, isNull);
      expect(() => s.chat('x'), throwsA(isA<BitNetNotLoadedException>()));

      final next = FakeEngine(model: _otherModel);
      await s.attachEngine(next);
      await _say(s, 'still there?');
      final prompt = next.lastPrompt!;
      expect(prompt, contains('hello'));
      // Rendered in the new model's template, from the trimmed reply (not
      // the old model's raw text with its leading space and newline).
      expect(prompt, isNot(contains('BITNETAssistant')));
      expect(prompt, isNot(contains(' Hi\n')));
      expect(s.transcript, hasLength(4));

      // Back to the first model: its replies render as generated again.
      await s.detachEngine();
      await s.attachEngine(first);
      await _say(s, 'and now?');
      expect(first.lastPrompt, contains('BITNETAssistant: Hi\n<|eot_id|>'));
    });

    test('detachEngine stops a running turn first', () async {
      final engine = FakeEngine(
        reply: 'long reply',
        perToken: const Duration(milliseconds: 5),
      );
      final s = BitNetSession(engine: engine);
      final turn = s.chat('go').join();
      await Future<void>.delayed(const Duration(milliseconds: 12));
      await s.detachEngine();
      final partial = await turn;
      expect(partial.length, lessThan('long reply'.length));
      expect(s.history, hasLength(2)); // the partial reply is kept
    });
  });

  group('clear / undo / regenerate', () {
    test('clear() empties the chat, the cache and the store', () async {
      final store = MemoryChatStore();
      final engine = FakeEngine();
      final s = BitNetSession(
        engine: engine,
        store: store,
        autoSave: true,
        systemPrompt: 'sys',
      )..addFact('Name: Sam');
      await _say(s, 'hi');
      await s.persist();
      await s.clear();
      expect(s.transcript, isEmpty);
      expect(s.history, isEmpty);
      expect(s.facts, isEmpty);
      expect(s.systemPrompt, 'sys');
      expect(engine.cacheOps, contains(startsWith('clear ')));
      expect(await store.readSnapshot(), isNull);
      final saved = (await store.read())!;
      expect(saved['transcript'], isEmpty);
    });

    test('clear(keepFacts: true) keeps the facts', () async {
      final s = BitNetSession(engine: FakeEngine())..addFact('Name: Sam');
      await _say(s, 'hi');
      await s.clear(keepFacts: true);
      expect(s.facts, ['Name: Sam']);
      expect(s.transcript, isEmpty);
    });

    test('undoLastExchange removes the last message and its reply', () async {
      final s = BitNetSession(engine: FakeEngine());
      await _say(s, 'one');
      await _say(s, 'two');
      expect(await s.undoLastExchange(), 'two');
      expect(s.transcript.map((m) => m.text).toList(), ['one', 'ok']);
      expect(s.history.map((t) => t.content).toList(), ['one', 'ok']);
      expect(await s.undoLastExchange(), 'one');
      expect(await s.undoLastExchange(), isNull);
    });

    test('regenerate asks the last message again', () async {
      final engine = FakeEngine(reply: 'first');
      final s = BitNetSession(engine: engine);
      await _say(s, 'question');
      engine.reply = 'second';
      expect(await s.regenerate().join(), 'second');
      expect(s.transcript.map((m) => m.text).toList(), ['question', 'second']);
      await s.clear();
      await expectLater(s.regenerate().join(), throwsA(isA<StateError>()));
    });

    test('removing a fact', () {
      final s = BitNetSession()
        ..addFact('a')
        ..addFact('b')
        ..addFact('a');
      expect(s.facts, ['b', 'a']);
      expect(s.removeFact('b'), isTrue);
      expect(s.removeFact('zzz'), isFalse);
      expect(s.memory, 'a');
    });
  });

  group('app lifecycle', () {
    test('hidden / paused save the chat and the snapshot once', () async {
      final store = MemoryChatStore();
      final engine = FakeEngine();
      final s = BitNetSession(engine: engine, store: store);
      await _say(s, 'hi');
      await s.handleAppLifecycle(AppLifecycleState.inactive);
      await s.handleAppLifecycle(AppLifecycleState.resumed);
      expect(store.writes, 0);
      await s.handleAppLifecycle(AppLifecycleState.hidden);
      await s.handleAppLifecycle(AppLifecycleState.paused);
      expect(store.writes, 2);
      expect(engine.cacheOps.where((o) => o.startsWith('save')), hasLength(1));
    });

    testWidgets('watchAppLifecycle reacts to the binding', (tester) async {
      final store = MemoryChatStore();
      final s = BitNetSession(engine: FakeEngine(), store: store);
      await tester.runAsync(() => _say(s, 'hi'));
      final watch = s.watchAppLifecycle();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.runAsync(s.save);
      expect(store.writes, greaterThanOrEqualTo(2));
      watch.dispose();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
  });
}
