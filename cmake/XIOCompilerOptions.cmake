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
  "Instrument host code for line coverage (gcov files, clang only)" OFF)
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

# Coverage of host code, for scripts/test/coverage-unit.sh and the VM
# tests: every object gets a .gcno file beside it and every program that
# runs adds its counts to a .gcda file there, which
# scripts/test/coverage-gcov.py turns into lcov. Line coverage of device
# code is measured another way, on the emulated GPU (tests/micro).
#
# This is gcov's kind of coverage and not clang's source-based kind
# (-fprofile-instr-generate), which the clang of ROCm 10.2 cannot build
# for a HIP source that is compiled with -fgpu-rdc, as all of them here
# are, and has a static initializer: "unknown special variable with
# appending linkage: llvm.global_ctors".
function(xio_add_code_coverage)
    if(NOT XIO_USE_CODE_COVERAGE)
        return()
    endif()

    add_compile_options(
      "$<$<COMPILE_LANGUAGE:HIP>:SHELL:-Xarch_host --coverage>")
    if(CMAKE_CXX_COMPILER_ID MATCHES "Clang")
        add_compile_options("$<$<COMPILE_LANGUAGE:CXX>:--coverage>")
    else()
        # GCC writes the same two files in a form llvm-cov does not read.
        message(WARNING
          "XIO_USE_CODE_COVERAGE: the C++ compiler is not clang, so only HIP "
          "sources are measured. Set CMAKE_CXX_COMPILER to ROCm's clang++.")
    endif()
    xio_add_host_link_options(--coverage)
endfunction()

# A program that links the library from outside this build, as the examples
# the integration tests build against an installed copy do, has to link the
# runtime the library writes its counts with. This puts that in what the
# library asks of whoever links it, which its exported target carries.
function(xio_export_code_coverage target)
    if(XIO_USE_CODE_COVERAGE)
        target_link_options(${target} INTERFACE
          "$<$<NOT:$<LINK_LANGUAGE:HIP>>:--coverage>"
          "$<$<LINK_LANGUAGE:HIP>:SHELL:-Xarch_host --coverage>")
    endif()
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
