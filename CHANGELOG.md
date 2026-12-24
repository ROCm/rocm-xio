# Changelog for rocm-xio

## UNRELEASED - rocm-xio 0.0.1

### Added

- SPDK mode (`-DXIO_BUILD_SPDK=ON`): `xio-spdk-tgt` owns an NVMe controller in
  user space, serves it as a `/dev/ublkbN` block device through SPDK's ublk
  target, and hands NVMe queue pairs and doorbells to other processes through
  `xio_*` RPCs. `xio-spdk-io` drives such a queue from the CPU or from a GPU
  kernel.
- `tools/vfu-doorbell`: a vfio-user doorbell test rig. A ringee device whose
  BAR carries configurable doorbell overlays (index, keyed, event) with readable
  per-key counters, a ringer device that writes programmed patterns to any guest
  physical address through `vfu_sgl_write`, and a guest tool that configures
  them and checks what arrived. It also reproduces the single-socket deadlock
  between a guest MMIO read and a server-initiated `DMA_WRITE`.
  An `event` region can carry a match value, so only that value rings, as for
  QEMU's pci-testdev doorbell. `ring` picks who writes (`--ringer`, the ringer
  device or the CPU) and what is rung (`--ringee`, the ringee, QEMU's
  pci-testdev or NVMe, or any PCI device), and `ring --preset` runs a whole
  named scenario, listed with its explicit command by `presets`.
- `sdma-ep`: several host-initiated queues (channels) for one GPU pair.
  `initHostQueue(src, dst, numChannels)` grows a pair to at least that many
  channels and never removes one, and `getHostChannelCount(src, dst)` says how
  many there are. Each channel is an ordered queue of its own, so a copy that
  waits on a flag in one does not hold back the others; the channels of a pair
  share its SDMA engine. In Python, `create_host_queue` takes `num_channels`
  and returns the highest channel index, and `get_host_channel_count` is new.
- Code coverage of `src/`, as two badges in `README.md`: of host code and of
  device code, from the tests that need no hardware, the VM tests and the micro
  tests together. `-DXIO_USE_CODE_COVERAGE=ON` instruments host code
  (`--coverage`), and `scripts/test/coverage-gcov.py` makes lcov of what a run
  leaves: `scripts/test/coverage-unit.sh` for the tests that need no hardware,
  and each VM lane for what its guest runs. Device code is measured on the
  emulated GPU, by the rocjitsu that serves it.
  `scripts/test/coverage-summary.py` merges them and leaves out the paths in
  `scripts/test/coverage-exclude.txt`: the BNXT and mlx5 RDMA providers, which
  no test without their hardware can run.
- Sanitizer builds of host code that work: `-DXIO_USE_SANITIZERS=ON` (address,
  leak and undefined behaviour) and `-DXIO_USE_THREAD_SANITIZER=ON`, with every
  report fatal. The options existed and did nothing. CI runs the tests that
  need no hardware under each.
- CI fails when code coverage falls under a floor: 17% of the host lines of
  `src/` from the tests that need no hardware, and 85% of the device lines of
  the micro tests' kernels.

### Changed

- `rdma-ep`: the initial send PSN of a queue pair is configurable with
  `ROCXIO_LOCAL_PSN` (default 0, as before). It is programmed as the send PSN,
  advertised in the local connection information, and seeds the BNXT and ERNIC
  send-PSN tracking and the mlx5 queue's send PSN; the peer's value is the
  receive PSN, so the two sides may differ. Before, the send PSN was always 0 and a peer expecting
  another PSN could not be connected to. The TCP connection information gains
  a PSN field and grows from 36 to 40 bytes: both nodes of a two-node run must
  use the same build.
- `tools/vfu-doorbell`: the ringer's register map is version 2, and `vfu-ring`
  refuses a ringee or ringer whose map version is not the one it was built for.
- `xio::XioComEnqueue` writes a queue entry with plain stores on the GPU, not
  volatile ones, which waited for each store in turn. An entry becomes visible
  to a peer at the system-scope fence that follows: the one in `XioComDoorbell`
  and `ringDoorbell`, a release-ordered system-scope atomic store, or `Fence =
  true`. Code that enqueued with no fence and no doorbell must add one.
- `sdma-ep` with OSS7 packets (gfx1250): the fused copy-and-signal packet is
  written in its stream form, the header and then only the wait and signal
  sections its bits announce (7, 12, 14 or 19 DWORDs), with system scope. It was
  always 19 DWORDs with a zeroed wait block, which the engine read as a copy
  from address 0. The producer reserves the length it emits, so a `putSignal`
  with a null signal no longer leaves the next producer waiting, and the ring
  dump decodes the packet at its real length.
- `sdma-ep`: a PCIe peer link for which KFD recommends no SDMA engine uses
  local engine 0, where queue creation failed with "No valid SDMA engine found
  for GPU pair". A link that forbids peer-to-peer DMA still fails.
- `sdma-ep`: under direct KFD scheduling (`amdgpu.sched_policy=2`) a queue is
  requested as an ordinary SDMA queue and KFD chooses the engine; a queue
  requested by engine id got a compute queue descriptor there. Under that
  policy an engine that is not a local PCIe one is refused.
- `rdma-ep`: dma-buf memory registration no longer depends on the kernel
  config alone. Kernels from 7.1 removed `CONFIG_DMABUF_MOVE_NOTIFY`, which
  made the old scan conclude that dma-buf was unsupported and left GPU memory
  unregistered. When the scan cannot confirm support, the first registration
  attempts it and keeps the result. `reg_mr()` falls back to plain
  registration when the attempt fails, skips the attempt for host memory, and
  `QueuePair` reports a failed registration instead of crashing on a null
  region. BNXT keeps its non-dma-buf CQ path until support is confirmed.
- Build: `-DXIO_KERNEL_HEADERS_DIR=<kernel tree>` takes the two Linux NVMe
  headers from a kernel source or headers tree, such as
  `/lib/modules/$(uname -r)/build`, and downloads nothing. Without it they are
  still downloaded at the pinned tag. Either way a file is kept only if it is
  the header, so a failed fetch leaves nothing behind for the next build to
  trip over.
- `xio-tester`: a run in which the endpoint itself switched to aggregate
  timing (`nvme-ep` or `rdma-ep` with a batch or several queues, and no
  `--less-timing`) prints its statistics. It printed "No valid timing data
  collected".
- `nvme-ep`: on an emulated controller (QEMU, SPDK vfio-user) a queue longer
  than a page is taken from a transparent huge page, so that it is the
  physically contiguous memory its creation with PC=1 says it is. It was
  ordinary host memory, whose pages are scattered: the controller read every
  command after the first page of the SQ from elsewhere, so a run of more than
  64 commands at the default queue length stopped with a completion error. The
  queue creation fails, naming a queue length that fits one page, when the
  kernel gives no huge page.
- `nvme-ep`: every run with aggregate timing fails when fewer I/Os completed
  than were asked for, not only a run in which the endpoint forced that timing.
  A run given `--less-timing` that stopped at a completion error exited 0.
- `rdma-ep`: a completion the NIC reports in error is counted on the
  `QueuePair`, with the status of the first, and no longer aborts the GPU
  kernel. `quiet()` and `quiet_single()` return once a queue pair has failed,
  `QueuePair::completion_errors()` and `first_error_status()` read the count
  in a kernel, and `Backend::completion_errors()` reads it on the host.
  `xio-tester rdma-ep` fails a run whose count is not zero; it used to report
  success for work the NIC had refused. Ionic, BNXT and MLX5 count; the
  `rocm-ernic` provider does not look at completion status.
- `rdma-ep`: the Ionic backend reads the RDMA version of the device and uses
  that version's work request opcodes. They were those of `IONIC_FW_VERSION`,
  chosen at build time, and a device of the other version failed every work
  request. The version comes from `ionic_dv_ctx_get_rdma_version()`, added by
  a new `rdma-core/ionic-gda` patch; a new or changed patch now rebuilds
  rdma-core.
- The library no longer asks whether the GPU is emulated. `ROCXIO_ROCJITSU`
  and the reads of the `emu_mode` parameter of amdgpu are gone, with what they
  switched: every host allocation taken through one path, `rdma-ep` without
  its GPU queue pair, `nvme-ep` without the device's wave and block sizes,
  the `sdma-ep` tester without the peer-access check, and a raw bus address
  for a PCI BAR that could not be registered. On the emulated GPU `rdma-ep`
  now runs as it does on hardware: a kernel posts the work requests and rings
  the NIC. `XIO_HOST_MEM_PLAIN` is plain heap memory everywhere, so memory a
  kernel uses has to be asked for with another flag.
- The rocjitsu image of the VM tests runs its rocjitsu under the posted-write
  shim of the micro tests (`tests/micro/shim/posted.c`). Under emulation a GPU
  kernel's ring of the NIC or of QEMU's drive is a message, and one whose
  answer the server waited for could end the GPU's session when it crossed a
  command from QEMU; it is now sent posted. `CTEST_ADVISORY` in
  `scripts/test/vm-guest-test-rdma.sh` can name tests whose failure is only a
  warning, for a rocjitsu without the shim; by default it names none.
- `nvme-ep`: a Key-Value run with a batch of more than one (the wavefront
  path) did nothing unless it was also `--infinite`: the key manifest was
  uploaded only inside the check of the amdgpu lockup timeout, and never
  reached the copies of the parameters the kernels are launched with. Such a
  run completed no command, and fails since the count of completions is
  checked.

### Removed

- `rdma-ep`: `Backend::cpu_loopback_smoke_test()`, the CPU verbs loopback
  that stood in for the GPU path on an emulated GPU.
- The pci-mmio-bridge: a QEMU device and a kernel-module thread that carried
  a GPU's doorbell to a controller QEMU emulates. Gone are the
  `--pci-mmio-bridge` option of `xio-tester`,
  `XioEndpointConfig::pciMmioBridge`,
  `rdma_ep::BackendConfig::pci_mmio_bridge`, `xio::genPciMmioBridgeCmd` and the
  other bridge functions of `xio.h`, and the ioctls
  `ROCM_XIO_GET_MMIO_BRIDGE_SHADOW_BUFFER`, `ROCM_XIO_SETUP_NVME_RELAY` and
  `ROCM_XIO_TEARDOWN_NVME_RELAY`. A kernel rings a doorbell with a store to the
  device's BAR. On an emulated GPU that store reaches a controller in the same
  guest through QEMU's `vfio-user-pci.x-peer-mmio`. A passed-through GPU can no
  longer ring a controller that QEMU emulates: pass the controller through too.
  `scripts/test/stage2_kv_rados_gpu.sh`, `stage3_kv_wavefront_gpu.sh` and
  `tests/manual/kv-doorbell`, which needed the bridge, are removed as well.

### Limitations

### Known issues
