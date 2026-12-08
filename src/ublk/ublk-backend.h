/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

#ifndef XIO_UBLK_BACKEND_H
#define XIO_UBLK_BACKEND_H

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>

namespace xio::ublk {

struct Geometry {
  uint64_t capacityBytes = 0;
  uint32_t lbaSize = 0;
};

struct BackendOptions {
  std::string controller;       /* NVMe controller node (nvme backend) */
  unsigned gpuId = 0;           /* HIP device index (nvme backend) */
  unsigned nvmeQueueId = 0;     /* 0 = auto (max_qid - ublk queue index) */
  unsigned nvmeQueueSize = 64;  /* NVMe SQ/CQ entries (nvme backend) */
  unsigned memoryMode = 0;      /* XIO_MEM_MODE_* (nvme backend) */
  bool cpuEngine = false;       /* CPU, not GPU, drives the NVMe queue */
  uint64_t ramBytes = 64 << 20; /* Capacity (ram backend) */
};

/**
 * One instance serves one ublk queue. Every method is called from that
 * queue's thread only; the nvme backend relies on this because the HIP
 * device context is bound to the calling thread in setup().
 */
class QueueBackend {
public:
  virtual ~QueueBackend() = default;

  /** @return 0 or a negative errno. */
  virtual int setup(unsigned queueIndex, unsigned depth, size_t maxIoBytes) = 0;

  /** Valid after a successful setup(). */
  virtual Geometry geometry() const = 0;

  /**
   * Per-tag data buffer of maxIoBytes. The ublk driver copies WRITE
   * payloads into it before delivering the request and copies READ
   * payloads out of it when the request is committed.
   */
  virtual void* buffer(unsigned tag) = 0;

  /** @return 0, -EAGAIN when the backend cannot accept more work yet,
   *          or another negative errno. */
  virtual int submit(unsigned tag, bool isWrite, uint64_t offset,
                     uint32_t length) = 0;

  /**
   * Collect one completion.
   * @param result Bytes transferred or a negative errno.
   * @return 1 when a completion was returned, 0 when none is ready.
   */
  virtual int reap(unsigned* tag, int* result) = 0;

  virtual void teardown() = 0;
};

/** Shared by all queues of one device; create() is thread-safe. */
class BackendFactory {
public:
  virtual ~BackendFactory() = default;
  virtual std::unique_ptr<QueueBackend> create() = 0;
};

std::unique_ptr<BackendFactory> makeRamBackendFactory(const BackendOptions& o);
std::unique_ptr<BackendFactory> makeNvmeBackendFactory(const BackendOptions& o);

} // namespace xio::ublk

#endif // XIO_UBLK_BACKEND_H
