#!/usr/bin/env bash
# Builds the bitnet.cpp backend for Linux x86-64 into linux/, as one
# self-contained libbitnet_bridge.so. `flutter run -d linux`, the command-line
# chat and the host tests all use that file.
#
# Needs: gcc/g++ (not clang: bitnet.cpp relies on -fpermissive), cmake, ninja,
# git, python3 with numpy. Sources are fetched at a pinned commit and patched
# (tool/_sources.sh).
#
# Optional env:
#   BITNET_CPP   your own microsoft/BitNet checkout (it is patched in place)
#   JOBS         parallel compile jobs (default: all cores)
#
# Usage:  ./tool/build_linux.sh
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_sources.sh"

prepare_bitnet_cpp
generate_lut_header x86_64

BUILD_DIR="$PKG_ROOT/native/build-linux-bitnet"
cmake -B "$BUILD_DIR" -G Ninja -S "$PKG_ROOT/native/bitnet" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER=gcc -DCMAKE_CXX_COMPILER=g++ \
    -DBITNET_CPP="$BITNET_CPP" \
    -DBITNET_CPU=avx2
cmake --build "$BUILD_DIR" --target bitnet_bridge -- -j"$JOBS"

OUT="$PKG_ROOT/linux/libbitnet_bridge.so"
strip --strip-unneeded -o "$OUT" "$BUILD_DIR/libbitnet_bridge.so"

echo
ls -la "$OUT"
echo "Exports: $(nm -D --defined-only "$OUT" | grep -c ' bn_') bn_* symbols (expected 18)"
