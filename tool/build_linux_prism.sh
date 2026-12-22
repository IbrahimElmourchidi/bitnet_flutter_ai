#!/usr/bin/env bash
# Builds the PrismML backend (Ternary Bonsai models) for Linux x86-64 into
# linux/, as one self-contained libprism_bridge.so exporting only bn_*.
#
# Sources are fetched at a pinned commit (tool/_sources.sh).
#
# Optional env:
#   PRISM_LLAMA_CPP   your own PrismML-Eng/llama.cpp checkout
#   JOBS              parallel compile jobs (default: all cores)
#
# Usage:  ./tool/build_linux_prism.sh
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_sources.sh"

prepare_prism_cpp

BUILD_DIR="$PKG_ROOT/native/build-linux-prism"
cmake -B "$BUILD_DIR" -G Ninja -S "$PKG_ROOT/native/prism" \
    -DCMAKE_BUILD_TYPE=Release \
    -DPRISM_LLAMA_CPP="$PRISM_LLAMA_CPP" \
    -DPRISM_CPU=avx2
cmake --build "$BUILD_DIR" --target prism_bridge -- -j"$JOBS"

OUT="$PKG_ROOT/linux/libprism_bridge.so"
strip --strip-unneeded -o "$OUT" "$BUILD_DIR/libprism_bridge.so"

echo
ls -la "$OUT"
echo "Exports: $(nm -D --defined-only "$OUT" | grep -c ' bn_') bn_* symbols (expected 18)"
