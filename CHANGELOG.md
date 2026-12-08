# Changelog for rocm-xio

## UNRELEASED - rocm-xio 0.0.1

### Added

- `xio-ublk`, an optional ublk server (`-DXIO_BUILD_UBLK=ON`) that exposes an
  NVMe namespace as a `/dev/ublkbN` block device with I/O issued by the GPU
  through `nvme-ep`.

### Changed

### Removed

### Limitations

### Known issues
