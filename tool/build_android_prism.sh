#!/usr/bin/env bash
# Builds the PrismML backend (Ternary Bonsai models) for Android into
# android/src/main/jniLibs/:
#
#   arm64-v8a/libprism_bridge.so       CPUs with dot product
#   arm64-v8a/libprism_bridge_v80.so   every other 64-bit ARM CPU, slower
#   x86_64/libprism_bridge.so          emulator
#
# Same requirements and conventions as tool/build_android.sh.
#
# Required env:
#   ANDROID_NDK       path to the NDK (r26 or later)
# Optional env:
#   PRISM_LLAMA_CPP   your own PrismML-Eng/llama.cpp checkout
#   ANDROID_API       minimum API level (default: 24)
#
# Usage:  ANDROID_NDK=$HOME/Android/Sdk/ndk/28.2.13676358 ./tool/build_android_prism.sh
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_sources.sh"
source "$(dirname "${BASH_SOURCE[0]}")/_android.sh"

prepare_prism_cpp

# build <abi> <PRISM_CPU> <output name>
build () {
    local abi="$1" cpu="$2" name="$3"
    android_build "$abi" "$PKG_ROOT/native/prism" \
        "$PKG_ROOT/native/build-android-prism-$abi-$cpu" \
        prism_bridge "$name" \
        -DPRISM_LLAMA_CPP="$PRISM_LLAMA_CPP" -DPRISM_CPU="$cpu"
}

build arm64-v8a dotprod prism_bridge
build arm64-v8a default prism_bridge_v80
build x86_64    default prism_bridge

android_report '*prism_bridge*'
