import 'dart:ffi' show Abi;
import 'dart:io' show Platform;
import 'dart:isolate';

import '../ffi/cpu_features.dart';
import 'cpu_speed.dart';
import 'cpu_topology.dart';

/// Native platform detection via `dart:io` + `dart:ffi`.
///
/// The companion web implementation lives in `platform_info_web.dart`; the two
/// are swapped by the conditional import in `device_profile.dart` so that
/// neither `dart:ffi` nor `dart:io` is referenced when compiling for the web
/// (both libraries are unavailable there and would fail to compile).
PlatformInfo detectPlatformInfo() {
  String abi;
  try {
    abi = Abi.current().toString().toLowerCase();
  } catch (_) {
    // Abi.current() throws UnsupportedError on ABIs the SDK doesn't know.
    abi = 'unknown';
  }
  return (
    os: Platform.operatingSystem,
    cores: Platform.numberOfProcessors,
    abi: abi,
    threads: CpuTopology.inferenceThreads,
    // The x86-64 Android library is for emulators, and built without AVX2 so
    // that it runs on any computer.
    fastSimd:
        CpuFeatures.armDotProduct &&
        CpuFeatures.avx2 &&
        !(Platform.isAndroid && abi.contains('x64')),
  );
}

/// [measureCpuSpeed] off the calling isolate (it is busy for ~0.2 s).
Future<double?> measureCpuSpeedInBackground() => Isolate.run(measureCpuSpeed);
