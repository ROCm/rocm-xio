/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * The vfu-doorbell ringee, as the micro tests use it: a PCI device whose
 * BAR0 decodes every doorbell write and keeps per-key counters. A GPU
 * kernel rings it, the CPU reads back exactly what arrived.
 *
 * The CPU reaches the BAR through the sysfs resource file. The GPU reaches
 * it through the same mapping registered with HIP as I/O memory, which is
 * the path a rocm-xio endpoint uses for a real device's doorbell BAR.
 */
#pragma once

#include <cerrno>
#include <string>

#include <dirent.h>
#include <fcntl.h>
#include <sys/mman.h>

#include "vfu-doorbell.h"
#include "xmt-gpu.h"

namespace xmt {

/* MMIO accessors are plain integer moves on purpose: KVM's instruction
 * emulator rejects an SSE move to an MMIO address, and an optimizing
 * compiler will otherwise use one for two adjacent 64-bit registers. */
inline uint32_t mmio_r32(const void* p) {
  uint32_t v;
  asm volatile("movl (%1), %0" : "=r"(v) : "r"(p));
  return v;
}
inline uint64_t mmio_r64(const void* p) {
  uint64_t v;
  asm volatile("movq (%1), %0" : "=r"(v) : "r"(p));
  return v;
}
inline void mmio_w8(void* p, uint8_t v) {
  asm volatile("movb %0, (%1)" : : "q"(v), "r"(p) : "memory");
}
inline void mmio_w16(void* p, uint16_t v) {
  asm volatile("movw %0, (%1)" : : "r"(v), "r"(p) : "memory");
}
inline void mmio_w32(void* p, uint32_t v) {
  asm volatile("movl %0, (%1)" : : "r"(v), "r"(p) : "memory");
}
inline void mmio_w64(void* p, uint64_t v) {
  asm volatile("movq %0, (%1)" : : "r"(v), "r"(p) : "memory");
}

/** Find a PCI device by vendor and device id; empty when absent. */
inline std::string pci_find(unsigned vendor, unsigned device) {
  std::string found;
  DIR* dir = opendir("/sys/bus/pci/devices");
  if (!dir)
    return found;
  while (struct dirent* e = readdir(dir)) {
    if (e->d_name[0] == '.')
      continue;
    std::string base = std::string("/sys/bus/pci/devices/") + e->d_name;
    unsigned v = 0, d = 0;
    if (FILE* f = fopen((base + "/vendor").c_str(), "r")) {
      if (fscanf(f, "%x", &v) != 1)
        v = 0;
      fclose(f);
    }
    if (FILE* f = fopen((base + "/device").c_str(), "r")) {
      if (fscanf(f, "%x", &d) != 1)
        d = 0;
      fclose(f);
    }
    if (v == vendor && d == device) {
      found = base;
      break;
    }
  }
  closedir(dir);
  return found;
}

/** One doorbell overlay of the ringee. */
struct RegionCfg {
  uint32_t model = VFU_DB_MODEL_INDEX;
  uint32_t flags = 0;
  uint64_t base = VFU_DB_RE_WINDOW_BASE;
  uint64_t size = VFU_DB_PAGE;
  uint32_t width = 4;
  uint32_t stride = 4;
  uint64_t match = 0;
};

struct KeyState {
  uint64_t last, count, head, regress, gaps, ooo, last_seq;
};

struct RegionStats {
  uint64_t writes, bad, gaps, ooo, nomatch;
};

class Ringee {
public:
  static Ringee& get() {
    static Ringee r;
    return r;
  }

  /** Empty when the ringee is mapped and answers; else the reason. */
  const std::string& why() {
    open_once();
    return why_;
  }

  uint32_t r32(unsigned off) const {
    return mmio_r32(bar_ + off);
  }
  uint64_t r64(unsigned off) const {
    return mmio_r64(bar_ + off);
  }
  void w32(unsigned off, uint32_t v) {
    mmio_w32(bar_ + off, v);
  }
  void w64(unsigned off, uint64_t v) {
    mmio_w64(bar_ + off, v);
  }
  uint8_t* cpu() {
    return bar_;
  }

  /** Clear every counter, key state and the write log. */
  void reset() {
    w32(VFU_DB_RE_CTRL, 1);
  }

  /**
   * Set one region; the model is written last, which applies it.
   * @return false when the ringee refused the configuration, which it
   *         shows by leaving the region off.
   */
  bool configure(unsigned region, const RegionCfg& c) {
    unsigned t = VFU_DB_RE_REGION_TABLE + region * VFU_DB_RE_REGION_STRIDE;
    w32(t + VFU_DB_RE_RG_MODEL, VFU_DB_MODEL_OFF);
    w32(t + VFU_DB_RE_RG_FLAGS, c.flags);
    w64(t + VFU_DB_RE_RG_BASE, c.base);
    w64(t + VFU_DB_RE_RG_SIZE, c.size);
    w32(t + VFU_DB_RE_RG_WIDTH, c.width);
    w32(t + VFU_DB_RE_RG_STRIDE, c.stride);
    w64(t + VFU_DB_RE_RG_MATCH, c.match);
    w32(t + VFU_DB_RE_RG_MODEL, c.model);
    return r32(t + VFU_DB_RE_RG_MODEL) == c.model;
  }

  /**
   * Turn every region off, then set region 0 and reset the counters.
   * @return false when the ringee refused the configuration.
   */
  bool only(const RegionCfg& c) {
    for (unsigned r = 0; r < VFU_DB_RE_MAX_REGIONS; r++)
      w32(VFU_DB_RE_REGION_TABLE + r * VFU_DB_RE_REGION_STRIDE +
            VFU_DB_RE_RG_MODEL,
          VFU_DB_MODEL_OFF);
    bool ok = configure(0, c);
    reset();
    return ok;
  }

  KeyState key(unsigned region, unsigned key) {
    w32(VFU_DB_RE_STATE_REGION, region);
    w32(VFU_DB_RE_STATE_KEY, key);
    return {r64(VFU_DB_RE_ST_LAST),     r64(VFU_DB_RE_ST_COUNT),
            r64(VFU_DB_RE_ST_HEAD),     r64(VFU_DB_RE_ST_REGRESS),
            r64(VFU_DB_RE_ST_SEQ_GAPS), r64(VFU_DB_RE_ST_SEQ_OOO),
            r64(VFU_DB_RE_ST_LAST_SEQ)};
  }

  RegionStats region(unsigned region) const {
    unsigned t = VFU_DB_RE_REGION_TABLE + region * VFU_DB_RE_REGION_STRIDE;
    return {r64(t + VFU_DB_RE_RG_WRITES), r64(t + VFU_DB_RE_RG_BAD),
            r64(t + VFU_DB_RE_RG_GAPS), r64(t + VFU_DB_RE_RG_OOO),
            r64(t + VFU_DB_RE_RG_NOMATCH)};
  }

  /**
   * Wait until the ringee has seen writes writes of any kind since the
   * last reset. A kernel's store need not have arrived when the kernel
   * ends: a device server that sends its stores posted does not wait for
   * QEMU to deliver them. The counters are exact only after this.
   * @return false when fewer arrived within timeout_ms; the counters then
   *         say which are missing.
   */
  bool settle(uint64_t writes, unsigned timeout_ms = 2000) {
    double deadline = detail::now_ms() + timeout_ms;
    while (r64(VFU_DB_RE_LOG_COUNT) < writes) {
      if (detail::now_ms() > deadline)
        return false;
      usleep(100);
    }
    return true;
  }

  uint64_t total_writes() const {
    return r64(VFU_DB_RE_TOTAL_WRITES);
  }
  uint64_t total_bad() const {
    return r64(VFU_DB_RE_TOTAL_BAD);
  }

  /**
   * The BAR as a GPU pointer. Registered with HIP once, as I/O memory,
   * the way xio maps a device BAR for a kernel to store to.
   * @return nullptr when registration fails; gpu_error() says why.
   */
  uint8_t* gpu() {
    if (!gpu_tried_) {
      gpu_tried_ = true;
      gpu_err_ = hipHostRegister(bar_, VFU_DB_RE_BAR_SIZE,
                                 hipHostRegisterIoMemory);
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

  /** The guest physical address of BAR0, from the sysfs resource file. */
  uint64_t phys() const {
    uint64_t start = 0;
    if (FILE* f = fopen((dev_ + "/resource").c_str(), "r")) {
      if (fscanf(f, "%" SCNx64, &start) != 1)
        start = 0;
      fclose(f);
    }
    return start;
  }

private:
  void open_once() {
    if (tried_)
      return;
    tried_ = true;
    std::string dev = pci_find(VFU_DB_PCI_VENDOR, VFU_DB_PCI_DEV_RINGEE);
    if (dev.empty()) {
      why_ = "no vfu-doorbell ringee (1de0:0001) on the PCI bus";
      return;
    }
    dev_ = dev;
    int fd = open((dev + "/resource0").c_str(), O_RDWR | O_SYNC);
    if (fd < 0) {
      why_ = dev + "/resource0: " + strerror(errno);
      return;
    }
    void* p = mmap(nullptr, VFU_DB_RE_BAR_SIZE, PROT_READ | PROT_WRITE,
                   MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) {
      why_ = std::string("mmap of the ringee BAR: ") + strerror(errno);
      return;
    }
    bar_ = (uint8_t*)p;
    if (r32(VFU_DB_RE_MAGIC) != VFU_DB_RE_MAGIC_VALUE) {
      why_ = "the ringee's magic register reads wrong";
      return;
    }
    /* The server decides the register map. vfu-doorbell.h is this tree's,
     * tools/vfu-doorbell, and the server is an image built from some
     * commit of it: one built from another map reports a version this
     * header does not know, and every offset below would be a guess. */
    uint32_t version = r32(VFU_DB_RE_VERSION);
    if (version != VFU_DB_RE_VERSION_VALUE)
      why_ = "the ringee reports register map version " +
             std::to_string(version) + ", not " +
             std::to_string(VFU_DB_RE_VERSION_VALUE) +
             ": the doorbell image and tools/vfu-doorbell/vfu-doorbell.h"
             " are of different register maps";
  }

  bool tried_ = false;
  bool gpu_tried_ = false;
  std::string why_;
  std::string dev_;
  uint8_t* bar_ = nullptr;
  uint8_t* gpu_ = nullptr;
  hipError_t gpu_err_ = hipSuccess;
};

/** One closing of the gate, as a kernel is given it: by value, in its job. */
struct GateRef {
  uint32_t* words; /**< go, done count, generation; GPU address. */
  uint32_t gen;    /**< The generation this kernel belongs to. */
};

/**
 * A gate between the host and a kernel that stores to a BAR.
 *
 * rocjitsu sends such a store to QEMU as a command on the GPU's vfio-user
 * socket and reads the socket for the reply. If the guest touches the GPU
 * at that moment, libvfio-user in rocjitsu takes the guest's command for
 * that reply and the stream never recovers: QEMU's client does not
 * negotiate twin_socket, which would give server commands a socket of
 * their own. The guest does touch the GPU: HIP rings the queue's doorbell
 * to launch the kernel, and again for the barrier hipDeviceSynchronize
 * submits.
 *
 * So the kernel waits at the gate before its first store, the host opens
 * it only after the launch call has returned, and the host leaves the GPU
 * alone until every thread has said it is done. Two words of registered
 * host memory, no MMIO to the GPU in either direction while the kernel
 * stores. What the guest does to other devices meanwhile does not matter:
 * a CPU thread may read the ringee all the while.
 *
 * The guest also goes on touching the GPU for some milliseconds after
 * hipDeviceSynchronize has returned. A case that launches once is clear
 * of the wait before it by the time its kernel stores; a loop of launches
 * is not, and calls quiet() before each.
 *
 * Every closing is a new generation. A kernel that outlives its case, for
 * instance one stuck on a store, neither passes a later case's gate nor
 * counts as one of that case's threads: the count word carries the low 16
 * bits of its generation above the count, and a thread adds to it with a
 * compare-and-swap that fails once the generation has moved on. So at most
 * 65535 threads, and a kernel 65536 closings old would count.
 */
class Gate {
public:
  static Gate& get() {
    static Gate g;
    return g;
  }

  /**
   * Close the gate under a new generation; call before the launch.
   * @return what the kernel passes to gate_wait and gate_done; words is
   *         nullptr when there is no memory for the gate.
   */
  GateRef close() {
    /* Portable: kernels of either GPU wait at this one buffer, and
     * which device was current when the first case closed the gate is
     * an accident of case order. */
    if (!buf_.ok() && buf_.err == hipSuccess)
      buf_ = Buf::make(Place::kRegistered, 4096, true);
    if (!buf_.ok())
      return {nullptr, 0};
    /* Generation 0 is what the words hold before the first closing. */
    if (++gen_ == 0)
      gen_ = 1;
    /* The generation and a count of none in one store: from here a
     * kernel of an earlier generation can no longer add to it. */
    words()[1] = gen_ << 16;
    return {(uint32_t*)buf_.gpu, gen_};
  }

  /**
   * Open the gate and wait, by the wall clock, for threads kernel threads
   * to finish. Call after the launch call has returned.
   * @return how many threads reported done; fewer than threads when
   *         timeout_ms passed first. Give it to gate_opened.
   */
  uint32_t open(uint32_t threads, unsigned timeout_ms = 5000) {
    /* A margin for the launch's own doorbell write to the GPU. */
    usleep(2000);
    words()[0] = gen_;
    double deadline = detail::now_ms() + timeout_ms;
    uint32_t done = words()[1] & 0xffffu;
    while (done < threads && detail::now_ms() < deadline) {
      usleep(100);
      done = words()[1] & 0xffffu;
    }
    /* And one for the threads to leave after they have reported. */
    if (done >= threads)
      usleep(1000);
    return done;
  }

  /**
   * Sleep until kQuietMs after the last wait made with XMT_SYNC or
   * xmt::synced. For a loop of launches whose kernels store to a BAR:
   * call it before each close(). Batches launched back to back wedged 9
   * micro VMs of 30 on the socket; 8 ms apart, none of 60.
   */
  void quiet() {
    double left = detail::last_wait_ms() + kQuietMs - detail::now_ms();
    if (left > 0)
      usleep((useconds_t)(left * 1000));
  }

private:
  static constexpr double kQuietMs = 8;
  volatile uint32_t* words() {
    return (volatile uint32_t*)buf_.cpu;
  }
  Buf buf_;
  uint32_t gen_ = 0;
};

/**
 * Kernel side: wait for the host to open the gate for this generation.
 * The wait is bounded so that a kernel whose host process died at the
 * gate does not spin in the emulator for ever.
 */
__device__ inline void gate_wait(GateRef g) {
  volatile uint32_t* go = g.words;
  for (uint32_t spin = 0; *go != g.gen && spin < (1u << 28); spin++) {
  }
}

/** What gate_count returns once the gate is at a later generation. */
constexpr uint32_t kGateMovedOn = ~0u;

/**
 * Kernel side: how many threads of this generation have said they are
 * done, or kGateMovedOn. One load, so the count is this generation's.
 */
__device__ inline uint32_t gate_count(GateRef g) {
  volatile uint32_t* count = g.words + 1;
  uint32_t now = *count;
  return (now & 0xffff0000u) == g.gen << 16 ? now & 0xffffu : kGateMovedOn;
}

/** Kernel side: this thread has made its last store. */
__device__ inline void gate_done(GateRef g) {
  __threadfence_system();
  volatile uint32_t* count = g.words + 1;
  const uint32_t mine = g.gen << 16;
  /* Checking the generation and adding must be one step: between two, the
   * host can close the gate and this thread count in the next case. */
  for (uint32_t old = *count; (old & 0xffff0000u) == mine;) {
    uint32_t seen = atomicCAS(&g.words[1], old, old + 1);
    if (seen == old)
      break;
    old = seen;
  }
}

/**
 * Check what Gate::open returned. On a shortfall the case fails with
 * "gate: D of T threads done" and is marked abandoned: threads are still
 * storing, so the caller must not call hipDeviceSynchronize, which would
 * cross them on the socket, and must leak() the buffers the kernel has.
 * @return true when every thread came through.
 */
inline bool gate_opened(Ctx& ctx, uint32_t done, uint32_t threads) {
  if (done >= threads)
    return true;
  ctx.fail(__FILE__, __LINE__, "gate: %u of %u threads done", done, threads);
  ctx.abandon();
  return false;
}

/** The guest physical address of a page this process has touched. */
inline uint64_t virt_to_phys(const void* p) {
  uint64_t entry = 0;
  int fd = open("/proc/self/pagemap", O_RDONLY);
  if (fd < 0)
    return 0;
  uint64_t page = (uint64_t)p / 4096;
  ssize_t n = pread(fd, &entry, sizeof(entry), (off_t)(page * 8));
  close(fd);
  if (n != (ssize_t)sizeof(entry) || !(entry >> 63))
    return 0;
  return (entry & ((1ull << 55) - 1)) * 4096 + (uint64_t)p % 4096;
}

/**
 * The vfu-doorbell ringer: a PCI device the guest programs to write a
 * pattern of values to a guest physical address. It reaches another
 * device's BAR the way the emulated GPU does, with no GPU involved, which
 * is what tells a broken delivery path from a broken GPU path.
 */
class Ringer {
public:
  /** One job: count writes of size bytes, the index rising by 1. */
  struct Job {
    uint64_t gpa = 0;    /**< Guest physical address of slot 0. */
    uint32_t count = 0;  /**< Writes in all, dealt round the slots. */
    uint32_t size = 4;   /**< Bytes per write: 1, 2, 4 or 8. */
    uint32_t nslots = 1; /**< Registers written in turn. */
    uint64_t stride = 0; /**< Bytes between registers; 0 means size. */
    uint64_t first = 1;  /**< The index of the first write to a slot. */
    uint32_t flags = 0;  /**< VFU_DB_RF_*. */
    uint32_t mode = VFU_DB_MODE_SGL;
  };

  struct Result {
    bool finished;   /**< The ringer said the job was over. */
    const char* why; /**< When not finished: the reason. */
    uint64_t sent, errors;
    uint32_t err_no;
  };

  Ringer() = default;
  Ringer(const Ringer&) = delete;
  Ringer& operator=(const Ringer&) = delete;
  ~Ringer() {
    if (bar_)
      munmap(bar_, VFU_DB_R_BAR_SIZE);
  }

  bool open_bar(std::string& why) {
    std::string dev = pci_find(VFU_DB_PCI_VENDOR, VFU_DB_PCI_DEV_RINGER);
    if (dev.empty()) {
      why = "no vfu-doorbell ringer (1de0:0002) on the PCI bus";
      return false;
    }
    int fd = ::open((dev + "/resource0").c_str(), O_RDWR | O_SYNC);
    if (fd < 0) {
      why = dev + "/resource0: " + strerror(errno);
      return false;
    }
    void* p = mmap(nullptr, VFU_DB_R_BAR_SIZE, PROT_READ | PROT_WRITE,
                   MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) {
      why = std::string("mmap of the ringer BAR: ") + strerror(errno);
      return false;
    }
    bar_ = (uint8_t*)p;
    if (mmio_r32(bar_ + VFU_DB_R_MAGIC) != VFU_DB_R_MAGIC_VALUE) {
      why = "the ringer's magic register reads wrong";
      return false;
    }
    /* As for the ringee: the server and this header must be of one map.
     * What a mode number means has changed between two of them. */
    uint32_t version = mmio_r32(bar_ + VFU_DB_R_VERSION);
    if (version != VFU_DB_R_VERSION_VALUE) {
      why = "the ringer reports register map version " +
            std::to_string(version) + ", not " +
            std::to_string(VFU_DB_R_VERSION_VALUE) +
            ": the doorbell image and tools/vfu-doorbell/vfu-doorbell.h"
            " are of different register maps";
      return false;
    }
    return true;
  }

  Result ring(const Job& job, unsigned timeout_ms = 5000) {
    /* The ringer ignores GO while a job runs, and one that timed out
     * earlier may still be running. */
    if (mmio_r32(bar_ + VFU_DB_R_STATUS) == VFU_DB_ST_RUNNING)
      return {false, "ringer busy: an earlier job is still running", 0, 0, 0};
    /* The ringer says it is done by storing a cookie in guest memory.
     * Its registers are not read while it writes: that read would wait
     * on the socket the ringer's own write is waiting on. */
    void* page = nullptr;
    if (posix_memalign(&page, 4096, 4096) != 0)
      return {false, "no memory for the completion page", 0, 0, ENOMEM};
    volatile uint64_t* done = (volatile uint64_t*)page;
    *done = 0;
    (void)mlock(page, 4096);
    /* Without the address the ringer has nowhere to say it is done, and
     * the wait below could only time out. */
    uint64_t done_gpa = virt_to_phys(page);
    if (done_gpa == 0) {
      munlock(page, 4096);
      free(page);
      return {false, "no physical address for the completion page", 0, 0, 0};
    }
    const uint64_t cookie = 0x646f6e6521ull;
    mmio_w64(bar_ + VFU_DB_R_GPA, job.gpa);
    mmio_w64(bar_ + VFU_DB_R_VALUE, job.first);
    mmio_w64(bar_ + VFU_DB_R_STEP, 1);
    mmio_w32(bar_ + VFU_DB_R_COUNT, job.count);
    mmio_w32(bar_ + VFU_DB_R_SIZE, job.size);
    mmio_w64(bar_ + VFU_DB_R_STRIDE, job.stride ? job.stride : job.size);
    mmio_w32(bar_ + VFU_DB_R_NSLOTS, job.nslots);
    mmio_w32(bar_ + VFU_DB_R_FLAGS, job.flags);
    mmio_w32(bar_ + VFU_DB_R_PATTERN, VFU_DB_PAT_MONOTONIC);
    mmio_w32(bar_ + VFU_DB_R_DELAY_NS, 0);
    mmio_w32(bar_ + VFU_DB_R_MODE, job.mode);
    mmio_w64(bar_ + VFU_DB_R_DONE_GPA, done_gpa);
    mmio_w64(bar_ + VFU_DB_R_DONE_VALUE, cookie);
    mmio_w32(bar_ + VFU_DB_R_GO, 1);
    double deadline = detail::now_ms() + timeout_ms;
    while (*done != cookie && detail::now_ms() < deadline)
      usleep(100);
    if (*done != cookie) {
      /* The page is leaked: the job may yet finish and store the cookie,
       * and by then freed memory would belong to something else. */
      return {false, "the ringer did not finish in time", 0, 0, 0};
    }
    Result r = {true, nullptr, mmio_r64(bar_ + VFU_DB_R_SENT),
                mmio_r64(bar_ + VFU_DB_R_ERRORS),
                mmio_r32(bar_ + VFU_DB_R_ERRNO)};
    munlock(page, 4096);
    free(page);
    return r;
  }

private:
  uint8_t* bar_ = nullptr;
};

/** Register the probes for kRingee and kRinger. */
inline void register_ringee_probes() {
  probe(kRingee, [] {
    return Ringee::get().why();
  });
  probe(kRinger, [] {
    return pci_find(VFU_DB_PCI_VENDOR, VFU_DB_PCI_DEV_RINGER).empty()
             ? std::string("no vfu-doorbell ringer (1de0:0002)")
             : std::string();
  });
}

} // namespace xmt
