import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Instruction sets the prebuilt native libraries depend on.
///
/// Running a library built for an instruction the CPU lacks kills the app
/// (SIGILL), and nothing in Dart can catch that, so it is checked before a
/// library is opened.
abstract final class CpuFeatures {
  /// ARMv8.2 dot-product instructions (`sdot`), which the fast arm64 build
  /// uses. Missing on older and some budget phones (Cortex-A53, A57, A72,
  /// A73, ...) and on iPhones before the 11 (A13 chip). `true` when it cannot be
  /// determined.
  static final bool armDotProduct = _armDotProduct();

  /// AVX2, FMA, F16C and BMI2, which the Linux x86-64 build uses (Intel
  /// since 2013, AMD since 2015). `true` when it cannot be determined.
  static final bool avx2 = _avx2();

  static bool _armDotProduct() {
    if (Platform.isIOS) {
      final flag = _sysctl('hw.optional.arm.FEAT_DotProd');
      if (flag != null) return flag != 0;
      // iOS 14 does not report the feature; go by the chip.
      final chip = _sysctl('hw.cpufamily');
      return chip == null ||
          !_appleWithoutDotProduct.contains(chip & 0xffffffff);
    }
    if (!Platform.isAndroid && !Platform.isLinux) return true;
    // Not an ARM CPU (the flag bits below mean something else there).
    final abi = Abi.current();
    if (abi != Abi.androidArm64 && abi != Abi.linuxArm64) return true;
    try {
      // The kernel's answer: the features every core has.
      final getauxval = DynamicLibrary.process()
          .lookupFunction<
            UnsignedLong Function(UnsignedLong),
            int Function(int)
          >('getauxval');
      const atHwcap = 16;
      const hwcapAsimdDp = 1 << 20;
      return getauxval(atHwcap) & hwcapAsimdDp != 0;
    } catch (_) {
      return parseCpuInfo(_cpuInfo())?.contains('asimddp') ?? true;
    }
  }

  /// An integer from Apple's `sysctlbyname`, or `null` if it has no [name].
  static int? _sysctl(String name) {
    try {
      final sysctlbyname = DynamicLibrary.process()
          .lookupFunction<
            Int Function(
              Pointer<Utf8>,
              Pointer<Int32>,
              Pointer<Size>,
              Pointer<Void>,
              Size,
            ),
            int Function(
              Pointer<Utf8>,
              Pointer<Int32>,
              Pointer<Size>,
              Pointer<Void>,
              int,
            )
          >('sysctlbyname');
      return using((arena) {
        final value = arena<Int32>();
        final size = arena<Size>()..value = sizeOf<Int32>();
        final rc = sysctlbyname(
          name.toNativeUtf8(allocator: arena),
          value,
          size,
          nullptr,
          0,
        );
        return rc == 0 ? value.value : null;
      });
    } catch (_) {
      return null;
    }
  }

  /// `hw.cpufamily` of Apple's A8 to A12 (CPUFAMILY_ARM_* in the SDK's
  /// `mach/machine.h`).
  static const _appleWithoutDotProduct = {
    0x2c91a47e, // A8
    0x92fb37c8, // A9
    0x67ceee93, // A10
    0xe81e7ef6, // A11
    0x07d34b9f, // A12
  };

  static bool _avx2() {
    if (!Platform.isLinux) return true;
    final flags = parseCpuInfo(_cpuInfo());
    return flags == null ||
        flags.containsAll(const {'avx2', 'fma', 'f16c', 'bmi2'});
  }

  static String _cpuInfo() {
    try {
      return File('/proc/cpuinfo').readAsStringSync();
    } catch (_) {
      return '';
    }
  }

  /// Feature names in the text of `/proc/cpuinfo` (`flags` on x86,
  /// `Features` on ARM), or `null` when it lists none.
  static Set<String>? parseCpuInfo(String text) {
    final m = RegExp(
      r'^(?:flags|Features)\s*:\s*(.+)$',
      multiLine: true,
    ).firstMatch(text);
    return m?[1]!.trim().split(RegExp(r'\s+')).toSet();
  }
}
