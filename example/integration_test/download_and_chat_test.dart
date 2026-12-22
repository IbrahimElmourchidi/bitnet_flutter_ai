// Downloads a small model for each native backend and asks it a question:
// the whole package on a real device or simulator, with nothing prepared.
// About 1.1 GB of downloads.
//
//   flutter test integration_test/download_and_chat_test.dart -d <device>
import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final model in [
    BitNetCatalog.falconE_1bInstruct, // bitnet.cpp
    BitNetCatalog.bonsai1_7b, // PrismML
  ]) {
    testWidgets('${model.displayName} downloads, loads and answers', (_) async {
      final ai = await BitNet.start(
        model: model,
        store: MemoryChatStore(),
        options: const GenerationOptions(maxNewTokens: 32, temperature: 0),
      );
      final reply = await ai.chat('What is the capital of Egypt?').join();
      final estimate = ai.device.estimateTokensPerSecond(model);
      final speed = await ai.measureSpeed();
      // ignore: avoid_print
      print(
        '${ai.device}\n${model.id}: "$reply"\n'
        'measured $speed, estimated ${estimate.toStringAsFixed(1)} tok/s',
      );
      await ai.dispose();
      expect(reply, contains('Cairo'));
    }, timeout: const Timeout(Duration(minutes: 15)));
  }
}
