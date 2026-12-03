import '../cache/model_cache.dart';
import '../device/device_inspector.dart';
import '../exceptions/bitnet_exception.dart';
import '../model/bitnet_model_info.dart';
import 'bitnet_engine.dart';
import 'engine_native.dart';

/// `BitNetEngine(model: ...)` in a Flutter app on a native platform: the
/// model is downloaded into the app's [ModelCache], after a RAM check.
///
/// Selected by the conditional import in `bitnet_engine.dart`.
BitNetEngine createEngine({required BitNetModelInfo model}) => NativeEngine(
      model,
      resolveModelPath: (m, onProgress) =>
          ModelCache.ensureModel(m, onProgress: onProgress),
      checkDevice: _checkRam,
    );

/// Refuses a model whose RAM floor the device does not meet, before its
/// (often gigabyte-sized) download starts.
Future<void> _checkRam(BitNetModelInfo model) async {
  final ram = await DeviceInspector.instance.totalPhysicalRamBytes();
  if (ram < model.minimumRamBytes) {
    throw BitNetUnsupportedDeviceException(ram,
        requiredRamBytes: model.minimumRamBytes, modelName: model.displayName);
  }
}
