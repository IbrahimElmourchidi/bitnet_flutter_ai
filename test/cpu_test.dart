@TestOn('vm')
library;

import 'dart:io';

import 'package:bitnet_flutter_ai/src/device/cpu_speed.dart';
import 'package:bitnet_flutter_ai/src/device/cpu_topology.dart';
import 'package:bitnet_flutter_ai/src/ffi/cpu_features.dart';
import 'package:flutter_test/flutter_test.dart';

List<CpuCore> _cores(Map<int, int> countBySpeed) => [
  for (final MapEntry(key: speed, value: count) in countBySpeed.entries)
    for (var i = 0; i < count; i++) CpuCore(speed),
];

void main() {
  group('threads', () {
    test('big cores only, when the phone has enough of them', () {
      expect(CpuTopology.threadsFor(_cores({1024: 1, 870: 3, 300: 4})), 4);
      expect(CpuTopology.threadsFor(_cores({1024: 4, 400: 4})), 4);
      expect(CpuTopology.threadsFor(_cores({1024: 2, 400: 6})), 4);
      expect(CpuTopology.threadsFor(_cores({1024: 2, 800: 6})), 6);
    });

    test('equal cores: leaves some to the app', () {
      expect(CpuTopology.threadsFor(_cores({1024: 8})), 6);
      expect(CpuTopology.threadsFor(_cores({1024: 4})), 3);
      expect(CpuTopology.threadsFor(_cores({1024: 2})), 2);
      expect(CpuTopology.threadsFor(_cores({1024: 1})), 1);
      expect(CpuTopology.threadsFor(_cores({0: 8})), 6);
      expect(CpuTopology.threadsFor(_cores({1024: 32})), 8);
    });

    test('without core details: half the logical CPUs', () {
      expect(CpuTopology.fallbackThreads(1), 1);
      expect(CpuTopology.fallbackThreads(2), 2);
      expect(CpuTopology.fallbackThreads(8), 4);
      expect(CpuTopology.fallbackThreads(64), 8);
    });

    test('reads cores from sysfs, counting hyper-threads once', () {
      final dir = Directory.systemTemp.createTempSync('cpus');
      addTearDown(() => dir.deleteSync(recursive: true));
      for (var i = 0; i < 4; i++) {
        final first = i - i % 2;
        File('${dir.path}/cpu$i/topology/thread_siblings_list')
          ..createSync(recursive: true)
          ..writeAsStringSync('$first-${first + 1}\n');
        File('${dir.path}/cpu$i/cpu_capacity')
            .writeAsStringSync(i < 2 ? '1024\n' : '500\n');
      }
      final cores = CpuTopology.readCores(dir, 4)!;
      expect(cores.map((c) => c.speed), [1024, 500]);
      expect(CpuTopology.readCores(Directory('${dir.path}/none'), 4), isNull);
    });

    test('this machine gets a sane number', () {
      expect(
        CpuTopology.inferenceThreads,
        inInclusiveRange(1, Platform.numberOfProcessors),
      );
    });
  });

  test('reads CPU features from /proc/cpuinfo', () {
    expect(
      CpuFeatures.parseCpuInfo(
        'processor\t: 0\nBogoMIPS\t: 38.40\n'
        'Features\t: fp asimd aes crc32 atomics asimddp\nCPU part\t: 0xd05\n',
      ),
      containsAll(['asimd', 'asimddp']),
    );
    expect(
      CpuFeatures.parseCpuInfo('flags\t\t: fpu sse4_2 avx2 fma'),
      isNot(contains('bmi2')),
    );
    expect(CpuFeatures.parseCpuInfo(''), isNull);
  });

  test('the CPU speed test is quick and positive', () {
    final sw = Stopwatch()..start();
    expect(measureCpuSpeed(), greaterThan(0));
    expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
  });
}
