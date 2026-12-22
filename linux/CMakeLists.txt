# Linux build glue for the bitnet_flutter_ai plugin.
#
# By default this only tells Flutter to copy the prebuilt libraries in this
# folder into the app's lib/ directory: nothing to install or configure. They
# need an x86-64 CPU with AVX2 (Intel since 2013, AMD since 2015) and
# glibc 2.34 or later (Ubuntu 22.04, Debian 12). Rebuild them for anything
# else with tool/build_linux.sh and tool/build_linux_prism.sh.
#
# To link against your own bitnet.cpp build instead, set BITNET_LLAMA_PREFIX
# (environment variable or -D) to a directory containing:
#   include/llama.h
#   lib/libllama.so
#   lib/libggml.so

cmake_minimum_required(VERSION 3.13)

# The Flutter tool requires the project name to match the plugin name.
set(PROJECT_NAME "bitnet_flutter_ai")
project(${PROJECT_NAME} LANGUAGES CXX)

if(NOT DEFINED BITNET_LLAMA_PREFIX AND DEFINED ENV{BITNET_LLAMA_PREFIX})
    set(BITNET_LLAMA_PREFIX "$ENV{BITNET_LLAMA_PREFIX}")
endif()

if(BITNET_LLAMA_PREFIX)
    foreach(file include/llama.h lib/libllama.so lib/libggml.so)
        if(NOT EXISTS "${BITNET_LLAMA_PREFIX}/${file}")
            message(FATAL_ERROR
                "bitnet_flutter_ai: BITNET_LLAMA_PREFIX is set to "
                "'${BITNET_LLAMA_PREFIX}', which has no ${file}.\n"
                "Unset it to use the prebuilt libraries.")
        endif()
    endforeach()
    message(STATUS "bitnet_flutter_ai: using BITNET_LLAMA_PREFIX=${BITNET_LLAMA_PREFIX}")

    # Read by native/CMakeLists.txt, so set before it is added.
    set(LLAMA_INSTALL_PREFIX "${BITNET_LLAMA_PREFIX}" CACHE PATH "" FORCE)
    add_subdirectory("${CMAKE_CURRENT_SOURCE_DIR}/../native"
                     "${CMAKE_CURRENT_BINARY_DIR}/native_build")

    # Resolve symlinks so the bundle contains real files, not dangling
    # absolute links into the developer's bitnet.cpp checkout.
    get_filename_component(LLAMA_BUNDLED_SO
        "${BITNET_LLAMA_PREFIX}/lib/libllama.so" REALPATH)
    get_filename_component(GGML_BUNDLED_SO
        "${BITNET_LLAMA_PREFIX}/lib/libggml.so"  REALPATH)
    set(BITNET_LIBRARIES
        "$<TARGET_FILE:bitnet_bridge>" "${LLAMA_BUNDLED_SO}" "${GGML_BUNDLED_SO}")
elseif(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64)$")
    set(BITNET_LIBRARIES "${CMAKE_CURRENT_SOURCE_DIR}/libbitnet_bridge.so")
else()
    message(FATAL_ERROR
        "bitnet_flutter_ai: the prebuilt Linux libraries are for x86-64, not "
        "${CMAKE_SYSTEM_PROCESSOR}. Build bitnet.cpp yourself and set "
        "BITNET_LLAMA_PREFIX (see BUILD_GUIDE.md).")
endif()

# The Ternary Bonsai backend, for x86-64 only.
if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64)$")
    list(APPEND BITNET_LIBRARIES "${CMAKE_CURRENT_SOURCE_DIR}/libprism_bridge.so")
endif()

# Tells Flutter which shared libraries to copy into <bundle>/lib/.
set(bitnet_flutter_ai_bundled_libraries ${BITNET_LIBRARIES} PARENT_SCOPE)
