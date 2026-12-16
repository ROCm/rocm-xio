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

### Changed

- `tools/vfu-doorbell`: the ringer's register map is version 2, and `vfu-ring`
  refuses a ringee or ringer whose map version is not the one it was built for.
- `xio::XioComEnqueue` writes a queue entry with plain stores on the GPU, not
  volatile ones, which waited for each store in turn. An entry becomes visible
  to a peer at the system-scope fence that follows: the one in `XioComDoorbell`
  and `ringDoorbell`, a release-ordered system-scope atomic store, or `Fence =
  true`. Code that enqueued with no fence and no doorbell must add one.

### Removed

### Limitations

### Known issues
