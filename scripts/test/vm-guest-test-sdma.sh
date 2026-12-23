#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# vm-guest-test-sdma.sh
#
# Build and test rocm-xio *inside* a provisioned test VM that is
# attached to a rocjitsu emulated AMD GPU over vfio-user. Run this
# in the guest, not on the host.
#
# Exercises the sdma-ep endpoint in single-GPU mode:
#   - Unit tests (packet layout, config) run on CPU
#   - xio-tester sdma-ep p2p --to-host smoke run transfers data from
#     GPU memory to pinned host memory via SDMA, then verifies it
#
# For multi-GPU P2P (XGMI/Infinity Fabric) tests, two physical GPUs
# are required and cannot run in the rocjitsu single-GPU VM.
#
# Environment variables:
#   SRC_DIR       rocm-xio source tree (default: ~/rocm-xio)
#   BUILD_DIR     Build directory (default: $SRC_DIR/build)
#   OFFLOAD_ARCH  GPU arch to compile for (default: gfx1250)
#   CTEST_LABEL   ctest label regex (default: sdma)
#   SKIP_GPU      Set to 1 to skip GPU bring-up and GPU tests
#   SDMA_SMOKE    Set to 1 to run the xio-tester sdma-ep smoke test, in
#                 which a GPU kernel submits the copy (default: 0, see
#                 below)

set -euo pipefail

SRC_DIR="${SRC_DIR:-${HOME}/rocm-xio}"
BUILD_DIR="${BUILD_DIR:-${SRC_DIR}/build}"
OFFLOAD_ARCH="${OFFLOAD_ARCH:-gfx1250}"
CTEST_LABEL="${CTEST_LABEL:-sdma}"
SKIP_GPU="${SKIP_GPU:-0}"

# shellcheck source=vm-guest-test-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/vm-guest-test-common.sh"

find_rocm
build_xio_tester

banner "Building sdma-ep unit tests and integration examples"
# Every test labelled sdma has to be built here: ctest reports one that is
# not as "Not Run", which fails the job.
sdma_targets=(test-sdma-config test-sdma-packet-layout
    test-sdma-oss7-fused-copy test-sdma-peer-engine test-sdma-queue-type
    test-sdma-host-channels)
# Only a build with the OSS7 packets has this one.
if grep -q '^XIO_SDMA_OSS7:BOOL=ON' "${BUILD_DIR}/CMakeCache.txt"; then
    sdma_targets+=(test-sdma-oss7-reservation)
fi
cmake --build "${BUILD_DIR}" \
    --target "${sdma_targets[@]}" \
    --parallel "$(( $(nproc) > 2 ? 2 : $(nproc) ))"

load_kernel_module

# --------------------------------------------------------------
# GPU bring-up: amdgpu is normally bound already and is left that way
# --------------------------------------------------------------
gpu_bringup

# --------------------------------------------------------------
# Tests
# --------------------------------------------------------------
banner "Running sdma-ep unit tests"
cd "${BUILD_DIR}"

# The unit tests run on the CPU and cover the packet builders, the OSS7
# stream form, engine selection and the queue type without hardware.
# test-sdma-oss7-reservation needs a GPU and test-sdma-host-channels two,
# and are skipped without them.
# Wrap with a wall-clock timeout: xio-tester can block in KFD/HSA
# syscalls that ignore SIGTERM.
timeout --kill-after=30 300 \
    sudo env \
    HSA_FORCE_FINE_GRAIN_PCIE=1 \
    ctest --label-regex "${CTEST_LABEL}" \
          --output-on-failure \
          --no-tests=error

if [ "${SKIP_GPU}" = "1" ]; then
    banner "Done (GPU smoke test skipped)"
    exit 0
fi

# Off by default. The smoke test submits from a GPU kernel, which ends in a
# store to the doorbell of the kernel's own GPU, and the pinned rocjitsu
# never retires that store: the run hangs. rocjitsu with rocm-systems
# #18614 to #18642 retires it, and the run passes there (2026-12-23); only
# the first eight of those are in develop.
if [ "${SDMA_SMOKE:-0}" = "1" ]; then
    # --------------------------------------------------------------
    # Single-GPU smoke test: SDMA GPU → pinned host
    # --------------------------------------------------------------
    banner "Running sdma-ep single-GPU smoke test (--to-host)"

    XIO_TESTER="${BUILD_DIR}/xio-tester"

    # --to-host: single GPU, SDMA from device memory to pinned host memory.
    # -n 10:      10 transfers; -v: verbose; --verify: LFSR data check.
    timeout --kill-after=30 120 \
        sudo env \
        HSA_FORCE_FINE_GRAIN_PCIE=1 \
        "${XIO_TESTER}" sdma-ep p2p \
            --to-host \
            --iterations 10 \
            --verify \
            --verbose
else
    banner "GPU smoke test not asked for (SDMA_SMOKE=1 runs it)"
fi

# --------------------------------------------------------------
# Integration: sdma-ep-p2p (build + skip-if-no-P2P run via ctest)
# --------------------------------------------------------------
banner "Running sdma-ep-p2p integration example (P2P skip expected)"

timeout --kill-after=30 120 \
    sudo env \
    HSA_FORCE_FINE_GRAIN_PCIE=1 \
    ctest --test-dir "${BUILD_DIR}" \
          --tests-regex "example-install-rocm-xio|example-sdma-ep-p2p" \
          --output-on-failure || true

banner "Done"
