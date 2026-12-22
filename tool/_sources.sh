# Shared by the tool/build_*.sh scripts (sourced, not run).
#
# Gives every build the same upstream sources: the exact commits below, with
# the patches in native/patches applied. Set BITNET_CPP / PRISM_LLAMA_CPP to
# build from your own checkout instead; it is then patched in place.
#
# To move to a newer upstream: change the commit, rebuild every platform, and
# run the tests in BUILD_GUIDE.md ("Checking a build").

BITNET_CPP_URL="https://github.com/microsoft/BitNet.git"
BITNET_CPP_COMMIT="01eb415772c342d9f20dc42772f1583ae1e5b102"
# The commit BITNET_CPP_COMMIT pins as its 3rdparty/llama.cpp submodule.
BITNET_LLAMA_URL="https://github.com/Eddie-Wang1120/llama.cpp.git"
BITNET_LLAMA_COMMIT="1f86f058de0c3f4098dedae2ae8653c335c868a1"

# Must be a commit whose ggml knows the tensor type the Bonsai GGUFs use
# (GGML_TYPE_PQ2_0); older ones refuse to load them.
PRISM_LLAMA_URL="https://github.com/PrismML-Eng/llama.cpp.git"
PRISM_LLAMA_COMMIT="38ae4abd37dece6f67bb98e1a7fca0bf1778461d"

PKG_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_ROOT="$PKG_ROOT/native/build-src"
JOBS="${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)}"

# fetch_commit <url> <commit> <dir>: a shallow checkout of exactly <commit>.
fetch_commit () {
    local url="$1" commit="$2" dir="$3"
    if [[ "$(git -C "$dir" rev-parse HEAD 2>/dev/null)" == "$commit" &&
          "$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" -ef "$dir" ]]; then
        return 0
    fi
    echo "Fetching $url @ ${commit:0:12}"
    mkdir -p "$dir"
    git -C "$dir" init -q
    git -C "$dir" fetch -q --depth 1 "$url" "$commit"
    git -C "$dir" checkout -q --force FETCH_HEAD
}

patch_applied () {
    git -C "$1" apply --check --reverse "$PKG_ROOT/native/patches/$2" 2>/dev/null
}

# apply_patch <git-dir> <patch>: idempotent; fails if it neither applies nor
# is already applied, because a missing kernel patch means wrong output or a
# crash at run time rather than a build error.
apply_patch () {
    local dir="$1" patch="$PKG_ROOT/native/patches/$2"
    if git -C "$dir" apply --check "$patch" 2>/dev/null; then
        git -C "$dir" apply "$patch"
        echo "Applied $2"
    elif patch_applied "$dir" "$2"; then
        echo "$2 already applied"
    else
        echo "ERROR: $2 does not apply to $dir." >&2
        echo "       Expected BitNet ${BITNET_CPP_COMMIT:0:12} with llama.cpp ${BITNET_LLAMA_COMMIT:0:12}." >&2
        return 1
    fi
}

# Sets BITNET_CPP to a patched checkout.
prepare_bitnet_cpp () {
    if [[ -z "${BITNET_CPP:-}" ]]; then
        BITNET_CPP="$SRC_ROOT/bitnet.cpp"
        fetch_commit "$BITNET_CPP_URL" "$BITNET_CPP_COMMIT" "$BITNET_CPP"
        fetch_commit "$BITNET_LLAMA_URL" "$BITNET_LLAMA_COMMIT" "$BITNET_CPP/3rdparty/llama.cpp"
    fi
    BITNET_CPP="$(cd "$BITNET_CPP" && pwd)"
    if [[ ! -f "$BITNET_CPP/3rdparty/llama.cpp/CMakeLists.txt" ]]; then
        echo "ERROR: $BITNET_CPP has no llama.cpp submodule." >&2
        echo "       Run: git -C \"$BITNET_CPP\" submodule update --init --recursive" >&2
        return 1
    fi
    # 0001: portable, bit-exact I2_S kernels (scalar + NEON).
    # 0003: no prompt-sized stack array in prefill (crashed with few threads).
    # 0004: NEON kernels for ARMv8.0 CPUs, which have no dot-product
    #       instructions.
    # (0002 is only for a newer llama.cpp than the one pinned above.)
    apply_patch "$BITNET_CPP/3rdparty/llama.cpp" 0003-i2s-gemm-no-stack-vla.patch
    # 0004 edits lines 0001 adds, so 0001 can only be checked before it.
    if ! patch_applied "$BITNET_CPP" 0004-i2s-neon-without-dotprod.patch; then
        apply_patch "$BITNET_CPP" 0001-i2s-portable-kernels.patch
        apply_patch "$BITNET_CPP" 0004-i2s-neon-without-dotprod.patch
    fi
}

# Sets PRISM_LLAMA_CPP to the fork's checkout.
prepare_prism_cpp () {
    if [[ -z "${PRISM_LLAMA_CPP:-}" ]]; then
        PRISM_LLAMA_CPP="$SRC_ROOT/prism-llama.cpp"
        fetch_commit "$PRISM_LLAMA_URL" "$PRISM_LLAMA_COMMIT" "$PRISM_LLAMA_CPP"
    fi
    PRISM_LLAMA_CPP="$(cd "$PRISM_LLAMA_CPP" && pwd)"
    if ! grep -q 'GGML_TYPE_PQ2_0' "$PRISM_LLAMA_CPP/ggml/include/ggml.h"; then
        echo "ERROR: $PRISM_LLAMA_CPP is too old: it cannot load the Bonsai models." >&2
        echo "       Use commit ${PRISM_LLAMA_COMMIT:0:12} of $PRISM_LLAMA_URL." >&2
        return 1
    fi
}

# Writes the lookup-table kernels header the bitnet.cpp build includes.
# (I2_S models do not use these kernels, but the header must exist.)
generate_lut_header () {
    local arch="$1"   # arm64 | x86_64
    if [[ "$arch" == arm64 ]]; then
        ( cd "$BITNET_CPP" && python3 utils/codegen_tl1.py --model bitnet_b1_58-3B \
            --BM 160,320,320 --BK 64,128,64 --bm 32,64,32 )
    else
        ( cd "$BITNET_CPP" && python3 utils/codegen_tl2.py --model bitnet_b1_58-3B \
            --BM 160,320,320 --BK 96,96,96 --bm 32,32,32 )
    fi
}
