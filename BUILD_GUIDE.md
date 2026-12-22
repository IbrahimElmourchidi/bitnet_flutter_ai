# Native Build Guide — bitnet_flutter_ai

How the native libraries of this package are built, and how to check them. Apps
that use the package do not need any of this: the Android and Linux libraries
ship with it.

---

## Overview

There are two backends. Both are the same bridge (`native/bn_core.inc`, the 18
`bn_*` functions of C ABI v4) on two different llama.cpp forks:

| Library | Upstream | Models |
|---|---|---|
| `bitnet_bridge` | [microsoft/BitNet](https://github.com/microsoft/BitNet) (bitnet.cpp) | BitNet and Falcon (`I2_S`) |
| `prism_bridge` | [PrismML-Eng/llama.cpp](https://github.com/PrismML-Eng/llama.cpp), branch `prism` | Ternary Bonsai (`PQ2_0`) |

Each library is **one self-contained file**: llama.cpp and ggml are linked
into it, and only the `bn_*` functions are exported. So nothing has to be
loaded first, the two backends can live in one process, and neither clashes
with another plugin that ships its own llama.cpp.

### Sources and patches

`tool/_sources.sh` pins the exact upstream commits. The first build fetches them
into `native/build-src/` (ignored by git) and applies the patches; later builds
reuse them. To build from your own checkout, set `BITNET_CPP` or
`PRISM_LLAMA_CPP`; it is then patched in place.

| Patch (`native/patches/`) | Why |
|---|---|
| `0001-i2s-portable-kernels` | Upstream's I2_S kernels are empty on CPUs without AVX2 or NEON (the emulator, WASM), and the NEON ones read the weights in the wrong order. Without it a model loads and prints `!!!!`. |
| `0002-i2s-arm-scalar-and-fastpath-gate` | Not applied: the same fixes for a newer llama.cpp than the pinned one. |
| `0003-i2s-gemm-no-stack-vla` | Reading a long prompt with few threads overflowed the stack and crashed. |
| `0004-i2s-neon-without-dotprod` | NEON kernels for ARM CPUs without the dot product instructions. |

The scripts stop with an error if a patch neither applies nor is already
applied.

### Tools

CMake 3.22+, Ninja, Git and Python 3 with `numpy` (bitnet.cpp generates a
header with it), plus what each platform below lists.

---

## Android

Needs the NDK (r26 or later; r28 is what the shipped files were built with), on
Linux or macOS.

```bash
export ANDROID_NDK=$HOME/Android/Sdk/ndk/28.2.13676358
./tool/build_android.sh          # bitnet.cpp backend
./tool/build_android_prism.sh    # PrismML backend
```

This writes to `android/src/main/jniLibs/`:

| File | For |
|---|---|
| `arm64-v8a/lib<backend>_bridge.so` | CPUs with the dot product instructions: Cortex-A55, A75 and later, most phones since 2018 |
| `arm64-v8a/lib<backend>_bridge_v80.so` | Every other 64-bit ARM CPU (Cortex-A53, A57, A72, A73) |
| `x86_64/lib<backend>_bridge.so` | Emulator. No AVX2, so it runs on any computer, slowly. `BITNET_ANDROID_X86_AVX2=1` builds a faster one that needs AVX2. |

The package chooses between the two arm64 files when it loads one
(`lib/src/ffi/cpu_features.dart`): the dot product build crashes on a CPU
without those instructions.

---

## Linux

```bash
sudo apt-get install -y build-essential cmake ninja-build git python3-numpy
./tool/build_linux.sh            # → linux/libbitnet_bridge.so
./tool/build_linux_prism.sh      # → linux/libprism_bridge.so
```

`flutter build linux` puts both next to the app. They need AVX2, FMA, F16C and
BMI2, `libgomp1`, and a glibc at least as new as the one on the build
machine. The files in this repository come from the workflow below, which
builds them on Ubuntu 22.04, and need 2.34.

> Use GCC. bitnet.cpp's kernels do not compile with Clang on Linux.

To link an app to a separately built llama.cpp instead, set
`BITNET_LLAMA_PREFIX` (see `linux/CMakeLists.txt`).

---

## iOS

Needs macOS with Xcode 16, or the workflow below.

```bash
./tool/build_ios.sh              # → ios/bitnet_flutter_ai/Frameworks/bitnet_bridge.xcframework (static)
./tool/build_ios_prism.sh        # → ios/bitnet_flutter_ai/Frameworks/prism_bridge.xcframework (dynamic)
```

Both have a device slice (`arm64`, A13 or later) and simulator slices (`arm64`,
`x86_64`). [ios/WORK_LEFT.md](ios/WORK_LEFT.md) lists what to check
afterwards.

---

## Web

```bash
source ~/emsdk/emsdk_env.sh
./tool/build_web.sh              # → example/web/
```

---

## All of them, without a Mac

`.github/workflows/native.yml` builds every platform on GitHub's machines. Run
it from the repository's **Actions** tab ("Native libraries" → "Run workflow"),
download the artifacts, unpack them over the folders named above, check them as
described next, and commit them.

---

## Desktop — Windows

### Tools needed

| Tool | Download |
|---|---|
| Visual Studio 2022 (C++ workload) | https://visualstudio.microsoft.com/vs/community/ |
| CMake 3.22+ | Bundled with VS, or https://cmake.org/download |

### 3a. Build libllama (Windows)

Open **x64 Native Tools Command Prompt for VS 2022**, then:

```bat
cd bitnet.cpp
cmake -B build-windows -G "Visual Studio 17 2022" -A x64 ^
      -DCMAKE_BUILD_TYPE=Release ^
      -DLLAMA_NATIVE=OFF ^
      -DLLAMA_BUILD_TESTS=OFF ^
      -DLLAMA_BUILD_EXAMPLES=OFF
cmake --build build-windows --config Release --target llama
```

Output: `bitnet.cpp\build-windows\bin\Release\llama.dll`
Import lib: `bitnet.cpp\build-windows\Release\llama.lib`

### 3b. Build bitnet_bridge.dll (Windows)

```bat
cd bitnet_flutter_ai\native
cmake -B build-windows -G "Visual Studio 17 2022" -A x64 ^
      -DCMAKE_BUILD_TYPE=Release ^
      -DLLAMA_INSTALL_PREFIX=..\..\bitnet.cpp\build-windows
cmake --build build-windows --config Release
```

Output: `native\build-windows\Release\bitnet_bridge.dll`

### 3c. Copy outputs

```bat
:: Create destination folders
mkdir bitnet_flutter_ai\windows
copy native\build-windows\Release\bitnet_bridge.dll  bitnet_flutter_ai\windows\
copy ..\bitnet.cpp\build-windows\bin\Release\llama.dll  bitnet_flutter_ai\windows\
```

> Both DLLs must ship together — `bitnet_bridge.dll` loads `llama.dll` at runtime.

---

## Desktop — macOS

### Tools needed

| Tool | Install |
|---|---|
| Xcode 15+ | App Store |
| Xcode Command Line Tools | `xcode-select --install` |
| CMake | `brew install cmake` |
| Ninja | `brew install ninja` |

### 3a. Build libllama (macOS)

```bash
cd bitnet.cpp
cmake -B build-macos -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DLLAMA_NATIVE=OFF \
      -DLLAMA_BUILD_TESTS=OFF \
      -DLLAMA_BUILD_EXAMPLES=OFF \
      -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64"   # universal binary
ninja -C build-macos llama
```

Output: `bitnet.cpp/build-macos/libllama.dylib`

### 3b. Build libbitnet_bridge.dylib (macOS)

```bash
cd bitnet_flutter_ai/native
cmake -B build-macos -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DLLAMA_INSTALL_PREFIX=../../bitnet.cpp/build-macos \
      -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64"
ninja -C build-macos
```

Output: `native/build-macos/bitnet_bridge.dylib`

### 3c. Fix the rpath so the dylib finds libllama at runtime

```bash
install_name_tool -add_rpath @loader_path \
    native/build-macos/bitnet_bridge.dylib
```

### 3d. Copy outputs

```bash
mkdir -p bitnet_flutter_ai/macos
cp native/build-macos/bitnet_bridge.dylib  bitnet_flutter_ai/macos/
cp bitnet.cpp/build-macos/libllama.dylib   bitnet_flutter_ai/macos/
```

---

## Checking a build

Get the BitNet model (1,187,801,280 bytes, SHA-256
`4221b252fdd5fd25e15847adfeb5ee88886506ba50b8a34548374492884c2162`):

```bash
curl -L -C - -o ggml-model-i2_s.gguf \
    https://huggingface.co/microsoft/bitnet-b1.58-2B-4T-gguf/resolve/main/ggml-model-i2_s.gguf
```

**1. The file.** The scripts print it at the end: 18 `bn_*` exports, and on
Android a LOAD alignment of `0x4000` (16 KB pages).

**2. The library alone** (Linux):

```bash
cc native/smoke_test.c -Inative -Llinux -lbitnet_bridge \
    -Wl,-rpath,$PWD/linux -o /tmp/smoke
/tmp/smoke ggml-model-i2_s.gguf "The capital of Egypt is" /tmp/smoke.kv

cc -O2 -pthread -Inative native/test/abi_v2_smoke.c \
    -Llinux -lbitnet_bridge -lm -Wl,-rpath,$PWD/linux -o /tmp/abi_smoke
/tmp/abi_smoke ggml-model-i2_s.gguf
# Prism: link -lprism_bridge and pass "chatml" after the model
```

**3. The whole package on the real model** (Linux). These are skipped unless
`BITNET_MODEL` is set:

```bash
export BITNET_MODEL=$PWD/ggml-model-i2_s.gguf LD_LIBRARY_PATH=$PWD/linux
flutter test test/real_model_test.dart
flutter test test/bitnet_start_real_test.dart
flutter test test/session_restore_real_test.dart
flutter test test/session_memory_real_test.dart   # about 7 minutes
```

**4. On a device or emulator.** Seed the model as described in
`example/integration_test/on_device_test.dart`, then:

```bash
cd example
flutter test integration_test/on_device_test.dart -d <device>
```

**5. The ARM kernels without a phone.** `native/test/i2s_kernel_test.c` compares
them with a plain implementation. Linked statically with the NDK it runs under
`qemu-aarch64 -cpu cortex-a53` (no dot product) and `-cpu cortex-a76`.

**6. The web worker:** `node --test test/web_js/worker_test.mjs`.

---

## Troubleshooting

| Problem | Likely cause | Fix |
|---|---|---|
| The model answers `!!!!` or nonsense | Kernels without patch 0001 | Build with the scripts, which apply it |
| Illegal instruction (`SIGILL`) | A library built for a newer CPU | On Android ship both arm64 files; elsewhere see the CPU requirements above |
| "tensor … has offset …, expected …" with a Bonsai model | Library and GGUF disagree on the format | Use the pinned fork and the catalog's `PQ2_0` files |
| `BitNetLibraryLoadException`: another ABI version | Library older than the Dart code | Rebuild it |
| "… does not apply" from a build script | Your own checkout is at another commit | Use the pinned one: unset `BITNET_CPP` |
| `DynamicLibrary.open failed` on Windows | A DLL is missing | `bitnet_bridge.dll` and `llama.dll` must both be in `windows/` |
