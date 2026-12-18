#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# coverage-unit.sh
#
# Line coverage of the library's host code from the tests that need no
# hardware. Builds the tree with -DXIO_USE_CODE_COVERAGE=ON, runs those
# tests and has coverage-gcov.py make lcov of the counts they leave.
#
#   scripts/test/coverage-unit.sh [cmake arguments...]
#
# Environment variables:
#   BUILD_DIR   Build tree (default: build-coverage)
#   ROCM_PATH   ROCm, whose clang++ compiles the C++ sources too
#               (default: /opt/rocm)
#   JOBS        Parallel build and test jobs (default: nproc)
#
# Output, in $BUILD_DIR/coverage:
#   unit.lcov   Line records, with paths relative to the repository
#   unit.txt    A table by file
#
# Only src/ is reported: the tests' own code is not the library's. Device
# code is not in it either, since it does not run on the host; that is
# measured on the emulated GPU (tests/micro). A test that fails does not
# stop the run: whether the tests pass is for the ordinary build to say.

set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_DIR="${BUILD_DIR:-${SRC_DIR}/build-coverage}"
ROCM_PATH="${ROCM_PATH:-/opt/rocm}"
JOBS="${JOBS:-$(nproc)}"

banner() { echo "=== $* ==="; }

banner "Configuring ${BUILD_DIR} with XIO_USE_CODE_COVERAGE=ON"
cmake -S "${SRC_DIR}" -B "${BUILD_DIR}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_TESTING=ON \
    -DXIO_USE_CODE_COVERAGE=ON \
    -DROCM_PATH="${ROCM_PATH}" \
    -DCMAKE_CXX_COMPILER="${ROCM_PATH}/llvm/bin/clang++" \
    "$@"
BUILD_DIR="$(cd "${BUILD_DIR}" && pwd)"

banner "Building"
cmake --build "${BUILD_DIR}" --parallel "${JOBS}"

# A program adds its counts to the .gcda files beside the objects it was
# linked from, so what an earlier run left has to go first.
find "${BUILD_DIR}" -name '*.gcda' -delete
mkdir -p "${BUILD_DIR}/coverage"

banner "Running the tests that need no hardware"
if ! HSA_FORCE_FINE_GRAIN_PCIE=1 \
    ctest --test-dir "${BUILD_DIR}" \
        --label-exclude 'hardware|system' \
        --resource-spec-file "${BUILD_DIR}/ctest-resources.json" \
        --parallel "${JOBS}"; then
    echo "coverage-unit: some tests failed; the coverage is of what ran" >&2
fi

banner "Reading the coverage of src/"
ROCM_PATH="${ROCM_PATH}" python3 "${SRC_DIR}/scripts/test/coverage-gcov.py" \
    --build "${BUILD_DIR}" \
    --root "${SRC_DIR}" \
    --lcov "${BUILD_DIR}/coverage/unit.lcov" \
    --table "${BUILD_DIR}/coverage/unit.txt"

banner "Wrote ${BUILD_DIR}/coverage/unit.lcov and unit.txt"
