#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# vm-guest-test-nvme.sh
#
# Build and test rocm-xio *inside* a provisioned test VM that is
# attached to a rocjitsu emulated GPU and a QEMU-emulated NVMe disk
# (--nvme 1). Run this in the guest, not on the host.
#
# Exercises the nvme-ep LBA path end to end. The NVMe controller is
# QEMU's built-in emulation, found by its model string since the guest
# may also have SPDK's controller. The GPU kernel stores to the drive's
# BAR0 doorbells itself: QEMU's x-peer-mmio announces that BAR to the
# rocjitsu vfio-user server (scripts/test/qemu-tool-peer-mmio.xml).
#
# Environment variables:
#   SRC_DIR            rocm-xio source tree (default: ~/rocm-xio)
#   BUILD_DIR          Build directory (default: $SRC_DIR/build)
#   OFFLOAD_ARCH       GPU arch to compile for (default: gfx1250)
#   ROCXIO_NVME_DEVICE NVMe block device path (default: namespace 1 of
#                      the controller whose model contains "QEMU NVMe")
#   CTEST_LABEL        ctest label regex (default: nvme)
#   CTEST_LABEL_EXCLUDE ctest label regex to leave out (default: kv, which
#                      vm-guest-test-kv.sh runs against the SPDK controller;
#                      empty leaves nothing out)
#   CTEST_EXCLUDE      ctest test-name regex to leave out (default: see
#                      below; empty leaves nothing out)
#   CTEST_EXCLUDE_EXTRA  More test names to leave out, on top of
#                      CTEST_EXCLUDE
#   SKIP_GPU           Set to 1 to skip GPU bring-up and GPU tests

set -euo pipefail

SRC_DIR="${SRC_DIR:-${HOME}/rocm-xio}"
BUILD_DIR="${BUILD_DIR:-${SRC_DIR}/build}"
OFFLOAD_ARCH="${OFFLOAD_ARCH:-gfx1250}"
CTEST_LABEL="${CTEST_LABEL:-nvme}"
CTEST_LABEL_EXCLUDE="${CTEST_LABEL_EXCLUDE-kv}"
# Left out of the default run:
#   queues-N  Each GPU doorbell is a message from the rocjitsu server to
#       QEMU, and QEMU's vfio-user client has no twin-socket support: a
#       doorbell that crosses a command from QEMU on the one socket ends
#       the GPU's session. Several queues ringing at once make that likely.
#   nvme-qid-quiesce-stress, nvme-qid-recreate-gpu-stress  Both need the
#       kernel module's snapshot of the driver's I/O queues, which it
#       cannot take on the guest's kernel ("could not resolve pci_dev").
#   nvme-smoke-batch-128  A batch wider than one wavefront fails about one
#       run in two on the emulated GPU: the drive rejects a command of the
#       batch as malformed. Batches of 16 and under are reliable.
CTEST_EXCLUDE="${CTEST_EXCLUDE-queues-[0-9]|nvme-qid-quiesce-stress|nvme-qid-recreate-gpu-stress|nvme-smoke-batch-128}"
if [ -n "${CTEST_EXCLUDE_EXTRA:-}" ]; then
    CTEST_EXCLUDE="${CTEST_EXCLUDE:+${CTEST_EXCLUDE}|}${CTEST_EXCLUDE_EXTRA}"
fi
SKIP_GPU="${SKIP_GPU:-0}"

# shellcheck source=vm-guest-test-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/vm-guest-test-common.sh"

if [ -z "${ROCXIO_NVME_DEVICE:-}" ]; then
    qemu_ctrl="$(nvme_ctrl_matching model "QEMU NVMe" || true)"
    ROCXIO_NVME_DEVICE="${qemu_ctrl:-/dev/nvme0}n1"
fi

# --------------------------------------------------------------
# Verify NVMe block device
# --------------------------------------------------------------
banner "Verifying NVMe block device ${ROCXIO_NVME_DEVICE}"

if [ ! -b "${ROCXIO_NVME_DEVICE}" ]; then
    echo "ERROR: NVMe block device ${ROCXIO_NVME_DEVICE} not found" >&2
    lspci -d ::0108 || true
    ls /dev/nvme* 2>/dev/null || echo "no nvme devices"
    exit 1
fi

# Print controller identity for diagnostics.
# Resolve a by-id or by-path name first: the controller is the kernel
# name less its namespace suffix (/dev/nvme0n1 -> /dev/nvme0).
ROCXIO_NVME_DEVICE="$(readlink -f "${ROCXIO_NVME_DEVICE}")"
ctrl="${ROCXIO_NVME_DEVICE%n*}"
sudo nvme id-ctrl "${ctrl}" 2>/dev/null | grep -E "^mn|^sn" | head -4 || true
echo "NVMe device: ${ROCXIO_NVME_DEVICE}"

find_rocm
build_xio_tester

banner "Building nvme-ep unit tests and queue-ID test helpers"
cmake --build "${BUILD_DIR}" \
    --target test-xio-quiesce-ns test-nvme-config test-nvme-helpers \
            test-nvme-kv-helpers test-nvme-hardware \
            resurrect-qid quiesce-qid unquiesce-qid hold-quiesce \
    --parallel "$(( $(nproc) > 2 ? 2 : $(nproc) ))"

load_kernel_module

# --------------------------------------------------------------
# A queue of the drive's own for rocm-xio
# --------------------------------------------------------------
# rocm-xio takes over the drive's last I/O queue. With one queue per CPU
# that queue is one the kernel uses, and the next kernel I/O on its CPU
# waits out a timeout and a controller reset. A poll queue is one more
# queue that ordinary I/O never uses. The driver sizes its queues at
# probe, so set the parameter and bind the drive again; the namespace
# keeps its by-id path, the nvmeN name may not.
banner "Giving the NVMe driver a spare queue for rocm-xio"
nvme_bdf="$(basename "$(readlink -f "/sys/class/nvme/$(basename "${ctrl}")/device")")"
[[ "${nvme_bdf}" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] || {
    echo "ERROR: no PCI address for ${ROCXIO_NVME_DEVICE} (controller ${ctrl})" >&2
    exit 1
}
nvme_id=""
for link in $(udevadm info --query=symlink --name="${ROCXIO_NVME_DEVICE}"); do
    case "${link}" in
        disk/by-id/nvme-*) nvme_id="${link}"; break ;;
    esac
done
echo 1 | sudo tee /sys/module/nvme/parameters/poll_queues > /dev/null
echo "${nvme_bdf}" | sudo tee /sys/bus/pci/drivers/nvme/unbind > /dev/null
echo "${nvme_bdf}" | sudo tee /sys/bus/pci/drivers/nvme/bind > /dev/null
sudo udevadm settle --timeout=30
if [ -n "${nvme_id}" ]; then
    for _ in $(seq 1 30); do
        [ -b "/dev/${nvme_id}" ] && break
        sleep 1
    done
    ROCXIO_NVME_DEVICE="$(readlink -f "/dev/${nvme_id}")"
fi
[ -b "${ROCXIO_NVME_DEVICE}" ] || {
    echo "ERROR: ${ROCXIO_NVME_DEVICE} did not come back after the rebind" >&2
    exit 1
}
echo "NVMe device: ${ROCXIO_NVME_DEVICE} (${nvme_bdf})"
sudo dmesg | grep -E 'nvme nvme[0-9]+: [0-9]+/[0-9]+/[0-9]+ default/read/poll' | tail -1 || true

# --------------------------------------------------------------
# GPU bring-up: amdgpu is normally bound already and is left that way
# --------------------------------------------------------------
gpu_bringup

# --------------------------------------------------------------
# Tests
# --------------------------------------------------------------
banner "Running nvme-ep LBA tests"
cd "${BUILD_DIR}"

# ROCXIO_NVME_DEVICE is the block device path, e.g. /dev/nvme0n1.
# Wrap with a wall-clock timeout: xio-tester can block in KFD/HSA syscalls
# that ignore SIGTERM; --kill-after=30 sends SIGKILL as a backstop.
ctest_args=(--label-regex "${CTEST_LABEL}" --output-on-failure --no-tests=error)
[ -n "${CTEST_LABEL_EXCLUDE}" ] && ctest_args+=(--label-exclude "${CTEST_LABEL_EXCLUDE}")
[ -n "${CTEST_EXCLUDE}" ] && ctest_args+=(--exclude-regex "${CTEST_EXCLUDE}")

# The queue-ID stress tests pin to CPU 7 by default, for an 8-CPU host.
STRESS_CPU="${STRESS_CPU:-$(( $(nproc) - 1 ))}"

timeout --kill-after=30 3000 \
    sudo env \
    ROCXIO_NVME_DEVICE="${ROCXIO_NVME_DEVICE}" \
    STRESS_CPU="${STRESS_CPU}" \
    ROCXIO_ROCJITSU=1 \
    HSA_FORCE_FINE_GRAIN_PCIE=1 \
    ctest "${ctest_args[@]}"

banner "Done"
