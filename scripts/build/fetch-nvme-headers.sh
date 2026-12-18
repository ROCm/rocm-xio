#!/bin/bash
# Get the two Linux NVMe headers the nvme-ep definitions are generated from.
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
# SPDX-License-Identifier: MIT
#
# Usage: fetch-nvme-headers.sh <output_directory> [<kernel_tree>]
#
# Without <kernel_tree> the headers are downloaded from the Linux repository
# at a pinned tag, so every build generates the same definitions.
#
# With <kernel_tree> nothing is downloaded: the headers are copied from that
# tree, which is a kernel source tree or an installed headers tree such as
# /lib/modules/$(uname -r)/build. Use it where the build has no network.

set -euo pipefail

KERNEL_TAG="v6.11"
KERNEL_REPO="https://raw.githubusercontent.com/torvalds/linux/${KERNEL_TAG}"
ATTEMPTS=5

OUTPUT_DIR="${1:-}"
KERNEL_TREE="${2:-}"

if [ -z "$OUTPUT_DIR" ]; then
    echo "Usage: $0 <output_directory> [<kernel_tree>]"
    exit 1
fi

mkdir -p "$OUTPUT_DIR"

# The file being written, removed if the script stops before installing it.
TMP_FILE=""
trap '[ -z "$TMP_FILE" ] || rm -f "$TMP_FILE"' EXIT

# The header, and a definition every version of it has. A file without the
# definition is not the header: an HTTP error page, or a download cut short.
NVME_H="include/linux/nvme.h"
NVME_H_OUT="${OUTPUT_DIR}/linux-nvme.h"
NVME_H_HAS="struct nvme_common_command"
NVME_IOCTL_H="include/uapi/linux/nvme_ioctl.h"
NVME_IOCTL_H_OUT="${OUTPUT_DIR}/linux-nvme_ioctl.h"
NVME_IOCTL_H_HAS="struct nvme_passthru_cmd"

is_header() {
    [ -s "$1" ] && grep -q -- "$2" "$1"
}

# install_header <checked file> <destination>: the destination only ever
# holds a checked header, so a failed run leaves nothing for CMake to reuse.
install_header() {
    chmod 0644 "$1"
    mv -f "$1" "$2"
    TMP_FILE=""
}

copy_header() {
    local path="$1" dest="$2" has="$3" src
    src="${KERNEL_TREE%/}/${path}"
    echo "  - Copying ${src}..."
    if [ ! -f "$src" ]; then
        echo "ERROR: ${src} not found." >&2
        echo "       ${KERNEL_TREE} must be a kernel source tree or an" >&2
        echo "       installed headers tree holding ${path}." >&2
        return 1
    fi
    if ! is_header "$src" "$has"; then
        echo "ERROR: ${src} has no '${has}'; it is not ${path}." >&2
        return 1
    fi
    TMP_FILE="$(mktemp "${dest}.XXXXXX")"
    cp "$src" "$TMP_FILE"
    install_header "$TMP_FILE" "$dest"
}

download_header() {
    local path="$1" dest="$2" has="$3" attempt
    echo "  - Downloading ${path}..."
    TMP_FILE="$(mktemp "${dest}.XXXXXX")"
    for attempt in $(seq 1 "$ATTEMPTS"); do
        if curl -sSfL "${KERNEL_REPO}/${path}" -o "$TMP_FILE" &&
           is_header "$TMP_FILE" "$has"; then
            install_header "$TMP_FILE" "$dest"
            return 0
        fi
        if [ "$attempt" -lt "$ATTEMPTS" ]; then
            echo "  Attempt $attempt failed, retrying in $((attempt * 10))s..."
            sleep "$((attempt * 10))"
        fi
    done
    echo "ERROR: could not download ${path} from ${KERNEL_REPO}." >&2
    echo "       To build without the network, take the headers from a" >&2
    echo "       kernel tree on this machine, for example:" >&2
    echo "         cmake -DXIO_KERNEL_HEADERS_DIR=/lib/modules/\$(uname -r)/build ..." >&2
    return 1
}

if [ -n "$KERNEL_TREE" ]; then
    echo "Taking NVMe headers from ${KERNEL_TREE}..."
    copy_header "$NVME_H" "$NVME_H_OUT" "$NVME_H_HAS"
    copy_header "$NVME_IOCTL_H" "$NVME_IOCTL_H_OUT" "$NVME_IOCTL_H_HAS"
else
    echo "Fetching NVMe headers from Linux ${KERNEL_TAG}..."
    download_header "$NVME_H" "$NVME_H_OUT" "$NVME_H_HAS"
    download_header "$NVME_IOCTL_H" "$NVME_IOCTL_H_OUT" "$NVME_IOCTL_H_HAS"
fi

echo "NVMe headers are in ${OUTPUT_DIR}/"
echo "  - linux-nvme.h (main NVMe definitions)"
echo "  - linux-nvme_ioctl.h (ioctl structures)"
