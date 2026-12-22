#!/usr/bin/env bash
# Runs the command-line chat (bin/bitnet_chat.dart) on Linux with the native
# libraries in linux/ on the loader path.
#
# Override the library folders with BITNET_LIB_PATH (colon-separated).
#
# Usage: ./tool/chat_cli.sh [--help | --say "..." | ...]
set -euo pipefail

PKG_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIBS="${BITNET_LIB_PATH:-$PKG_ROOT/linux}"

export LD_LIBRARY_PATH="$LIBS${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
cd "$PKG_ROOT"
exec dart run bin/bitnet_chat.dart "$@"
