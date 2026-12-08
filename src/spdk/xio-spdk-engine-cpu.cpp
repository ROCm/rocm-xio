/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * CPU engine: an ordinary user-space thread owns the NVMe queue pair. It
 * writes SQEs into the shared ring, rings the SQ tail doorbell in BAR0,
 * and polls the CQ, without any system call on the I/O path.
 */

#include <atomic>
#include <cerrno>
#include <cstdio>
#include <cstring>

#include <sys/mman.h>

#include "xio-spdk-engine.h"

namespace xio::spdk {

namespace {

constexpr size_t kBar0MapBytes = 2 * kNvmePage;
constexpr uint8_t kOpWrite = 0x01;
constexpr uint8_t kOpRead = 0x02;

struct Sqe {
  uint8_t opcode;
  uint8_t flags;
  uint16_t cid;
  uint32_t nsid;
  uint64_t reserved;
  uint64_t mptr;
  uint64_t prp1;
  uint64_t prp2;
  uint32_t cdw10;
  uint32_t cdw11;
  uint32_t cdw12;
  uint32_t cdw13;
  uint32_t cdw14;
  uint32_t cdw15;
};
static_assert(sizeof(Sqe) == 64, "NVMe SQE is 64 bytes");

struct Cqe {
  uint32_t cdw0;
  uint32_t reserved;
  uint16_t sqHead;
  uint16_t sqId;
  uint16_t cid;
  uint16_t status; /* bit 0 is the phase tag */
};
static_assert(sizeof(Cqe) == 16, "NVMe CQE is 16 bytes");

class CpuEngine final : public Engine {
public:
  ~CpuEngine() override {
    stop();
  }

  int start(const Layout& layout) override {
    l_ = layout;
    if (l_.queue->cqDoorbell + sizeof(uint32_t) > kBar0MapBytes)
      return -ERANGE;
    bar0_ = static_cast<uint8_t*>(mapBar0(l_.queue->traddr, kBar0MapBytes));
    if (!bar0_) {
      int e = errno;
      fprintf(stderr, "xio-spdk-io: map BAR0 of %s: %s\n",
              l_.queue->traddr.c_str(), strerror(e));
      return -e;
    }
    sq_ = reinterpret_cast<Sqe*>(l_.mem->addr + l_.sqOffset);
    cq_ = reinterpret_cast<volatile Cqe*>(l_.mem->addr + l_.cqOffset);
    return 0;
  }

  int submit(uint32_t slot, uint64_t lba, uint32_t blocks,
             bool isWrite) override {
    if (inflight_ >= l_.queue->qsize - 1)
      return -EAGAIN;

    size_t dataOff = l_.dataOffset + static_cast<size_t>(slot) * l_.slotBytes;
    size_t bytes = static_cast<size_t>(blocks) * l_.queue->lbaSize;

    Sqe sqe = {};
    sqe.opcode = isWrite ? kOpWrite : kOpRead;
    sqe.cid = static_cast<uint16_t>(slot);
    sqe.nsid = l_.queue->nsid;
    sqe.prp1 = l_.mem->iova(dataOff);
    if (bytes > 2 * kNvmePage)
      sqe.prp2 = l_.mem->iova(l_.prpOffset + slot * kNvmePage);
    else if (bytes > kNvmePage)
      sqe.prp2 = l_.mem->iova(dataOff + kNvmePage);
    sqe.cdw10 = static_cast<uint32_t>(lba);
    sqe.cdw11 = static_cast<uint32_t>(lba >> 32);
    sqe.cdw12 = blocks - 1;

    memcpy(&sq_[sqTail_], &sqe, sizeof(sqe));
    sqTail_ = (sqTail_ + 1) % l_.queue->qsize;
    inflight_++;

    /* The SQE must be visible to the device before the doorbell write. */
    std::atomic_thread_fence(std::memory_order_seq_cst);
    writeDoorbell(l_.queue->sqDoorbell, sqTail_);
    return 0;
  }

  int reap(uint32_t* slot, uint16_t* status) override {
    if (!inflight_)
      return 0;
    volatile Cqe* cqe = &cq_[cqHead_];
    uint16_t st = cqe->status;
    if ((st & 1) != phase_)
      return 0;

    *slot = cqe->cid;
    *status = st >> 1;

    cqHead_ = (cqHead_ + 1) % l_.queue->qsize;
    if (cqHead_ == 0)
      phase_ ^= 1;
    inflight_--;
    writeDoorbell(l_.queue->cqDoorbell, cqHead_);
    return 1;
  }

  void stop() override {
    if (bar0_)
      munmap(bar0_, kBar0MapBytes);
    bar0_ = nullptr;
  }

private:
  void writeDoorbell(uint32_t offset, uint32_t value) {
    *reinterpret_cast<volatile uint32_t*>(bar0_ + offset) = value;
  }

  Layout l_;
  uint8_t* bar0_ = nullptr;
  Sqe* sq_ = nullptr;
  volatile Cqe* cq_ = nullptr;
  uint32_t sqTail_ = 0;
  uint32_t cqHead_ = 0;
  uint16_t phase_ = 1; /* a new queue's first pass completes with phase 1 */
  uint32_t inflight_ = 0;
};

} // anonymous namespace

std::unique_ptr<Engine> makeCpuEngine() {
  return std::make_unique<CpuEngine>();
}

} // namespace xio::spdk
