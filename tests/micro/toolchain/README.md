<!-- Copyright (c) Advanced Micro Devices, Inc. All rights reserved.

SPDX-License-Identifier: MIT
-->

# The micro tests' toolchain image

`xio-micro build` compiles the test binaries inside a container, so the
toolchain is whatever image `--toolchain` names. This directory builds a
small one.

```bash
docker build -t xio-micro-toolchain:local tests/micro/toolchain
tests/micro/xio-micro all --guest-image <guest> \
  --toolchain xio-micro-toolchain:local --coverage
```

## Why it is here

The two images that already work are too big to pull on every pull
request:

| Image                                | Size    | Why not                        |
| ------------------------------------ | ------- | ------------------------------ |
| `rocm/dev-ubuntu-24.04:10.2.0-full`  | 9.5 GB  | More than a hosted runner has  |
| The guest image, imported            | 7.9 GB  | Needs the import first         |
| This one                             | 0.9 GB  |                                |

The tests need a compiler that targets gfx1250, the HIP runtime their
binaries load, and the coverage tools. They need none of the maths
libraries, which is where the vendor image's size is. So this installs
four packages, unpacks the HIP headers rather than installing them, and
deletes the compiler front ends nothing here runs.

**This image is a stand-in.** The same recipe is specified for
`batesste-ci-images` to publish as `ubuntu-rocm-hip-slim`, with that
repository's pinning and provenance. When it exists, point
`TOOLCHAIN_IMAGE` in `.github/workflows/test-micro.yml` at it and delete
this directory.

## What it guarantees

The build fails unless, in the image as it ships:

- `hipcc --offload-arch=gfx1250` compiles and links a HIP program, with
  `-Xarch_host -fprofile-instr-generate -fcoverage-mapping` and
  `-Xarch_device -gline-tables-only`, which is what `--coverage` adds;
- every library of that binary, of `libamdhip64.so` and of
  `libhsa-runtime64.so` resolves, `libamd_comgr` among them;
- `llvm-cov`, `llvm-profdata` and `llvm-dwarfdump` run, which the host
  and GPU coverage reports need;
- `/opt/rocm` holds the usual directories, since `--rocm` defaults to it.

What it does **not** carry is a kernel source tree. The NVMe cases take
their command definitions from the guest kernel's `nvme.h`, which
`xio-micro base` puts in the base beside the kernel, so nothing is lost.

## Moving ROCm

`ROCM_VERSION` and `ROCM_PKG_VERSION` in the Dockerfile are the only
place this repository names a ROCm release for the micro tests. Change
them together and run the tests; the compiler must still target
gfx1250, which is the architecture the emulated GPU reports.

Verified on 2026-12-11 with ROCm 10.2.0-2: builds in 36 s, 880 MB, and
the micro tests give the same 900 case results as the 7.9 GB guest
toolchain.
