# Builds libbitnet_bridge as ONE self-contained shared library: the bridge plus
# bitnet.cpp's llama and ggml, linked static, exporting only the bn_* C ABI.
# This is what the package ships for Android and Linux (tool/build_android.sh,
# tool/build_linux.sh). One file means nothing to pre-load, and no clash with
# another plugin's libllama.so / libggml.so / libomp.so in the same app.
#
# ../CMakeLists.txt remains for linking against separately built llama/ggml
# libraries (BITNET_LLAMA_PREFIX, Windows, macOS).
cmake_minimum_required(VERSION 3.14)
project(bitnet_bridge_bundle C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT DEFINED BITNET_CPP)
    message(FATAL_ERROR "Set -DBITNET_CPP=<path to a patched microsoft/BitNet checkout>")
endif()

# CPU baseline, so one binary runs on every CPU it is meant for:
#   BITNET_CPU=default    x86-64: SSSE3 (every 64-bit Android emulator);
#                         arm64: ARMv8.2 with dot product
#   BITNET_CPU=armv8.0    arm64 without dot product (older / budget phones)
#   BITNET_CPU=avx2       x86-64 with AVX2, FMA and F16C (2013 and later)
set(BITNET_CPU "default" CACHE STRING "default | armv8.0 | avx2")

set(BUILD_SHARED_LIBS    OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TESTS    OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_COMMON   OFF CACHE BOOL "" FORCE)
set(GGML_NATIVE          OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP          ON  CACHE BOOL "" FORCE)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

if(BITNET_CPU STREQUAL "avx2")
    set(GGML_AVX  ON CACHE BOOL "" FORCE)
    set(GGML_AVX2 ON CACHE BOOL "" FORCE)
    set(GGML_FMA  ON CACHE BOOL "" FORCE)
    set(GGML_F16C ON CACHE BOOL "" FORCE)
elseif(BITNET_CPU STREQUAL "armv8.0")
    # ggml's CMake raises the baseline to ARMv8.2 whenever the compiler can;
    # pre-seeding these feature checks keeps it at the ABI's ARMv8.0.
    set(GGML_COMPILER_SUPPORT_DOTPROD     OFF CACHE INTERNAL "")
    set(COMPILER_SUPPORTS_ARMV82_DOTPROD  OFF CACHE INTERNAL "")
endif()

if(ANDROID)
    # FindOpenMP picks the NDK's libomp.so, which would then have to ship next
    # to the library; point it at the static one.
    execute_process(
        COMMAND ${CMAKE_C_COMPILER} --target=${CMAKE_C_COMPILER_TARGET}
                -print-file-name=libomp.a
        OUTPUT_VARIABLE _static_omp OUTPUT_STRIP_TRAILING_WHITESPACE)
    if(NOT EXISTS "${_static_omp}")
        message(FATAL_ERROR "This NDK has no static libomp.a (looked for ${_static_omp})")
    endif()
    set(OpenMP_omp_LIBRARY "${_static_omp}" CACHE FILEPATH "" FORCE)
endif()

# EXCLUDE_FROM_ALL: bitnet.cpp turns its server example on unconditionally.
add_subdirectory(${BITNET_CPP} bitnet_cpp_build EXCLUDE_FROM_ALL)

add_library(bitnet_bridge SHARED ${CMAKE_CURRENT_SOURCE_DIR}/../bitnet_bridge.cc)

target_include_directories(bitnet_bridge PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/..
    ${BITNET_CPP}/3rdparty/llama.cpp/include
    ${BITNET_CPP}/3rdparty/llama.cpp/ggml/include
)
target_link_libraries(bitnet_bridge PRIVATE llama)

# The file name (without "lib") the library is built and loaded as.
set(BRIDGE_OUTPUT_NAME "bitnet_bridge" CACHE STRING "")
set_target_properties(bitnet_bridge PROPERTIES OUTPUT_NAME "${BRIDGE_OUTPUT_NAME}")

target_link_options(bitnet_bridge PRIVATE
    "-Wl,--version-script=${CMAKE_CURRENT_SOURCE_DIR}/../bitnet_bridge.map"
    # Drop what the bridge never calls.
    "-Wl,--gc-sections"
)
if(ANDROID)
    # 16 KB pages are required for new Android versions (older NDKs default to
    # 4 KB).
    target_link_options(bitnet_bridge PRIVATE "-Wl,-z,max-page-size=16384")
elseif(UNIX AND NOT APPLE)
    # Do not depend on the build machine's C++ runtime version.
    target_link_options(bitnet_bridge PRIVATE "-static-libstdc++" "-static-libgcc")
endif()
