# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# The toolchain the micro tests compile in: hipcc for gfx1250, the HIP
# runtime the test binaries load, llvm-cov, and Python for the tool that
# makes line coverage of device code. About 0.9 GB, where the vendor's dev
# image is 9.5 GB, because the tests need a compiler and a runtime and none
# of the maths libraries. See README.md in this directory for why it is
# here rather than pulled.
#
#   docker build -t xio-micro-toolchain:local tests/micro/toolchain
#   tests/micro/xio-micro all --toolchain xio-micro-toolchain:local ...

ARG BASE_IMAGE=ubuntu:26.04

# ---------------------------------------------------------------------
# Take the packages apart in a stage of their own, so the apt lists, the
# keyring and the downloaded archives stay out of the published layers.
FROM ${BASE_IMAGE} AS sdk
ENV DEBIAN_FRONTEND=noninteractive

# The ROCm this image carries. Moving it is an edit here and a run of
# the micro tests; nothing else in the repository names it.
ARG ROCM_VERSION=10.2
ARG ROCM_PKG_VERSION=10.2.0-2

# The archive path carries the distribution, so it is read from the base
# image rather than written twice.
RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates curl gnupg && \
    mkdir -p /etc/apt/keyrings && \
    curl -fsSL https://stable.repo.amd.com/rocm/gpg/packages.gpg | \
      gpg --dearmor -o /etc/apt/keyrings/amdrocm.gpg && \
    . /etc/os-release && \
    printf 'Types: deb\nURIs: https://stable.repo.amd.com/rocm/core/packages/ubuntu%s\nSuites: stable\nComponents: main\nArchitectures: amd64\nSigned-By: /etc/apt/keyrings/amdrocm.gpg\n' \
      "$(echo "$VERSION_ID" | tr -d .)" \
      > /etc/apt/sources.list.d/rocm.sources && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
      amdrocm-llvm${ROCM_VERSION}=${ROCM_PKG_VERSION} \
      amdrocm-runtime${ROCM_VERSION}=${ROCM_PKG_VERSION} \
      amdrocm-base${ROCM_VERSION}=${ROCM_PKG_VERSION} \
      amdrocm-sysdeps${ROCM_VERSION}=${ROCM_PKG_VERSION}

# apt-get download writes to the working directory.
WORKDIR /tmp
RUN apt-get download amdrocm-runtime-dev${ROCM_VERSION}=${ROCM_PKG_VERSION} && \
    dpkg-deb -x amdrocm-runtime-dev${ROCM_VERSION}_*.deb / && \
    rm -f /tmp/*.deb

# The HIP headers are unpacked rather than installed: the package that
# would pull them in depends on amdrocm-llvm-dev, a 151 MB archive that
# unpacks to 2 GB of static LLVM, MLIR and flang libraries hipcc never
# reads. dpkg therefore does not know about these headers; the record
# below is what says they are there.
#
# What is deleted after it is the rest of the compiler's front ends and
# tools. Removing them is worth about 130 MB and costs nothing the tests
# use; libclang_rt.profile stays, since --coverage links against it.
RUN set -eux; \
    R=/opt/rocm/core-${ROCM_VERSION}; L=$R/lib/llvm; \
    dpkg-query -W -f='${Package} ${Version}\n' 'amdrocm-*' > $R/.info/packages; \
    echo "amdrocm-runtime-dev${ROCM_VERSION} ${ROCM_PKG_VERSION} (unpacked)" \
      >> $R/.info/packages; \
    cd $L/bin; \
    rm -f flang* amdflang bbc tco fir-* f18-* mlir-* clang-tidy \
      run-clang-tidy clang-doc clang-query clang-move clang-include-* \
      clang-apply-replacements clang-change-namespace clang-reorder-fields \
      find-all-symbols modularize pp-trace *tblgen* wasm-ld ld64.lld \
      lld-link yaml-bench llvm-omp-kernel-replay clang-cl* clang-dxc \
      amdclang-cl llvm-lib llvm-dlltool; \
    cd $L/lib; \
    rm -f libMLIR* libmlir_* libclang.so*; \
    rm -rf clang/*/finclude

# ---------------------------------------------------------------------
FROM ${BASE_IMAGE}
ENV DEBIAN_FRONTEND=noninteractive
ARG ROCM_VERSION=10.2

# The C++ standard library the test binaries link against, and Python for
# rocjitsu/gpu-line-cov.py, which the report step runs here, beside the
# llvm-dwarfdump it reads a kernel's line table with.
RUN apt-get update && \
    apt-get install -y --no-install-recommends libstdc++-14-dev python3 && \
    rm -rf /var/lib/apt/lists/*

COPY --from=sdk /opt/rocm /opt/rocm

# The package that would make these links pulls in every maths library,
# so they are made by hand. /opt/rocm is the path xio-micro's --rocm
# defaults to.
RUN set -eux; cd /opt/rocm; \
    for d in bin lib include llvm amdgcn libexec share; do \
      ln -s core-${ROCM_VERSION}/$d $d; \
    done

ENV ROCM_PATH=/opt/rocm \
    PATH=/opt/rocm/bin:/opt/rocm/llvm/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Assert the image does what it is for, in the image it ships as: a
# device-code compile and link for gfx1250 with the host instrumented
# for coverage, every runtime library resolving, and the coverage tools
# present. A successful build elsewhere does not prove any of it.
RUN set -eux; cd /tmp; \
    printf '%s\n' \
      '#include <hip/hip_runtime.h>' \
      '__global__ void k(int* p) { p[threadIdx.x] = threadIdx.x; }' \
      'int main() {' \
      '  int n = 0;' \
      '  return hipGetDeviceCount(&n) == hipSuccess ? 0 : 0;' \
      '}' > hello.hip; \
    hipcc --offload-arch=gfx1250 -O2 -std=c++17 \
      -Xarch_host -fprofile-instr-generate -Xarch_host -fcoverage-mapping \
      -Xarch_device -gline-tables-only -o hello hello.hip -lpthread; \
    LD_LIBRARY_PATH=/opt/rocm/lib ldd hello /opt/rocm/lib/libamdhip64.so \
      /opt/rocm/lib/libhsa-runtime64.so > ldd.txt; \
    ! grep -q "not found" ldd.txt; \
    grep -q libamd_comgr ldd.txt; \
    llvm-cov --version > /dev/null; \
    llvm-profdata --version > /dev/null; \
    llvm-dwarfdump --version > /dev/null; \
    hipconfig --version; \
    rm -f hello hello.hip ldd.txt

# Last, so the steps above still install and write as root. xio-micro
# runs this image with -u of its own either way; this is for anyone who
# does not, and it is what the image scanners ask for.
USER ubuntu
