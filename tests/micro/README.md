<!-- Copyright (c) Advanced Micro Devices, Inc. All rights reserved.

SPDX-License-Identifier: MIT -->

# rocm-xio micro tests

Small GPU tests of the primitives every rocm-xio endpoint is built from, run
against an emulated GPU. They need no GPU, NIC or drive, and no full VM image:
the host needs Docker, Python 3.12 and, for one of the two tiers, `/dev/kvm`.

The tests are HIP binaries compiled once for the emulated gfx1250. Each binary
is a matrix of cases. The same binaries run in two tiers:

| Tier    | What runs the kernels                                       |
| ------- | ----------------------------------------------------------- |
| `local` | rocjitsu's local mode in a container, two GPUs. No VM.      |
| `vm`    | A micro VM: kernel and initramfs, devices over vfio-user.   |

A case says what it needs: a GPU, two GPUs, a real KFD, the ringee, the ringer,
the NVMe controller. In the `local` tier a case whose need is absent is skipped.
A micro VM has every device, so there the same absence is a failure.

Measured on an Alola storage node (32 cores) on 2026-12-11, with the rocjitsu
image that has the pc-coverage plugin: 900 cases, 459 of which pass in the
`local` tier and 858 in the `vm` tier. `xmt-sdma` has been added since: 71
cases, 15 of which pass in the `local` tier and 39 in the `vm` tier, where 32
are known issues. The `run` step
took 12.6 s of wall clock for both tiers, five containers and five micro VMs,
eight at a time. A VM took 7.4 to 12.6 s, its device servers included, and its
two GPUs were ready 4.4 to 4.8 s after the kernel started. One VM carrying every
binary, on its own, takes 22 s.

## Run it

```bash
# Once: a guest image to take the kernel and GPU modules from. Needs
# oras and zstd on the host, a privileged container, and room for the
# guest's disk.
tests/micro/import-guest-image.sh -t xio-micro-guest:local

# Everything, as CTest tests: build, both tiers a set at a time, report.
cmake -S tests/micro -B build-micro/ctest \
  -DXIO_MICRO_GUEST_IMAGE=xio-micro-guest:local -DXIO_MICRO_COVERAGE=ON
ctest --test-dir build-micro/ctest -L micro -j 8 --output-on-failure

# The same without CTest, as one run, from base and build to the report.
tests/micro/xio-micro all --guest-image xio-micro-guest:local --coverage
```

### The CTest tests

[CMakeLists.txt](CMakeLists.txt) registers the tests. It needs no compiler, so
`tests/micro` configures on its own, as above, or as part of rocm-xio with
`-DXIO_BUILD_MICRO_TESTS=ON`, which is off by default.

| Test            | What                                                  |
| --------------- | ----------------------------------------------------- |
| `micro-setup`   | Fixture: `xio-micro setup`: base, build, doorbell, image |
| `micro-local-*` | One set of cases in the `local` tier, 13 sets         |
| `micro-vm-*`    | Every case of one binary in a micro VM, 5 VMs         |
| `micro-report`  | Fixture clean-up: `xio-micro report` over all sets    |

All have the label `micro`; `micro-local` and `micro-vm` select a tier, and
`ctest -R micro-local-queue` the sets of one binary. A set is a `xio-micro run
--only <binary> --filter <glob> --set <name>`: `--set` keeps the results in
`results/sets/<name>`, so that sets run side by side, and `report` merges them.
The `local` sets name the groups that have a case the `local` tier can run, and
a new group is in no set until `CMakeLists.txt` names it. The `vm` tier is not
divided further: a set there costs a VM boot.

| Option                   | What                                        |
| ------------------------ | ------------------------------------------- |
| `XIO_MICRO_GUEST_IMAGE`  | `--guest-image`; also the default toolchain |
| `XIO_MICRO_TOOLCHAIN`    | `--toolchain`                               |
| `XIO_MICRO_COVERAGE`     | Build with `--coverage`                     |
| `XIO_MICRO_FAIL_ON_RACE` | `report --fail-on-race`                     |
| `XIO_MICRO_VM`           | The `vm` tier; on when the host has `/dev/kvm` |
| `XIO_MICRO_WORK`         | `--work` (default: `build-micro`)           |

The exit status is 0 only when every case passed, was skipped or is a known
issue, each tier had at least one pass, and the report could measure what it was
asked to. Results land in `build-micro/results/` (`--work` moves `build-micro`):

| Path                 | What                                               |
| -------------------- | -------------------------------------------------- |
| `report.md`          | The summary and the coverage figures               |
| `junit.xml`          | One suite for each binary, tier and set            |
| `sets/<set>/`        | With `run --set`: the results of that set alone    |
| `results.json`       | Every case, and the images and options of the run  |
| `coverage/`          | `host.*` (llvm-cov), `gpu.lcov`, `gpu.json`        |
| `local/<binary>/`    | `tap.log`, `stderr.log`, rocjitsu's plugin logs    |
| `vm/<binary>/`       | `tap.log`, `console.log`, server logs, artifacts   |

While working on a test, the steps are separate:

```bash
X="tests/micro/xio-micro --guest-image xio-micro-guest:local"
$X build                       # recompile the tests and the shim
$X doorbell                    # rebuild the vfu-doorbell image, if it changed
$X image                       # repack the tests segment
$X run --tier local            # no VM
$X run --tier vm --only xmt-doorbell --filter 'doorbell/keyed/*'
$X run --tier vm --repeat 20 --jobs 30 --retries 0   # hunt for flakes
$X report
$X clean                       # containers a killed run left behind
```

`run` refuses an initramfs that does not hold the binaries last built, and a
`--filter` or `--only` that matches nothing fails the run. `--toolchain IMAGE`
compiles in another image; the guest image is then needed only for `base`, whose
output (`build-micro/base`, 65 MB) can be kept and the guest image removed.
`toolchain/` builds a 0.9 GB image that compiles these tests and runs the
report's tools, and nothing else, which is what CI uses and what to use when the
7.9 GB guest image is more than you want on a laptop. `xio-micro --help` lists
every option.

## What is tested

Cases, and how many pass in each tier (2026-12-11):

| Binary         | Cases | `local` | `vm` | What                              |
| -------------- | ----- | ------- | ---- | --------------------------------- |
| `xmt-smoke`    | 32    | 31      | 32   | Device, launch, the data pattern  |
| `xmt-queue`    | 252   | 173     | 252  | The queue helpers, the round trip |
| `xmt-doorbell` | 459   | 203     | 417  | Kernels ringing a device register |
| `xmt-nvme`     | 92    | 29      | 92   | A kernel driving NVMe queues      |
| `xmt-twogpu`   | 65    | 23      | 65   | Two GPUs, alone and together      |
| `xmt-sdma`     | 71    | 15      | 39   | SDMA queues and their packets     |
| Total          | 971   | 474     | 897  |                                   |

The rest are skipped by need in the `local` tier (497) and are known issues in
the `vm` tier (74: 42 in `xmt-doorbell`, 32 in `xmt-sdma`).

**`xmt-smoke`** is what fails first when the environment is wrong: a device is
present, a kernel runs, and `xio::dataPattern` written by one side verifies on
the other over every placement.

**`xmt-queue`** runs `xio::XioComEnqueue` and `xio::XioComDequeue` over
registered host memory, pinned host memory and device memory, with entries of 8
to 256 bytes, with and without the fence. `roundtrip` is the whole protocol,
live: each GPU thread posts an entry, rings a doorbell, waits for its completion
and checks it, while a CPU thread plays the device. `windowed` keeps several
entries outstanding, up to a full ring, and `batch` runs the protocol in turns.
Ring depths make the ring wrap and the phase bit flip, and the doorbell index
starts near 65536 so that it wraps too. The doorbell is a word of memory or a
register of the ringee, whose own count of the rings is then checked as well.

**`xmt-doorbell`** is the doorbell half of an endpoint with the device taken
away. A kernel stores to a register in the BAR of the
[vfu-doorbell][vfu-doorbell] ringee, a vfio-user PCI device that decodes every
write as a real device would and keeps counters for each key, so a lost,
repeated, reordered, mis-sized or misplaced write shows as a number. The matrix
is

- doorbell model: `index` (one register per queue, as NVMe), `keyed` (one
  register shared by many queues, as ionic), `event`, and `match` (one value is
  the doorbell);
- register width of 1, 2, 4 and 8 bytes, the 4-byte and 8-byte ones at two
  spacings, with and without sequence numbers, and an index that wraps at 65536;
- the store: a plain store, a fenced store, a `SEQ_CST` atomic store as the RDMA
  endpoints write it out, and the helpers `xio::XioComDoorbell`,
  `xio::ringDoorbell` (both forms) and `xio::ringDoorbellFenced`;
- thread shape: one thread, a partial wave, a full wave, two waves, and several
  workgroups;
- contention: many writers on one register;
- stores a device must reject, and faults the ringee must detect, which show
  that the checks can fail;
- baselines with no GPU: the CPU and the vfu-doorbell ringer ring the ringee,
  which tells a broken delivery path from a broken GPU path.

Every `index` and `keyed` case has a `doorbell-memory/` twin: the same kernel
storing to host memory, compared byte for byte with the expected image, guard
bytes included. The twin needs no ringee, so the kernel also runs in the `local`
tier, under the race detector.

The ringee and the ringer are not pulled. `xio-micro doorbell` builds their
image from `tools/vfu-doorbell` of this checkout, the tree whose
`vfu-doorbell.h` the tests compile against, so servers and tests are always of
one register map. The image is named by the content of its sources and built
again only when they change; `--doorbell-image` names another.

**`xmt-nvme`** drives QEMU's emulated NVMe controller, which no guest driver
binds, from user space. A kernel does what `src/endpoints/nvme-ep/nvme-ep.hip`
does, with the same helpers: it writes SQEs with `xio::XioComEnqueue`, rings the
SQ tail doorbell in BAR0 with `xio::ringDoorbell`, polls the CQ with
`xio::XioComDequeue` and rings the CQ head doorbell; the CPU checks the data
through a queue of its own. Cases vary queue depth (2 to 2048), batch (1 to
511), queue count and ids, transfer size (512 bytes to 64 KiB, with PRP lists),
placement, and commands and doorbell values the controller must refuse. The
`nvme-sim/` twins run the same kernel with a CPU thread as the drive, which is
how it runs in the `local` tier. The `ep-helpers` cases call nvme-ep's own
`sqeSetup`, `calculatePrps` and `cqeOk`; they are skipped when the toolchain
image has no kernel headers to generate `nvme-ep-generated.h` from. The
endpoint's own kernel is not run: its private segment is over the limit below.

**`xmt-twogpu`** covers two GPUs: both are present with distinct bus addresses,
each runs kernels, both are live at once, one host buffer is shared, device
memory of one is reached from the other (`hipMemcpyPeer` and a kernel), one
enqueues what the other dequeues, both ring the ringee at once, and both run the
live round trip at once. The peer cases need a real KFD and so run in the `vm`
tier only.

**`xmt-sdma`** runs the SDMA endpoint's queue and packet code against an SDMA
engine of the emulated GPU. A queue is made through KFD, so these cases need a
VM and the `local` tier skips them, all but `reserve`; the sources of sdma-ep
are compiled into the binary. `host` puts the packets from the CPU through the
host handle and rings the doorbell. `host/channels` makes several host queues
for one pair, checks that their count grows and never shrinks, and puts a copy
that waits on a flag on one channel and a plain copy on another: the plain copy
must complete while the first waits, and the first once the flag is set. `dev`
puts them from a GPU kernel with the helpers of `sdma_device.hpp`, a copy, a
copy and a signal or a counter, and a signal alone, from one producer and from
up to 16 waves that take turns on the ring, between device and host memory in
each direction. `dev/wrap` skips ahead with NOP packets to a few bytes from the
end of the 8 MiB ring and puts copies across it. The one thing a kernel cannot
do on the emulated GPU is ring the doorbell of its own GPU: that store never
retires, and the kernel hangs in it (`kernel-doorbell`). So the `dev` cases run
the device code on a copy of the queue handle whose doorbell is a word of host
memory, which the host rings once the kernel is done: all of a submission but
that store. The cases that put a copy with a signal or a counter in one packet
fail on gfx1250, where the emulated engine makes the copy and never applies the
signal; see Known issues. `reserve` puts each kind of packet, alone and three in
a row, on a ring in plain device memory with no engine behind it, and reads back
what the producer reserved, committed, stored to the doorbell and placed: all
four must be the bytes of the packets, and a fused copy must announce its signal
in its header only when it has one. A producer that reserves more than it places
leaves the next one waiting for ever. These need no queue, so they run in both
tiers.

## Writing a case

A case is a name, what it needs, and a function. Cases are registered from
loops, which is how one file covers a matrix. Put the file in
`cases/xmt-<name>.hip`; the build picks it up.

```cpp
#include "xio.h"
#include "xmt-ringee.h"

struct Job {
  volatile uint32_t* reg; /* The first doorbell register, in the BAR. */
  uint32_t* rang;         /* One word per thread, in host memory. */
  uint32_t threads;
  xmt::GateRef gate;
};

__global__ void ring_kernel(Job j) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= j.threads)
    return;
  xmt::gate_wait(j.gate);
  xio::ringDoorbell(j.reg + 2 * t, t + 1);
  j.rang[t] = 1;
  xmt::gate_done(j.gate);
}

XMT_REGISTER(example) {
  xmt::register_gpu_probes();
  xmt::register_ringee_probes();
  for (uint32_t threads : {1u, 32u})
    xmt::add(xmt::fmt("example/ring/t%u", threads), xmt::kGpu | xmt::kRingee,
             [=](xmt::Ctx& ctx) {
               auto& ree = xmt::Ringee::get();
               xmt::RegionCfg cfg; /* 4-byte index registers */
               cfg.stride = 8;
               XMT_REQUIRE(ctx, ree.only(cfg));
               XMT_REQUIRE(ctx, ree.gpu() != nullptr);
               xmt::Buf rang = xmt::Buf::make(xmt::Place::kRegistered, 4096);
               XMT_HIP(ctx, rang.err);

               auto& gate = xmt::Gate::get();
               Job j = {};
               j.reg = (uint32_t*)(ree.gpu() + VFU_DB_RE_WINDOW_BASE);
               j.rang = (uint32_t*)rang.gpu;
               j.threads = threads;
               j.gate = gate.close();
               XMT_REQUIRE(ctx, j.gate.words != nullptr);
               hipLaunchKernelGGL(ring_kernel, dim3(1), dim3(threads), 0, 0, j);
               uint32_t done = gate.open(threads);
               if (!xmt::gate_opened(ctx, done, threads)) {
                 rang.leak();
                 return;
               }
               XMT_SYNC(ctx, &rang);

               XMT_CHECK(ctx, ree.settle(threads));
               XMT_CHECK_EQ(ctx, ree.region(0).writes, threads);
               XMT_CHECK_EQ(ctx, ree.total_bad(), 0);
               for (uint32_t t = 0; t < threads; t++)
                 XMT_CHECK_EQ(ctx, ((uint32_t*)rang.cpu)[t], 1);
             });
}
XMT_MAIN()
```

The framework is `include/xmt.h`: TAP output and a watchdog for each case. A
case that hangs or crashes ends the process, and the runner starts the binary
again after that case, in both tiers, so one bad case costs one case.
`include/xmt-gpu.h` has the probes and `xmt::Buf`, a buffer by placement that
frees itself; `include/xmt-ringee.h` has the ringee, the ringer and the gate;
`include/xmt-nvme.h` the NVMe controller; `include/xmt-queue-proto.h` the queue
entries and kernels that `xmt-queue` and `xmt-twogpu` both run.

Rules a case has to follow:

- **The gate, for any kernel that stores to a BAR.** The kernel calls
  `xmt::gate_wait` before its first store and `xmt::gate_done` after its last.
  The host calls `Gate::close()` before the launch, `Gate::open()` after the
  launch call has returned, and touches the GPU again only when
  `xmt::gate_opened` says every thread came through. On a shortfall the case has
  failed with "gate: D of T threads done", a kernel is still running, and the
  case must return without calling `hipDeviceSynchronize` and must `leak()` the
  buffers the kernel has. The reason is known issue 3. In a loop of such
  launches, call `Gate::quiet()` before each `close()`.
- **Wait with `XMT_SYNC`**, naming the buffers the kernels were given. A failed
  wait leaks them instead of freeing them under a kernel, and `Gate::quiet()`
  measures from the last such wait.
- **A store to a device has not arrived when the kernel ends.** Wait for the
  device to have seen it before reading the device's state:
  `Ringee::settle(writes)` for the ringee.
- **Name a GPU by its bus address, not by its HIP ordinal.** The two GPUs of a
  micro VM are probed side by side, so which one HIP numbers 0 changes from boot
  to boot. `xmt-twogpu.hip` maps PCI slot order to ordinals with
  `hipDeviceGetPCIBusId` and names its cases `gpu0` and `gpu1` in slot order. A
  case that changes the current device puts it back.
- **Keep a kernel's private segment small.** The emulated GPU provisions scratch
  for full occupancy, and a launch stalls above about 1300 bytes per thread.

## Coverage

`xio-micro report` gives four measures:

- **GPU kernels run.** rocjitsu's instruction-mix plugin records every dispatch
  in the `local` tier, and a kernel a test binary defines that never ran there
  is listed. 33 of 35 on 2026-12-11; the other two, `add_kernel` and
  `ring_kernel` of `xmt-twogpu`, run only in cases the `local` tier skips.
- **GPU lines.** Source lines of device code that ran, in both tiers, `xio.h` as
  inlined into each kernel included. `--coverage` gives device code a line table
  (`-Xarch_device -gline-tables-only`, which changes no instruction), rocjitsu's
  pc-coverage plugin records the program counters that ran, and
  `rocjitsu/gpu-line-cov.py` looks them up. 303 of 317 lines (95.6%) on
  2026-12-17, 72 of 78 of them in `src/`. The plugin is not in the CI's rocjitsu
  image: it is one of two patches in `rocjitsu/`, and the image the tests run is
  that image with them, which `rocjitsu/build-image.sh` builds. With a
  `--rocjitsu-image` that has no plugin the report says "Not measured: the
  rocjitsu image has no pc-coverage plugin". See
  [rocjitsu/README.md](rocjitsu/README.md).
- **Host lines.** Source-based `llvm-cov` of the host half of the test binaries,
  merged over both tiers; the guest sends its profiles out of the VM. The report
  gives the library, `src/`, apart from the tests' own code: 675 of 4423 lines
  (15.3%) on 2026-12-17, and 57.6% of lines with `tests/micro/`. Only `xmt-sdma`
  links library sources, so most of `src/` is not in these binaries at all;
  the tests that need no hardware and the VM tests measure it
  (`docs/how-to/testing.rst`).
- **Race detector.** rocjitsu's race plugin and wait checking are on in the
  `local` tier. 0 findings on 2026-12-11; `report --fail-on-race` fails on one.
- **Instruction rules.** `instruction-rules.txt` names instructions a kernel
  must not execute, and the report checks them against the same instruction-mix
  records. It is how a cost that only shows on hardware is kept from coming
  back: `xio::XioComEnqueue` without its fence must not wait on its stores.

The report fails when a measure it was asked for is missing, such as a `local`
run that left no plugin log.

What is not measured:

- Kernels on the second GPU in the `local` tier. With two GPUs, rocjitsu's
  plugins observe the first only, so neither the race detector nor the kernel
  and line figures see what ran on the other. In the `vm` tier each GPU is a
  rocjitsu of its own and both are seen.
- Races in the `vm` tier: only pc-coverage is loaded there.
- Branches and regions of device code. The line figure counts the rows of the
  line table, and at `-O2` the optimiser folds a header into few rows: all of
  `xio.h` is 5. A `__device__` helper no kernel calls has no rows and is absent,
  not 0%.
- Anything outside the test binaries: the endpoints' own kernels and the kernel
  module.

## Known issues

`known-issues.txt` lists cases that do not pass today and why. A `hang` line
keeps a case from running, and it is reported as `known`. A `fail` line lets the
case run: a failed check is then `xfail`, a pass is `xpass` and fails the run
until the line is removed, and a hang or a crash stays what it is.
`--known-issues none` runs everything as written. Three limits of the emulation
stack were found by these tests. The first two are in the file, 42 cases in all.
Two more, in the SDMA endpoint and its emulation, are listed after them.

1. **rocjitsu does not retire a store by several lanes of one wave to adjacent
   registers of a BAR.** It coalesces the lanes' stores into one span, and its
   vfio-user transport refuses a span that is not mmap-backed, which a peer BAR
   never is: `refusing to reach 0x...+128 because it is outside this transport's
   mmap-only policy`. The kernel hangs. One lane, or registers that are not
   adjacent, are fine: the same cases at twice the stride run.
2. **The same refusal for one unaligned store to a BAR.**
3. **A device's store to a BAR can cross a guest access to that device on the
   vfio-user socket.** A server stores to another device's BAR by sending QEMU a
   `DMA_WRITE` command, and libvfio-user then reads the same socket for the
   reply. A connection is one socket unless the client negotiates `twin_socket`,
   and QEMU's client does not. So when a guest access to the device is in the
   socket at that moment, the library in the server takes the guest's command
   for the reply, fails the store with `Protocol error`, and reads what is left
   of the command as the next header (`not a command req`). The connection never
   recovers, and the vCPU waits in QEMU for the message time-out, 60 s here.
   QEMU's side is not at fault; see [libvfio-user issue 279][lvu-279].

   Three things stand against it:

   - **The shim.** `shim/posted.c` is an `LD_PRELOAD` for the device servers
     that sends the `DMA_WRITE` posted, with `NO_REPLY` set, so the server never
     reads the socket for a reply. `build` compiles it and the `vm` tier
     preloads it into every server; `--no-shim` leaves it out. Its cost is that
     a store is no longer complete when the kernel ends, hence the settle rule
     above. It can go when QEMU's vfio-user client negotiates `twin_socket`, or
     when the servers send the store posted themselves. The rocjitsu image
     carries a copy, preloaded, for the VM tests, whose rocjitsu qemu-tool
     starts; see [rocjitsu/README.md](rocjitsu/README.md).
   - **The gate.** HIP touches the GPU when it launches a kernel and when it
     waits for one, so the tests keep those away from the kernel's stores, as
     described under "Writing a case". This holds without the shim.
   - **The retry.** `xio-micro` watches the servers' logs for the two messages.
     Two seconds after the first it stops the VM, and it boots the shard again,
     `--retries` times at most, only when every bad case is a hang or a case
     that never reported, at or after the message. A failed check is never
     discarded, a shard booted again more than `--max-reboots` times fails the
     run, and the discarded attempts are in `junit.xml`.

   On 2026-12-11, `run --tier vm --repeat 10 --jobs 30 --retries 0` gave 250 of
   250 VMs clean with the shim and 100 of 100 with `--no-shim`.
4. **A kernel's store to the doorbell of its own GPU never retires.** An SDMA
   queue's doorbell is in the GPU's own doorbell BAR. A kernel that submits as
   sdma-ep does reserves ring space, places the packets, takes its turn on the
   commit word and updates the write pointer, then hangs in the doorbell store;
   nothing is copied and the emulator logs nothing. Found by marking each step
   of the submission in host memory. It is one case in the file,
   `sdma/kernel-doorbell/*`, and the reason sdma-ep's GPU path has not been
   exercised under rocjitsu. The `dev` cases step round it: see `xmt-sdma`.
5. **The signal fused into a copy on gfx1250 is never applied.** `putSignal`,
   `putCounter` and `putSignalCounter` emit one `COPY_LINEAR_WAIT_SIGNAL_MI4`
   packet: the header, the copy and the signal, 12 dwords. This rocjitsu makes
   the copy, and the data is right, but the signal or the counter stays 0 where
   1 is expected, in device or in host memory. 31 cases, in the file as `fail`
   lines, so they run and a rocjitsu that applies the signal (rocm-systems
   #18641) shows as passes. A plain copy followed by a signal works, which
   `put-then-signal` shows, and `sdma/reserve/*` checks the packet a kernel
   places without an engine. Before the packet was compacted it was 19 dwords
   with a zero wait block, which the engine read as a copy from address 0: a
   page fault, and signal 11.

## How the micro VM is put together

`xio-micro image` writes an initramfs in two segments, which the kernel unpacks
one after the other: a base segment (BusyBox, the GPU modules, the libraries the
tests load, the emulated GPU's firmware; 75 MB, rebuilt when the contents of any
of those change) and a tests segment (the binaries and `guest/init`; 0.6 MB).
`run` appends a third with what differs from run to run: the cases not to run
and the filter. QEMU boots the kernel directly, with 2 vCPUs and 2048 MiB. There
is no disk, no network and no login.

Every micro VM has the same devices, each behind a PCIe root port, so any binary
runs in any of them:

| Device          | What serves it                                     |
| --------------- | -------------------------------------------------- |
| `gpu0`, `gpu1`  | Two rocjitsu containers, one vfio-user socket each |
| `ringee`        | A vfu-doorbell container                           |
| `ringer`        | A vfu-doorbell container                           |
| NVMe controller | QEMU itself: a 64 MiB raw file, 128 queue pairs    |

Each GPU is a rocjitsu of its own, because one rocjitsu that serves several
functions does not let a kernel store to another device's BAR. The kernel is
told `driver_async_probe=amdgpu`, so the two GPUs probe side by side. QEMU runs
with `x-peer-mmio=on`, which announces each device's BAR to the other servers so
that a store by one device to another's BAR arrives there, and with
`x-no-posted-writes=on`. The NVMe controller has shadow doorbells and ioeventfd
off, so every doorbell store reaches the device model.

The guest has three serial ports:

| Port    | File            | What                                        |
| ------- | --------------- | ------------------------------------------- |
| `ttyS0` | `console.log`   | The kernel, the binaries' stderr, init      |
| `ttyS1` | `tap.log`       | TAP between `XMT-BEGIN` and `XMT-END`       |
| `ttyS2` | `artifacts.tar` | A tar of `/xmt/out`: profiles and `dmesg`   |

`guest/init` is PID 1. It loads the modules, waits for KFD to show both GPUs,
sets Bus Master Enable on the vfu-doorbell devices, reserves 8 huge pages for
the NVMe queues, runs each binary, resuming it after a case that hung or
crashed, writes the tar and powers off. The runner adds a case of its own when
something no TAP line stands for went wrong: `startup`, `exit`, `plan`,
`infrastructure` (a device server died) or `artifacts` (the tar did not arrive
whole).

By default each binary has a VM of its own, `--jobs` at a time; `--no-shard`
runs every binary in one VM.

## In CI

`.github/workflows/test-micro.yml` runs the CTest tests, with coverage and
`--fail-on-race`, on a hosted runner, for pull requests and pushes to `main`
that touch what the tests compile. It compiles in the image `toolchain/` builds,
which it keeps in the Actions cache, as it does `build-micro/base`, so that the
guest image is imported only when the guest or `xio-micro` changes. It writes
`report.md` to the job summary and uploads `build-micro/results`. It uses
qemu-tool-action only to prepare the runner (`/dev/kvm`, oras, zstd): the action
boots full guest images and waits for SSH, and a micro VM has neither.
`.github/workflows/coverage.yml` takes `coverage/host.lcov` and
`coverage/gpu.lcov` from the results of a run on `main` for the coverage badges
of the top README, which also count what the tests that need no hardware and the
VM tests run.

<!-- References -->

[lvu-279]: https://github.com/nutanix/libvfio-user/issues/279
[vfu-doorbell]: ../../tools/vfu-doorbell
