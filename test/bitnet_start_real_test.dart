// BitNet.start() end to end on the real model: choose, load, chat, measure the
// speed, and continue the chat after a restart.
//
// Skipped unless BITNET_MODEL points at the BitNet 2B-4T GGUF. Linux:
//
//   BITNET_MODEL=~/.local/share/<app>/bitnet_flutter_ai/ggml-model-i2_s.gguf \
//   LD_LIBRARY_PATH=linux flutter test test/bitnet_start_real_test.dart
@TestOn('vm')
@Tags(['real-model'])
library;

import 'dart:io';

import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

final _modelPath = Platform.environment['BITNET_MODEL'];

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

void main() {
  late Directory root;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    root = await Directory.systemTemp.createTemp('bitnet_start_test_');
    PathProviderPlatform.instance = _FakePathProvider(root.path);
    // The model, as if it had been downloaded.
    final models = Directory(p.join(root.path, 'bitnet_flutter_ai'));
    await models.create();
    await Link(p.join(models.path, BitNetCatalog.defaultModel.ggufFileName))
        .create(File(_modelPath!).absolute.path);
  });

  tearDown(() => root.delete(recursive: true));

  test(
    'start, chat, measure, restart',
    () async {
      // An estimate before anything was measured.
      final before = await BitNet.expectedSpeed(BitNetCatalog.defaultModel);
      expect(before.measured, isFalse);

      final clock = Stopwatch()..start();
      var ai = await BitNet.start(
        options: const GenerationOptions(maxNewTokens: 40, temperature: 0),
      );
      addTearDown(() => ai.dispose());
      expect(ai.model, BitNetCatalog.defaultModel);
      expect(ai.model.isBitNet, isTrue);
      // ignore: avoid_print
      print('${ai.device}; started in ${clock.elapsedMilliseconds} ms');

      final reply = await ai.chat('My name is Sam. What is 2 + 2?').join();
      // ignore: avoid_print
      print('reply: $reply');
      expect(reply, contains('4'));

      final speed = await ai.measureSpeed();
      // ignore: avoid_print
      print(
        'estimated ${before.tokensPerSecond.toStringAsFixed(1)} tok/s, '
        'measured $speed',
      );
      expect(speed.tokensPerSecond, greaterThan(0));
      final after = await BitNet.expectedSpeed(BitNetCatalog.defaultModel);
      expect(after, (tokensPerSecond: speed.tokensPerSecond, measured: true));

      // "Restart the app": the chat is still there, and the model knows it.
      await ai.dispose();
      ai = await BitNet.start(
        options: const GenerationOptions(maxNewTokens: 24, temperature: 0),
      );
      expect(ai.session.transcript, hasLength(2));
      final again = await ai.chat('What is my name?').join();
      // ignore: avoid_print
      print('after the restart: $again (${ai.session.lastPromptStats})');
      expect(again, contains('Sam'));
      await ai.dispose();
    },
    skip: _modelPath == null ? 'set BITNET_MODEL to run' : null,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
