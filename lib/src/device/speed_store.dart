import 'dart:convert';

import '../diagnostics/bitnet_log.dart';
import '../engine/benchmark.dart';
import 'speed_store_io.dart'
    if (dart.library.js_interop) 'speed_store_web.dart' as platform;

/// Remembers the measured speed of each model on this device, so an app can
/// show the real figure instead of an estimate on later launches.
abstract final class SpeedStore {
  /// Measured tokens per second by `BitNetModelInfo.id`. Empty when nothing
  /// was measured yet.
  static Future<Map<String, double>> all() async {
    try {
      final raw = await platform.readSpeeds();
      if (raw == null) return const {};
      final json = jsonDecode(raw);
      if (json is! Map<String, Object?>) return const {};
      return {
        for (final MapEntry(:key, :value) in json.entries)
          if (value is num) key: value.toDouble(),
      };
    } catch (e) {
      // Only a convenience: without it, callers fall back to the estimate.
      BitNetLog.log('device', 'could not read measured speeds: $e');
      return const {};
    }
  }

  /// Saves [result], replacing an earlier one for the same model.
  static Future<void> save(SpeedResult result) async {
    try {
      await platform.writeSpeeds(jsonEncode({
        ...await all(),
        result.modelId: result.tokensPerSecond,
      }));
    } catch (e) {
      BitNetLog.log('device', 'could not save the measured speed: $e');
    }
  }
}
