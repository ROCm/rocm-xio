#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# test-nvme-ep-bad-config.sh
#
# nvme-ep refuses a configuration it cannot run, and says why. Each case is
# an xio-tester invocation that has to fail with a given message before any
# queue is created: a run that succeeds, or fails for another reason, fails
# the test. No I/O is done. What the command line parser refuses by itself
# (a missing --controller, an --access-pattern or --kv-op that is not one of
# the choices) is not here.
#
# Environment variables:
#   XIO_TESTER          xio-tester binary (default: ./build/xio-tester)
#   ROCXIO_NVME_DEVICE  NVMe namespace or controller (or NVME_DEVICE)
#
# Exits 77 (skip) without a device, root or the binary.

set -u

XIO_TESTER="${XIO_TESTER:-./build/xio-tester}"
DEVICE="${ROCXIO_NVME_DEVICE:-${NVME_DEVICE:-}}"

if [ -z "$DEVICE" ]; then
    echo "SKIP: ROCXIO_NVME_DEVICE not set"
    exit 77
fi
if [ ! -e "$DEVICE" ]; then
    echo "SKIP: NVMe device $DEVICE not found"
    exit 77
fi
if [ "$EUID" -ne 0 ]; then
    echo "SKIP: requires root (run with sudo)"
    exit 77
fi
if [ ! -f "$XIO_TESTER" ]; then
    echo "SKIP: xio-tester not found at $XIO_TESTER"
    exit 77
fi

# A namespace's controller, as run-nvme-smoke-test.sh resolves it.
node="$(basename "$(readlink -f "$DEVICE")")"
if [[ "$node" =~ ^nvme[0-9]+n[0-9]+$ ]]; then
    CONTROLLER="/dev/$(basename "$(readlink -f \
        "/sys/class/block/$node/device")")"
else
    CONTROLLER="/dev/$node"
fi

failures=0
out="$(mktemp)"
trap 'rm -f "$out"' EXIT

# rejects MESSAGE ARGS...: xio-tester nvme-ep ARGS has to fail and say
# MESSAGE.
rejects() {
    local message="$1"
    shift
    if timeout 60 "$XIO_TESTER" nvme-ep "$@" > "$out" 2>&1; then
        echo "FAIL: accepted: nvme-ep $*"
        failures=$((failures + 1))
    elif ! grep -q -F -- "$message" "$out"; then
        echo "FAIL: nvme-ep $* did not say: $message"
        tail -n 5 "$out"
        failures=$((failures + 1))
    else
        echo "ok: $message"
    fi
}

ctrl=(--controller "$CONTROLLER")

rejects "Failed to resolve NVMe device path" \
    --controller /dev/nvme-no-such-device --read-io 1
rejects "At least one of --read-io or --write-io" "${ctrl[@]}"
rejects "--infinite requires exactly one of --read-io" \
    "${ctrl[@]}" --infinite --read-io 1 --write-io 1
rejects "--verify requires --write-io" "${ctrl[@]}" --verify --read-io 4
rejects "--verify requires --read-io (nothing to verify" \
    "${ctrl[@]}" --verify --write-io 4
rejects "--verify requires --read-io <= --write-io" \
    "${ctrl[@]}" --verify --read-io 8 --write-io 4
rejects "--verify requires --batch-size 1" \
    "${ctrl[@]}" --verify --read-io 4 --write-io 4 --batch-size 4
rejects "--verify is incompatible with --infinite" \
    "${ctrl[@]}" --verify --infinite --kv-op retrieve --key k --read-io 1
rejects "--verify in KV mode requires --kv-op retrieve" \
    "${ctrl[@]}" --verify --kv-op store --key k --write-io 1 --read-io 1
rejects "KV mode requires --key or --keys" \
    "${ctrl[@]}" --kv-op store --write-io 1
rejects "--key must be 1..16 bytes for KV mode" \
    "${ctrl[@]}" --kv-op store --key 0123456789abcdefX --write-io 1
rejects "--keys (multiple) requires --batch-size > 1" \
    "${ctrl[@]}" --kv-op store --keys a b --write-io 2 --batch-size 1
rejects "--kv-op store requires --write-io > 0" \
    "${ctrl[@]}" --kv-op store --key k --read-io 1
rejects "--kv-op retrieve requires --read-io > 0" \
    "${ctrl[@]}" --kv-op retrieve --key k --write-io 1
rejects "--kv-op exec requires --key" \
    "${ctrl[@]}" --kv-op exec --write-io 1
rejects "--kv-op exec does not support --batch-size > 1" \
    "${ctrl[@]}" --kv-op exec --key k --write-io 1 --batch-size 4
rejects "--kv-op exec requires --write-io > 0" \
    "${ctrl[@]}" --kv-op exec --key k --read-io 1

if [ "$failures" -ne 0 ]; then
    echo "$failures case(s) failed"
    exit 1
fi
echo "PASS"
