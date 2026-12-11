/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * GPU engine: nvme-ep's persistent GPU kernel owns the NVMe queue pair
 * handed out by xio-spdk-tgt. The kernel writes SQEs into the shared
 * ring, rings the BAR0 doorbells and polls the CQ; the CPU only posts
 * work items and collects them.
 */

#include <hip/hip_runtime.h>

#ifndef __HIP_DEVICE_COMPILE__

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <deque>

/* xio.h pulls in nvme-ep.h before the types it needs are defined, so
 * include it explicitly afterwards (same workaround as the fio engine). */
#define NVME_EP_H
#include <xio.h>
#undef NVME_EP_H
#include <nvme-ep.h>

#include "xio-spdk-engine.h"

namespace xio::spdk {

namespace {

constexpr size_t kBar0MapBytes = 2 * kNvmePage;

/** Pinned host allocation with its GPU-visible alias. */
template <typename T>
struct Shared {
  T* cpu = nullptr;
  T* gpu = nullptr;
  void* raw = nullptr;

  int alloc(size_t count) {
    void* p = nullptr;
    if (hipHostMalloc(&p, count * sizeof(T), hipHostMallocDefault) !=
        hipSuccess)
      return -ENOMEM;
    memset(p, 0, count * sizeof(T));
    raw = p;
    cpu = static_cast<T*>(p);
    void* g = nullptr;
    if (hipHostGetDevicePointer(&g, p, 0) != hipSuccess)
      return -EIO;
    gpu = static_cast<T*>(g);
    return 0;
  }

  void release() {
    if (raw)
      (void)hipHostFree(raw);
    raw = nullptr;
    cpu = gpu = nullptr;
  }
};

class GpuEngine final : public Engine {
public:
  explicit GpuEngine(int gpuId) : gpuId_(gpuId) {
  }

  ~GpuEngine() override {
    stop();
  }

  int start(const Layout& layout) override {
    l_ = layout;
    const Queue& q = *l_.queue;
    const Memory& mem = *l_.mem;

    if (q.cqDoorbell != q.sqDoorbell + nvme_ep::doorBellStride) {
      fprintf(stderr, "xio-spdk-io: gpu engine needs a 4-byte doorbell "
                      "stride\n");
      return -ENOTSUP;
    }
    unsigned dom, bus, dev, fn;
    if (sscanf(q.traddr.c_str(), "%x:%x:%x.%x", &dom, &bus, &dev, &fn) != 4)
      return -EINVAL;
    uint32_t bdf = ROCM_XIO_BDF(dom, bus, dev, fn);

    hipError_t herr = hipSetDevice(gpuId_);
    if (herr != hipSuccess) {
      fprintf(stderr, "xio-spdk-io: hipSetDevice(%d): %s\n", gpuId_,
              hipGetErrorString(herr));
      return -EIO;
    }

    /* The queue rings and data buffers stay in the memory shared with
     * the target; give the GPU a view of it. */
    herr = hipHostRegister(mem.addr, mem.size, hipHostRegisterMapped);
    if (herr != hipSuccess) {
      fprintf(stderr, "xio-spdk-io: hipHostRegister(shared memory): %s\n",
              hipGetErrorString(herr));
      return -EIO;
    }
    registered_ = true;
    void* base = nullptr;
    herr = hipHostGetDevicePointer(&base, mem.addr, 0);
    if (herr != hipSuccess) {
      fprintf(stderr, "xio-spdk-io: hipHostGetDevicePointer: %s\n",
              hipGetErrorString(herr));
      return -EIO;
    }
    uint8_t* gpuBase = static_cast<uint8_t*>(base);

    void *bar0Cpu = nullptr, *bar0Gpu = nullptr;
    int rc = mapPciBar(bdf, 0, &bar0Cpu, &bar0Gpu, kBar0MapBytes);
    if (rc < 0 || !bar0Gpu) {
      fprintf(stderr, "xio-spdk-io: GPU mapping of BAR0 on %s failed: %d\n",
              q.traddr.c_str(), rc);
      return rc < 0 ? rc : -EIO;
    }

    size_t dataBytes = static_cast<size_t>(l_.depth) * l_.slotBytes;
    size_t dataPages = dataBytes / kNvmePage;
    if (pageIovas_.alloc(dataPages) || slotPrp_.alloc(l_.depth) ||
        state_.alloc(2) || ring_.alloc(l_.depth) || stopFlag_.alloc(1))
      return -ENOMEM;
    for (size_t p = 0; p < dataPages; p++)
      pageIovas_.cpu[p] = mem.iova(l_.dataOffset + p * kNvmePage);
    for (uint32_t s = 0; s < l_.depth; s++)
      slotPrp_.cpu[s] = mem.iova(l_.prpOffset + s * kNvmePage);
    /* state[0] = sq_tail | cq_head << 16, state[1] = expected phase. */
    state_.cpu[1] = 1;

    XioEndpointConfig ep = {};
    ep.submissionQueue = gpuBase + l_.sqOffset;
    ep.completionQueue = gpuBase + l_.cqOffset;
    ep.iterations = 1;
    ep.numThreads = 1;

    nvme_ep::nvmeIoParams io = {};
    io.lbaSize = q.lbaSize;
    io.lbasPerIo = l_.slotBytes / q.lbaSize;
    io.nsid = q.nsid;
    io.queueSize = static_cast<uint16_t>(q.qsize);
    io.batchSize = 1;
    io.wavefrontSize = 32;
    io.readIo = 1;

    nvme_ep::nvmeDoorbellParams db = {};
    db.nvmeBar0Gpu = bar0Gpu;
    db.nvmeTargetBdf = bdf;
    db.doorbellOffset = q.sqDoorbell;

    nvme_ep::nvmeBufferParams bp = {};
    bp.readBuffer = bp.writeBuffer = gpuBase + l_.dataOffset;
    bp.bufferSize = dataBytes;
    bp.readBufferDma = bp.writeBufferDma = mem.iova(l_.dataOffset);
    bp.readPagePhysAddrs = bp.writePagePhysAddrs = pageIovas_.gpu;
    bp.readNumPages = bp.writeNumPages = static_cast<uint32_t>(dataPages);
    if (l_.slotBytes > 2 * kNvmePage) {
      /* prpListPool stays null: the lists were written by the CPU. */
      bp.prpListPoolDma = slotPrp_.cpu[0];
      bp.prpListPageDmas = slotPrp_.gpu;
      bp.prpEntriesPerCmd = nvme_ep::prpListEntriesPerPage();
      bp.prpSlotsPerBatch = 1;
    }

    herr = hipStreamCreate(&stream_);
    if (herr != hipSuccess)
      return -EIO;

    (void)hipDeviceSynchronize();
    (void)hipGetLastError();
    hipLaunchKernelGGL(nvme_ep::gpuKernelPersistent, dim3(1), dim3(1), 0,
                       stream_, ep, io, db, bp, state_.gpu, ring_.gpu, l_.depth,
                       stopFlag_.gpu, 1u);
    herr = hipGetLastError();
    if (herr != hipSuccess) {
      fprintf(stderr, "xio-spdk-io: gpuKernelPersistent launch: %s\n",
              hipGetErrorString(herr));
      return -EIO;
    }
    running_ = true;
    return 0;
  }

  int submit(uint32_t slot, uint64_t lba, uint32_t blocks,
             bool isWrite) override {
    volatile nvme_ep::nvmeWorkItem* item = &ring_.cpu[produced_ % l_.depth];
    if (item->seq != 0)
      return -EAGAIN;
    item->lba = lba;
    item->lbas = blocks;
    item->slot = slot;
    item->is_write = isWrite ? 1 : 0;
    item->seq = produced_ * 2 + 1; /* odd: ready for the GPU */
    produced_++;
    inflight_.push_back(slot);
    return 0;
  }

  int reap(uint32_t* slot, uint16_t* status) override {
    if (inflight_.empty())
      return 0;
    volatile nvme_ep::nvmeWorkItem* item = &ring_.cpu[consumed_ % l_.depth];
    if (item->seq != consumed_ * 2 + 2) /* even: done */
      return 0;
    item->seq = 0;
    consumed_++;
    /* The kernel completes in submission order and does not pass the
     * NVMe status back. */
    *slot = inflight_.front();
    *status = 0;
    inflight_.pop_front();
    return 1;
  }

  void stop() override {
    if (running_) {
      *stopFlag_.cpu = 1;
      (void)hipStreamSynchronize(stream_);
      running_ = false;
    }
    if (stream_) {
      (void)hipStreamDestroy(stream_);
      stream_ = nullptr;
    }
    pageIovas_.release();
    slotPrp_.release();
    state_.release();
    ring_.release();
    stopFlag_.release();
    if (registered_) {
      (void)hipHostUnregister(l_.mem->addr);
      registered_ = false;
    }
  }

private:
  int gpuId_;
  Layout l_;
  bool registered_ = false;
  bool running_ = false;
  hipStream_t stream_ = nullptr;
  Shared<uint64_t> pageIovas_;
  Shared<uint64_t> slotPrp_;
  Shared<volatile uint32_t> state_;
  Shared<nvme_ep::nvmeWorkItem> ring_;
  Shared<volatile uint32_t> stopFlag_;
  uint32_t produced_ = 0;
  uint32_t consumed_ = 0;
  std::deque<uint32_t> inflight_;
};

} // anonymous namespace

std::unique_ptr<Engine> makeGpuEngine(int gpuId) {
  return std::make_unique<GpuEngine>(gpuId);
}

} // namespace xio::spdk

#endif /* !__HIP_DEVICE_COMPILE__ */
