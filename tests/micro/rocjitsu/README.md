<!-- Copyright (c) Advanced Micro Devices, Inc. All rights reserved.

SPDX-License-Identifier: MIT -->

# rocjitsu patches for the micro tests

Line coverage of GPU device code needs two things the CI's rocjitsu image
(`c1beef0`) does not have: a record of which instructions of a kernel ran, and
execution plugins in the mode that serves a VM. This directory carries both as
patches, a script that builds a rocjitsu image with them, and the tool that
turns the record into source-line coverage. The image the micro tests run is the
one that script builds, and so is the one the VM tests run
(`scripts/test/qemu-tool-coverage.xml`).

| File                                              | What                 |
| ------------------------------------------------- | -------------------- |
| `0001-rocjitsu-pc-coverage-plugin.patch`          | The plugin           |
| `0002-rocjitsu-vfio-load-execution-plugins.patch` | Plugins when serving |
| `build-image.sh`                                  | Builds the image     |
| `gpu-line-cov.py`                                 | Records to lcov      |

Both patches apply, in order, to [ROCm/rocm-systems][rocm-systems] at `c1beef0`,
the commit of the pinned rocjitsu image, with `patch -p1` or `git apply` from
the top of that repository.

## The patches

**`0001`, the `pc-coverage` plugin.** A new execution plugin beside
instruction-mix, which it is modelled on. It counts, for every wavefront, how
often each program counter is reached, and writes one `rocjitsu.pc_coverage.v1`
record for each dispatch that ends and a summary for each loaded kernel at
shutdown. A program counter is reported as its distance from the kernel
descriptor (`pc - kernel_object`), which is the same in the loaded image and in
the ELF file, so the plugin reads no ELF and no debug information: a reader who
has the code object adds the value of the `<kernel>.kd` symbol and looks the
address up in the line table. The patch has the plugin, its build rules, three
unit tests and a section of `docs/plugins.md` that specifies the record.

**`0002`, plugins when serving a VMM.** `rocjitsu --vfio-socket` built its
machine without calling the plugin loader, so a `plugins` key in the config was
ignored and `--plugin` was refused. The patch

- loads the group from the config keys a launch reads, installs it before the
  engine runs and shuts it down after the engine stops, so an orderly stop
  (`SIGINT`, `SIGTERM`) writes the plugins' summaries;
- lifts the refusal of `--plugin` with `--vfio-socket`;
- applies the wait-checking requirement of the race plugin, which moves from
  `rj_vm_load_plugins()` into a `SoC` method both hosts call;
- refuses to serve several functions with a plugin loaded, because plugin state
  is keyed on a dispatch ID that is unique within one GPU only;
- makes the statically linked CLI find its plugins when it was started through
  `PATH`. `dladdr()` names the main executable as the command line did, which
  then has no directory to look beside, and a server, unlike a launch, never
  re-executes itself by full path.

A served guest's kernels are recorded without their symbol (`?`): rocjitsu
cannot walk from the descriptor back to the ELF header through guest memory.
`gpu-line-cov.py` identifies them by layout instead.

## Building the image

```bash
tests/micro/rocjitsu/build-image.sh \
  -s ~/Projects/rocm-systems \
  -c xio-micro-guest:local
```

`-s` is a rocm-systems checkout that has `c1beef0`; the source is exported from
it with `git archive`, so the checkout is not touched. `-c` is the image to
compile in: any image with the ROCm compiler, cmake, ninja, ccache and patch,
such as the guest image the micro tests already use as their toolchain. The
result is the CI's rocjitsu image (`rocjitsu-base` of `xio-micro images`) with
`/usr/local/bin/rocjitsu` replaced by the patched build and
`librocjitsu_plugin_pc-coverage.so` added to `/usr/local/lib`, followed by
`ldconfig`. Everything else in the image, `librocjitsu.so` and the plugins it
shipped with included, is that image's build.

The image also preloads the posted-write shim, `../shim/posted.c`, built here
as `/usr/local/lib/xio-posted.so` and named by `LD_PRELOAD` in the image's
environment. A rocjitsu that qemu-tool starts for a VM test gets it that way,
since qemu-tool passes a server an image and a config and nothing else: a GPU
kernel's store to another device's BAR then leaves as a posted message and
cannot end the GPU's session by crossing a command from QEMU. `xio-micro` sets
`LD_PRELOAD` itself for every server it starts, to its own build of the shim or,
with `--no-shim`, to nothing.

The image also gets a config, `gfx1250_mi455x_pc_coverage.json`: its own
`gfx1250_mi455x.json` with the plugin on and the records written to
`/var/lib/rocjitsu/pc-coverage/pc-coverage.log`. `xio-micro` writes a config of
its own for each rocjitsu it starts and does not use this one. It is for
qemu-tool, which starts the rocjitsu that serves a VM test's guest and takes a
config by its name.

A first build takes about three
minutes on 32 cores and needs the network for rocjitsu's own dependencies; later
ones reuse the build tree under `-w`.

The rebuilt binary reports `git revision: unknown`: it is built from an export,
and it is no longer exactly `c1beef0`.

The image is named as `xio-micro` is pinned to it (`rocjitsu` of `xio-micro
images`; `-t` names another), so a build is what the tests then run, with no
option. CI pulls that name, so after a change to a patch or to the base image:
give the pin in `xio-micro` a new tag, build, and push it.

```bash
docker push "$(tests/micro/xio-micro images | sed -n 's/^rocjitsu=//p')"
```

A new package on GHCR is private until its visibility is changed, and CI can
only pull a public one.

## From records to lines

```bash
python3 tests/micro/rocjitsu/gpu-line-cov.py \
  --binary build/bin/xmt-queue \
  --log results/local/xmt-queue/pc-coverage.log \
  --log results/vm/xmt-queue/pc-coverage.log \
  --only /src/ --map /src=$PWD \
  --lcov gpu.info --json gpu.json
```

`--loaded ELF`, after a `--binary`, is for a runtime that translates a code
object on its way to the GPU, as ROCr's hotswap does in a qemu-tool guest: from
gfx1250 revision B0, which the compiler writes, to A0. The records are then of
the translated code, whose functions are at other addresses and of other
lengths, while the line table is still of the code as compiled. ELF is the
translated code object, which `rj_pretranslate` of the rocjitsu image makes from
the one `--extract` takes out of a binary:

```bash
python3 tests/micro/rocjitsu/gpu-line-cov.py --extract build/xio-tester in/obj
docker run --rm --network none -u "$(id -u):$(id -g)" \
  -v "$PWD/in:/in:ro" -v "$PWD/out:/out" --entrypoint rj_pretranslate \
  "$(tests/micro/xio-micro images | sed -n 's/^rocjitsu=//p')" \
  --store-root /out /in/obj
python3 tests/micro/rocjitsu/gpu-line-cov.py \
  --binary in/obj --loaded out/gfx1250-b0-a0/v1/*.obj \
  --log pc-coverage.log --lcov gpu.info
```

The tool matches a record against the translated code and takes each address
back to the compiled code by aligning the two versions of a function on their
32-bit words. Code the translation puts outside every function, as it does for
some loops, has no counterpart: it is counted in `unmapped_pcs` of the JSON
summary, and a line that ran only there reads as not run. The micro tests' own
guest has no translator, so their records need none of this.
`.github/workflows/test-vm.yml` does it for every lane.

The binaries have to be compiled with a device line table (`-Xarch_device -g`),
which leaves the device code itself unchanged. The tool needs `llvm-dwarfdump`,
so it runs in the toolchain image, and nothing else beyond the Python standard
library. `--help` describes the inputs and the JSON summary; `--self-test`
checks the tool against a code object and logs it makes up, with no GPU,
compiler or `llvm-dwarfdump`.

What the figures mean:

- A line can run when the line table has a row for it inside a function of the
  code object. That includes `xio.h` as inlined into each kernel.
- A `__device__` helper that no kernel uses has no code and so is absent, not
  0%.
- At `-O2` the optimiser folds much of a header into few rows. The figure is
  exact for the code that was generated, and small for the source that was
  written.

## Upstream status

Neither patch has been submitted. They are intended for
[ROCm/rocm-systems][rocm-systems], under `emulation/rocjitsu`, as two changes:
the plugin, which is generic and touches no existing behaviour, and separately
the change that enables plugins when serving.

Before upstreaming:

- Rebase onto `develop`. At `772ab534e0` both patches still apply, but
  `wavefront.h` has moved to `rocjitsu/vm/amdgpu/cu/wavefront.h`, which the
  plugin includes. Neither patch has been built there.
- Run the repository's pre-commit hooks. The C++ in the patches is formatted
  with the repository's `.clang-format`; gersemi has not been run on the CMake
  changes.
- The second patch has command-line tests for its three refusals but no test
  that serves a client with a plugin loaded; that was exercised only through the
  micro VM. `tests/vmm/vfio_server_dispatch_test.cpp` is the place for one.
- Only `pc-coverage` has been run when serving. The logging, instruction-mix,
  throughput and race plugins load there but are untested.
- Serving several functions with plugins needs a design, not a patch: a group
  for each GPU, and sinks that name the GPU in what they write. A launch has the
  same limit today.
- Worth offering with the plugin: the symbol of a guest-loaded kernel
  (`find_elf_base` in `command_processor.cpp` gives up on guest memory), and the
  load bias of the code object in `KernelDispatchInfo`, which would let a reader
  do without the layout match.

<!-- References -->

[rocm-systems]: https://github.com/ROCm/rocm-systems
