import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DeviceProfile', () {
    test('canRun and isComfortableFor honour RAM thresholds', () {
      const lowRam = DeviceProfile(
        os: 'android',
        abi: 'androidarm64',
        cpuCores: 8,
        totalRamBytes: 2 * 1024 * 1024 * 1024,
      );
      expect(lowRam.canRun(BitNetCatalog.bitnet2B4T), isFalse);
      expect(lowRam.isComfortableFor(BitNetCatalog.bitnet2B4T), isFalse);

      const okRam = DeviceProfile(
        os: 'android',
        abi: 'androidarm64',
        cpuCores: 8,
        totalRamBytes: 6 * 1024 * 1024 * 1024,
      );
      expect(okRam.canRun(BitNetCatalog.bitnet2B4T), isTrue);
    });

    test('estimateTokensPerSecond returns positive, plausible values', () {
      const desktopX64 = DeviceProfile(
        os: 'linux',
        abi: 'linuxx64',
        cpuCores: 8,
        totalRamBytes: 16 * 1024 * 1024 * 1024,
      );
      final est = desktopX64.estimateTokensPerSecond(BitNetCatalog.bitnet2B4T);
      // Reference anchor was 12.5 tok/s; same class device should be near it.
      expect(est, greaterThan(8.0));
      expect(est, lessThan(20.0));
    });

    test('mobile arm64 is slower than desktop x64 for the same cores', () {
      const desktop = DeviceProfile(
        os: 'linux',
        abi: 'linuxx64',
        cpuCores: 8,
        totalRamBytes: 8 * 1024 * 1024 * 1024,
      );
      const mobile = DeviceProfile(
        os: 'android',
        abi: 'androidarm64',
        cpuCores: 8,
        totalRamBytes: 8 * 1024 * 1024 * 1024,
      );
      expect(
        mobile.estimateTokensPerSecond(BitNetCatalog.bitnet2B4T),
        lessThan(desktop.estimateTokensPerSecond(BitNetCatalog.bitnet2B4T)),
      );
    });

    test('estimate is clamped to a positive minimum even on weak devices', () {
      const tinyArm = DeviceProfile(
        os: 'android',
        abi: 'androidarm64',
        cpuCores: 2,
        totalRamBytes: 3 * 1024 * 1024 * 1024,
      );
      final est = tinyArm.estimateTokensPerSecond(BitNetCatalog.bitnet2B4T);
      expect(est, greaterThanOrEqualTo(0.5));
    });
  });

  test(
    'the Android emulator, without AVX2, is estimated near what it does',
    () {
      const emulator = DeviceProfile(
        os: 'android',
        abi: 'android_x64',
        cpuCores: 4,
        totalRamBytes: 4 * 1024 * 1024 * 1024,
        inferenceThreads: 3,
        hasFastSimd: false,
        cpuSpeed: DeviceProfile.referenceCpuSpeed,
      );
      // Measured: 4.2 tok/s.
      expect(
        emulator.estimateTokensPerSecond(BitNetCatalog.defaultModel),
        inInclusiveRange(2.5, 5),
      );
    },
  );

  group('recommendedModel', () {
    DeviceProfile phone(double gb, {double? cpuSpeed, bool fastSimd = true}) =>
        DeviceProfile(
          os: 'android',
          abi: 'androidarm64',
          cpuCores: 8,
          totalRamBytes: (gb * 1024 * 1024 * 1024).round(),
          inferenceThreads: 4,
          cpuSpeed: cpuSpeed,
          hasFastSimd: fastSimd,
        );

    test('is the default model on ordinary phones, whatever their RAM', () {
      for (final gb in [3.6, 5.5, 7.4, 11.2, 15.0]) {
        expect(
          phone(gb).recommendedModel(),
          BitNetCatalog.defaultModel,
          reason: '$gb GB',
        );
      }
    });

    test('is a small one with less RAM, and none with too little', () {
      expect(phone(2.75).recommendedModel(), BitNetCatalog.falconE_1bInstruct);
      expect(phone(1).recommendedModel(), isNull);
    });

    test('is the smallest one on a slow CPU', () {
      final slow = phone(
        5.5,
        cpuSpeed: DeviceProfile.referenceCpuSpeed / 6,
        fastSimd: false,
      );
      final m = slow.recommendedModel()!;
      expect(m, BitNetCatalog.falconE_1bInstruct);
      expect(slow.estimateTokensPerSecond(m), lessThan(4));
    });

    test('is a BitNet model unless asked otherwise', () {
      const bonsai = [BitNetCatalog.bonsai1_7b];
      expect(phone(8).recommendedModel(from: bonsai), isNull);
      expect(
        phone(8).recommendedModel(from: bonsai, bitNetOnly: false),
        BitNetCatalog.bonsai1_7b,
      );
    });

    test('works in a browser that does not tell the RAM', () {
      const firefox = DeviceProfile(
        os: 'web',
        abi: 'wasm',
        cpuCores: 8,
        totalRamBytes: 0,
        inferenceThreads: 1,
      );
      expect(firefox.canRun(BitNetCatalog.bitnet2B4T), isTrue);
      expect(firefox.canRun(BitNetCatalog.falcon3_7bInstruct), isFalse);
      expect(firefox.canRun(BitNetCatalog.bonsai1_7b), isFalse);
      expect(firefox.recommendedModel(), BitNetCatalog.falconE_1bInstruct);
    });
  });

  test('the estimate follows the measured CPU speed', () {
    DeviceProfile at(double? speed) => DeviceProfile(
      os: 'android',
      abi: 'androidarm64',
      cpuCores: 8,
      totalRamBytes: 8 * 1024 * 1024 * 1024,
      inferenceThreads: 4,
      cpuSpeed: speed,
    );
    double tps(double? speed) =>
        at(speed).estimateTokensPerSecond(BitNetCatalog.bitnet2B4T);
    const ref = DeviceProfile.referenceCpuSpeed;
    expect(tps(ref), closeTo(2 * tps(ref / 2), 0.01));
  });

  test('current() measures this device', () async {
    final p = await DeviceProfile.current();
    expect(p.cpuSpeed, greaterThan(0));
    expect(p.inferenceThreads, inInclusiveRange(1, p.cpuCores));
    expect((await DeviceProfile.current(quickTest: false)).cpuSpeed, isNull);
  });
}
