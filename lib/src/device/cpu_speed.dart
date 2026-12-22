import 'dart:typed_data';

/// What `detectPlatformInfo` reports.
///
/// `threads` is what the engine runs the model on, `fastSimd` whether the CPU
/// has the instructions of the fast native build (see `CpuFeatures`).
typedef PlatformInfo = ({
  String os,
  int cores,
  String abi,
  int threads,
  bool fastSimd,
});

/// Measures how fast one CPU core is at the kind of work a BitNet model does
/// (multiplying small integers and adding them up), in millions of
/// multiply-adds per second. Takes about 0.2 seconds and blocks the isolate.
double measureCpuSpeed() {
  // Small enough for the L1 / L2 cache of any phone, like the model's own
  // inner loop: this compares cores, not memory.
  final a = Int8List(16 * 1024);
  final b = Int8List(16 * 1024);
  for (var i = 0; i < a.length; i++) {
    a[i] = i % 3;
    b[i] = (i * 31) % 255 - 127;
  }
  _dot(a, b); // compile it before timing (debug builds)

  // The best of several short runs: other work on the device only ever makes
  // a run slower.
  var best = 0.0;
  final total = Stopwatch()..start();
  while (total.elapsedMilliseconds < 200) {
    final sw = Stopwatch()..start();
    var runs = 0;
    while (sw.elapsedMicroseconds < 10000) {
      _sink ^= _dot(a, b);
      runs++;
    }
    final speed = runs * a.length / sw.elapsedMicroseconds;
    if (speed > best) best = speed;
  }
  return best;
}

// ignore: unused_element
int _sink = 0; // keeps the results in use, so the work is not optimised away

int _dot(Int8List a, Int8List b) {
  var sum = 0;
  for (var i = 0; i < a.length; i++) {
    sum += a[i] * b[i];
  }
  return sum;
}
