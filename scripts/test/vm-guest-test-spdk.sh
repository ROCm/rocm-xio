#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Build and test rocm-xio's SPDK mode inside a qemu-tool guest.
#
# Run from the root of a rocm-xio checkout in the guest. It builds SPDK
# (unless XIO_SPDK_DIR names a built tree), builds xio-spdk-tgt and
# xio-spdk-io, moves one emulated NVMe drive to vfio-pci, and checks:
#
#   - verified I/O on a queue pair handed out by the target (cpu engine)
#   - a ublk disk on the same namespace, under its /dev/xio- alias
#   - data written on one path reads back correctly on the other
#   - ublk and two client queues running at once
#   - a killed client's queue and memory being reclaimed
#   - a clean target shutdown
#
# Environment:
#   XIO_SPDK_DIR       Built SPDK tree to use instead of building one.
#   XIO_SPDK_REF       SPDK tag to build (default below).
#   XIO_SPDK_NVME_BDF  PCI address of the NVMe drive to take. Default: the
#                      first QEMU-emulated NVMe controller with no mounted
#                      or held namespace.
#   XIO_HIP_ARCH       GPU architecture to compile device code for.
#   XIO_SPDK_TEST_GPU  1 also runs the gpu engine. Off by default: see the
#                      note at the gpu step.
#   XIO_SPDK_KEEP      1 leaves the target running and the drive on
#                      vfio-pci at exit, for debugging.

set -euo pipefail

XIO_SPDK_REF="${XIO_SPDK_REF:-v26.09}"
# main's device code does not yet link for gfx1250, the emulated GPU of a
# qemu-tool guest: its s_waitcnt uses are not selectable for GFX12 by the
# ROCm 10 compiler. The cpu engine does not run device code, so compile
# it for an architecture that links.
XIO_HIP_ARCH="${XIO_HIP_ARCH:-gfx942}"
XIO_SPDK_TEST_GPU="${XIO_SPDK_TEST_GPU:-0}"
XIO_SPDK_KEEP="${XIO_SPDK_KEEP:-0}"

SRC="$(pwd)"
WORK="${XIO_SPDK_WORK:-$HOME/xio-spdk-test}"
BUILD="$SRC/build-spdk"
LOG="$WORK/logs"
SOCK=/var/tmp/spdk.sock
HUGEPAGES=512
QEMU_NVME_ID="0x1b36:0x0010"
JOBS="$(nproc)"

banner() { printf '\n==== %s ====\n' "$*"; }
die() {
  echo "ERROR: $*" >&2
  exit 1
}

[ -f "$SRC/src/spdk/xio-spdk-tgt.c" ] || die "run from a rocm-xio checkout"
mkdir -p "$WORK" "$LOG"

TGT_PID=""
BDF=""
ORIG_DRIVER=""

cleanup() {
  local rc=$?
  set +e
  if [ "$XIO_SPDK_KEEP" = 1 ]; then
    echo "XIO_SPDK_KEEP=1: leaving the target and $BDF as they are"
    exit "$rc"
  fi
  sudo pkill -9 -x xio-spdk-io 2>/dev/null
  if [ -n "$TGT_PID" ] && sudo kill -0 "$TGT_PID" 2>/dev/null; then
    sudo kill -INT "$TGT_PID"
    for _ in $(seq 30); do
      sudo kill -0 "$TGT_PID" 2>/dev/null || break
      sleep 1
    done
    sudo kill -9 "$TGT_PID" 2>/dev/null
  fi
  if [ -n "$BDF" ] && [ -n "$ORIG_DRIVER" ]; then
    rebind "$BDF" "$ORIG_DRIVER"
  fi
  if [ "$rc" -ne 0 ] && [ -f "$LOG/tgt.log" ]; then
    echo "---- last lines of the target log ----"
    tail -n 40 "$LOG/tgt.log"
  fi
  exit "$rc"
}
trap cleanup EXIT

# rebind BDF DRIVER: move a PCI device to another driver through sysfs.
rebind() {
  local bdf=$1 drv=$2 dev=/sys/bus/pci/devices/$1
  if [ -e "$dev/driver" ]; then
    echo "$bdf" | sudo tee "$dev/driver/unbind" >/dev/null
  fi
  echo "$drv" | sudo tee "$dev/driver_override" >/dev/null
  echo "$bdf" | sudo tee /sys/bus/pci/drivers_probe >/dev/null
  echo "" | sudo tee "$dev/driver_override" >/dev/null
  [ "$(basename "$(readlink "$dev/driver")")" = "$drv" ]
}

rpc() { sudo "$SPDK/scripts/rpc.py" -s "$SOCK" "$@"; }
xrpc() { sudo "$SRC/scripts/xio-spdk-rpc" -s "$SOCK" "$@"; }
io() { sudo "$BUILD/xio-spdk-io" --socket "$SOCK" --bdev Xio0n1 "$@"; }

# expect_clean FILE: the run reported I/O and neither errors nor mismatches.
expect_clean() {
  grep -q 'ops=[1-9]' "$1" || die "no I/O completed: $(cat "$1")"
  if [ -n "$(grep 'ops=' "$1" | grep -Ev 'io_errors=0 mismatches=0')" ]; then
    die "I/O errors or mismatches: $(cat "$1")"
  fi
}

# pattern gen|check FILE OFFSET SIZE: the data xio-spdk-io writes with its
# default seed, so the ublk path can be compared against it.
pattern() {
  python3 - "$@" <<'EOF'
import struct
import sys

mode, path, off, size = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
mask = (1 << 64) - 1
data = b"".join(
    struct.pack("<Q", ((off + i + 1) * 0x9E3779B97F4A7C15) & mask)
    for i in range(0, size, 8)
)
if mode == "gen":
    with open(path, "wb") as f:
        f.write(data)
else:
    with open(path, "rb") as f:
        sys.exit(0 if f.read() == data else 1)
EOF
}

# ---------------------------------------------------------------------
banner "SPDK"
if [ -n "${XIO_SPDK_DIR:-}" ]; then
  SPDK="$XIO_SPDK_DIR"
  [ -d "$SPDK/build/lib/pkgconfig" ] || die "$SPDK is not a built SPDK tree"
  echo "using $SPDK"
else
  SPDK="$WORK/spdk"
  sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    git build-essential pkg-config meson ninja-build nasm \
    python3-pyelftools python3-tabulate \
    libnuma-dev libaio-dev uuid-dev libssl-dev libcunit1-dev \
    libncurses-dev liburing-dev zlib1g-dev libelf-dev
  if [ ! -d "$SPDK/.git" ]; then
    git clone --quiet --depth 1 --branch "$XIO_SPDK_REF" \
      https://github.com/spdk/spdk.git "$SPDK"
    git -C "$SPDK" submodule update --quiet --init --depth 1
  fi
  (
    cd "$SPDK"
    ./configure --with-ublk --without-nvme-cuse \
      --disable-tests --disable-unit-tests --disable-examples \
      >"$LOG/spdk-configure.log" 2>&1
    make -j "$JOBS" >"$LOG/spdk-make.log" 2>&1
  ) || {
    tail -n 30 "$LOG/spdk-configure.log" "$LOG/spdk-make.log"
    die "SPDK build failed"
  }
fi
git -C "$SPDK" describe --tags --always 2>/dev/null || true

# ---------------------------------------------------------------------
banner "rocm-xio SPDK mode"
PKG_CONFIG_PATH="$SPDK/build/lib/pkgconfig" cmake -S "$SRC" -B "$BUILD" \
  -DCMAKE_BUILD_TYPE=Release \
  -DXIO_BUILD_SPDK=ON \
  -DBUILD_TESTING=OFF \
  -DGDA_BNXT=OFF \
  -DCMAKE_HIP_ARCHITECTURES="$XIO_HIP_ARCH" \
  >"$LOG/cmake.log" 2>&1 || {
  tail -n 30 "$LOG/cmake.log"
  die "configure failed"
}
cmake --build "$BUILD" --target xio-spdk-tgt xio-spdk-io -j "$JOBS" \
  >"$LOG/build.log" 2>&1 || {
  grep -E 'error|undefined' -A3 "$LOG/build.log" | head -n 40
  die "build failed"
}
ls -l "$BUILD/xio-spdk-tgt" "$BUILD/xio-spdk-io"

# ---------------------------------------------------------------------
banner "NVMe drive"
BDF="${XIO_SPDK_NVME_BDF:-}"
if [ -z "$BDF" ]; then
  for dev in /sys/bus/pci/devices/*; do
    [ "$(cat "$dev/class")" = "0x010802" ] || continue
    [ "$(cat "$dev/vendor"):$(cat "$dev/device")" = "$QEMU_NVME_ID" ] || continue
    busy=0
    for ns in "$dev"/nvme/nvme*/nvme*n*; do
      [ -e "$ns" ] || continue
      if [ -n "$(lsblk -no MOUNTPOINTS "/dev/$(basename "$ns")" | tr -d '[:space:]')" ] ||
        [ -n "$(ls "$ns/holders" 2>/dev/null)" ]; then
        busy=1
      fi
    done
    if [ "$busy" = 0 ]; then
      BDF="$(basename "$dev")"
      break
    fi
  done
fi
[ -n "$BDF" ] || die "no unused QEMU-emulated NVMe controller found"
ORIG_DRIVER="$(basename "$(readlink "/sys/bus/pci/devices/$BDF/driver" || echo nvme)")"
echo "taking $BDF (currently on $ORIG_DRIVER)"

sudo modprobe vfio-pci
sudo modprobe ublk_drv
# A qemu-tool guest has no IOMMU, so vfio needs its no-IOMMU mode.
if [ -e /sys/module/vfio/parameters/enable_unsafe_noiommu_mode ] &&
  [ ! -d /sys/kernel/iommu_groups/0 ]; then
  echo 1 | sudo tee /sys/module/vfio/parameters/enable_unsafe_noiommu_mode \
    >/dev/null
fi
rebind "$BDF" vfio-pci || die "could not bind $BDF to vfio-pci"
if [ "$(cat /proc/sys/vm/nr_hugepages)" -lt "$HUGEPAGES" ]; then
  echo "$HUGEPAGES" | sudo tee /proc/sys/vm/nr_hugepages >/dev/null
fi
grep HugePages_Total /proc/meminfo

# ---------------------------------------------------------------------
banner "target"
sudo rm -f "$SOCK"
# The log stays owned by the caller, who reads it below.
# shellcheck disable=SC2024
sudo "$BUILD/xio-spdk-tgt" -r "$SOCK" -s 256 -A "$BDF" >"$LOG/tgt.log" 2>&1 &
for _ in $(seq 30); do
  grep -q 'xio-spdk-tgt ready' "$LOG/tgt.log" && break
  sleep 1
done
grep -q 'xio-spdk-tgt ready' "$LOG/tgt.log" || die "target did not start"
TGT_PID="$(pgrep -n -f "^$BUILD/xio-spdk-tgt ")"
rpc bdev_nvme_attach_controller -b Xio0 -t PCIe -a "$BDF"
[ "$(xrpc xio_get_queues)" = "[]" ] || die "target starts with queues"

# ---------------------------------------------------------------------
banner "cpu engine: verified I/O at each PRP shape"
for bs in 4k 8k 64k 128k; do
  io --engine cpu --rw verify --bs "$bs" --size 32m --offset 1g | tee "$LOG/io.txt"
  expect_clean "$LOG/io.txt"
done

# ---------------------------------------------------------------------
banner "ublk disk and its alias"
rpc ublk_create_target
rpc ublk_start_disk Xio0n1 0 -q 2 -d 128
xrpc xio_ublk_alias '{"ublk_id": 0, "name": "ci"}'
[ -b /dev/xio-ci ] || die "/dev/xio-ci is not a block device"

MB=$((1024 * 1024))
SIZE=$((4 * MB))

banner "client queue writes, ublk reads"
OFF=$((2048 * MB))
io --engine cpu --rw verify --bs 64k --size "$SIZE" --offset "$OFF" | tee "$LOG/io.txt"
expect_clean "$LOG/io.txt"
sudo dd if=/dev/xio-ci of="$WORK/read.bin" bs=1M skip=$((OFF / MB)) count=4 \
  iflag=direct status=none
pattern check "$WORK/read.bin" "$OFF" "$SIZE" || die "ublk read back wrong data"

banner "ublk writes, client queue checks"
OFF=$((3072 * MB))
pattern gen "$WORK/write.bin" "$OFF" "$SIZE"
sudo dd if="$WORK/write.bin" of=/dev/xio-ci bs=1M seek=$((OFF / MB)) \
  oflag=direct status=none
io --engine cpu --rw check --bs 64k --size "$SIZE" --offset "$OFF" | tee "$LOG/io.txt"
expect_clean "$LOG/io.txt"

# ---------------------------------------------------------------------
banner "ublk and two client queues at once"
sudo fio --name=ublk --filename=/dev/xio-ci --direct=1 --ioengine=io_uring \
  --iodepth=16 --bs=4k --rw=randread --runtime=10 --time_based=1 \
  --output="$LOG/fio.txt" &
PIDS="$!"
io --engine cpu --rw randread --bs 4k --runtime 10 --size 1g >"$LOG/c1.txt" &
PIDS="$PIDS $!"
io --engine cpu --rw randread --bs 4k --runtime 10 --size 1g --seed 7 >"$LOG/c2.txt" &
PIDS="$PIDS $!"
sleep 4
xrpc xio_get_queues | tee "$LOG/queues.json"
[ "$(grep -c '"qid"' "$LOG/queues.json")" = 2 ] || die "expected two client queues"
# shellcheck disable=SC2086
wait $PIDS
grep -E 'read: IOPS|err=' "$LOG/fio.txt"
grep -q 'err= 0' "$LOG/fio.txt" || die "fio on the ublk disk failed"
cat "$LOG/c1.txt" "$LOG/c2.txt"
expect_clean "$LOG/c1.txt"
expect_clean "$LOG/c2.txt"

# ---------------------------------------------------------------------
banner "a killed client is reclaimed"
io --engine cpu --rw randread --bs 4k --runtime 60 --size 1g >/dev/null &
VICTIM=$!
sleep 3
[ "$(xrpc xio_get_queues)" != "[]" ] || die "client did not get a queue"
sudo pkill -9 -x xio-spdk-io
wait "$VICTIM" || true
sleep 3
[ "$(xrpc xio_get_queues)" = "[]" ] || die "queue of a killed client not reclaimed"
grep -c 'reclaiming' "$LOG/tgt.log"
io --engine cpu --rw verify --bs 4k --size 8m --offset 1g | tee "$LOG/io.txt"
expect_clean "$LOG/io.txt"

# ---------------------------------------------------------------------
if [ "$XIO_SPDK_TEST_GPU" = 1 ]; then
  # Needs, beyond what a stock qemu-tool fleet gives a guest: device code
  # built for the guest's GPU (XIO_HIP_ARCH), amdgpu bound, and a fleet in
  # which the GPU's doorbell store reaches the NVMe BAR; see
  # scripts/test/qemu-tool-peer-mmio.xml.
  banner "gpu engine"
  sudo env LD_LIBRARY_PATH=/opt/rocm/lib ROCXIO_ROCJITSU=1 \
    HSA_FORCE_FINE_GRAIN_PCIE=1 timeout -s KILL 300 \
    "$BUILD/xio-spdk-io" --socket "$SOCK" --bdev Xio0n1 --engine gpu \
    --rw verify --bs 4k --size 1m --offset 3500m --depth 4 | tee "$LOG/io.txt"
  expect_clean "$LOG/io.txt"
fi

# ---------------------------------------------------------------------
banner "target log and shutdown"
if grep -q 'ERROR' "$LOG/tgt.log"; then
  grep 'ERROR' "$LOG/tgt.log" | head -n 10
  die "the target logged errors"
fi
sudo kill -INT "$TGT_PID"
for _ in $(seq 30); do
  sudo kill -0 "$TGT_PID" 2>/dev/null || break
  sleep 1
done
sudo kill -0 "$TGT_PID" 2>/dev/null && die "target did not shut down"
TGT_PID=""
[ ! -e /dev/xio-ci ] || die "alias left behind after shutdown"

banner "PASS"
