# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

# Build options that instrument or check the code: code coverage, the
# sanitizers and the strict warning sets. xio_set_compiler_flags() applies
# the ones that are on to every target made after it in the directory it is
# called from and below, which is how the top-level CMakeLists.txt uses it:
# an executable has to be linked with the runtime of whatever the library it
# links was instrumented with, so a per-target list would have to name them
# all.
#
# Most sources here are HIP, compiled once for the host and once for each
# GPU. Instrumentation is for the host side only: device code has no
# profile or sanitizer runtime to link against. xio_add_host_compile_options()
# and xio_add_host_link_options() are how a flag is given to the host side
# alone.

include(XIOClangCompilerOptions)
include(XIOGNUCompilerOptions)
include(XIOSanitizers)

option(XIO_USE_CODE_COVERAGE
  "Instrument host code for llvm-cov (source-based coverage, clang only)" OFF)
option(XIO_STRICT_WARNINGS
  "Compile with the strict warning sets of XIO*CompilerOptions.cmake" OFF)

# Add compile options to the host side of what is compiled in this
# directory and below: as they are for C and C++ sources, and each behind
# -Xarch_host for HIP sources.
function(xio_add_host_compile_options)
    foreach(flag IN LISTS ARGN)
        add_compile_options(
          "$<$<COMPILE_LANGUAGE:C,CXX>:${flag}>"
          "$<$<COMPILE_LANGUAGE:HIP>:SHELL:-Xarch_host ${flag}>")
    endforeach()
endfunction()

# The same for the link. A HIP link is of the host program and of the
# device code in it, and the clang of ROCm 10.2 hands an option it is given
# to both: "unsupported option '-fsanitize=thread' for target
# 'amdgpu-amd-amdhsa'".
function(xio_add_host_link_options)
    foreach(flag IN LISTS ARGN)
        add_link_options(
          "$<$<NOT:$<LINK_LANGUAGE:HIP>>:${flag}>"
          "$<$<LINK_LANGUAGE:HIP>:SHELL:-Xarch_host ${flag}>")
    endforeach()
endfunction()

# Source-based coverage of host code, for scripts/test/coverage-unit.sh.
# Line coverage of device code comes from the micro tests (tests/micro).
function(xio_add_code_coverage)
    if(NOT XIO_USE_CODE_COVERAGE)
        return()
    endif()

    # Some compilers cannot do it for a source that is built with -fgpu-rdc,
    # as all of them here are, and has a static initializer: say so now, not
    # at the third source of the library.
    include(CheckSourceCompiles)
    set(CMAKE_REQUIRED_FLAGS
      "-fgpu-rdc -Xarch_host -fprofile-instr-generate")
    set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
    check_source_compiles(HIP "
      #include <hip/hip_runtime.h>
      #include <string>
      static std::string name = std::string(\"a\") + \"b\";
      __global__ void kernel(int* p) { p[0] = 1; }
      int host(int x) { return x > 1 ? (int)name.size() : x; }
      " XIO_CODE_COVERAGE_COMPILES)
    if(NOT XIO_CODE_COVERAGE_COMPILES)
        message(FATAL_ERROR
          "XIO_USE_CODE_COVERAGE: ${CMAKE_HIP_COMPILER} cannot instrument "
          "the host code of a HIP source built with -fgpu-rdc (it fails with "
          "\"unknown special variable with appending linkage: "
          "llvm.global_ctors\"). The clang of ROCm 7.2 can; the one of ROCm "
          "10.2 cannot. See docs/how-to/testing.rst.")
    endif()

    add_compile_options(
      "$<$<COMPILE_LANGUAGE:HIP>:SHELL:-Xarch_host -fprofile-instr-generate>"
      "$<$<COMPILE_LANGUAGE:HIP>:SHELL:-Xarch_host -fcoverage-mapping>")
    if(CMAKE_CXX_COMPILER_ID MATCHES "Clang")
        add_compile_options(
          "$<$<COMPILE_LANGUAGE:CXX>:-fprofile-instr-generate>"
          "$<$<COMPILE_LANGUAGE:CXX>:-fcoverage-mapping>")
    else()
        message(WARNING
          "XIO_USE_CODE_COVERAGE: the C++ compiler is not clang, so only HIP "
          "sources are measured. Set CMAKE_CXX_COMPILER to ROCm's clang++.")
    endif()
    xio_add_host_link_options(-fprofile-instr-generate)
endfunction()

# The warning sets of XIOClangCompilerOptions.cmake and
# XIOGNUCompilerOptions.cmake, by the compiler of each language. They are
# off by default because the tree does not meet them: on 2026-12-18 the
# library alone had about 1100 distinct warnings with ROCm 10.2's clang,
# most of them old-style casts, anonymous structs and sign conversions, and
# ten -Werror=switch-enum errors that stop the build. The sets also turn
# on stack protection and automatic variable initialization, which change
# the code a kernel compiles to.
function(xio_add_strict_warnings)
    if(NOT XIO_STRICT_WARNINGS)
        return()
    endif()
    foreach(language IN ITEMS C CXX HIP)
        set(compiler_id "${CMAKE_${language}_COMPILER_ID}")
        set(compiler_version "${CMAKE_${language}_COMPILER_VERSION}")
        set(flags "")
        if(compiler_id STREQUAL "GNU")
            get_xio_gnu_warning_flags(flags ${compiler_version})
        elseif(compiler_id MATCHES "Clang")
            get_xio_clang_warning_flags(flags ${compiler_version})
        endif()
        if(flags)
            add_compile_options("$<$<COMPILE_LANGUAGE:${language}>:${flags}>")
        endif()
    endforeach()
endfunction()

# Apply the options that are on to every target made after this call, in
# this directory and below.
function(xio_set_compiler_flags)
    xio_add_strict_warnings()
    xio_add_code_coverage()
    xio_add_sanitizers()
endfunction()
