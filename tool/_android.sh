# Shared by tool/build_android*.sh (sourced after _sources.sh, not run).

if [[ -z "${ANDROID_NDK:-}" ||
      ! -f "$ANDROID_NDK/build/cmake/android.toolchain.cmake" ]]; then
    echo "ERROR: set ANDROID_NDK to your NDK, e.g. \$HOME/Android/Sdk/ndk/28.2.13676358" >&2
    exit 1
fi
ANDROID_API="${ANDROID_API:-24}"
JNI_LIBS="$PKG_ROOT/android/src/main/jniLibs"
NDK_BIN="$(echo "$ANDROID_NDK"/toolchains/llvm/prebuilt/*/bin)"

# android_build <abi> <source dir> <build dir> <cmake target> <output name> [defines...]
# Builds lib<target>.so and installs it, stripped, as jniLibs/<abi>/lib<output name>.so.
android_build () {
    local abi="$1" src="$2" build_dir="$3" target="$4" name="$5"; shift 5
    echo "=== Android $abi: lib$name.so ==="
    cmake -B "$build_dir" -G Ninja -S "$src" \
        -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK/build/cmake/android.toolchain.cmake" \
        -DANDROID_ABI="$abi" \
        -DANDROID_PLATFORM="android-$ANDROID_API" \
        -DANDROID_STL=c++_static \
        -DCMAKE_BUILD_TYPE=Release \
        -DBRIDGE_OUTPUT_NAME="$name" \
        "$@"
    cmake --build "$build_dir" --target "$target" -- -j"$JOBS"
    mkdir -p "$JNI_LIBS/$abi"
    "$NDK_BIN/llvm-strip" --strip-unneeded \
        -o "$JNI_LIBS/$abi/lib$name.so" "$build_dir/lib$name.so"
}

# android_report <name pattern>: sizes, exports and page alignment. Fails when a
# library needs another one that Android does not have.
android_report () {
    echo
    local f
    for f in "$JNI_LIBS"/*/lib$1.so; do
        printf '%-34s %6s KB  %s bn_* exports, LOAD align %s\n' \
            "${f#"$JNI_LIBS"/}" "$(( $(wc -c < "$f") / 1024 ))" \
            "$("$NDK_BIN/llvm-nm" -D --defined-only "$f" | grep -c ' bn_')" \
            "$("$NDK_BIN/llvm-readelf" -lW "$f" | awk '$1=="LOAD"{print $NF}' | sort -u | tr '\n' ' ')"
    done
    echo "(expected: 18 exports, LOAD align 0x4000)"
    for f in "$JNI_LIBS"/*/lib$1.so; do
        if "$NDK_BIN/llvm-readelf" -dW "$f" | grep NEEDED |
                grep -vE '\[lib(c|m|dl|log)\.so\]'; then
            echo "ERROR: ${f#"$JNI_LIBS"/} is not self-contained (see above)" >&2
            return 1
        fi
    done
}
