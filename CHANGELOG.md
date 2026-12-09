# Changelog for rocm-xio

## UNRELEASED - rocm-xio 0.0.1

### Added

- SPDK mode (`-DXIO_BUILD_SPDK=ON`): `xio-spdk-tgt` owns an NVMe controller in
  user space, serves it as a `/dev/ublkbN` block device through SPDK's ublk
  target, and hands NVMe queue pairs and doorbells to other processes through
  `xio_*` RPCs. `xio-spdk-io` drives such a queue from the CPU or from a GPU
  kernel.

### Changed

### Removed

### Limitations

### Known issues
