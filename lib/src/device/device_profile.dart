import 'package:meta/meta.dart';

import 'device_inspector.dart';
// Swaps dart:io/dart:ffi platform detection for a browser-based one on web, so
// this file (reachable from the example's Device tab) compiles for the web.
// dart.library.js_interop (not dart.library.html) — see the note in
// engine/bitnet_engine.dart: `dart:html` is absent under dart2wasm.
import 'platform_info_impl.dart'
    if (dart.library.js_interop) 'platform_info_web.dart';
import '../model/bitnet_model_info.dart';

/// Snapshot of the current device's hardware capabilities, used to decide
/// which model to load and to forecast inference speed before a user
/// commits to a multi-hundred-megabyte download.
///
/// ```dart
/// final device = await DeviceProfile.current();
/// final model = device.recommendedModel();
/// for (final m in BitNetCatalog.all) {
///   print('${m.displayName}: BitNet ${m.isBitNet}, runs ${device.canRun(m)}, '
///       'about ${device.estimateTokensPerSecond(m).round()} tok/s');
/// }
/// ```
class DeviceProfile {
  /// Operating system identifier (`'android'`, `'ios'`, `'linux'`, `'macos'`,
  /// `'windows'`, `'web'`, or `'unknown'`).
  final String os;

  /// Lowercase ABI name as reported by [Abi.current], e.g.
  /// `'androidarm64'`, `'iosarm64'`, `'linuxx64'`. On web this is `'wasm'`.
  final String abi;

  /// Number of logical CPU cores reported by the OS.
  final int cpuCores;

  /// Total physical RAM in bytes, or 0 when the device does not say (Firefox
  /// and Safari never do).
  final int totalRamBytes;

  /// CPU threads the engine runs a model on here (fewer than [cpuCores]: see
  /// `BitNetEngine`).
  final int inferenceThreads;

  /// Whether the CPU has the instructions of the fast native build
  /// (dot-product on ARM, AVX2 on x86). Older phones do not, and run a
  /// slower build. `false` on the Android emulator, whose build is the
  /// slowest: speeds there say nothing about a phone.
  final bool hasFastSimd;

  /// Measured speed of one CPU core, in millions of multiply-adds per second.
  /// `null` when it was not measured ([current] with `quickTest: false`, or
  /// on the web); [estimateTokensPerSecond] then goes by the kind of device
  /// only.
  final double? cpuSpeed;

  const DeviceProfile({
    required this.os,
    required this.abi,
    required this.cpuCores,
    required this.totalRamBytes,
    int? inferenceThreads,
    this.hasFastSimd = true,
    this.cpuSpeed,
  }) : inferenceThreads =
           inferenceThreads ??
           (cpuCores <= 4 ? cpuCores : (cpuCores <= 16 ? cpuCores ~/ 2 : 8));

  /// Captures the current device's profile.
  ///
  /// With [quickTest], also measures the CPU for about 0.2 seconds (on a
  /// background isolate; once per app run), which makes
  /// [estimateTokensPerSecond] tell a fast phone from a slow one.
  static Future<DeviceProfile> current({bool quickTest = true}) async {
    final ram = await DeviceInspector.instance.totalPhysicalRamBytes();
    final info = detectPlatformInfo();
    return DeviceProfile(
      os: info.os,
      abi: info.abi,
      cpuCores: info.cores,
      totalRamBytes: ram,
      inferenceThreads: info.threads,
      hasFastSimd: info.fastSimd,
      cpuSpeed: quickTest
          ? await (_cpuSpeed ??= measureCpuSpeedInBackground())
          : null,
    );
  }

  static Future<double?>? _cpuSpeed;

  /// Whether [totalRamBytes] is known.
  bool get isRamKnown => totalRamBytes > 0;

  /// Whether this platform has an engine for [model], whatever the device's
  /// memory (the web cannot run every model).
  bool supports(BitNetModelInfo model) => os != 'web' || model.supportsWeb;

  /// Whether [model] can be loaded here: the platform supports it and the
  /// device has its minimum RAM (or does not say how much it has).
  bool canRun(BitNetModelInfo model) =>
      supports(model) && (!isRamKnown || model.fitsRam(totalRamBytes));

  /// Whether [model] runs well here: [canRun], with the recommended RAM, at
  /// an estimated [minTokensPerSecond] or more (default 4 tok/s — comfortably
  /// faster than typical reading speed).
  bool isComfortableFor(
    BitNetModelInfo model, {
    double minTokensPerSecond = 4.0,
  }) =>
      canRun(model) &&
      (!isRamKnown || model.fitsRamComfortably(totalRamBytes)) &&
      estimateTokensPerSecond(model) >= minTokensPerSecond;

  /// The model to use on this device, or `null` when it can run none.
  ///
  /// That is [BitNetCatalog.defaultModel] if it runs well here
  /// ([isComfortableFor]), else the largest model that does, else the smallest
  /// download that can be loaded at all.
  ///
  /// Only BitNet models are considered unless [bitNetOnly] is `false`. Pass
  /// [from] to choose among your own models instead of the catalog.
  BitNetModelInfo? recommendedModel({
    bool bitNetOnly = true,
    double minTokensPerSecond = 4.0,
    Iterable<BitNetModelInfo> from = BitNetCatalog.all,
  }) {
    final usable = [
      for (final m in from)
        if (canRun(m) && (m.isBitNet || !bitNetOnly)) m,
    ];
    if (usable.isEmpty) return null;
    final good = [
      for (final m in usable)
        if (isComfortableFor(m, minTokensPerSecond: minTokensPerSecond)) m,
    ];
    if (good.contains(BitNetCatalog.defaultModel)) {
      return BitNetCatalog.defaultModel;
    }
    if (good.isNotEmpty) {
      return good.reduce((a, b) => b.paramsBillion > a.paramsBillion ? b : a);
    }
    return usable.reduce((a, b) => b.ggufSizeBytes < a.ggufSizeBytes ? b : a);
  }

  /// Estimate of the tokens per second [model] generates on this device,
  /// before downloading it. A token is about three quarters of an English
  /// word.
  ///
  /// It is a rough guide ("expect about N tok/s"): it is calibrated on one
  /// laptop and scaled by this device's measured [cpuSpeed] and
  /// [inferenceThreads]. Once the model is loaded, `engine.benchmark()`
  /// measures the real speed.
  double estimateTokensPerSecond(BitNetModelInfo model) {
    // The WASM build is single-threaded and scalar.
    if (_archFamily() == _Arch.wasm) {
      return (_webTokensPerSecond * _refParamsB / model.paramsBillion).clamp(
        0.1,
        60.0,
      );
    }

    // 1. One core against the reference laptop's.
    final speed = cpuSpeed;
    final arch = _archFamily();
    final coreScale = speed != null
        // Same scalar speed, but its vector unit does less per clock.
        ? speed /
              referenceCpuSpeed *
              (arch == _Arch.x64
                  ? (hasFastSimd ? 1.0 : _scalarScale)
                  : (hasFastSimd ? 0.6 : 0.3))
        : switch (arch) {
                _Arch.x64 => 1.0,
                _Arch.arm64Mobile => 0.4,
                _Arch.arm64Desktop => 0.8,
                _ => 0.5,
              } *
              (hasFastSimd ? 1.0 : (arch == _Arch.x64 ? _scalarScale : 0.5));

    // 2. More threads help less and less: they share the memory bandwidth.
    final threadScale =
        _threadScale(inferenceThreads) / _threadScale(_refThreads);

    // 3. Every weight is used once per token.
    final paramScale = _refParamsB / model.paramsBillion;

    // 4. Other formats than I2_S.
    final quantScale = switch (model.quantization) {
      BitNetQuantization.i2s => 1.0,
      BitNetQuantization.tl1 => 1.1,
      BitNetQuantization.tl2 => 1.05,
      BitNetQuantization.q2_0 => _prismScale,
      BitNetQuantization.q4km => 0.7, // not BitNet — generic GGUF baseline
      BitNetQuantization.other => 0.6,
    };

    // 5. Just at the minimum RAM, the OS keeps evicting the model's pages.
    final ramScale = !isRamKnown
        ? 1.0
        : _ramPressureScale(
            totalRamBytes,
            min: (model.minimumRamBytes * BitNetModelInfo.ramTolerance).round(),
            recommended:
                (model.recommendedRamBytes * BitNetModelInfo.ramTolerance)
                    .round(),
          );

    final est =
        _refTokensPerSecond *
        coreScale *
        threadScale *
        paramScale *
        quantScale *
        ramScale;
    return est.clamp(0.1, 100.0);
  }

  // Reference: BitNet b1.58 2B-4T on a Ryzen 7 5700U laptop (8 cores, 16
  // hardware threads), Linux, 6 threads, measured 2026-12-22.
  static const _refTokensPerSecond = 19.0;
  static const _refThreads = 6;
  static const _refParamsB = 2.0;
  static const _webTokensPerSecond = 1.5;
  static const _prismScale = 1.3;

  /// x86-64 without AVX2 (the Android emulator) has only the scalar kernels:
  /// 4.2 tok/s measured with 3 threads on the reference laptop.
  static const _scalarScale = 0.2;

  /// [cpuSpeed] of the reference laptop. Debug builds are JIT-compiled, and
  /// run the test itself (not the model) at half the speed.
  @visibleForTesting
  static const double referenceCpuSpeed =
      bool.fromEnvironment('dart.vm.product') ||
          bool.fromEnvironment('dart.vm.profile')
      ? 1240
      : 600;

  /// Fits the reference laptop: 10, 18, 19 and 18 tok/s with 1, 4, 6 and 8
  /// threads.
  static double _threadScale(int threads) => threads / (threads + 1.5);

  _Arch _archFamily() {
    if (abi.contains('wasm')) return _Arch.wasm;
    if (abi.contains('x64')) return _Arch.x64;
    if (abi.contains('arm64') || abi.contains('aarch64')) {
      if (os == 'android' || os == 'ios') return _Arch.arm64Mobile;
      return _Arch.arm64Desktop;
    }
    return _Arch.unknown;
  }

  @override
  String toString() =>
      'DeviceProfile($os/$abi, ${cpuCores}c, '
      '${(totalRamBytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB, $inferenceThreads threads)';
}

enum _Arch { x64, arm64Mobile, arm64Desktop, wasm, unknown }

double _ramPressureScale(
  int total, {
  required int min,
  required int recommended,
}) {
  if (total >= recommended) return 1.0;
  if (total <= min) return 0.6;
  final t = (total - min) / (recommended - min);
  return 0.6 + 0.4 * t;
}
