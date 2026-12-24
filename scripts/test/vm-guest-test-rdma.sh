#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# vm-guest-test-rdma.sh
#
# Build and test rocm-xio *inside* a provisioned test VM that is
# attached to a rocjitsu emulated GPU and a rocm-ernic emulated ionic
# RDMA NIC, both presented over vfio-user. Run this in the guest.
#
# Exercises the rdma-ep loopback path on the NIC's loopback backend,
# which reflects RDMA packets back to the sender: a GPU kernel writes the
# work requests to the queue pair and rings the NIC's doorbell.
#
# Environment variables:
#   SRC_DIR       rocm-xio source tree (default: ~/rocm-xio)
#   BUILD_DIR     Build directory (default: $SRC_DIR/build)
#   OFFLOAD_ARCH  GPU arch to compile for (default: gfx1250)
#   VENDOR        RDMA vendor to test (default: ionic)
#   CTEST_LABEL   ctest label regex (default: rdma)
#   CTEST_EXCLUDE ctest test-name regex to leave out (default: see below;
#                 empty leaves nothing out)
#   CTEST_ADVISORY  ctest test-name regex of tests to run last, whose
#                 failure does not fail this script (default: none; see
#                 below for when to name some)
#   CTEST_ADVISORY_TIMEOUT  Seconds those tests may take together
#                 (default: 600)
#   SKIP_GPU      Set to 1 to skip GPU bring-up and GPU tests

set -euo pipefail

SRC_DIR="${SRC_DIR:-${HOME}/rocm-xio}"
BUILD_DIR="${BUILD_DIR:-${SRC_DIR}/build}"
OFFLOAD_ARCH="${OFFLOAD_ARCH:-gfx1250}"
CTEST_LABEL="${CTEST_LABEL:-rdma}"
# Left out of the default run:
#   rdma-ep-num-queues-N, rdma-ep-batch-N-queues-N  Each GPU doorbell is a
#       message from the rocjitsu server to QEMU, and QEMU's vfio-user
#       client has no twin-socket support: a doorbell that crosses a
#       command from QEMU on the one socket ends the GPU's session. Several
#       queues ringing at once make that likely.
#   rdma-write-bw-loopback  The guest image's ib_write_bw is built against
#       its own rdma-core and does not load the patched one built here.
CTEST_EXCLUDE="${CTEST_EXCLUDE-rdma-ep-num-queues|rdma-ep-batch-[0-9]+-queues|rdma-write-bw-loopback}"
# Tests to run last and report without failing the script. None by default.
#
# rocm-ernic's doorbell BAR cannot be mapped, so a GPU kernel's ring of the
# NIC is a message from the rocjitsu server to QEMU, which hands it to the
# NIC's server. When the server waits for the answer, a command from QEMU
# that crosses it on the one socket ends the GPU's session, as above, and
# every GPU test after it hangs: with one queue that is rare, not
# impossible. The rocjitsu image of scripts/test/qemu-tool-coverage.xml
# does not wait. It preloads the posted-write shim of the micro tests
# (tests/micro/shim/posted.c), and the ring leaves as a posted message.
#
# With a rocjitsu that has no such shim, name the tests in which a kernel
# rings the NIC here, so that the session's end is a warning:
#   CTEST_ADVISORY='^test-rdma-loopback|^rdma-xio-loopback|^rdma-ep-batch-[0-9]+$'
CTEST_ADVISORY="${CTEST_ADVISORY-}"
CTEST_ADVISORY_TIMEOUT="${CTEST_ADVISORY_TIMEOUT:-600}"
SKIP_GPU="${SKIP_GPU:-0}"
VENDOR="${VENDOR:-ionic}"

# shellcheck source=vm-guest-test-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/vm-guest-test-common.sh"

find_rocm
# Enable the GDA ionic provider so the patched rdma-core is built and
# the GDA RDMA tests can use direct-verbs doorbell access.
CMAKE_EXTRA_FLAGS="-DGDA_IONIC=ON"
export CMAKE_EXTRA_FLAGS
build_xio_tester

banner "Installing patched rdma-core (GDA ionic provider)"
cmake --build "${BUILD_DIR}" --target install-rdma-core --parallel "$(( $(nproc) > 2 ? 2 : $(nproc) ))"

# Register patched libionic so dlopen("libionic.so") picks the GDA version.
# The system libionic lacks ionic_dv_qp_set_gda; without this ldconfig step
# dlopen resolves the system lib via /etc/ld.so.cache and DV init fails.
RDMA_LIB="${BUILD_DIR}/_deps/rdma-core/install/lib"
echo "${RDMA_LIB}" | sudo tee /etc/ld.so.conf.d/rocm-xio-rdma-core.conf > /dev/null
sudo ldconfig

banner "Building rdma-ep unit tests"
cmake --build "${BUILD_DIR}" \
    --target test-rdma-config test-rdma-vendors test-rdma-endian \
            test-rdma-common test-rdma-backend-config test-bnxt-sizing \
            test-dmabuf-verdict test-ibv-wrapper-dmabuf test-rdma-psn \
            test-rdma-2node test-rdma-completion-errors \
            test-rdma-loopback \
    --parallel "$(( $(nproc) > 2 ? 2 : $(nproc) ))"

load_kernel_module

# --------------------------------------------------------------
# GPU bring-up: amdgpu is normally bound already and is left that way
# --------------------------------------------------------------
gpu_bringup

# --------------------------------------------------------------
# udev naming rules must be installed BEFORE loading ionic so the
# rules fire on module load and rename the interface to rocm-ionic0.
# --------------------------------------------------------------
banner "Installing rocm-xio udev rules"
sudo "${SRC_DIR}/udev/setup-udev-rules.sh" --install
sudo udevadm control --reload-rules

# --------------------------------------------------------------
# ionic RDMA driver
# The ernic-rocjitsu qcow2 ships with ionic and ionic_rdma pre-installed
# via DKMS for its kernel.  Do not rebuild from source; just reload.
# Unload first so udev fires the rename rules on re-load.
# --------------------------------------------------------------
banner "Loading ionic RDMA drivers"
sudo modprobe -r ionic_rdma 2>/dev/null || true
sudo modprobe -r ionic 2>/dev/null || true
sudo modprobe ionic
sudo modprobe ionic_rdma
sudo udevadm trigger

banner "Waiting for rocm-ionic0 to appear"
for _ in $(seq 1 30); do
    [ -d /sys/class/net/rocm-ionic0 ] && break
    sleep 2
done
[ -d /sys/class/net/rocm-ionic0 ] || {
    echo "ERROR: rocm-ionic0 did not appear after udev trigger" >&2
    ip link show || true
    exit 1
}

banner "Configuring ionic loopback"
sudo env VENDOR="${VENDOR}" \
    "${SRC_DIR}/scripts/test/setup-rdma-loopback.sh"

# --------------------------------------------------------------
# Tests
# --------------------------------------------------------------
banner "Running rdma-ep loopback tests (VENDOR=${VENDOR})"
cd "${BUILD_DIR}"

RDMA_DEVICE="rocm-rdma-${VENDOR}0"

# Wrap with a wall-clock timeout: xio-tester can block in KFD/HSA syscalls
# that ignore SIGTERM; --kill-after=30 sends SIGKILL as a backstop.
run_ctest() { # run_ctest SECONDS CTEST-ARGS...
    local limit="$1"
    shift
    timeout --kill-after=30 "${limit}" \
        sudo env \
        VENDOR="${VENDOR}" \
        ROCXIO_RDMA_DEVICE="${RDMA_DEVICE}" \
        PROVIDER="${VENDOR}" \
        HSA_FORCE_FINE_GRAIN_PCIE=1 \
        ctest "$@"
}

ctest_args=(--label-regex "${CTEST_LABEL}" --output-on-failure --no-tests=error)

required_exclude="${CTEST_EXCLUDE}"
if [ -n "${CTEST_ADVISORY}" ]; then
    required_exclude="${required_exclude:+${required_exclude}|}${CTEST_ADVISORY}"
fi
required_args=("${ctest_args[@]}")
[ -n "${required_exclude}" ] && required_args+=(--exclude-regex "${required_exclude}")
run_ctest 1000 "${required_args[@]}"

if [ -n "${CTEST_ADVISORY}" ]; then
    banner "Running the advisory tests (CTEST_ADVISORY)"
    # The first failure is the end of the GPU's session more often than
    # not, so do not wait out the timeouts of the tests after it.
    advisory_args=("${ctest_args[@]}" --tests-regex "${CTEST_ADVISORY}"
                   --stop-on-failure)
    [ -n "${CTEST_EXCLUDE}" ] && advisory_args+=(--exclude-regex "${CTEST_EXCLUDE}")
    advisory_rc=0
    run_ctest "${CTEST_ADVISORY_TIMEOUT}" "${advisory_args[@]}" || advisory_rc=$?
    if [ "${advisory_rc}" -ne 0 ]; then
        echo "::warning title=rdma-ep advisory tests::The advisory tests" \
             "did not all pass (ctest exit ${advisory_rc}). They do not" \
             "fail this job; see the comment beside CTEST_ADVISORY in" \
             "vm-guest-test-rdma.sh."
    fi
fi

banner "Done"
