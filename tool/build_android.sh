#!/usr/bin/env bash
# Builds the bitnet.cpp backend for Android into android/src/main/jniLibs/:
#
#   arm64-v8a/libbitnet_bridge.so       CPUs with dot product (most phones
#                                       since 2018)
#   arm64-v8a/libbitnet_bridge_v80.so   every other 64-bit ARM CPU, slower
#   x86_64/libbitnet_bridge.so          emulator
#
# Each is one self-contained, stripped file. The package picks the right
# arm64 one at run time (lib/src/ffi/cpu_features.dart).
#
# Needs: Android NDK r26 or later, cmake, ninja, git, python3 with numpy.
# Sources are fetched at a pinned commit and patched (tool/_sources.sh).
#
# Required env:
#   ANDROID_NDK   path to the NDK
# Optional env:
#   BITNET_CPP    your own microsoft/BitNet checkout (it is patched in place)
#   ANDROID_API   minimum API level (default: 24)
#   BITNET_ANDROID_X86_AVX2=1   faster emulator build; crashes on a host CPU
#                               without AVX2
#
# Usage:  ANDROID_NDK=$HOME/Android/Sdk/ndk/28.2.13676358 ./tool/build_android.sh
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_sources.sh"
source "$(dirname "${BASH_SOURCE[0]}")/_android.sh"

prepare_bitnet_cpp

# The TL1 lookup-table kernels stay off, as on every other platform: they serve
# only TL1 files (every BitNet model in the catalog is I2_S), and compiling
# them takes many minutes.
#
# build <abi> <BITNET_CPU> <output name>
build () {
    local abi="$1" cpu="$2" name="$3"
    android_build "$abi" "$PKG_ROOT/native/bitnet" \
        "$PKG_ROOT/native/build-android-bitnet-$abi-$cpu" \
        bitnet_bridge "$name" \
        -DBITNET_CPP="$BITNET_CPP" -DBITNET_CPU="$cpu"
}

generate_lut_header arm64
build arm64-v8a default bitnet_bridge
build arm64-v8a armv8.0 bitnet_bridge_v80

generate_lut_header x86_64
x86_cpu=default
[[ "${BITNET_ANDROID_X86_AVX2:-0}" == 1 ]] && x86_cpu=avx2
build x86_64 "$x86_cpu" bitnet_bridge

android_report '*bitnet_bridge*'
