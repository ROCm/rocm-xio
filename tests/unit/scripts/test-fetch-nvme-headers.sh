#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Unit checks for scripts/build/fetch-nvme-headers.sh. Nothing is downloaded:
# the kernel tree is synthetic, and curl and sleep are stubs on PATH.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
FETCH="${REPO_ROOT}/scripts/build/fetch-nvme-headers.sh"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

TREE="${TMPDIR}/tree"
BIN="${TMPDIR}/bin"
LOG="${TMPDIR}/log"
mkdir -p "${TREE}/include/linux" "${TREE}/include/uapi/linux" "${BIN}"

NVME_H="struct nvme_common_command { __u8 opcode; };"
NVME_IOCTL_H="struct nvme_passthru_cmd { __u8 opcode; };"
echo "${NVME_H}" > "${TREE}/include/linux/nvme.h"
echo "${NVME_IOCTL_H}" > "${TREE}/include/uapi/linux/nvme_ioctl.h"

fail() {
    echo "FAIL: $*" >&2
    [ ! -f "${LOG}" ] || sed 's/^/    /' "${LOG}" >&2
    exit 1
}

# A run leaves two headers or nothing at all, and never a temporary file.
expect_headers() {
    local out="$1"
    [ "$(cat "${out}/linux-nvme.h")" = "${NVME_H}" ] ||
        fail "$2: linux-nvme.h is not the header"
    [ "$(cat "${out}/linux-nvme_ioctl.h")" = "${NVME_IOCTL_H}" ] ||
        fail "$2: linux-nvme_ioctl.h is not the header"
    [ "$(find "${out}" -type f | wc -l)" -eq 2 ] ||
        fail "$2: files other than the two headers were left"
}

expect_nothing() {
    local out="$1"
    [ -z "$(find "${out}" -type f 2>/dev/null)" ] ||
        fail "$2: a failed run left $(find "${out}" -type f | tr '\n' ' ')"
}

# --- A kernel tree: copied, nothing downloaded -------------------------------

cat > "${BIN}/curl" <<'EOF'
#!/bin/bash
echo "curl must not run when a kernel tree is given" >&2
exit 99
EOF
cat > "${BIN}/sleep" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "${BIN}/curl" "${BIN}/sleep"
export PATH="${BIN}:${PATH}"

OUT="${TMPDIR}/out-tree"
"${FETCH}" "${OUT}" "${TREE}" > "${LOG}" 2>&1 || fail "kernel tree: exit $?"
expect_headers "${OUT}" "kernel tree"

OUT="${TMPDIR}/out-missing"
if "${FETCH}" "${OUT}" "${TMPDIR}/no-such-tree" > "${LOG}" 2>&1; then
    fail "missing tree: the script succeeded"
fi
grep -q "not found" "${LOG}" || fail "missing tree: no 'not found' message"
expect_nothing "${OUT}" "missing tree"

# A file of the right name that is not the header.
BAD="${TMPDIR}/bad-tree"
mkdir -p "${BAD}/include/linux" "${BAD}/include/uapi/linux"
echo "<html>429 Too Many Requests</html>" > "${BAD}/include/linux/nvme.h"
echo "${NVME_IOCTL_H}" > "${BAD}/include/uapi/linux/nvme_ioctl.h"
OUT="${TMPDIR}/out-bad"
if "${FETCH}" "${OUT}" "${BAD}" > "${LOG}" 2>&1; then
    fail "bad tree: the script succeeded"
fi
expect_nothing "${OUT}" "bad tree"

# --- No kernel tree: downloaded ----------------------------------------------

# curl -sSfL URL -o FILE; the stub answers from ${CURL_MODE}.
cat > "${BIN}/curl" <<'EOF'
#!/bin/bash
url="" out=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift ;;
        -*) ;;
        *) url="$1" ;;
    esac
    shift
done
echo "$url" >> "${CURL_LOG}"
case "${CURL_MODE}" in
    ok)
        case "$url" in
            */v6.11/include/linux/nvme.h)
                echo "struct nvme_common_command { __u8 opcode; };" > "$out" ;;
            */v6.11/include/uapi/linux/nvme_ioctl.h)
                echo "struct nvme_passthru_cmd { __u8 opcode; };" > "$out" ;;
            *) exit 22 ;;
        esac ;;
    error-page)
        echo "<html>429 Too Many Requests</html>" > "$out" ;;
    refused)
        echo "curl: (60) SSL certificate problem" >&2
        exit 60 ;;
esac
EOF
export CURL_LOG="${TMPDIR}/curl.log"

OUT="${TMPDIR}/out-download"
CURL_MODE=ok "${FETCH}" "${OUT}" > "${LOG}" 2>&1 || fail "download: exit $?"
expect_headers "${OUT}" "download"
[ "$(wc -l < "${CURL_LOG}")" -eq 2 ] || fail "download: expected two requests"

# A server that answers with an error page and a success status.
for mode in error-page refused; do
    : > "${CURL_LOG}"
    OUT="${TMPDIR}/out-${mode}"
    if CURL_MODE="${mode}" "${FETCH}" "${OUT}" > "${LOG}" 2>&1; then
        fail "${mode}: the script succeeded"
    fi
    expect_nothing "${OUT}" "${mode}"
    [ "$(wc -l < "${CURL_LOG}")" -eq 5 ] ||
        fail "${mode}: expected five attempts at the first header"
    grep -q "XIO_KERNEL_HEADERS_DIR" "${LOG}" ||
        fail "${mode}: the error does not name XIO_KERNEL_HEADERS_DIR"
done

echo "PASS"
