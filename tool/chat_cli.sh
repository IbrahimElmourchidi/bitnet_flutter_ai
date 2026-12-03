#!/usr/bin/env bash
# Runs the command-line chat (bin/bitnet_chat.dart) on Linux with the native
# libraries built by this repo on the loader path:
#   native/build-linux/libbitnet_bridge.so   (tool: cmake --build native/build-linux)
#   ../bitnet.cpp/build-linux/...            (libllama.so, libggml.so)
#   linux/libprism_bridge.so                 (tool/build_linux_prism.sh)
#
# Override the library folders with BITNET_LIB_PATH (colon-separated).
#
# Usage: ./tool/chat_cli.sh [--help | --say "..." | ...]
set -euo pipefail

PKG_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BITNET_CPP="${BITNET_CPP:-$PKG_ROOT/../bitnet.cpp}"
LIBS="${BITNET_LIB_PATH:-$PKG_ROOT/native/build-linux:$BITNET_CPP/build-linux/3rdparty/llama.cpp/src:$BITNET_CPP/build-linux/3rdparty/llama.cpp/ggml/src:$PKG_ROOT/linux}"

export LD_LIBRARY_PATH="$LIBS${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
cd "$PKG_ROOT"
exec dart run bin/bitnet_chat.dart "$@"
