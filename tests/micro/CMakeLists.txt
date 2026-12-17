# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

# The micro tests as CTest tests: tests/micro/xio-micro, one test for each
# set of cases. README.md describes the tests; this file only says which
# sets there are.
#
# The tests are not compiled by this build. They are compiled for the
# emulated GPU in a toolchain container and run in containers, so this
# directory needs no compiler and no ROCm, and configures two ways:
#
#   as part of rocm-xio   cmake -S . -B build -DXIO_BUILD_MICRO_TESTS=ON ...
#   on its own            cmake -S tests/micro -B build-micro/ctest ...
#
# and then, either way:
#
#   ctest --test-dir <build> -L micro -j 8 --output-on-failure
#
#   micro-setup      fixture: the guest base, the binaries, the initramfs
#   micro-local-*    a set of cases under rocjitsu's local mode
#   micro-vm-*       every case of one binary, in a micro VM of its own
#   micro-report     fixture clean-up: coverage and the summary of all sets
#
# Labels: micro on all of them, micro-local and micro-vm on the tiers.

if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  cmake_minimum_required(VERSION 3.21)
  project(rocm-xio-micro-tests LANGUAGES NONE)
  enable_testing()
  set(_xio_micro_default ON)
else()
  set(_xio_micro_default OFF)
endif()

option(XIO_BUILD_MICRO_TESTS
  "Register the micro tests on the emulated GPU (needs Docker)"
  ${_xio_micro_default})
if(NOT XIO_BUILD_MICRO_TESTS)
  return()
endif()

set(XIO_MICRO_TOOLCHAIN "" CACHE STRING
  "Docker image the micro tests compile in (default: the guest image)")
set(XIO_MICRO_GUEST_IMAGE "" CACHE STRING
  "Docker image of a guest root file system, for the kernel of the micro VM")
set(XIO_MICRO_WORK "${CMAKE_CURRENT_SOURCE_DIR}/../../build-micro" CACHE PATH
  "Where xio-micro builds and writes results")
option(XIO_MICRO_COVERAGE "Build the micro tests for coverage" OFF)
option(XIO_MICRO_FAIL_ON_RACE
  "Fail micro-report when rocjitsu's race detector has findings" OFF)
if(EXISTS /dev/kvm)
  set(_xio_micro_vm ON)
else()
  set(_xio_micro_vm OFF)
endif()
option(XIO_MICRO_VM "Register the vm tier of the micro tests (needs /dev/kvm)"
  ${_xio_micro_vm})

if(NOT XIO_MICRO_TOOLCHAIN AND NOT XIO_MICRO_GUEST_IMAGE)
  message(FATAL_ERROR
    "The micro tests need XIO_MICRO_TOOLCHAIN or XIO_MICRO_GUEST_IMAGE: "
    "see tests/micro/README.md")
endif()

find_package(Python3 3.12 REQUIRED COMPONENTS Interpreter)

cmake_path(ABSOLUTE_PATH XIO_MICRO_WORK NORMALIZE OUTPUT_VARIABLE _work)
set(_xio_micro
  ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/xio-micro --work ${_work})

set(_setup ${_xio_micro} setup)
if(XIO_MICRO_TOOLCHAIN)
  list(APPEND _setup --toolchain ${XIO_MICRO_TOOLCHAIN})
endif()
if(XIO_MICRO_GUEST_IMAGE)
  list(APPEND _setup --guest-image ${XIO_MICRO_GUEST_IMAGE})
endif()
if(XIO_MICRO_COVERAGE)
  list(APPEND _setup --coverage)
endif()
if(NOT XIO_MICRO_VM)
  list(APPEND _setup --tier local)
endif()

add_test(NAME micro-setup COMMAND ${_setup})
set_tests_properties(micro-setup PROPERTIES
  FIXTURES_SETUP xio-micro LABELS "micro" TIMEOUT 1800)

set(_report ${_xio_micro} report)
if(XIO_MICRO_FAIL_ON_RACE)
  list(APPEND _report --fail-on-race)
endif()
add_test(NAME micro-report COMMAND ${_report})
set_tests_properties(micro-report PROPERTIES
  FIXTURES_CLEANUP xio-micro LABELS "micro" TIMEOUT 600)

# xio_micro_set(<tier> <set> <binary> [<filter>])
#
# One CTest test, micro-<tier>-<set>: the cases of <binary> whose name
# matches the glob <filter>, or all of them. The globs of the sets of one
# binary must cover every case it has: xio-micro fails a set that matches
# none, and README.md says how to see that none is left out.
function(xio_micro_set tier set binary)
  set(_name micro-${tier}-${set})
  set(_cmd ${_xio_micro} run --tier ${tier} --only ${binary}
    --set ${tier}-${set})
  if(ARGC GREATER 3)
    list(APPEND _cmd --filter "${ARGV3}")
  endif()
  add_test(NAME ${_name} COMMAND ${_cmd})
  if(tier STREQUAL "vm")
    set(_timeout 1200)
  else()
    set(_timeout 600)
  endif()
  set_tests_properties(${_name} PROPERTIES
    FIXTURES_REQUIRED xio-micro
    LABELS "micro;micro-${tier}"
    TIMEOUT ${_timeout})
endfunction()

# ---- local tier: a set for each group of cases -----------------------
# Only the groups that have a case the local tier can run: the others need
# a device local mode has not got, and run in the vm tier alone. A new
# group of cases is in no set until a line here names it; `xio-micro run
# --tier local` with no --set runs every case and shows what there is.
xio_micro_set(local smoke xmt-smoke "smoke/*")
xio_micro_set(local pattern xmt-smoke "pattern/*")
foreach(_group enqueue dequeue roundtrip batch windowed)
  xio_micro_set(local queue-${_group} xmt-queue "queue/${_group}/*")
endforeach()
# The twins of the doorbell cases that store to host memory, not a BAR.
xio_micro_set(local doorbell-index xmt-doorbell "doorbell-memory/index/*")
xio_micro_set(local doorbell-keyed xmt-doorbell "doorbell-memory/keyed/*")
xio_micro_set(local doorbell-keyed-ring3 xmt-doorbell
  "doorbell-memory/keyed-ring3-*")
# The NVMe kernel with a CPU thread as the drive.
xio_micro_set(local nvme-sim xmt-nvme "nvme-sim/*")
xio_micro_set(local twogpu xmt-twogpu "twogpu/*")
# The SDMA producers on a ring in plain device memory, with no engine.
xio_micro_set(local sdma-reserve xmt-sdma "sdma/reserve/*")

# ---- vm tier: a VM for each binary -----------------------------------
# A set smaller than a binary would cost a VM boot, 7 to 12 s, each.
if(XIO_MICRO_VM)
  foreach(_bin smoke queue doorbell nvme twogpu sdma)
    xio_micro_set(vm ${_bin} xmt-${_bin})
  endforeach()
endif()
