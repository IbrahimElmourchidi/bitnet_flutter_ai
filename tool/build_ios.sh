#!/usr/bin/env bash
# Cross-compile bitnet.cpp (llama + ggml) and libbitnet_bridge as STATIC
# libraries for Apple iOS, then bundle them into an .xcframework that the
# CocoaPods podspec vendors.
#
# Produces (under ios/bitnet_flutter_ai/Frameworks/):
#   bitnet_bridge.xcframework
#     ├── ios-arm64/                 (device)
#     └── ios-arm64_x86_64-simulator (simulator, fat)
#
# Each slice is a single static archive that merges:
#   libbitnet_bridge.a + libllama.a + libggml*.a
# so the app links one library and Dart's DynamicLibrary.process() resolves
# the bn_* symbols out of the app binary.
#
# Required tools: Xcode, cmake, ninja, python3, libtool, lipo (all standard on
# a machine with Xcode + Homebrew cmake/ninja).
#
# Sources are fetched at a pinned commit and patched (tool/_sources.sh).
#
# Optional env:
#   BITNET_CPP   your own microsoft/BitNet checkout (it is patched in place)
#   IOS_DEPLOY   minimum iOS version (default: 14.0)
#
# Usage:
#   ./tool/build_ios.sh
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/_sources.sh"
IOS_DEPLOY="${IOS_DEPLOY:-14.0}"

prepare_bitnet_cpp
generate_lut_header arm64

# ---------------------------------------------------------------------------
# iOS-build hygiene for the classic (Eddie-Wang1120) llama.cpp tree. Under
# -DCMAKE_SYSTEM_NAME=iOS its examples/server subdirs emit install(TARGETS ...)
# for MACOSX_BUNDLE executables with no BUNDLE DESTINATION → configure FAILS.
# We only need the static `llama`/`ggml` libs, so:
#   (a) don't let the bitnet.cpp root force the server example ON, and
#   (b) gate add_subdirectory(examples) behind LLAMA_BUILD_EXAMPLES.
# Both edits are idempotent and only touch the local build-dep checkout (never
# committed). Newer trees already gate these, so the sed is a no-op there.
sanitize_cmake_for_ios () {
    local root_cml="$BITNET_CPP/CMakeLists.txt"
    local llama_cml="$BITNET_CPP/3rdparty/llama.cpp/CMakeLists.txt"
    if [[ -f "$root_cml" ]] && grep -q 'set(LLAMA_BUILD_SERVER ON CACHE BOOL "Build llama.cpp server" FORCE)' "$root_cml"; then
        perl -0pi -e 's/^set\(LLAMA_BUILD_SERVER ON CACHE BOOL "Build llama\.cpp server" FORCE\)/# [build_ios.sh] server example disabled for iOS static build\nset(LLAMA_BUILD_SERVER OFF CACHE BOOL "Build llama.cpp server" FORCE)/m' "$root_cml"
        echo "Sanitized (server OFF): $root_cml"
    fi
    if [[ -f "$llama_cml" ]] && grep -qE '^add_subdirectory\(examples\)' "$llama_cml"; then
        perl -0pi -e 's/^add_subdirectory\(examples\)/if (LLAMA_BUILD_EXAMPLES)\n    add_subdirectory(examples)\nendif()/m' "$llama_cml"
        echo "Sanitized (examples gated): $llama_cml"
    fi
}
sanitize_cmake_for_ios

# ---------------------------------------------------------------------------
# NOTE ON KERNELS: the BitNet b1.58 2B-4T model is I2_S-quantised and runs
# entirely on the I2_S matmul kernels (always compiled; made portable by the
# patch above). The TL1/TL2 LUT kernels are a separate optimisation that is
# NOT used for this model, and their generated header (bitnet-lut-kernels.h)
# references ggml_tensor::backend / GGML_BACKEND_TYPE_CPU — both removed from
# the pinned llama.cpp fork — so enabling TL1/TL2 fails to compile. We build
# WITHOUT BITNET_ARM_TL1 / BITNET_X86_TL2 and rely on the I2_S path, matching
# how the runtime bridge (n_gpu_layers=0, I2_S) actually executes.
# ---------------------------------------------------------------------------

# build_slice <tag> <sysroot> <arch> [extra cmake defines...]
#   tag: device-arm64 | sim-arm64 | sim-x86_64
build_slice () {
    local tag="$1"; shift
    local sysroot="$1"; shift
    local arch="$1"; shift
    local extra=("$@")

    echo "==================================================="
    echo "Building iOS slice: $tag  (sdk=$sysroot arch=$arch)"
    echo "==================================================="

    local common_cmake=(
        -G Ninja
        -DCMAKE_SYSTEM_NAME=iOS
        -DCMAKE_OSX_SYSROOT="$sysroot"
        -DCMAKE_OSX_ARCHITECTURES="$arch"
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOY"
        -DCMAKE_BUILD_TYPE=Release
        -DBUILD_SHARED_LIBS=OFF
    )

    # 1. Build llama + ggml (static). Wipe any stale build dir so cached CMake
    #    defines (e.g. a prior TL1 run) don't leak into this configuration.
    #    NOTE: BLAS/Accelerate is deliberately OFF. When enabled, ggml routes
    #    quantized prefill matmuls through the BLAS backend, which dequantizes
    #    I2_S weights via a generic row-dequant + sgemm path never exercised on
    #    Android. I2_S stores its scale at the END of tensor data (see the
    #    portable-i2s-kernels patch), so that generic path yields garbage/flat
    #    logits and bn_prompt fails. Matching Android's CPU-only i2_s kernels.
    local build_dir="$BITNET_CPP/build-ios-$tag"
    rm -rf "$build_dir"
    cmake -B "$build_dir" -S "$BITNET_CPP" \
        "${common_cmake[@]}" \
        ${extra[@]+"${extra[@]}"} \
        -DLLAMA_BUILD_TESTS=OFF \
        -DLLAMA_BUILD_EXAMPLES=OFF \
        -DLLAMA_BUILD_SERVER=OFF \
        -DLLAMA_BUILD_COMMON=OFF \
        -DLLAMA_CURL=OFF \
        -DGGML_METAL=OFF \
        -DGGML_BLAS=OFF \
        -DGGML_ACCELERATE=OFF \
        -DGGML_NATIVE=OFF \
        -DGGML_OPENMP=OFF
    cmake --build "$build_dir" --target llama -- -j"$JOBS"

    # 2. Stage the install prefix the bridge CMake expects.
    local stage="$BITNET_CPP/stage-ios-$tag"
    rm -rf "$stage"
    mkdir -p "$stage/lib" "$stage/include"
    # llama.cpp puts headers under 3rdparty/llama.cpp; the bridge only needs llama.h
    ln -sf "$BITNET_CPP/3rdparty/llama.cpp/include/llama.h" "$stage/include/llama.h"
    for h in "$BITNET_CPP"/3rdparty/llama.cpp/ggml/include/*.h; do
        ln -sf "$h" "$stage/include/$(basename "$h")"
    done
    # A dummy libllama so the bridge CMake's EXISTS check passes; the real
    # static archives are merged in step 4 (we don't link the bridge against
    # llama here — it's a static lib, symbols resolve at final app-link time).
    : > "$stage/lib/libllama.dylib"

    # 3. Build libbitnet_bridge.a (static) for this slice.
    local bridge_build="$PKG_ROOT/native/build-ios-$tag"
    rm -rf "$bridge_build"
    cmake -B "$bridge_build" -S "$PKG_ROOT/native" \
        "${common_cmake[@]}" \
        ${extra[@]+"${extra[@]}"} \
        -DIOS=ON \
        -DLLAMA_INSTALL_PREFIX="$stage"
    cmake --build "$bridge_build" --target bitnet_bridge_static -- -j"$JOBS"

    # 4. Merge bridge + llama + all ggml static archives into ONE archive.
    local merged_dir="$PKG_ROOT/native/merged-ios-$tag"
    rm -rf "$merged_dir"; mkdir -p "$merged_dir"
    local archives=()
    archives+=("$bridge_build/libbitnet_bridge.a")
    while IFS= read -r a; do archives+=("$a"); done < <(
        find "$build_dir" -name 'libllama.a' -o -name 'libggml*.a' | sort -u
    )
    echo "  merging ${#archives[@]} archives:"
    printf '    %s\n' "${archives[@]}"
    libtool -static -o "$merged_dir/libbitnet_bridge.a" "${archives[@]}"
    echo "  ✓ $merged_dir/libbitnet_bridge.a"
}

# arm64 device (I2_S kernels only — TL1/TL2 disabled, see note above)
build_slice "device-arm64" "iphoneos" "arm64"

# arm64 simulator
build_slice "sim-arm64" "iphonesimulator" "arm64"

# x86_64 simulator (portable scalar i2_s kernels from the patch)
build_slice "sim-x86_64" "iphonesimulator" "x86_64"

# ---------------------------------------------------------------------------
# Lipo the two simulator slices into one fat archive, then assemble the
# .xcframework (device + fat-simulator).
# ---------------------------------------------------------------------------
SIM_FAT="$PKG_ROOT/native/merged-ios-sim-fat"
rm -rf "$SIM_FAT"; mkdir -p "$SIM_FAT"
lipo -create \
    "$PKG_ROOT/native/merged-ios-sim-arm64/libbitnet_bridge.a" \
    "$PKG_ROOT/native/merged-ios-sim-x86_64/libbitnet_bridge.a" \
    -output "$SIM_FAT/libbitnet_bridge.a"

XCF="$PKG_ROOT/ios/bitnet_flutter_ai/Frameworks/bitnet_bridge.xcframework"
rm -rf "$XCF"

# xcodebuild's -headers takes a DIRECTORY, not a file. Handing it the .h
# directly makes it copy the file *to* <slice>/Headers, so each slice's
# declared HeadersPath resolves to a regular file instead of a header search
# directory and `#import <bitnet_bridge/bitnet_bridge.h>` cannot resolve.
# Nothing imports it today (the keep-alive shim in bitnet_force_link.m declares
# the bn_* prototypes extern on purpose), but the xcframework should still be
# well-formed. Stage a real directory. Named build-* so the root .gitignore's
# native/build-*/ rule already covers it.
HDR_DIR="$PKG_ROOT/native/build-ios-headers"
rm -rf "$HDR_DIR"; mkdir -p "$HDR_DIR"
cp "$PKG_ROOT/native/bitnet_bridge.h" "$HDR_DIR/bitnet_bridge.h"

xcodebuild -create-xcframework \
    -library "$PKG_ROOT/native/merged-ios-device-arm64/libbitnet_bridge.a" \
        -headers "$HDR_DIR" \
    -library "$SIM_FAT/libbitnet_bridge.a" \
        -headers "$HDR_DIR" \
    -output "$XCF"

echo
echo "✓ Built $XCF"
find "$XCF" -name '*.a' -exec lipo -info {} \;

echo "bn_* symbols per slice (expected 18):"
for a in "$XCF"/*/libbitnet_bridge.a; do
    echo "  $(nm -gU "$a" 2>/dev/null | grep -o ' _bn_[a-z_]*' | sort -u | wc -l)  ${a#"$XCF"/}"
done
