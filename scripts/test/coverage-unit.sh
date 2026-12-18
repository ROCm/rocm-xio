#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# coverage-unit.sh
#
# Line coverage of the library's host code from the tests that need no
# hardware. Builds the tree with -DXIO_USE_CODE_COVERAGE=ON, runs those
# tests and writes what llvm-cov makes of the profiles they leave.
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
#   unit.txt    llvm-cov's table, by file
#
# Only src/ is reported: the tests' own code is not the library's. Device
# code is not in it either, since it does not run on the host; the micro
# tests measure that (tests/micro). A test that fails does not stop the
# run: whether the tests pass is for the ordinary build to say.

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

# A profile for each binary, which the runs of that binary add to: tests
# run side by side, and several tests run the same binary.
PROFRAW_DIR="${BUILD_DIR}/coverage/profraw"
mkdir -p "${PROFRAW_DIR}"
find "${PROFRAW_DIR}" -name '*.profraw' -delete

banner "Running the tests that need no hardware"
if ! LLVM_PROFILE_FILE="${PROFRAW_DIR}/%m.profraw" \
    HSA_FORCE_FINE_GRAIN_PCIE=1 \
    ctest --test-dir "${BUILD_DIR}" \
        --label-exclude 'hardware|system' \
        --resource-spec-file "${BUILD_DIR}/ctest-resources.json" \
        --parallel "${JOBS}"; then
    echo "coverage-unit: some tests failed; the coverage is of what ran" >&2
fi

mapfile -t PROFILES < <(find "${PROFRAW_DIR}" -name '*.profraw' -size +0)
if [ "${#PROFILES[@]}" -eq 0 ]; then
    echo "coverage-unit: the tests left no profiles" >&2
    exit 1
fi

# llvm-profdata has to be of the compiler's profile format, and a ROCm does
# not always ship one: take the first that reads these profiles.
PROFDATA="${BUILD_DIR}/coverage/unit.profdata"
LLVM_BIN=""
mapfile -t LLVM_DIRS < <(
    echo "${ROCM_PATH}/llvm/bin"
    find /usr/lib -maxdepth 1 -name 'llvm-*' 2>/dev/null |
        sort -t- -k2 -n -r | sed 's|$|/bin|'
    dirname "$(command -v llvm-profdata 2>/dev/null || echo /nonexistent/x)"
)
for dir in "${LLVM_DIRS[@]}"; do
    if [ -x "${dir}/llvm-profdata" ] && [ -x "${dir}/llvm-cov" ] &&
        "${dir}/llvm-profdata" merge -sparse "${PROFILES[@]}" \
            -o "${PROFDATA}" 2>/dev/null; then
        LLVM_BIN="${dir}"
        break
    fi
done
if [ -z "${LLVM_BIN}" ]; then
    echo "coverage-unit: no llvm-profdata and llvm-cov that read the" \
        "profiles of ${ROCM_PATH}/llvm/bin/clang++ (looked in:" \
        "${LLVM_DIRS[*]})" >&2
    exit 1
fi
banner "Merged ${#PROFILES[@]} profiles with ${LLVM_BIN}/llvm-profdata"

# Every binary that was built with coverage, run or not: library code that
# only a hardware test links is code no test here ran.
OBJECTS=()
while IFS= read -r -d '' bin; do
    if grep -q __llvm_covmap "${bin}"; then
        OBJECTS+=("${bin}")
    fi
done < <(find "${BUILD_DIR}" -type f -executable \
    -not -path '*/CMakeFiles/*' -not -path '*/_deps/*' -print0)
if [ "${#OBJECTS[@]}" -eq 0 ]; then
    echo "coverage-unit: no binary in ${BUILD_DIR} has coverage data" >&2
    exit 1
fi
OBJECT_ARGS=("${OBJECTS[0]}")
for bin in "${OBJECTS[@]:1}"; do
    OBJECT_ARGS+=(-object "${bin}")
done

banner "Exporting the coverage of src/ from ${#OBJECTS[@]} binaries"
"${LLVM_BIN}/llvm-cov" export -format=lcov \
    -instr-profile="${PROFDATA}" "${OBJECT_ARGS[@]}" "${SRC_DIR}/src" |
    sed "s|^SF:${SRC_DIR}/|SF:|" > "${BUILD_DIR}/coverage/unit.lcov"
"${LLVM_BIN}/llvm-cov" report \
    -instr-profile="${PROFDATA}" "${OBJECT_ARGS[@]}" "${SRC_DIR}/src" |
    sed "s|^${SRC_DIR}/||" > "${BUILD_DIR}/coverage/unit.txt"

tail -n 1 "${BUILD_DIR}/coverage/unit.txt"
banner "Wrote ${BUILD_DIR}/coverage/unit.lcov and unit.txt"
