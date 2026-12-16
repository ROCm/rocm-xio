/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * A user-space NVMe driver for the micro tests, as small as it can be.
 *
 * The controller is QEMU's emulated one, with no kernel driver bound and
 * no rocm-xio.ko. The test maps BAR0 through sysfs, resets and enables the
 * controller itself, and puts every queue in locked host memory whose
 * guest physical address it reads from /proc/self/pagemap: the micro guest
 * has no IOMMU, so a guest physical address is a DMA address. Interrupts
 * are never used. INTx is disabled and masked, I/O completion queues are
 * created without IEN, and everything polls.
 *
 * The controller is reset each time a test binary starts, which deletes
 * whatever queues an earlier process left behind.
 */
#pragma once

#include <string>
#include <vector>

#include <sys/mman.h>

#include "xmt-ringee.h"

namespace xmt {

struct NvmeSqe {
  uint8_t opcode;
  uint8_t flags;
  uint16_t cid;
  uint32_t nsid;
  uint64_t rsvd;
  uint64_t mptr;
  uint64_t prp1;
  uint64_t prp2;
  uint32_t cdw10, cdw11, cdw12, cdw13, cdw14, cdw15;
};
static_assert(sizeof(NvmeSqe) == 64, "an NVMe SQE is 64 bytes");

struct NvmeCqe {
  uint32_t result;
  uint32_t rsvd;
  uint16_t sq_head;
  uint16_t sq_id;
  uint16_t cid;
  uint16_t status; /**< Bit 0 is the phase, bits 15:1 the status field. */
};
static_assert(sizeof(NvmeCqe) == 16, "an NVMe CQE is 16 bytes");

/** Controller registers, as offsets into BAR0. */
enum : uint32_t {
  kNvmeCap = 0x00,
  kNvmeVs = 0x08,
  kNvmeIntms = 0x0c,
  kNvmeCc = 0x14,
  kNvmeCsts = 0x1c,
  kNvmeAqa = 0x24,
  kNvmeAsq = 0x28,
  kNvmeAcq = 0x30,
  /** SQ y's tail doorbell is at 8 * y from here, CQ y's head 4 further:
   *  the controller's doorbell stride (CAP.DSTRD) is checked to be 0. */
  kNvmeDoorbells = 0x1000,
};

/** NVMe opcodes the tests send. */
enum : uint8_t {
  kNvmeDeleteSq = 0x00,
  kNvmeCreateSq = 0x01,
  kNvmeDeleteCq = 0x04,
  kNvmeCreateCq = 0x05,
  kNvmeIdentify = 0x06,
  kNvmeSetFeatures = 0x09,
  kNvmeFlush = 0x00,
  kNvmeWrite = 0x01,
  kNvmeRead = 0x02,
};

/** The status field of a CQE, for the errors the tests provoke. Each has
 *  Do Not Retry set, as QEMU's controller reports them. */
enum : uint16_t {
  kNvmeDnr = 0x4000,
  kNvmeBadOpcode = kNvmeDnr | 0x01,
  kNvmeBadNsid = kNvmeDnr | 0x0b,
  kNvmeLbaRange = kNvmeDnr | 0x80,
  /** Not a status: no completion came in time. */
  kNvmeNoReply = 0xffff,
};

/** Where memory a device is given the address of comes from. */
enum class DmaKind {
  kLocked, /**< mmap, locked; registered with HIP when a kernel needs it. */
  kHuge,   /**< As kLocked, on 2 MiB pages: contiguous beyond 4 KiB. */
  kPinned, /**< hipHostMalloc, then locked. */
};

inline const char* dma_name(DmaKind k) {
  switch (k) {
    case DmaKind::kLocked:
      return "locked";
    case DmaKind::kHuge:
      return "huge";
    default:
      return "pinned";
  }
}

/**
 * Host memory a device can be given the address of: locked, so it stays
 * where it is, with the guest physical address of each page.
 *
 * It owns its memory and gives it back when it goes out of scope. The one
 * time that is wrong is when a kernel may still be running: see leak().
 * The device must be done with it first: delete the queues whose commands
 * name it before it goes.
 */
struct Dma {
  void* cpu = nullptr;
  void* gpu = nullptr; /**< nullptr unless made for the GPU. */
  size_t size = 0;
  DmaKind kind = DmaKind::kLocked;
  std::string err;

  Dma() = default;
  Dma(const Dma&) = delete;
  Dma& operator=(const Dma&) = delete;
  Dma(Dma&& o) noexcept {
    take(o);
  }
  Dma& operator=(Dma&& o) noexcept {
    if (this != &o) {
      release();
      take(o);
    }
    return *this;
  }
  ~Dma() {
    release();
  }

  bool ok() const {
    return err.empty() && cpu;
  }

  /** The address a device uses for the byte at off. */
  uint64_t phys(size_t off) const {
    return pages_[off / 4096] + off % 4096;
  }

  /** True when bytes from off follow one another in physical memory, as
   *  a queue must. */
  bool contiguous(size_t off, size_t bytes) const {
    for (size_t at = off + 4096; at < off + bytes; at += 4096)
      if (phys(at) != phys(off) + (at - off))
        return false;
    return true;
  }

  /**
   * @param bytes     rounded up to whole pages of the kind
   * @param kind      where the memory comes from
   * @param for_gpu   a kernel must reach it: gpu is set. kPinned always is.
   * @param identity  a CPU thread plays the drive, so an address given to
   *                  it is the process's own virtual address. Nothing is
   *                  locked and no huge pages are used, and so nothing
   *                  needs root or a VM.
   */
  static Dma make(size_t bytes, DmaKind kind, bool for_gpu,
                  bool identity = false) {
    Dma d;
    if (identity && kind == DmaKind::kHuge)
      kind = DmaKind::kLocked;
    d.kind = kind;
    size_t unit = kind == DmaKind::kHuge ? (2u << 20) : 4096;
    d.size = (bytes + unit - 1) / unit * unit;
    if (kind == DmaKind::kPinned) {
      hipError_t e = hipHostMalloc(&d.cpu, d.size, hipHostMallocDefault);
      if (e != hipSuccess) {
        d.cpu = nullptr;
        d.err = std::string("hipHostMalloc: ") + hipGetErrorString(e);
        return d;
      }
      d.gpu = d.cpu;
      if ((uintptr_t)d.cpu % 4096)
        d.err = "hipHostMalloc memory does not start on a page";
      else if (!identity && mlock(d.cpu, d.size) != 0)
        d.err = std::string("mlock: ") + strerror(errno);
      else
        d.locked_ = !identity;
    } else {
      int flags = MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE;
      if (!identity)
        flags |= MAP_LOCKED;
      if (kind == DmaKind::kHuge)
        flags |= MAP_HUGETLB;
      void* p = mmap(nullptr, d.size, PROT_READ | PROT_WRITE, flags, -1, 0);
      if (p == MAP_FAILED) {
        d.err = std::string("mmap of ") + dma_name(kind) +
                " memory: " + strerror(errno);
        return d;
      }
      d.cpu = p;
    }
    if (!d.err.empty())
      return d;
    memset(d.cpu, 0, d.size);
    d.err = d.find_pages(identity);
    if (d.err.empty() && for_gpu && kind != DmaKind::kPinned) {
      hipError_t e = hipHostRegister(d.cpu, d.size, hipHostRegisterDefault);
      d.registered_ = e == hipSuccess;
      if (e == hipSuccess)
        e = hipHostGetDevicePointer(&d.gpu, d.cpu, 0);
      if (e != hipSuccess) {
        d.gpu = nullptr;
        d.err = std::string("hipHostRegister: ") + hipGetErrorString(e);
      }
    }
    return d;
  }

  /** Give the memory back now. */
  void release() {
    if (registered_)
      (void)hipHostUnregister(cpu);
    if (kind == DmaKind::kPinned) {
      if (locked_)
        (void)munlock(cpu, size);
      if (cpu)
        (void)hipHostFree(cpu);
    } else if (cpu) {
      munmap(cpu, size);
    }
    forget();
  }

  /**
   * Keep the memory for the life of the process. For memory a kernel may
   * still be using: one that did not come through the gate, or one
   * hipDeviceSynchronize could not wait for.
   */
  void leak() {
    forget();
  }

private:
  /* One read of the page map for the whole range. An entry has the page
   * frame number in bits 54:0, which reads as 0 without CAP_SYS_ADMIN,
   * and "present" in bit 63. */
  std::string find_pages(bool identity) {
    size_t n = size / 4096;
    pages_.resize(n);
    if (identity) {
      for (size_t i = 0; i < n; i++)
        pages_[i] = (uint64_t)cpu + i * 4096;
      return {};
    }
    int fd = open("/proc/self/pagemap", O_RDONLY);
    if (fd < 0)
      return std::string("/proc/self/pagemap: ") + strerror(errno);
    ssize_t want = (ssize_t)(n * 8);
    ssize_t got = pread(fd, pages_.data(), (size_t)want,
                        (off_t)((uintptr_t)cpu / 4096 * 8));
    close(fd);
    if (got != want)
      return "/proc/self/pagemap: short read";
    for (size_t i = 0; i < n; i++) {
      uint64_t frame = pages_[i] & ((1ull << 55) - 1);
      if (!(pages_[i] >> 63) || !frame)
        return "the page map gave no physical address";
      pages_[i] = frame * 4096;
    }
    return {};
  }
  void forget() {
    cpu = gpu = nullptr;
    registered_ = locked_ = false;
  }
  void take(Dma& o) {
    cpu = o.cpu;
    gpu = o.gpu;
    size = o.size;
    kind = o.kind;
    err = std::move(o.err);
    pages_ = std::move(o.pages_);
    registered_ = o.registered_;
    locked_ = o.locked_;
    o.forget();
  }
  std::vector<uint64_t> pages_; /* one address per 4 KiB page */
  bool registered_ = false;     /* hipHostRegister succeeded */
  bool locked_ = false;         /* mlock of pinned memory succeeded */
};

/**
 * One queue pair as the CPU drives it: the admin queue, or an I/O one. At
 * most 64 entries, so that each queue is one page: the SQ is the first
 * page of mem, the CQ the second, and two pages of data follow.
 */
struct NvmeQueue {
  static constexpr uint32_t kMaxDepth = 64;
  Dma mem;
  uint32_t qid = 0, depth = 0, tail = 0, head = 0, phase = 1;
  uint16_t next_cid = 0;
  /** A command got no reply, or the wrong one. Nothing more is sent: a
   *  late completion would be taken for the next command's. */
  bool dead = false;

  bool alloc(uint32_t id, uint32_t entries) {
    qid = id;
    depth = entries;
    if (entries < 2 || entries > kMaxDepth) {
      mem.err = "a depth of " + std::to_string(entries) + ", not 2 to " +
                std::to_string(kMaxDepth);
      return false;
    }
    mem = Dma::make(4 * 4096, DmaKind::kLocked, false);
    return mem.ok();
  }
  /** One of the two data pages, and its address for a PRP. */
  void* data(unsigned i) const {
    return (char*)mem.cpu + (2 + i) * 4096;
  }
  uint64_t data_phys(unsigned i) const {
    return mem.phys((2 + i) * 4096);
  }
};

class Nvme {
public:
  static Nvme& get() {
    static Nvme n;
    return n;
  }

  /** Empty when the controller is enabled and ready; else the reason. */
  const std::string& why() {
    open_once();
    return why_;
  }

  uint32_t r32(unsigned off) const {
    return mmio_r32(bar_ + off);
  }
  void w32(unsigned off, uint32_t v) {
    mmio_w32(bar_ + off, v);
  }
  size_t bar_size() const {
    return bar_size_;
  }
  uint64_t bar_phys() const {
    return bar_phys_;
  }
  /** Bytes in a logical block of namespace 1. */
  uint32_t lba_size() const {
    return lba_size_;
  }
  /** Logical blocks in namespace 1. */
  uint64_t lbas() const {
    return lbas_;
  }
  /** I/O queue pairs the controller granted: ids 1 to this. */
  uint32_t max_queues() const {
    return max_queues_;
  }
  /** Entries the controller allows in one queue. */
  uint32_t mqes() const {
    return mqes_;
  }
  const std::string& model() const {
    return model_;
  }
  NvmeQueue& admin_queue() {
    return admin_;
  }

  /**
   * BAR0 as a GPU pointer. Registered with HIP once, as I/O memory, the
   * way xio maps a device BAR for a kernel to store to.
   * @return nullptr when registration fails; gpu_error() says why.
   */
  uint8_t* gpu() {
    if (!gpu_tried_) {
      gpu_tried_ = true;
      gpu_err_ = hipHostRegister(bar_, bar_size_, hipHostRegisterIoMemory);
      void* p = nullptr;
      if (gpu_err_ == hipSuccess)
        gpu_err_ = hipHostGetDevicePointer(&p, bar_, 0);
      gpu_ = (uint8_t*)p;
    }
    return gpu_;
  }
  hipError_t gpu_error() const {
    return gpu_err_;
  }

  /** Put one SQE on a CPU queue without ringing; returns its cid. */
  uint16_t post(NvmeQueue& q, NvmeSqe sqe) {
    sqe.cid = q.next_cid++;
    memcpy((char*)q.mem.cpu + (size_t)q.tail * 64, &sqe, 64);
    q.tail = (q.tail + 1) % q.depth;
    return sqe.cid;
  }

  /** Ring the SQ tail doorbell of a CPU queue. */
  void ring_sq(const NvmeQueue& q) {
    w32(kNvmeDoorbells + 8 * q.qid, q.tail);
  }

  /**
   * Wait for the next completion on a CPU queue and consume it.
   * @return the 15-bit status field, or kNvmeNoReply when none came
   *         within timeout_ms of wall clock
   */
  uint16_t reap(NvmeQueue& q, NvmeCqe* out = nullptr,
                unsigned timeout_ms = 5000) {
    if (q.dead)
      return kNvmeNoReply;
    volatile NvmeCqe* c = (volatile NvmeCqe*)((char*)q.mem.cpu + 4096) + q.head;
    double start = detail::now_ms();
    while ((c->status & 1) != q.phase) {
      double waited = detail::now_ms() - start;
      if (waited > timeout_ms)
        return kNvmeNoReply;
      /* The drive answers within tens of microseconds, which is less
       * than the shortest sleep costs in the guest. */
      if (waited > 0.3)
        usleep(50);
    }
    NvmeCqe cqe;
    memcpy(&cqe, (const void*)c, sizeof(cqe));
    if (out)
      *out = cqe;
    if (++q.head == q.depth) {
      q.head = 0;
      q.phase ^= 1;
    }
    w32(kNvmeDoorbells + 8 * q.qid + 4, q.head);
    return cqe.status >> 1;
  }

  /**
   * Post, ring, reap: one command on a CPU queue.
   * @return the status field; kNvmeNoReply also when the completion was
   *         for another command
   */
  uint16_t cmd(NvmeQueue& q, const NvmeSqe& sqe, NvmeCqe* out = nullptr) {
    if (q.dead)
      return kNvmeNoReply;
    uint16_t cid = post(q, sqe);
    ring_sq(q);
    NvmeCqe cqe = {};
    uint16_t st = reap(q, &cqe);
    if (st == kNvmeNoReply || cqe.cid != cid) {
      q.dead = true;
      st = kNvmeNoReply;
    }
    if (out)
      *out = cqe;
    return st;
  }
  uint16_t admin(const NvmeSqe& sqe, NvmeCqe* out = nullptr) {
    return cmd(admin_, sqe, out);
  }

  /**
   * Create I/O completion queue qid: contiguous, polled.
   * @return the status of the command
   */
  uint16_t create_cq(uint32_t qid, uint64_t phys, uint32_t depth) {
    NvmeSqe c = {};
    c.opcode = kNvmeCreateCq;
    c.prp1 = phys;
    c.cdw10 = ((depth - 1) << 16) | qid;
    c.cdw11 = 1; /* physically contiguous, no interrupt */
    return admin(c);
  }

  /** Create I/O submission queue qid, completing into CQ cqid. */
  uint16_t create_sq(uint32_t qid, uint64_t phys, uint32_t depth,
                     uint32_t cqid) {
    NvmeSqe s = {};
    s.opcode = kNvmeCreateSq;
    s.prp1 = phys;
    s.cdw10 = ((depth - 1) << 16) | qid;
    s.cdw11 = (cqid << 16) | 1; /* its CQ, physically contiguous */
    return admin(s);
  }

  /** Delete an SQ. The controller ends the SQ's outstanding commands
   *  first, so their data memory is free once this returns. */
  uint16_t delete_sq(uint32_t qid) {
    NvmeSqe d = {};
    d.opcode = kNvmeDeleteSq;
    d.cdw10 = qid;
    return admin(d);
  }

  /** Delete a CQ; every SQ that completes into it must be gone. */
  uint16_t delete_cq(uint32_t qid) {
    NvmeSqe d = {};
    d.opcode = kNvmeDeleteCq;
    d.cdw10 = qid;
    return admin(d);
  }

  /** A page for an Identify, and its address: kept for the whole run. */
  void* identify_page() const {
    return admin_.data(0);
  }
  uint64_t identify_phys() const {
    return admin_.data_phys(0);
  }

  /** Read or write nlb blocks at lba through a CPU queue, one data page. */
  uint16_t rw(NvmeQueue& q, bool write, uint64_t lba, uint32_t nlb,
              uint64_t data_phys, uint32_t nsid = 1) {
    NvmeSqe s = {};
    s.opcode = write ? kNvmeWrite : kNvmeRead;
    s.nsid = nsid;
    s.prp1 = data_phys;
    s.cdw10 = (uint32_t)lba;
    s.cdw11 = (uint32_t)(lba >> 32);
    s.cdw12 = nlb - 1;
    return cmd(q, s);
  }

private:
  /* The I/O queue pairs asked for: all the micro VM's controller has. */
  static constexpr uint32_t kWantQueues = 128;

  void open_once() {
    if (tried_)
      return;
    tried_ = true;
    /* QEMU's emulated controller. The first one found is the one used. */
    std::string dev = pci_find(0x1b36, 0x0010);
    if (dev.empty()) {
      why_ = "no QEMU NVMe controller (1b36:0010) on the PCI bus";
      return;
    }
    if (access((dev + "/driver").c_str(), F_OK) == 0) {
      why_ = "a kernel driver is bound to the NVMe controller";
      return;
    }
    /* Memory decode and bus mastering on, INTx off. */
    int cfg = open((dev + "/config").c_str(), O_RDWR);
    if (cfg < 0) {
      why_ = dev + "/config: " + strerror(errno);
      return;
    }
    uint16_t cmd = 0;
    bool ok = pread(cfg, &cmd, 2, 4) == 2;
    cmd |= 0x0406;
    ok = ok && pwrite(cfg, &cmd, 2, 4) == 2;
    close(cfg);
    if (!ok) {
      why_ = "cannot set the PCI command register of the NVMe controller";
      return;
    }
    uint64_t start = 0, end = 0;
    if (FILE* f = fopen((dev + "/resource").c_str(), "r")) {
      if (fscanf(f, "%" SCNx64 " %" SCNx64, &start, &end) != 2)
        start = end = 0;
      fclose(f);
    }
    if (!start || end <= start) {
      why_ = "the NVMe controller has no BAR0";
      return;
    }
    bar_phys_ = start;
    bar_size_ = end - start + 1;
    int fd = open((dev + "/resource0").c_str(), O_RDWR | O_SYNC);
    if (fd < 0) {
      why_ = dev + "/resource0: " + strerror(errno);
      return;
    }
    void* p = mmap(nullptr, bar_size_, PROT_READ | PROT_WRITE, MAP_SHARED, fd,
                   0);
    close(fd);
    if (p == MAP_FAILED) {
      why_ = std::string("mmap of the NVMe BAR: ") + strerror(errno);
      return;
    }
    bar_ = (uint8_t*)p;
    uint32_t cap_lo = r32(kNvmeCap), cap_hi = r32(kNvmeCap + 4);
    mqes_ = (cap_lo & 0xffff) + 1;
    unsigned timeout_ms = ((cap_lo >> 24) & 0xff) * 500 + 500;
    if ((cap_hi & 0xf) != 0) {
      why_ = "CAP.DSTRD is not 0";
      return;
    }
    /* CC.MPS is left 0 below: the queues and PRPs are in 4 KiB pages. */
    if (((cap_hi >> 16) & 0xf) != 0) {
      why_ = "the controller cannot use 4 KiB pages (CAP.MPSMIN)";
      return;
    }
    /* Disable, which also undoes what the firmware or an earlier process
     * set up, then program the admin queue and enable. */
    w32(kNvmeCc, 0);
    if (!wait_ready(0, timeout_ms)) {
      why_ = "the controller did not leave ready after CC.EN=0";
      return;
    }
    w32(kNvmeIntms, 0xffffffffu);
    if (!admin_.alloc(0, 32)) {
      why_ = "admin queue memory: " + admin_.mem.err;
      return;
    }
    w32(kNvmeAqa, ((admin_.depth - 1) << 16) | (admin_.depth - 1));
    uint64_t asq = admin_.mem.phys(0), acq = admin_.mem.phys(4096);
    w32(kNvmeAsq, (uint32_t)asq);
    w32(kNvmeAsq + 4, (uint32_t)(asq >> 32));
    w32(kNvmeAcq, (uint32_t)acq);
    w32(kNvmeAcq + 4, (uint32_t)(acq >> 32));
    /* CQ entries of 16 bytes, SQ entries of 64, enable. */
    w32(kNvmeCc, (4u << 20) | (6u << 16) | 1u);
    if (!wait_ready(1, timeout_ms)) {
      why_ = fmt("the controller did not become ready: CSTS=0x%x",
                 r32(kNvmeCsts));
      return;
    }
    NvmeSqe s = {};
    s.opcode = kNvmeIdentify;
    s.prp1 = identify_phys();
    s.cdw10 = 1; /* the controller */
    uint16_t st = admin(s);
    if (st) {
      why_ = fmt("Identify Controller failed: status 0x%x", st);
      return;
    }
    model_.assign((const char*)identify_page() + 24, 40);
    model_.erase(model_.find_last_not_of(' ') + 1);
    s.nsid = 1;
    s.cdw10 = 0; /* the namespace */
    st = admin(s);
    if (st) {
      why_ = fmt("Identify Namespace 1 failed: status 0x%x", st);
      return;
    }
    const uint8_t* ns = (const uint8_t*)identify_page();
    memcpy(&lbas_, ns, 8);
    uint8_t flbas = ns[26] & 0xf;
    lba_size_ = 1u << ns[128 + 4 * flbas + 2];
    NvmeSqe f = {};
    f.opcode = kNvmeSetFeatures;
    f.cdw10 = 0x07; /* Number of Queues, both counts zero-based */
    f.cdw11 = ((kWantQueues - 1) << 16) | (kWantQueues - 1);
    NvmeCqe cqe = {};
    st = admin(f, &cqe);
    if (st) {
      why_ = fmt("Set Features (Number of Queues) failed: status 0x%x", st);
      return;
    }
    uint32_t nsq = (cqe.result & 0xffff) + 1, ncq = (cqe.result >> 16) + 1;
    max_queues_ = nsq < ncq ? nsq : ncq;
  }

  bool wait_ready(uint32_t want, unsigned timeout_ms) {
    double deadline = detail::now_ms() + timeout_ms;
    while ((r32(kNvmeCsts) & 1) != want) {
      if (detail::now_ms() > deadline)
        return false;
      usleep(100);
    }
    return true;
  }

  bool tried_ = false, gpu_tried_ = false;
  std::string why_, model_;
  uint8_t* bar_ = nullptr;
  uint8_t* gpu_ = nullptr;
  size_t bar_size_ = 0;
  uint64_t bar_phys_ = 0;
  hipError_t gpu_err_ = hipSuccess;
  NvmeQueue admin_;
  uint32_t lba_size_ = 0, max_queues_ = 0, mqes_ = 0;
  uint64_t lbas_ = 0;
};

/**
 * An I/O queue pair the CPU drives, for its side of a cross-check. The
 * queues are deleted when it goes out of scope.
 */
class NvmeCpuPair {
public:
  NvmeCpuPair() = default;
  NvmeCpuPair(const NvmeCpuPair&) = delete;
  NvmeCpuPair& operator=(const NvmeCpuPair&) = delete;
  ~NvmeCpuPair() {
    (void)close();
  }

  /**
   * Create the pair.
   * @return empty, or what went wrong
   */
  std::string open(uint32_t qid, uint32_t depth) {
    auto& nv = Nvme::get();
    if (!q.alloc(qid, depth))
      return "CPU queue memory: " + q.mem.err;
    uint16_t st = nv.create_cq(qid, q.mem.phys(4096), depth);
    if (st)
      return fmt("create CQ %u: status 0x%x", qid, st);
    has_cq_ = true;
    st = nv.create_sq(qid, q.mem.phys(0), depth, qid);
    if (st)
      return fmt("create SQ %u: status 0x%x", qid, st);
    has_sq_ = true;
    return {};
  }

  /** Read or write nlb blocks, at most a page, at lba: from data page
   *  0 for a write, into data page 1 for a read. */
  uint16_t rw(bool write, uint64_t lba, uint32_t nlb) {
    return Nvme::get().rw(q, write, lba, nlb, q.data_phys(write ? 0 : 1));
  }

  /**
   * Delete the queues.
   * @return the status of the first deletion that failed, or 0
   */
  uint16_t close() {
    auto& nv = Nvme::get();
    uint16_t st = has_sq_ ? nv.delete_sq(q.qid) : 0;
    uint16_t st_cq = has_cq_ ? nv.delete_cq(q.qid) : 0;
    has_sq_ = has_cq_ = false;
    return st ? st : st_cq;
  }

  NvmeQueue q;

private:
  bool has_cq_ = false, has_sq_ = false;
};

/** Register the probe for kNvme; it brings the controller up. */
inline void register_nvme_probes() {
  probe(kNvme, [] {
    return Nvme::get().why();
  });
}

} // namespace xmt
