#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# vm-guest-test-common.sh
#
# Shared setup functions for vm-guest-test-kv.sh and vm-guest-test-nvme.sh.
# Source this file; do not execute it directly.
#
# Functions provided:
#   banner MESSAGE         Print a visible section header.
#   gpu_bringup            Load amdgpu and wait for a KFD agent.
#   nvme_ctrl_matching F P Print the first /dev/nvmeN whose sysfs attribute
#                          F (serial, model) contains P.
#   find_rocm              Set ROCM_PATH and update PATH.
#   build_xio_tester       cmake configure + build xio-tester.
#   load_kernel_module     Install udev rules and insmod rocm-xio.ko.
#   write_coverage         With XIO_COVERAGE=1, what build_xio_tester has
#                          the script run when it ends.
#
# Environment variables consumed (with defaults):
#   SRC_DIR       rocm-xio source tree   (default: ~/rocm-xio)
#   BUILD_DIR     cmake build directory  (default: $SRC_DIR/build)
#   OFFLOAD_ARCH  GPU offload arch       (default: gfx1250)
#   SKIP_GPU      Set to 1 to skip GPU bring-up  (default: 0)
#   XIO_COVERAGE  Set to 1 to measure line coverage. Host code is built
#                 with -DXIO_USE_CODE_COVERAGE=ON and device code with a
#                 line table, and when the script ends, however it ends,
#                 $BUILD_DIR/coverage holds:
#                   host.lcov, host.txt  the host lines that ran, from
#                       scripts/test/coverage-gcov.py
#                   device/<program>     the device code of each program
#                       that was built, for tests/micro/rocjitsu/
#                       gpu-line-cov.py to look up what the rocjitsu
#                       serving the GPU recorded
#                   source-dir           $SRC_DIR, which the paths in a
#                       line table of that device code start with
#                 (default: 0)
#   XIO_KERNEL_HEADERS_DIR  Kernel tree to take the NVMe headers from, for a
#                 guest with no route to GitHub, e.g.
#                 /lib/modules/$(uname -r)/build  (default: download them)

banner() {
    echo ""
    echo "=== $* ==="
}

# A qemu-tool xio guest has several NVMe controllers (QEMU's own drive, the
# SPDK KV controller), and their /dev/nvmeN order is not fixed.
nvme_ctrl_matching() {
    local field="$1" pattern="$2" ctrl
    for ctrl in /sys/class/nvme/nvme[0-9]*; do
        [ -r "${ctrl}/${field}" ] || continue
        if grep -q -- "${pattern}" "${ctrl}/${field}"; then
            echo "/dev/$(basename "${ctrl}")"
            return 0
        fi
    done
    return 1
}

gpu_bringup() {
    if [ "${SKIP_GPU}" = "1" ]; then
        banner "GPU bring-up skipped (SKIP_GPU=1)"
        return 0
    fi

    # Signal rocjitsu emulated GPU to all xio-common helpers so they use
    # posix_memalign instead of hipHostMalloc (which triggers WARN_ON).
    export ROCXIO_ROCJITSU=1

    # qemu-tool-action's gpu input may already have staged the firmware and
    # loaded amdgpu; probing again would reload it under a live KFD.
    if [ -d /sys/class/kfd/kfd/topology/nodes/1 ]; then
        banner "amdgpu already bound to the rocjitsu emulated device"
    else
        banner "Loading amdgpu against the rocjitsu emulated device"
        sudo /usr/local/bin/amdgpu-probe
    fi

    banner "Waiting for a KFD agent to appear"
    for _ in $(seq 1 60); do
        if [ -d /sys/class/kfd/kfd/topology/nodes/1 ]; then
            break
        fi
        sleep 5
    done
    if [ ! -d /sys/class/kfd/kfd/topology/nodes/1 ]; then
        echo "ERROR: no KFD agent after amdgpu load" >&2
        sudo dmesg | tail -100 >&2
        return 1
    fi

    banner "KFD agent"
    for node in /sys/class/kfd/kfd/topology/nodes/[1-9]*; do
        [ -r "${node}/properties" ] || continue
        echo "${node}:"
        grep -E '^(gfx_target_version|simd_count|vendor_id|device_id) ' \
            "${node}/properties" || true
    done
    # Skip rocminfo on rocjitsu: it triggers amdgpu_vm_make_compute WARN_ON
    # which corrupts the guest page cache and causes all subsequent test
    # invocations to segfault in libhsa/libdrm/libc.
    if command -v rocminfo > /dev/null && \
       [ "$(cat /sys/module/amdgpu/parameters/emu_mode 2>/dev/null || echo 0)" = "0" ]; then
        rocminfo | grep -E 'Name:|gfx' || true
    fi
}

find_rocm() {
    roots=()
    for d in /opt/rocm /opt/rocm-*; do
        [ -d "${d}" ] && roots+=("${d}")
    done
    if [ "${#roots[@]}" -eq 0 ]; then
        echo "ERROR: no /opt/rocm* directory in the guest at all." >&2
        return 1
    fi

    if [ -z "${ROCM_PATH:-}" ]; then
        hip_lang=$(find "${roots[@]}" -maxdepth 5 \
                       -type d -name hip-lang -path '*/cmake/*' 2>/dev/null |
                       head -1 || true)
        if [ -n "${hip_lang}" ]; then
            ROCM_PATH=$(dirname "$(dirname "$(dirname "${hip_lang}")")")
        else
            hipcc=$(find "${roots[@]}" -maxdepth 4 \
                        -type f \( -name hipcc -o -name amdclang++ \) 2>/dev/null |
                        head -1 || true)
            if [ -n "${hipcc}" ]; then
                ROCM_PATH=$(dirname "$(dirname "${hipcc}")")
            fi
        fi
    fi
    if [ -z "${ROCM_PATH:-}" ]; then
        echo "ERROR: no HIP toolchain under ${roots[*]}." >&2
        return 1
    fi
    echo "Using ROCM_PATH=${ROCM_PATH}"
    export ROCM_PATH
    export PATH="${ROCM_PATH}/bin:${PATH}"
}

build_xio_tester() {
    # Patch amdgpu DKMS source to suppress WARN_ONs that corrupt the guest
    # page cache on rocjitsu emulated GPU.  Must run before loading amdgpu.
    if ls /usr/src/amdgpu-* > /dev/null 2>&1; then
        banner "Patching amdgpu DKMS for rocjitsu compatibility"
        "${SRC_DIR}/scripts/test/patch-amdgpu-rocjitsu.sh" || \
            echo "WARNING: amdgpu patch failed; WARN_ONs may corrupt page cache" >&2
    fi

    banner "Configuring rocm-xio"

    HIP_CXX=""
    for c in "${ROCM_PATH}/bin/amdclang++" "${ROCM_PATH}/bin/hipcc" \
             "${ROCM_PATH}/llvm/bin/clang++"; do
        [ -x "${c}" ] && HIP_CXX="${c}" && break
    done
    if [ -n "${HIP_CXX}" ]; then
        echo "Using HIP compiler: ${HIP_CXX}"
    else
        echo "WARNING: no amdclang++/hipcc found under ${ROCM_PATH}" >&2
    fi

    # With XIO_COVERAGE=1, ROCm's clang++ compiles the C++ sources too,
    # because llvm-cov does not read the counts g++ writes. The line table
    # of device code changes no instruction and is a small part of full
    # debug info.
    local coverage_flags=()
    if [ "${XIO_COVERAGE:-0}" = "1" ]; then
        coverage_flags=(
            -DXIO_USE_CODE_COVERAGE=ON
            "-DCMAKE_CXX_COMPILER=${ROCM_PATH}/llvm/bin/clang++"
            "-DCMAKE_HIP_FLAGS=-Xarch_device -gline-tables-only")
        trap write_coverage EXIT
    fi

    # Release (not RelWithDebInfo): debug info inflates the HIP device-code
    # link step beyond 7 GiB, causing ld.lld to abort on standard GitHub
    # runners.  Optimisation level is unchanged (-O2/-O3), so GPU dispatch
    # still completes on the rocjitsu emulated target.
    # CMAKE_EXTRA_FLAGS may be set by the caller to pass additional -D flags.
    cmake -S "${SRC_DIR}" -B "${BUILD_DIR}" \
        ${HIP_CXX:+-DCMAKE_HIP_COMPILER="${HIP_CXX}"} \
        -DCMAKE_BUILD_TYPE=Release \
        -DOFFLOAD_ARCH="${OFFLOAD_ARCH}" \
        -DROCM_PATH="${ROCM_PATH}" \
        -DCMAKE_PREFIX_PATH="${ROCM_PATH}" \
        -DBUILD_TESTING=ON \
        ${XIO_KERNEL_HEADERS_DIR:+-DXIO_KERNEL_HEADERS_DIR="${XIO_KERNEL_HEADERS_DIR}"} \
        "${coverage_flags[@]}" \
        ${CMAKE_EXTRA_FLAGS:-}

    banner "Building rocm-xio (xio-tester only)"
    # Cap at 2 parallel jobs: the HIP device-code link step (ld.lld + clang
    # offload bundler) consumes ~3-4 GiB per job and OOMs the 8 GiB VM with
    # nproc=4.
    local build_jobs
    build_jobs=$(( $(nproc) > 2 ? 2 : $(nproc) ))
    cmake --build "${BUILD_DIR}" --target xio-tester --parallel "${build_jobs}"
}

# What a coverage build ran, for the workflow to take out of the guest. It
# is an EXIT trap, so that a run whose tests fail leaves it too, and it
# does not change how the script ends.
write_coverage() {
    banner "Writing the coverage of what ran"
    local out="${BUILD_DIR}/coverage" bin
    mkdir -p "${out}/device"
    python3 "${SRC_DIR}/scripts/test/coverage-gcov.py" \
        --build "${BUILD_DIR}" --root "${SRC_DIR}" \
        --lcov "${out}/host.lcov" --table "${out}/host.txt" ||
        echo "WARNING: no host coverage was written" >&2
    # Of each program with device code in it, only that: the rest of a
    # program is of no use outside the guest.
    while IFS= read -r -d '' bin; do
        grep -q __CLANG_OFFLOAD_BUNDLE__ "${bin}" || continue
        python3 "${SRC_DIR}/tests/micro/rocjitsu/gpu-line-cov.py" \
            --extract "${bin}" "${out}/device/$(basename "${bin}")" ||
            echo "WARNING: no device code taken from ${bin}" >&2
    done < <(find "${BUILD_DIR}" -type f -executable \
        -not -path '*/CMakeFiles/*' -not -path '*/_deps/*' \
        -not -path "${out}/*" -print0)
    realpath "${SRC_DIR}" > "${out}/source-dir"
    ls -l "${out}" "${out}/device" || true
}

load_kernel_module() {
    banner "Installing rocm-xio udev rules"
    sudo "${SRC_DIR}/udev/setup-udev-rules.sh" --install

    banner "Building and loading the rocm-xio kernel module"
    # A BTF-enabled guest kernel runs pahole on every module it builds; the
    # qemu-tool guest image does not ship it, so leave BTF out instead.
    local btf=()
    if ! command -v pahole > /dev/null; then
        echo "pahole not found; building rocm-xio.ko without BTF"
        btf=(CONFIG_DEBUG_INFO_BTF_MODULES=)
    fi
    make -C "${SRC_DIR}/kernel/rocm-xio" "${btf[@]}"
    sudo rmmod rocm_xio 2>/dev/null || true
    sudo insmod "${SRC_DIR}/kernel/rocm-xio/rocm-xio.ko"
    grep -q '^rocm_xio ' /proc/modules || {
        echo "ERROR: rocm-xio module did not load" >&2
        sudo dmesg | tail -50 >&2
        return 1
    }
}
