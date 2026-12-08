# Changelog for rocm-xio

## UNRELEASED - rocm-xio 0.0.1

### Added

- `xio-ublk`, an optional ublk server (`-DXIO_BUILD_UBLK=ON`) that exposes an
  NVMe namespace as a `/dev/ublkbN` block device. Each ublk queue owns one NVMe
  queue and its doorbells, driven either by the GPU through `nvme-ep` or by the
  server thread from user space (`--engine cpu`).

### Changed

### Removed

### Limitations

### Known issues
