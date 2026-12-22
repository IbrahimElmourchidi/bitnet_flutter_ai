import 'dart:io';
import 'dart:math' as math;

/// One physical CPU core.
final class CpuCore {
  /// Speed relative to the other cores (Linux `cpu_capacity`, else maximum
  /// frequency); 0 when unknown.
  final int speed;
  const CpuCore(this.speed);
}

/// How many threads to run the model with.
///
/// More is not better: all threads wait for the slowest one after every step
/// of the model, so hyper-threads and a phone's small cores hold the big ones
/// back. Measured with BitNet 2B-4T on 8 cores / 16 threads: about 16 tok/s
/// with 4 to 8 threads, 3 tok/s with 16.
abstract final class CpuTopology {
  /// Threads to use on this device.
  static final int inferenceThreads = _detect();

  static int _detect() {
    final logical = Platform.numberOfProcessors;
    if (Platform.isLinux || Platform.isAndroid) {
      final cores = readCores(Directory('/sys/devices/system/cpu'), logical);
      if (cores != null) return threadsFor(cores);
    }
    // iOS / macOS: efficiency cores are fast enough to help, but leave two
    // cores to the app (what llama.cpp's own iOS app does).
    if (Platform.isIOS || Platform.isMacOS) {
      return (logical - 2).clamp(math.min(2, logical), 8);
    }
    return fallbackThreads(logical);
  }

  /// Half the logical CPUs (one per core with hyper-threading), at most 8.
  static int fallbackThreads(int logical) =>
      logical <= 2 ? math.max(1, logical) : math.min(8, logical ~/ 2);

  /// The physical cores listed under [dir] (`/sys/devices/system/cpu`), or
  /// `null` when it cannot be read.
  static List<CpuCore>? readCores(Directory dir, int logical) {
    String? read(String path) {
      try {
        return File('${dir.path}/$path').readAsStringSync().trim();
      } catch (_) {
        return null;
      }
    }

    final seen = <String>{};
    final cores = <CpuCore>[];
    for (var i = 0; i < logical; i++) {
      final siblings = read('cpu$i/topology/thread_siblings_list');
      if (siblings == null) return null;
      if (!seen.add(siblings)) continue; // another thread of a counted core
      final speed =
          read('cpu$i/cpu_capacity') ??
          read('cpu$i/cpufreq/cpuinfo_max_freq') ??
          '';
      cores.add(CpuCore(int.tryParse(speed) ?? 0));
    }
    return cores.isEmpty ? null : cores;
  }

  /// Threads for a CPU with these physical [cores].
  static int threadsFor(List<CpuCore> cores) {
    final fastest = cores.map((c) => c.speed).reduce(math.max);
    // A core at half the speed of the fastest one or less is a "small" core.
    final fast = cores
        .where((c) => c.speed * 2 > fastest || fastest == 0)
        .length;
    final hasSmall = fast < cores.length;
    // With small cores around, those run the app; otherwise leave it some.
    final threads = hasSmall
        ? fast
        : switch (fast) {
            <= 2 => fast,
            <= 5 => fast - 1,
            _ => fast - 2,
          };
    // One or two big cores alone (2 big + 6 small phones) lose to four
    // threads that also use small ones.
    final atLeast = math.min(cores.length, hasSmall ? 4 : 1);
    return threads.clamp(atLeast, 8);
  }
}
