# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

# Sanitizer builds of host code. xio_add_sanitizers() is called by
# xio_set_compiler_flags() (XIOCompilerOptions.cmake) and applies to every
# target made after it. Device code is left alone: a sanitizer has no
# runtime on a GPU.
#
# Every report is fatal (-fno-sanitize-recover=all), so a test that trips a
# sanitizer fails instead of printing and passing.

option(XIO_USE_SANITIZERS
  "Build with -fsanitize=address, leak, and undefined" OFF)
option(XIO_USE_THREAD_SANITIZER
  "Build with -fsanitize=thread (not compatible with XIO_USE_SANITIZERS)"
  OFF)
option(XIO_USE_INTEGER_SANITIZER
  "Build with -fsanitize=integer (clang only)" OFF)

if(XIO_USE_THREAD_SANITIZER)
    message(WARNING
      "TSAN has known problems with higher levels of entropy, try "
      "using `sudo sysctl vm.mmap_rnd_bits=28` if you encounter "
      "errors concerning unexpected memory mappings.")
endif()

function(xio_add_sanitizers)
    if(XIO_USE_SANITIZERS AND XIO_USE_THREAD_SANITIZER)
        message(FATAL_ERROR
          "XIO_USE_SANITIZERS is not compatible with "
          "XIO_USE_THREAD_SANITIZER")
    endif()

    set(sanitizers "")
    if(XIO_USE_SANITIZERS)
        list(APPEND sanitizers address leak undefined)
    endif()
    if(XIO_USE_THREAD_SANITIZER)
        list(APPEND sanitizers thread)
    endif()

    if(sanitizers)
        list(JOIN sanitizers "," sanitize)
        xio_add_host_compile_options(
          -fsanitize=${sanitize}
          -fno-sanitize-recover=all
          -fno-omit-frame-pointer)
        xio_add_host_link_options(-fsanitize=${sanitize})
    endif()

    # clang-only
    #
    # This has a very small runtime penalty (<1%) and will kill the process if
    # undefined integer behaviour occurs (like wrapping a signed integer).
    if(XIO_USE_INTEGER_SANITIZER)
        if(NOT CMAKE_CXX_COMPILER_ID MATCHES "Clang" OR
           NOT CMAKE_HIP_COMPILER_ID MATCHES "Clang")
            message(FATAL_ERROR
              "The integer sanitizer is only available on clang")
        endif()
        xio_add_host_compile_options(
          -fsanitize=integer
          -fsanitize-minimal-runtime
          -fno-sanitize-recover=integer)
        xio_add_host_link_options(
          -fsanitize=integer
          -fsanitize-minimal-runtime)
    endif()
endfunction()
