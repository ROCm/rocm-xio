#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Import the root file system of a published qemu-tool guest image as a
# Docker image, which is what `xio-micro base --guest-image` reads the guest
# kernel and its GPU modules from. It can also serve as the toolchain, since
# the guest carries the ROCm it was built with.
#
#   tests/micro/import-guest-image.sh [-r OCI_REF] [-t DOCKER_TAG] [-w DIR]
#
# The guest image is a qcow2 published as an OCI artifact. This pulls it
# with oras, converts it to a raw file with qemu-img in a privileged
# container of the QEMU image, attaches that to a loop device read-only
# and streams the root partition into `docker import`. The host needs
# Docker, oras and zstd. While it runs it needs room under DIR for the
# qcow2 and then for the raw file made from it, which is the size of the
# guest's disk; it removes both and leaves the Docker image, of about
# 8 GB.
#
# Run it once per guest image: `xio-micro base` then takes what it needs
# (about 60 MB) and the Docker image can be removed if another toolchain
# is used.

set -euo pipefail

# The guest and the QEMU image are the ones xio-micro is pinned to; the
# tag of the Docker image is the guest's date.
HERE=$(cd "$(dirname "$0")" && pwd)
IMAGES=$("$HERE/xio-micro" images)
REF=$(sed -n 's/^guest=//p' <<<"$IMAGES")
QEMU_IMAGE=$(sed -n 's/^qemu=//p' <<<"$IMAGES")
if [ -z "$REF" ] || [ -z "$QEMU_IMAGE" ]; then
  echo "error: xio-micro images names no guest or no qemu image" >&2
  exit 1
fi
TAG=${REF##*:}
TAG=xio-micro-guest:${TAG%%.*}
WORK=${TMPDIR:-/tmp}/xio-micro-import

while getopts "r:t:w:h" opt; do
  case "$opt" in
    r) REF=$OPTARG ;;
    t) TAG=$OPTARG ;;
    w) WORK=$OPTARG ;;
    *)
      sed -n '5,24p' "$0"
      exit 2
      ;;
  esac
done

for tool in oras zstd; do
  command -v "$tool" >/dev/null || {
    echo "error: $tool is not installed" >&2
    exit 1
  }
done

# A directory of this run's own: whatever an earlier pull left in WORK is
# not mistaken for this one's, and all of it goes when the script ends,
# however it ends.
mkdir -p "$WORK"
RUN=$(mktemp -d "$WORK/import.XXXXXX")
# Until the import is known to be whole it has a name nothing else uses.
PARTIAL=xio-micro-import:partial-$$
cleanup() {
  rm -rf "$RUN"
  docker rmi "$PARTIAL" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "Pulling $REF"
oras pull "$REF" -o "$RUN" >/dev/null
set -- "$RUN"/*.qcow2.zst
if [ $# != 1 ] || [ ! -f "$1" ]; then
  echo "error: $REF does not hold exactly one .qcow2.zst" >&2
  exit 1
fi
zstd -d -f -T0 -q "$1" -o "$RUN/guest.qcow2"
rm -f "$1"

echo "Importing the root file system as $TAG"
# Partition 1 is the root of an Ubuntu cloud image and partition 13 its
# /boot. Converted to a raw file first: a loop device needs no kernel
# module the host may not have, where qemu-nbd needs nbd.
docker run --rm --privileged --entrypoint bash \
  -e PATH=/opt/qemu/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  -v "$RUN:/g" -v /dev:/dev "$QEMU_IMAGE" -euc '
    qemu-img convert -O raw /g/guest.qcow2 /g/guest.raw
    rm -f /g/guest.qcow2
    loop=$(losetup -f --show -P -r /g/guest.raw)
    trap "umount /mnt/r/boot /mnt/r 2>/dev/null; losetup -d $loop" EXIT
    mkdir -p /mnt/r
    mount -t ext4 -o ro,noload "${loop}p1" /mnt/r
    mount -t ext4 -o ro,noload "${loop}p13" /mnt/r/boot || true
    tar -C /mnt/r --numeric-owner -cf - .
  ' | docker import - "$PARTIAL" >/dev/null

# pipefail has stopped the script by now if the container failed part way
# through the tar; only a whole import gets the name that was asked for.
docker run --rm "$PARTIAL" sh -c \
  'echo "kernel: $(ls /lib/modules)"; ls -d /opt/rocm* 2>/dev/null'
docker tag "$PARTIAL" "$TAG"
echo "Done: $TAG"
