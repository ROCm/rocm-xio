/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * GPU-initiated NVMe backend for xio-ublk. Each ublk queue owns one
 * NVMe I/O queue and one gpuKernelPersistent instance, driven through
 * the same rxio_* shim as the fio engine.
 */

#include <cerrno>
#include <cstdio>
#include <deque>

#include "rocm-xio-hip.h"
#include "ublk-backend.h"

namespace xio::ublk {

namespace {

/* XIO_MEM_MODE_DATA_DEVICE from xio.h, which needs the HIP compiler. */
constexpr unsigned kMemModeDataDevice = 0x8;

class NvmeQueueBackend final : public QueueBackend {
public:
  explicit NvmeQueueBackend(const BackendOptions& o) : opts_(o) {
  }

  ~NvmeQueueBackend() override {
    teardown();
  }

  int setup(unsigned queueIndex, unsigned depth, size_t maxIoBytes) override {
    uint16_t qid = 0;
    if (opts_.nvmeQueueId) {
      if (queueIndex >= opts_.nvmeQueueId) {
        fprintf(stderr,
                "xio-ublk: --nvme-queue-id %u leaves no NVMe queue for "
                "ublk queue %u\n",
                opts_.nvmeQueueId, queueIndex);
        return -ERANGE;
      }
      qid = static_cast<uint16_t>(opts_.nvmeQueueId - queueIndex);
    }

    ctx_ = rxio_ctx_alloc();
    if (!ctx_)
      return -ENOMEM;

    int rc = rxio_setup(ctx_, opts_.controller.c_str(), qid,
                        static_cast<uint16_t>(opts_.nvmeQueueSize),
                        maxIoBytes * depth, maxIoBytes, static_cast<int>(depth),
                        opts_.memoryMode, static_cast<int>(opts_.gpuId),
                        static_cast<int>(queueIndex));
    if (rc < 0) {
      teardown();
      return rc;
    }

    if (!rxio_host_buf(ctx_, 0)) {
      fprintf(stderr, "xio-ublk: data buffer is not host-accessible\n");
      teardown();
      return -EINVAL;
    }

    geometry_.lbaSize = rxio_lba_size(ctx_);
    geometry_.capacityBytes = rxio_ns_capacity_lbas(ctx_) * geometry_.lbaSize;

    rc = rxio_start_persistent(ctx_, static_cast<int>(depth));
    if (rc < 0) {
      teardown();
      return rc;
    }
    return 0;
  }

  Geometry geometry() const override {
    return geometry_;
  }

  void* buffer(unsigned tag) override {
    return rxio_host_buf(ctx_, static_cast<int>(tag));
  }

  int submit(unsigned tag, bool isWrite, uint64_t offset,
             uint32_t length) override {
    int rc = rxio_post_work(ctx_, offset / geometry_.lbaSize,
                            length / geometry_.lbaSize, isWrite ? 1 : 0,
                            static_cast<int>(tag));
    if (rc == -ENOSPC)
      return -EAGAIN;
    if (rc < 0)
      return rc;
    inflight_.push_back({tag, length});
    return 0;
  }

  int reap(unsigned* tag, int* result) override {
    if (inflight_.empty())
      return 0;
    int rc = rxio_reap(ctx_);
    if (rc == 0)
      return 0;
    /* The persistent kernel completes work items in submission order and
     * does not report the NVMe status field. */
    *tag = inflight_.front().tag;
    *result = rc < 0 ? -EIO : static_cast<int>(inflight_.front().length);
    inflight_.pop_front();
    return 1;
  }

  void teardown() override {
    if (!ctx_)
      return;
    rxio_teardown(ctx_);
    rxio_ctx_free(ctx_);
    ctx_ = nullptr;
  }

private:
  struct Inflight {
    unsigned tag;
    uint32_t length;
  };

  BackendOptions opts_;
  struct rxio_queue_ctx* ctx_ = nullptr;
  Geometry geometry_;
  std::deque<Inflight> inflight_;
};

class NvmeBackendFactory final : public BackendFactory {
public:
  explicit NvmeBackendFactory(const BackendOptions& o) : opts_(o) {
  }

  std::unique_ptr<QueueBackend> create() override {
    return std::make_unique<NvmeQueueBackend>(opts_);
  }

private:
  BackendOptions opts_;
};

} // anonymous namespace

std::unique_ptr<BackendFactory> makeNvmeBackendFactory(
  const BackendOptions& o) {
  if (o.controller.empty()) {
    fprintf(stderr, "xio-ublk: nvme backend needs --controller\n");
    return nullptr;
  }
  if (o.memoryMode & kMemModeDataDevice) {
    fprintf(stderr,
            "xio-ublk: memory mode 0x%x places the data buffer in GPU "
            "VRAM, which the ublk driver cannot copy to or from\n",
            o.memoryMode);
    return nullptr;
  }
  if (o.nvmeQueueSize < 2 || o.nvmeQueueSize > 4096) {
    fprintf(stderr, "xio-ublk: --nvme-queue-size must be 2..4096\n");
    return nullptr;
  }
  return std::make_unique<NvmeBackendFactory>(o);
}

} // namespace xio::ublk
