# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

# CPU-only syntax checks for repository shell scripts.

function(xio_add_bash_syntax_test name script)
  add_test(NAME ${name}
    COMMAND bash -n ${script})
  set_tests_properties(${name} PROPERTIES
    LABELS "unit;scripts"
    TIMEOUT 30)
endfunction()

function(xio_add_bash_unit_test name script)
  add_test(NAME ${name}
    COMMAND bash ${script})
  set_tests_properties(${name} PROPERTIES
    LABELS "unit;scripts"
    TIMEOUT 30)
endfunction()

xio_add_bash_syntax_test(
  test-script-generate-endpoint-files
  ${CMAKE_SOURCE_DIR}/scripts/build/generate-endpoint-files.sh)
xio_add_bash_syntax_test(
  test-script-generate-rdma-vendor-headers
  ${CMAKE_SOURCE_DIR}/scripts/build/generate-rdma-vendor-headers.sh)
xio_add_bash_syntax_test(
  test-script-fetch-rdma-headers
  ${CMAKE_SOURCE_DIR}/scripts/build/fetch-rdma-headers.sh)
xio_add_bash_syntax_test(
  test-script-build-rdma-core
  ${CMAKE_SOURCE_DIR}/scripts/build/build-rdma-core.sh)
xio_add_bash_syntax_test(
  test-script-rocm-xio-check
  ${CMAKE_SOURCE_DIR}/scripts/rocm-xio-check)
xio_add_bash_syntax_test(
  test-script-fetch-nvme-headers
  ${CMAKE_SOURCE_DIR}/scripts/build/fetch-nvme-headers.sh)
xio_add_bash_syntax_test(
  test-script-extract-nvme-defines
  ${CMAKE_SOURCE_DIR}/scripts/build/extract-nvme-defines.sh)
xio_add_bash_syntax_test(
  test-script-test-nvme-random-write-verify
  ${CMAKE_SOURCE_DIR}/scripts/test/test-nvme-ep-random-write-verify.sh)
xio_add_bash_syntax_test(
  test-script-test-xio-tester-nvme-ep
  ${CMAKE_SOURCE_DIR}/scripts/test/test-xio-tester-nvme-ep.sh)
xio_add_bash_syntax_test(
  test-script-test-nvme-data-verification
  ${CMAKE_SOURCE_DIR}/scripts/test/test-nvme-ep-data-verification.sh)
xio_add_bash_syntax_test(
  test-script-test-rdma-write-bw-loopback
  ${CMAKE_SOURCE_DIR}/scripts/test/test-rdma-ep-write-bw-loopback.sh)
xio_add_bash_syntax_test(
  test-script-test-rdma-verbs-loopback
  ${CMAKE_SOURCE_DIR}/scripts/test/test-rdma-ep-verbs-loopback.sh)
xio_add_bash_syntax_test(
  test-script-test-xio-tester-rdma-ep
  ${CMAKE_SOURCE_DIR}/scripts/test/test-xio-tester-rdma-ep.sh)
xio_add_bash_syntax_test(
  test-script-test-rdma-xio-loopback
  ${CMAKE_SOURCE_DIR}/scripts/test/test-rdma-ep-xio-loopback.sh)
xio_add_bash_syntax_test(
  test-script-setup-rdma-loopback
  ${CMAKE_SOURCE_DIR}/scripts/test/setup-rdma-loopback.sh)
xio_add_bash_syntax_test(
  test-script-coverage-unit
  ${CMAKE_SOURCE_DIR}/scripts/test/coverage-unit.sh)
xio_add_bash_syntax_test(
  test-script-run-nvme-smoke-test
  ${CMAKE_SOURCE_DIR}/tests/system/nvme-ep/run-nvme-smoke-test.sh)
xio_add_bash_syntax_test(
  test-script-nvme-ep-bad-config
  ${CMAKE_SOURCE_DIR}/tests/system/nvme-ep/test-nvme-ep-bad-config.sh)
xio_add_bash_syntax_test(
  test-script-run-nvme-script-test
  ${CMAKE_SOURCE_DIR}/tests/system/nvme-ep/run-nvme-script-test.sh)
xio_add_bash_syntax_test(
  test-script-run-2node-test
  ${CMAKE_SOURCE_DIR}/tests/unit/rdma-ep/run-2node-test.sh)
xio_add_bash_syntax_test(
  test-script-run-rdma-script-test
  ${CMAKE_SOURCE_DIR}/tests/system/rdma-ep/run-rdma-script-test.sh)
xio_add_bash_syntax_test(
  test-script-setup-udev-rules
  ${CMAKE_SOURCE_DIR}/udev/setup-udev-rules.sh)
xio_add_bash_syntax_test(
  test-script-setup-bnxt-re-dkms
  ${CMAKE_SOURCE_DIR}/kernel/bnxt/setup-bnxt-re-dkms.sh)
xio_add_bash_syntax_test(
  test-script-setup-rocm-ernic-eth-rdma-dkms
  ${CMAKE_SOURCE_DIR}/kernel/rocm-ernic/setup-rocm-ernic-eth-rdma-dkms.sh)
xio_add_bash_syntax_test(
  test-script-setup-ionic-eth-rdma-dkms
  ${CMAKE_SOURCE_DIR}/kernel/ionic/setup-ionic-eth-rdma-dkms.sh)
xio_add_bash_syntax_test(
  test-script-dkms-common
  ${CMAKE_SOURCE_DIR}/kernel/dkms-common.sh)

# The coverage scripts, on input they make up: the merge of lcov files
# into the figures, the reading of gcov's output, and the line coverage of
# device code from what a rocjitsu recorded.
find_package(Python3 COMPONENTS Interpreter QUIET)
if(Python3_FOUND)
  foreach(script IN ITEMS
      scripts/test/coverage-summary.py
      scripts/test/coverage-gcov.py
      tests/micro/rocjitsu/gpu-line-cov.py)
    cmake_path(GET script STEM name)
    add_test(NAME test-${name}
      COMMAND ${Python3_EXECUTABLE}
        ${CMAKE_SOURCE_DIR}/${script} --self-test)
    set_tests_properties(test-${name} PROPERTIES
      LABELS "unit;scripts"
      TIMEOUT 30)
  endforeach()
endif()

xio_add_bash_unit_test(
  test-rocm-xio-check
  ${CMAKE_SOURCE_DIR}/tests/unit/scripts/test-rocm-xio-check.sh)

# The NVMe header fetch with a synthetic kernel tree and a stub curl: no
# network.
xio_add_bash_unit_test(
  test-fetch-nvme-headers
  ${CMAKE_SOURCE_DIR}/tests/unit/scripts/test-fetch-nvme-headers.sh)

# Runtime BTF check: verifies struct nvme_queue field offsets against the
# rocm_xio_nvmeq_layout mirror in the kernel module. Skips (exit 77) when
# pahole or /sys/kernel/btf/nvme is absent, so this is safe in headless CI.
xio_add_bash_syntax_test(
  test-script-nvme-queue-layout
  ${CMAKE_SOURCE_DIR}/tests/unit/scripts/test-nvme-queue-layout.sh)
xio_add_bash_unit_test(
  test-nvme-queue-layout
  ${CMAKE_SOURCE_DIR}/tests/unit/scripts/test-nvme-queue-layout.sh)
set_tests_properties(test-nvme-queue-layout PROPERTIES
  LABELS "unit;scripts;nvme;kernel"
  SKIP_RETURN_CODE 77)

xio_add_bash_syntax_test(
  test-script-sdma-bw-common
  ${CMAKE_SOURCE_DIR}/examples/sdma-ep-bench/scripts/benchmark-common.sh)
xio_add_bash_syntax_test(
  test-script-sdma-bw-single
  ${CMAKE_SOURCE_DIR}/examples/sdma-ep-bench/scripts/bench-bandwidth-single.sh)
xio_add_bash_syntax_test(
  test-script-sdma-bw-multiproducer
  ${CMAKE_SOURCE_DIR}/examples/sdma-ep-bench/scripts/bench-bandwidth-multiproducer.sh)
xio_add_bash_syntax_test(
  test-script-sdma-bw-contention-singlequeue
  ${CMAKE_SOURCE_DIR}/examples/sdma-ep-bench/scripts/bench-contention-singlequeue.sh)
xio_add_bash_syntax_test(
  test-script-sdma-bw-contention-multiqueue
  ${CMAKE_SOURCE_DIR}/examples/sdma-ep-bench/scripts/bench-contention-multiqueue.sh)
xio_add_bash_syntax_test(
  test-script-sdma-rate
  ${CMAKE_SOURCE_DIR}/examples/sdma-ep-bench/scripts/bench-packet-rate.sh)
xio_add_bash_syntax_test(
  test-script-sdma-latency
  ${CMAKE_SOURCE_DIR}/examples/sdma-ep-bench/scripts/bench-latency.sh)
xio_add_bash_syntax_test(
  test-script-sdma-rate-isolated
  ${CMAKE_SOURCE_DIR}/examples/sdma-ep-bench/scripts/bench-packet-rate-isolated.sh)
