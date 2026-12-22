import 'dart:async';

import 'cache/model_cache.dart';
import 'device/device_profile.dart';
import 'device/speed_store.dart';
import 'diagnostics/bitnet_log.dart';
import 'engine/benchmark.dart';
import 'engine/bitnet_engine.dart';
import 'engine/generation_options.dart';
import 'exceptions/bitnet_exception.dart';
import 'model/bitnet_model_info.dart';
import 'session/bitnet_session.dart';
import 'session/chat_store.dart';
import 'session/session_lifecycle.dart';

/// The shortest way to a local AI chat: picks a model for the device,
/// downloads and loads it, and opens the app's chat.
///
/// ```dart
/// final ai = await BitNet.start(
///   onProgress: (p) => print('${(p * 100).round()}%'),
/// );
/// await for (final text in ai.chat('Hello!')) {
///   stdout.write(text);
/// }
/// await ai.dispose();
/// ```
///
/// The chat is saved after every turn and continues on the next launch.
/// Everything underneath stays reachable for apps that need more:
/// [session] (history, facts, structured extraction) and [engine].
class BitNet {
  /// The device the model was chosen for.
  final DeviceProfile device;

  /// The conversation.
  final BitNetSession session;

  /// The loaded engine.
  final BitNetEngine engine;

  final BitNetLifecycleWatch? _lifecycle;
  bool _disposed = false;

  BitNet._(this.device, this.session, this.engine, this._lifecycle);

  /// The model in use.
  BitNetModelInfo get model => engine.model;

  /// Loads a model and opens the chat.
  ///
  /// * [model]: the model to use. Left out, it is a suitable one that is
  ///   already downloaded, else [DeviceProfile.recommendedModel]. Show the
  ///   user what will be downloaded first with [chooseModel].
  /// * [bitNetOnly]: choose among BitNet models only (the default).
  /// * [onProgress]: download progress, from 0.0 to 1.0.
  /// * [store]: where the chat is kept (default:
  ///   [ChatStore.platformDefault]). `MemoryChatStore()` forgets it.
  /// * [saveInBackground]: also save the model's memory of the chat when the
  ///   app goes to the background, so the next launch answers sooner.
  ///
  /// Throws [BitNetUnsupportedDeviceException] when no model fits the device,
  /// and what [BitNetEngine.load] throws.
  static Future<BitNet> start({
    BitNetModelInfo? model,
    bool bitNetOnly = true,
    String? systemPrompt,
    void Function(double progress)? onProgress,
    GenerationOptions options = const GenerationOptions(),
    ChatStore? store,
    bool saveInBackground = true,
    int? threads,
  }) async {
    final device = await DeviceProfile.current(quickTest: model == null);
    final chosen = model ?? await _choose(device, bitNetOnly: bitNetOnly);
    BitNetLog.log('start', '${chosen.id} on $device');
    final engine = BitNetEngine(model: chosen, threads: threads);
    try {
      await engine.load(onProgress: onProgress);
      final session = await BitNetSession.open(
        engine: engine,
        systemPrompt: systemPrompt,
        store: store,
        options: options,
      );
      return BitNet._(
        device,
        session,
        engine,
        saveInBackground ? session.watchAppLifecycle() : null,
      );
    } catch (_) {
      await engine.dispose();
      rethrow;
    }
  }

  /// The model [start] would use on this device, e.g. to tell the user its
  /// size before downloading it.
  static Future<BitNetModelInfo> chooseModel({bool bitNetOnly = true}) async =>
      _choose(await DeviceProfile.current(), bitNetOnly: bitNetOnly);

  static Future<BitNetModelInfo> _choose(
    DeviceProfile device, {
    required bool bitNetOnly,
  }) async {
    final best = device.recommendedModel(bitNetOnly: bitNetOnly);
    if (best == null) {
      final smallest = BitNetCatalog.all
          .where((m) => m.isBitNet || !bitNetOnly)
          .reduce((a, b) => b.minimumRamBytes < a.minimumRamBytes ? b : a);
      throw BitNetUnsupportedDeviceException(
        device.totalRamBytes,
        requiredRamBytes: smallest.minimumRamBytes,
        modelName: smallest.displayName,
      );
    }
    // The quick test varies a little from launch to launch; never let that
    // cause a second multi-gigabyte download.
    final downloaded = await _downloaded();
    if (downloaded.contains(best.id)) return best;
    return device.recommendedModel(
          bitNetOnly: bitNetOnly,
          minTokensPerSecond: 3,
          from: BitNetCatalog.all.where(
            (m) =>
                downloaded.contains(m.id) &&
                device.isComfortableFor(m, minTokensPerSecond: 3),
          ),
        ) ??
        best;
  }

  static Future<Set<String>> _downloaded() async {
    try {
      final status = await ModelCache.cachedStatus(BitNetCatalog.all);
      return {
        for (final MapEntry(:key, :value) in status.entries)
          if (value) key,
      };
    } catch (_) {
      return const {}; // the web keeps models in the browser's own cache
    }
  }

  /// Tokens per second to expect from [model] here: the measured speed if
  /// [measureSpeed] ran for it on this device before, else an estimate.
  static Future<({double tokensPerSecond, bool measured})> expectedSpeed(
    BitNetModelInfo model,
  ) async {
    final measured = (await SpeedStore.all())[model.id];
    if (measured != null) return (tokensPerSecond: measured, measured: true);
    final device = await DeviceProfile.current();
    return (
      tokensPerSecond: device.estimateTokensPerSecond(model),
      measured: false,
    );
  }

  /// Sends [message] and streams the reply. See [BitNetSession.chat].
  Stream<String> chat(String message, {GenerationOptions? options}) =>
      session.chat(message, options: options);

  /// Stops the reply being generated, keeping what is there.
  Future<void> stop() => session.stop();

  /// Measures the real speed of the loaded model (a few seconds) and
  /// remembers it for [expectedSpeed].
  Future<SpeedResult> measureSpeed() async {
    final result = await engine.benchmark();
    await SpeedStore.save(result);
    return result;
  }

  /// Saves the chat and frees the model.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _lifecycle?.dispose();
    try {
      await session.stop();
      await session.persist();
      await session.detachEngine();
    } finally {
      await engine.dispose();
    }
  }
}
