# Changelog for rocm-xio

## UNRELEASED - rocm-xio 0.0.1

### Added

- SPDK mode (`-DXIO_BUILD_SPDK=ON`): `xio-spdk-tgt` owns an NVMe controller in
  user space, serves it as a `/dev/ublkbN` block device through SPDK's ublk
  target, and hands NVMe queue pairs and doorbells to other processes through
  `xio_*` RPCs. `xio-spdk-io` drives such a queue from the CPU or from a GPU
  kernel.

### Changed

- `rdma-ep`: dma-buf memory registration no longer depends on the kernel
  config alone. Kernels from 7.1 removed `CONFIG_DMABUF_MOVE_NOTIFY`, which
  made the old scan conclude that dma-buf was unsupported and left GPU memory
  unregistered. When the scan cannot confirm support, the first registration
  attempts it and keeps the result. `reg_mr()` falls back to plain
  registration when the attempt fails, skips the attempt for host memory, and
  `QueuePair` reports a failed registration instead of dereferencing a null
  region. BNXT keeps its non-dma-buf CQ path until support is confirmed.
### Removed

### Limitations

### Known issues
