/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Two emulated GPUs: both are there, each runs kernels, memory of one is
 * reached from the other, and both ring the same device. The cases are
 * ordered from the least to the most demanding of the emulation stack.
 *
 *   device      the count, the properties and the bus addresses
 *   launch      a kernel on each device
 *   select      hipSetDevice back and forth; both devices live at once
 *   host-shared one host buffer, a kernel of each device on its half
 *   concurrent  two kernels running at once, in step through host memory
 *   peer        device memory of one GPU reached from the other: by the
 *               runtime (hipMemcpyPeer), by a kernel, and by a kernel
 *               while a kernel of the owner watches
 *   queue       xio::XioComEnqueue on one device, xio::XioComDequeue on
 *               the same or the other
 *   ringee      each device rings the vfu-doorbell ringee: alone, in
 *               turn, both at once, and one while the host drives the other
 *   roundtrip   the live queue protocol of xmt-queue on both devices at
 *               once, the doorbells in memory or on the ringee
 *
 * "gpu0" and "gpu1" in a case name are the GPUs in PCI slot order, not HIP
 * ordinals: the two devices are probed side by side, so which of them HIP
 * numbers 0 changes from boot to boot.
 *
 * Device memory is zeroed and waited for on its owner before the other GPU
 * touches it, since hipMemset is ordered only on its own device, and is
 * freed on its owner. The peer cases need a real KFD: the local emulator
 * gives each GPU an address space the other cannot reach.
 */

#include <atomic>
#include <thread>
#include <vector>

#include "xio.h"
#include "xmt-ringee.h"

namespace {

__global__ void iota_kernel(uint32_t* out, uint32_t n, uint32_t mul) {
  uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n)
    out[i] = i * mul + 1;
}

/** out[i] = in[i] + add; in or out may be the other device's memory. */
__global__ void add_kernel(const uint32_t* in, uint32_t* out, uint32_t n,
                           uint32_t add) {
  uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n)
    out[i] = in[i] + add;
}

/** One thread stores 1..count to a register, between the gate's halves. */
__global__ void ring_kernel(volatile uint32_t* reg, uint32_t count,
                            xmt::GateRef gate) {
  if (blockIdx.x != 0 || threadIdx.x != 0)
    return;
  xmt::gate_wait(gate);
  for (uint32_t i = 1; i <= count; i++)
    *reg = i;
  xmt::gate_done(gate);
}

/** Wait for *go, then set *done: two kernels on two devices in step. */
__global__ void relay_kernel(volatile uint32_t* go, volatile uint32_t* done,
                             uint32_t value) {
  if (blockIdx.x != 0 || threadIdx.x != 0)
    return;
  for (uint32_t spin = 0; *go == 0 && spin < (1u << 28); spin++) {
  }
  __threadfence_system();
  *done = *go + value;
}

/** The word a slot holds: a function of the thread, slot and position. */
__host__ __device__ inline uint64_t word_at(uint32_t thread, uint32_t slot,
                                            uint32_t word) {
  uint64_t x = ((uint64_t)thread << 40) ^ ((uint64_t)slot << 16) ^ word;
  x ^= x >> 33;
  x *= 0xff51afd7ed558ccdull;
  x ^= x >> 33;
  return x | 1;
}

__global__ void enqueue_kernel(uint8_t* ring, uint32_t depth,
                               uint32_t threads) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= threads)
    return;
  uint64_t entry[8];
  for (uint32_t slot = 0; slot < depth; slot++) {
    for (uint32_t w = 0; w < 8; w++)
      entry[w] = word_at(t, slot, w);
    xio::XioComEnqueue<64, true>(entry, ring + ((size_t)t * depth + slot) * 64);
  }
}

__global__ void dequeue_kernel(const uint8_t* ring, uint64_t* sums,
                               uint32_t depth, uint32_t threads) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= threads)
    return;
  uint64_t entry[8];
  uint64_t sum = 0;
  for (uint32_t slot = 0; slot < depth; slot++) {
    xio::XioComDequeue<64>(ring + ((size_t)t * depth + slot) * 64, entry);
    for (uint32_t w = 0; w < 8; w++)
      sum += entry[w] * (slot * 131u + w + 1);
  }
  sums[t] = sum;
}

/* ---- the live round trip, as in xmt-queue ------------------------------ */

constexpr uint32_t kSqeSize = 64;
constexpr uint32_t kCqeSize = 16;
constexpr uint32_t kDepth = 8;  /* slots in each ring */
constexpr uint32_t kCount = 20; /* entries each queue carries: wraps twice */
/* Doorbell registers 8 bytes apart: see known-issues.txt on stores by
 * several lanes to adjacent registers of a BAR. */
constexpr uint32_t kDbStride = 8;

struct Sqe {
  uint32_t cid;
  uint32_t thread;
  uint64_t payload;
  uint64_t pad[6];
};
static_assert(sizeof(Sqe) == kSqeSize, "Sqe is one submission slot");

/* The phase bit is in the second word, which the device writes last: a
 * consumer that sees the phase flip can read the whole entry. */
struct Cqe {
  uint64_t result;
  uint32_t cid;
  uint16_t thread;
  uint16_t status; /* bit 0: phase */
};
static_assert(sizeof(Cqe) == kCqeSize, "Cqe is one completion slot");

__host__ __device__ inline uint64_t payload_of(uint32_t thread, uint32_t i) {
  return word_at(thread, i, 7);
}
__host__ __device__ inline uint64_t result_of(uint64_t payload) {
  return payload * 0x9e3779b97f4a7c15ull + 1;
}

/** What each GPU thread reports. */
struct Report {
  uint32_t completed;
  uint32_t mismatches;
  uint32_t timeouts;
  uint32_t pad;
};

struct Trip {
  uint8_t* sq;       /* threads * kDepth submission slots */
  uint8_t* cq;       /* threads * kDepth completion slots */
  uint8_t* doorbell; /* queue 0's doorbell register */
  Report* report;
  xmt::GateRef gate; /* see xmt-ringee.h */
  uint32_t threads;
  uint32_t spin; /* polls before a completion counts as timed out */
};

/* Each thread, on a queue pair of its own: post an entry, ring the
 * doorbell, wait for the completion. */
__global__ void roundtrip_kernel(Trip trip) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= trip.threads)
    return;
  uint8_t* sq = trip.sq + (size_t)t * kDepth * kSqeSize;
  uint8_t* cq = trip.cq + (size_t)t * kDepth * kCqeSize;
  uint32_t* doorbell = reinterpret_cast<uint32_t*>(trip.doorbell +
                                                   t * kDbStride);
  Report r = {};
  xmt::gate_wait(trip.gate);
  for (uint32_t i = 0; i < kCount && !r.timeouts; i++) {
    uint32_t slot = i % kDepth;
    Sqe sqe = {};
    sqe.cid = i;
    sqe.thread = t;
    sqe.payload = payload_of(t, i);
    xio::XioComEnqueue<kSqeSize>(&sqe, sq + (size_t)slot * kSqeSize);
    xio::XioComDoorbell<uint32_t>(doorbell, i + 1);

    /* The phase flips each time the ring wraps, starting at 1. */
    uint16_t phase = ((i / kDepth) & 1) ^ 1;
    volatile uint64_t* word1 = reinterpret_cast<volatile uint64_t*>(
      cq + (size_t)slot * kCqeSize + 8);
    uint32_t polls = 0;
    while ((uint16_t)((*word1 >> 48) & 1) != phase && polls < trip.spin)
      polls++;
    if (polls >= trip.spin) {
      r.timeouts++;
      break;
    }
    Cqe cqe;
    xio::XioComDequeue<kCqeSize>(cq + (size_t)slot * kCqeSize, &cqe);
    if (cqe.cid != i || cqe.thread != t ||
        cqe.result != result_of(payload_of(t, i)))
      r.mismatches++;
    r.completed++;
  }
  trip.report[t] = r;
  xmt::gate_done(trip.gate);
}

/* ---- devices ----------------------------------------------------------- */

/**
 * The HIP ordinal of a GPU named by its place in PCI slot order. Should
 * HIP give both the same bus address, the ordinal is the place, and
 * twogpu/device/distinct-bdf fails.
 */
int ordinal(int gpu) {
  static int first = -1;
  if (first < 0) {
    char bdf[2][32] = {};
    for (int d : {0, 1})
      (void)hipDeviceGetPCIBusId(bdf[d], sizeof(bdf[d]), d);
    first = strcmp(bdf[0], bdf[1]) > 0 ? 1 : 0;
  }
  return gpu == 0 ? first : 1 - first;
}

/**
 * Puts HIP back on the device a case started on when the case ends,
 * however it ends: the cases after it, and the gate, expect to start
 * where the binary did. Declared first in a case, so that it acts after
 * everything else of the case has been given back.
 */
struct Home {
  int was = 0;
  Home() {
    (void)hipGetDevice(&was);
  }
  Home(const Home&) = delete;
  Home& operator=(const Home&) = delete;
  ~Home() {
    (void)hipSetDevice(was);
  }
};

/**
 * Select a GPU by its place in slot order.
 * @return false, with the case failed, when HIP refused.
 */
bool on_gpu(xmt::Ctx& ctx, int line, int gpu) {
  hipError_t e = hipSetDevice(ordinal(gpu));
  if (e != hipSuccess)
    ctx.fail(__FILE__, line, "hipSetDevice to gpu%d: %s", gpu,
             hipGetErrorString(e));
  return e == hipSuccess;
}

/**
 * Device memory of one GPU, zeroed. The zeroing has been waited for when
 * make() returns, so the other GPU may store to the memory at once, and
 * the memory is freed on the GPU it came from.
 */
struct DevMem {
  int gpu = 0;
  xmt::Buf buf;

  DevMem() = default;
  DevMem(DevMem&&) = default;
  ~DevMem() {
    if (buf.gpu) {
      (void)hipSetDevice(ordinal(gpu));
      buf.release();
    }
  }

  /** Allocate on a GPU, which is the current device afterwards; buf.err
   * says how it went. */
  static DevMem make(int gpu, size_t bytes) {
    DevMem m;
    m.gpu = gpu;
    hipError_t e = hipSetDevice(ordinal(gpu));
    if (e == hipSuccess) {
      m.buf = xmt::Buf::make(xmt::Place::kDevice, bytes);
      e = m.buf.err;
    }
    if (e == hipSuccess) {
      e = hipDeviceSynchronize();
      /* The zeroing may still be running. */
      if (e != hipSuccess)
        m.buf.leak();
    }
    m.buf.err = e;
    return m;
  }

  template <typename T>
  T* as() const {
    return (T*)buf.gpu;
  }
};

/**
 * One GPU's access to the other's device memory, taken back, from the GPU
 * that was given it, when the case ends.
 */
struct Peer {
  int user = -1, owner = -1;

  Peer() = default;
  Peer(const Peer&) = delete;
  Peer& operator=(const Peer&) = delete;
  ~Peer() {
    (void)disable();
  }

  /** Let GPU user reach memory of GPU owner; user is current afterwards. */
  hipError_t enable(int user_gpu, int owner_gpu) {
    hipError_t e = hipSetDevice(ordinal(user_gpu));
    if (e == hipSuccess)
      e = hipDeviceEnablePeerAccess(ordinal(owner_gpu), 0);
    if (e == hipSuccess) {
      user = user_gpu;
      owner = owner_gpu;
    }
    return e;
  }

  /** Take the access back; the user is the current device afterwards. */
  hipError_t disable() {
    if (user < 0)
      return hipSuccess;
    hipError_t e = hipSetDevice(ordinal(user));
    if (e == hipSuccess)
      e = hipDeviceDisablePeerAccess(ordinal(owner));
    user = -1;
    return e;
  }

  /** Leave the access on: a kernel may still be using it. */
  void leak() {
    user = -1;
  }
};

/**
 * Nothing waits any more for a kernel the case launched: keep what the
 * kernel was given, and have the runner start the next case in a new
 * process.
 */
void strand(xmt::Ctx& ctx, Peer* peer, std::initializer_list<xmt::Buf*> live) {
  for (xmt::Buf* b : live)
    b->leak();
  if (peer)
    peer->leak();
  ctx.abandon();
}

/**
 * hipDeviceSynchronize on the current device.
 * @return false when it failed; the buffers are then leaked, and the
 *         peer access, if any, is left on.
 */
bool waited(xmt::Ctx& ctx, int line, Peer* peer,
            std::initializer_list<xmt::Buf*> live) {
  if (xmt::synced(ctx, __FILE__, line, live))
    return true;
  if (peer)
    peer->leak();
  return false;
}

/** Select a GPU by its place in slot order; returns from the case if not. */
#define ON_GPU(ctx, gpu)                                                       \
  do {                                                                         \
    if (!on_gpu(ctx, __LINE__, gpu))                                           \
      return;                                                                  \
  } while (0)

/**
 * As ON_GPU, for when a kernel the case launched has not been waited for:
 * if the case must return, the peer access (Peer*, or nullptr) and the
 * buffers (Buf*) that kernel was given are kept. See strand().
 */
#define ON_GPU_LIVE(ctx, gpu, peer, ...)                                       \
  do {                                                                         \
    if (!on_gpu(ctx, __LINE__, gpu)) {                                         \
      strand(ctx, peer, {__VA_ARGS__});                                        \
      return;                                                                  \
    }                                                                          \
  } while (0)

/**
 * hipDeviceSynchronize on the current device, naming the peer access
 * (Peer*, or nullptr) and the buffers (Buf*) the kernels were given;
 * returns from the case on failure, with those kept.
 */
#define SYNC(ctx, peer, ...)                                                   \
  do {                                                                         \
    if (!waited(ctx, __LINE__, peer, {__VA_ARGS__}))                           \
      return;                                                                  \
  } while (0)

/**
 * Run iota_kernel over n words on the current device.
 * @return the HIP error, with the count of wrong words in *wrong
 */
hipError_t iota(uint32_t n, uint32_t mul, unsigned* wrong) {
  *wrong = 0;
  xmt::Buf out = xmt::Buf::make(xmt::Place::kDevice, n * 4);
  if (!out.ok())
    return out.err;
  hipLaunchKernelGGL(iota_kernel, dim3((n + 63) / 64), dim3(64), 0, 0,
                     (uint32_t*)out.gpu, n, mul);
  hipError_t e = hipDeviceSynchronize();
  if (e != hipSuccess) {
    out.leak();
    return e;
  }
  std::vector<uint32_t> got(n);
  e = out.get(got.data(), n * 4);
  for (uint32_t i = 0; i < n && e == hipSuccess; i++)
    *wrong += got[i] != i * mul + 1;
  return e;
}

bool run_iota(xmt::Ctx& ctx, int gpu, uint32_t n, uint32_t mul) {
  if (!on_gpu(ctx, __LINE__, gpu))
    return false;
  unsigned wrong = 0;
  hipError_t e = iota(n, mul, &wrong);
  if (e != hipSuccess) {
    ctx.fail(__FILE__, __LINE__, "iota on gpu%d: %s", gpu,
             hipGetErrorString(e));
    return false;
  }
  XMT_CHECK_EQ(ctx, wrong, 0);
  return wrong == 0;
}

/** The ringee's BAR as the current device addresses it. */
hipError_t ringee_bar(uint8_t** bar) {
  void* p = nullptr;
  hipError_t e = hipHostGetDevicePointer(&p, xmt::Ringee::get().cpu(), 0);
  *bar = (uint8_t*)p;
  return e;
}

/** Register key of the ringee's index window, 4 bytes to a register, as
 * the current device addresses it. */
hipError_t ringee_reg(const xmt::RegionCfg& cfg, unsigned key,
                      volatile uint32_t** reg) {
  uint8_t* bar = nullptr;
  hipError_t e = ringee_bar(&bar);
  *reg = (volatile uint32_t*)(bar + cfg.base + key * 4);
  return e;
}

/* ---- the twin round trip ----------------------------------------------- */

/**
 * One GPU's side of the twin round trip: the queues, the doorbells and
 * the reports of its threads in one host buffer, a page or more to each,
 * and the CPU's part as the device behind them.
 */
struct Lane {
  int gpu = 0;
  bool ringee = false; /* the doorbells are ringee registers, not memory */
  uint32_t key0 = 0;   /* ringee: the key of queue 0's register */
  uint32_t threads = 0;
  xmt::Buf mem;
  size_t cq_off = 0, db_off = 0, rep_off = 0;
  Trip trip = {};

  /** Lay the queues out and take their addresses on the lane's GPU. */
  bool make(xmt::Ctx& ctx) {
    auto pages = [](size_t bytes) {
      return (bytes + 4095) / 4096 * 4096;
    };
    cq_off = pages((size_t)threads * kDepth * kSqeSize);
    db_off = cq_off + pages((size_t)threads * kDepth * kCqeSize);
    rep_off = db_off + pages((size_t)threads * kDbStride);
    /* Portable: it is registered on whichever device is current here,
     * and the lane's GPU may be the other one. */
    mem = xmt::Buf::make(xmt::Place::kRegistered,
                         rep_off + pages(threads * sizeof(Report)), true);
    if (!mem.ok()) {
      ctx.fail(__FILE__, __LINE__, "queue memory: %s",
               hipGetErrorString(mem.err));
      return false;
    }
    if (!on_gpu(ctx, __LINE__, gpu))
      return false;
    void* base = nullptr;
    uint8_t* bar = nullptr;
    hipError_t e = hipHostGetDevicePointer(&base, mem.cpu, 0);
    if (e == hipSuccess && ringee)
      e = ringee_bar(&bar);
    if (e != hipSuccess) {
      ctx.fail(__FILE__, __LINE__, "gpu%d has no address for the queues: %s",
               gpu, hipGetErrorString(e));
      return false;
    }
    trip.sq = (uint8_t*)base;
    trip.cq = (uint8_t*)base + cq_off;
    trip.report = (Report*)((uint8_t*)base + rep_off);
    trip.doorbell = ringee ? bar + VFU_DB_RE_WINDOW_BASE + key0 * kDbStride
                           : (uint8_t*)base + db_off;
    trip.threads = threads;
    trip.spin = 1u << 24;
    return true;
  }

  /** The doorbell value of one queue, as the device reads it. A read of
   * a ringee register returns the last value stored to it. */
  uint32_t tail(uint32_t t) {
    if (ringee)
      return xmt::mmio_r32(xmt::Ringee::get().cpu() + VFU_DB_RE_WINDOW_BASE +
                           (key0 + t) * kDbStride) &
             0xffffu;
    return *(volatile uint32_t*)((char*)mem.cpu + db_off + t * kDbStride);
  }

  /** The device completes entry i of queue t. */
  void complete(uint32_t t, uint32_t i) {
    size_t slot = (size_t)t * kDepth + i % kDepth;
    Sqe sqe;
    memcpy(&sqe, (char*)mem.cpu + slot * kSqeSize, sizeof(sqe));
    Cqe cqe = {};
    cqe.result = result_of(sqe.payload);
    cqe.cid = sqe.cid;
    cqe.thread = (uint16_t)sqe.thread;
    cqe.status = ((i / kDepth) & 1) ^ 1;
    volatile uint64_t* out = (volatile uint64_t*)((char*)mem.cpu + cq_off +
                                                  slot * kCqeSize);
    uint64_t words[2];
    memcpy(words, &cqe, sizeof(words));
    out[0] = words[0];
    std::atomic_thread_fence(std::memory_order_seq_cst);
    out[1] = words[1];
  }

  /** Every thread completed every entry, and the ringee, if it is the
   * doorbell, saw each queue's rings in order up to the last. */
  void check(xmt::Ctx& ctx) {
    const Report* r = (const Report*)((const char*)mem.cpu + rep_off);
    uint64_t completed = 0, mismatches = 0, timeouts = 0;
    for (uint32_t t = 0; t < threads; t++) {
      completed += r[t].completed;
      mismatches += r[t].mismatches;
      timeouts += r[t].timeouts;
    }
    XMT_CHECK_EQ(ctx, completed, (uint64_t)threads * kCount);
    XMT_CHECK_EQ(ctx, mismatches, 0);
    XMT_CHECK_EQ(ctx, timeouts, 0);
    for (uint32_t t = 0; ringee && t < threads && ctx.failures() < 4; t++) {
      auto k = xmt::Ringee::get().key(0, key0 + t);
      XMT_CHECK_EQ(ctx, k.count, kCount);
      XMT_CHECK_EQ(ctx, k.head, kCount);
      XMT_CHECK_EQ(ctx, k.regress, 0);
    }
  }
};

/* Both GPUs run the round trip at once, each on queues and doorbells of
 * its own, behind one gate, while one CPU thread is the device for both.
 * first is the GPU launched first; a and b say whether its doorbells and
 * the other's are ringee registers. */
void add_twin(int first, bool a, bool b, uint32_t threads) {
  auto db = [](bool ringee) {
    return ringee ? "ringee" : "memory";
  };
  xmt::add(xmt::fmt("twogpu/roundtrip/gpu%d-%s/gpu%d-%s/t%u", first, db(a),
                    1 - first, db(b), threads),
           xmt::kGpu2 | (a || b ? (unsigned)xmt::kRingee : 0u),
           [=](xmt::Ctx& ctx) {
             Home home;
             auto& ree = xmt::Ringee::get();
             auto& gate = xmt::Gate::get();
             const uint64_t rings = ((uint64_t)a + b) * threads * kCount;
             if (a || b) {
               xmt::RegionCfg cfg;
               cfg.stride = kDbStride;
               XMT_REQUIRE(ctx, ree.only(cfg));
               XMT_REQUIRE(ctx, ree.gpu() != nullptr);
             }
             Lane lane[2];
             for (int l : {0, 1}) {
               lane[l].gpu = l == 0 ? first : 1 - first;
               lane[l].ringee = l == 0 ? a : b;
               lane[l].key0 = l * threads;
               lane[l].threads = threads;
               if (!lane[l].make(ctx))
                 return;
             }
             xmt::GateRef g = gate.close();
             XMT_REQUIRE(ctx, g.words != nullptr);
             lane[0].trip.gate = lane[1].trip.gate = g;
             ON_GPU(ctx, lane[0].gpu);
             hipLaunchKernelGGL(roundtrip_kernel, dim3(1), dim3(threads), 0, 0,
                                lane[0].trip);
             ON_GPU_LIVE(ctx, lane[1].gpu, nullptr, &lane[0].mem, &lane[1].mem);
             hipLaunchKernelGGL(roundtrip_kernel, dim3(1), dim3(threads), 0, 0,
                                lane[1].trip);

             /* The device: for each queue, read the doorbell and complete
              * every entry up to it. */
             std::atomic<bool> stop{false};
             std::atomic<uint64_t> served{0};
             std::thread device([&] {
               std::vector<uint32_t> head(2 * threads, 0);
               while (!stop.load(std::memory_order_relaxed)) {
                 bool idle = true;
                 for (int l : {0, 1})
                   for (uint32_t t = 0; t < threads; t++) {
                     uint32_t& h = head[l * threads + t];
                     uint32_t tail = lane[l].tail(t);
                     while (h != tail && h < kCount) {
                       lane[l].complete(t, h++);
                       served.fetch_add(1, std::memory_order_relaxed);
                       idle = false;
                     }
                   }
                 if (idle)
                   std::this_thread::yield();
               }
             });
             uint32_t done = gate.open(2 * threads, 10000);
             stop = true;
             device.join();
             if (!xmt::gate_opened(ctx, done, 2 * threads)) {
               lane[0].mem.leak();
               lane[1].mem.leak();
               return;
             }
             for (int l : {0, 1}) {
               ON_GPU_LIVE(ctx, lane[l].gpu, nullptr, &lane[0].mem,
                           &lane[1].mem);
               SYNC(ctx, nullptr, &lane[0].mem, &lane[1].mem);
             }
             if (a || b)
               XMT_CHECK(ctx, ree.settle(rings));
             XMT_CHECK_EQ(ctx, served.load(), 2ull * threads * kCount);
             for (int l : {0, 1})
               lane[l].check(ctx);
             if (a || b) {
               XMT_CHECK_EQ(ctx, ree.total_writes(), rings);
               XMT_CHECK_EQ(ctx, ree.total_bad(), 0);
             }
           });
}

const unsigned kPeer = xmt::kGpu2 | xmt::kKfd;
const unsigned kRing = xmt::kGpu2 | xmt::kRingee;

} // namespace

XMT_REGISTER(twogpu) {
  xmt::register_gpu_probes();
  xmt::register_ringee_probes();

  xmt::add("twogpu/device/count", xmt::kGpu2, [](xmt::Ctx& ctx) {
    int n = 0;
    XMT_HIP(ctx, hipGetDeviceCount(&n));
    XMT_CHECK_EQ(ctx, n, 2);
  });

  /* The two are served from one configuration, so they are the same GPU
   * twice over. */
  xmt::add("twogpu/device/properties", xmt::kGpu2, [](xmt::Ctx& ctx) {
    hipDeviceProp_t prop[2] = {};
    for (int d : {0, 1}) {
      XMT_HIP(ctx, hipGetDeviceProperties(&prop[d], d));
      ctx.note("device %d: %s, %s, %zu MiB", d, prop[d].name,
               prop[d].gcnArchName, prop[d].totalGlobalMem >> 20);
      XMT_CHECK(ctx, prop[d].totalGlobalMem != 0);
      XMT_CHECK(ctx, strncmp(prop[d].gcnArchName, "gfx", 3) == 0);
    }
    XMT_CHECK(ctx, strcmp(prop[0].gcnArchName, prop[1].gcnArchName) == 0);
    XMT_CHECK_EQ(ctx, prop[0].totalGlobalMem, prop[1].totalGlobalMem);
  });

  /* Every case here tells the two apart by bus address. */
  xmt::add("twogpu/device/distinct-bdf", xmt::kGpu2, [](xmt::Ctx& ctx) {
    char bdf[2][32] = {};
    for (int d : {0, 1}) {
      XMT_HIP(ctx, hipDeviceGetPCIBusId(bdf[d], sizeof(bdf[d]), d));
      ctx.note("device %d: pci %s", d, bdf[d]);
    }
    XMT_CHECK(ctx, strcmp(bdf[0], bdf[1]) != 0);
    ctx.note("gpu0 is device %d, gpu1 is device %d", ordinal(0), ordinal(1));
    XMT_CHECK(ctx, strcmp(bdf[ordinal(0)], bdf[ordinal(1)]) < 0);
  });

  for (int gpu : {0, 1})
    for (uint32_t n : {1u, 64u, 1000u})
      xmt::add(xmt::fmt("twogpu/launch/gpu%d/n%u", gpu, n), xmt::kGpu2,
               [=](xmt::Ctx& ctx) {
                 Home home;
                 run_iota(ctx, gpu, n, 3 + gpu);
               });

  /* Device selection: back and forth, each launch on the device chosen. */
  xmt::add("twogpu/select/alternate", xmt::kGpu2, [](xmt::Ctx& ctx) {
    Home home;
    for (int round = 0; round < 6; round++) {
      if (!run_iota(ctx, round & 1, 100, 5 + round))
        return;
      int cur = -1;
      XMT_HIP(ctx, hipGetDevice(&cur));
      XMT_CHECK_EQ(ctx, cur, ordinal(round & 1));
    }
  });

  /* Buffers and kernels live on both devices at once. */
  xmt::add("twogpu/select/both-live", xmt::kGpu2, [](xmt::Ctx& ctx) {
    Home home;
    const uint32_t n = 256;
    DevMem mem0 = DevMem::make(0, n * 4);
    XMT_HIP(ctx, mem0.buf.err);
    DevMem mem1 = DevMem::make(1, n * 4);
    XMT_HIP(ctx, mem1.buf.err);
    DevMem* mem[2] = {&mem0, &mem1};
    ON_GPU(ctx, 0);
    hipLaunchKernelGGL(iota_kernel, dim3(n / 64), dim3(64), 0, 0,
                       mem0.as<uint32_t>(), n, 7u);
    ON_GPU_LIVE(ctx, 1, nullptr, &mem0.buf, &mem1.buf);
    hipLaunchKernelGGL(iota_kernel, dim3(n / 64), dim3(64), 0, 0,
                       mem1.as<uint32_t>(), n, 8u);
    for (int gpu : {0, 1}) {
      ON_GPU_LIVE(ctx, gpu, nullptr, &mem0.buf, &mem1.buf);
      SYNC(ctx, nullptr, &mem0.buf, &mem1.buf);
      std::vector<uint32_t> got(n);
      XMT_HIP(ctx, mem[gpu]->buf.get(got.data(), n * 4));
      unsigned wrong = 0;
      for (uint32_t i = 0; i < n; i++)
        wrong += got[i] != i * (7 + gpu) + 1;
      XMT_CHECK_EQ(ctx, wrong, 0);
    }
  });

  /* One host buffer, a kernel of each device on its own half. */
  for (xmt::Place place : xmt::kSharedPlaces)
    xmt::add(xmt::fmt("twogpu/host-shared/%s", xmt::place_name(place)),
             xmt::kGpu2, [=](xmt::Ctx& ctx) {
               Home home;
               const uint32_t n = 128;
               xmt::Buf buf = xmt::Buf::make(place, 2 * n * 4, true);
               XMT_HIP(ctx, buf.err);
               for (int gpu : {0, 1}) {
                 ON_GPU(ctx, gpu);
                 void* p = nullptr;
                 XMT_HIP(ctx, hipHostGetDevicePointer(&p, buf.cpu, 0));
                 ctx.note("gpu%d sees host %p at %p", gpu, buf.cpu, p);
                 hipLaunchKernelGGL(iota_kernel, dim3(n / 64), dim3(64), 0, 0,
                                    (uint32_t*)p + gpu * n, n, 11 + gpu);
                 SYNC(ctx, nullptr, &buf);
               }
               unsigned wrong = 0;
               const uint32_t* host = (const uint32_t*)buf.cpu;
               for (int gpu : {0, 1})
                 for (uint32_t i = 0; i < n; i++)
                   wrong += host[gpu * n + i] != i * (11 + gpu) + 1;
               XMT_CHECK_EQ(ctx, wrong, 0);
             });

  /* Two kernels, one on each device, running at once and in step through
   * host memory: the first waits for the host, the second for the first. */
  for (int a : {0, 1})
    xmt::add(xmt::fmt("twogpu/concurrent/relay/gpu%d-then-gpu%d", a, 1 - a),
             xmt::kGpu2, [=](xmt::Ctx& ctx) {
               Home home;
               int b = 1 - a;
               xmt::Buf buf = xmt::Buf::make(xmt::Place::kPinned, 4096, true);
               XMT_HIP(ctx, buf.err);
               volatile uint32_t* w = (volatile uint32_t*)buf.cpu;
               void* pa = nullptr;
               void* pb = nullptr;
               ON_GPU(ctx, a);
               XMT_HIP(ctx, hipHostGetDevicePointer(&pa, buf.cpu, 0));
               ON_GPU(ctx, b);
               XMT_HIP(ctx, hipHostGetDevicePointer(&pb, buf.cpu, 0));
               hipLaunchKernelGGL(relay_kernel, dim3(1), dim3(1), 0, 0,
                                  (uint32_t*)pb + 1, (uint32_t*)pb + 2, 100u);
               ON_GPU_LIVE(ctx, a, nullptr, &buf);
               hipLaunchKernelGGL(relay_kernel, dim3(1), dim3(1), 0, 0,
                                  (uint32_t*)pa + 0, (uint32_t*)pa + 1, 10u);
               usleep(2000);
               XMT_CHECK_EQ(ctx, w[1], 0);
               XMT_CHECK_EQ(ctx, w[2], 0);
               w[0] = 1;
               SYNC(ctx, nullptr, &buf);
               ON_GPU_LIVE(ctx, b, nullptr, &buf);
               SYNC(ctx, nullptr, &buf);
               XMT_CHECK_EQ(ctx, w[1], 11);
               XMT_CHECK_EQ(ctx, w[2], 111);
             });

  for (int src : {0, 1})
    xmt::add(xmt::fmt("twogpu/peer/can-access/gpu%d-to-gpu%d", src, 1 - src),
             kPeer, [=](xmt::Ctx& ctx) {
               int can = 0;
               XMT_HIP(ctx, hipDeviceCanAccessPeer(&can, ordinal(src),
                                                   ordinal(1 - src)));
               XMT_CHECK_EQ(ctx, can, 1);
             });

  /* hipMemcpyPeer: the runtime moves the bytes. */
  for (int src : {0, 1})
    for (uint32_t bytes : {64u, 4096u, 65536u})
      xmt::add(xmt::fmt("twogpu/peer/memcpy-peer/gpu%d-to-gpu%d/b%u", src,
                        1 - src, bytes),
               kPeer, [=](xmt::Ctx& ctx) {
                 Home home;
                 int dst = 1 - src;
                 std::vector<uint8_t> host(bytes), back(bytes);
                 for (uint32_t i = 0; i < bytes; i++)
                   host[i] = (uint8_t)(i * 7 + src + 1);
                 DevMem from = DevMem::make(src, bytes);
                 XMT_HIP(ctx, from.buf.err);
                 XMT_HIP(ctx, from.buf.put(host.data(), bytes));
                 DevMem to = DevMem::make(dst, bytes);
                 XMT_HIP(ctx, to.buf.err);
                 XMT_HIP(ctx, hipMemcpyPeer(to.buf.gpu, ordinal(dst),
                                            from.buf.gpu, ordinal(src), bytes));
                 XMT_HIP(ctx, to.buf.get(back.data(), bytes));
                 XMT_CHECK(ctx, memcmp(host.data(), back.data(), bytes) == 0);
               });

  /* A kernel of one device reads, or writes, device memory of the other
   * after hipDeviceEnablePeerAccess: the device does the peer access. */
  for (int owner : {0, 1})
    for (bool peer_writes : {false, true})
      for (uint32_t n : {1u, 64u, 2048u})
        xmt::add(xmt::fmt("twogpu/peer/kernel-%s/gpu%d-%s-gpu%d/n%u",
                          peer_writes ? "write" : "read", 1 - owner,
                          peer_writes ? "writes" : "reads", owner, n),
                 kPeer, [=](xmt::Ctx& ctx) {
                   Home home;
                   int peer = 1 - owner;
                   std::vector<uint32_t> host(n), back(n);
                   for (uint32_t i = 0; i < n; i++)
                     host[i] = 0x1000 * (owner + 1) + i;
                   DevMem own = DevMem::make(owner, n * 4);
                   XMT_HIP(ctx, own.buf.err);
                   DevMem mine = DevMem::make(peer, n * 4);
                   XMT_HIP(ctx, mine.buf.err);
                   Peer access;
                   XMT_HIP(ctx, access.enable(peer, owner));
                   DevMem& in = peer_writes ? mine : own;
                   DevMem& out = peer_writes ? own : mine;
                   ON_GPU(ctx, in.gpu);
                   XMT_HIP(ctx, in.buf.put(host.data(), n * 4));
                   ON_GPU(ctx, peer);
                   hipLaunchKernelGGL(add_kernel, dim3((n + 63) / 64), dim3(64),
                                      0, 0, in.as<const uint32_t>(),
                                      out.as<uint32_t>(), n, 5u);
                   SYNC(ctx, &access, &own.buf, &mine.buf);
                   ON_GPU(ctx, out.gpu);
                   XMT_HIP(ctx, out.buf.get(back.data(), n * 4));
                   unsigned wrong = 0;
                   for (uint32_t i = 0; i < n; i++)
                     wrong += back[i] != host[i] + 5;
                   XMT_CHECK_EQ(ctx, wrong, 0);
                   XMT_HIP(ctx, access.disable());
                 });

  /* A kernel of the owner waits on a word of its own device memory that a
   * kernel of the peer stores to: a peer store seen by a running kernel. */
  for (int owner : {0, 1})
    xmt::add(xmt::fmt("twogpu/peer/signal/gpu%d-wakes-gpu%d", 1 - owner, owner),
             kPeer, [=](xmt::Ctx& ctx) {
               Home home;
               int peer = 1 - owner;
               xmt::Buf go = xmt::Buf::make(xmt::Place::kPinned, 4096, true);
               XMT_HIP(ctx, go.err);
               ((volatile uint32_t*)go.cpu)[0] = 7;
               DevMem own = DevMem::make(owner, 4096);
               XMT_HIP(ctx, own.buf.err);
               uint32_t* word = own.as<uint32_t>();
               Peer access;
               XMT_HIP(ctx, access.enable(peer, owner));
               void* pgo = nullptr;
               XMT_HIP(ctx, hipHostGetDevicePointer(&pgo, go.cpu, 0));
               ON_GPU(ctx, owner);
               /* The owner waits for word[0], then word[1] = word[0] + 100. */
               hipLaunchKernelGGL(relay_kernel, dim3(1), dim3(1), 0, 0, word,
                                  word + 1, 100u);
               ON_GPU_LIVE(ctx, peer, &access, &own.buf, &go);
               /* The peer finds go set, so word[0] = 7 + 10 at once. */
               hipLaunchKernelGGL(relay_kernel, dim3(1), dim3(1), 0, 0,
                                  (uint32_t*)pgo, word, 10u);
               SYNC(ctx, &access, &own.buf, &go);
               ON_GPU_LIVE(ctx, owner, &access, &own.buf, &go);
               SYNC(ctx, &access, &own.buf, &go);
               uint32_t got[2] = {};
               XMT_HIP(ctx, own.buf.get(got, 8));
               XMT_CHECK_EQ(ctx, got[0], 17);
               XMT_CHECK_EQ(ctx, got[1], 117);
               XMT_HIP(ctx, access.disable());
             });

  /* The queue primitives across devices: `maker` enqueues into a ring in
   * `owner`'s device memory, `owner` dequeues and checksums. With maker
   * the owner it is the round trip on one device, on each of the two. */
  for (int owner : {0, 1})
    for (int maker : {0, 1})
      for (uint32_t threads : {1u, 32u})
        xmt::add(xmt::fmt("twogpu/queue/gpu%d-enqueues/gpu%d-dequeues/t%u",
                          maker, owner, threads),
                 maker == owner ? (unsigned)xmt::kGpu2 : kPeer,
                 [=](xmt::Ctx& ctx) {
                   Home home;
                   const uint32_t depth = 8, size = 64;
                   DevMem ring = DevMem::make(owner,
                                              (size_t)threads * depth * size);
                   XMT_HIP(ctx, ring.buf.err);
                   DevMem sums = DevMem::make(owner, threads * 8);
                   XMT_HIP(ctx, sums.buf.err);
                   Peer access;
                   if (maker != owner)
                     XMT_HIP(ctx, access.enable(maker, owner));
                   ON_GPU(ctx, maker);
                   hipLaunchKernelGGL(enqueue_kernel, dim3(1), dim3(threads), 0,
                                      0, ring.as<uint8_t>(), depth, threads);
                   SYNC(ctx, &access, &ring.buf, &sums.buf);
                   ON_GPU(ctx, owner);
                   hipLaunchKernelGGL(dequeue_kernel, dim3(1), dim3(threads), 0,
                                      0, ring.as<const uint8_t>(),
                                      sums.as<uint64_t>(), depth, threads);
                   SYNC(ctx, &access, &ring.buf, &sums.buf);
                   std::vector<uint64_t> got(threads);
                   XMT_HIP(ctx, sums.buf.get(got.data(), threads * 8));
                   unsigned wrong = 0;
                   for (uint32_t t = 0; t < threads; t++) {
                     uint64_t want = 0;
                     for (uint32_t slot = 0; slot < depth; slot++)
                       for (uint32_t w = 0; w < size / 8; w++)
                         want += word_at(t, slot, w) * (slot * 131u + w + 1);
                     wrong += got[t] != want;
                   }
                   XMT_CHECK_EQ(ctx, wrong, 0);
                   XMT_HIP(ctx, access.disable());
                 });

  /* Each device rings the ringee, on a register of its own; the ringee
   * counts both. which is the GPU that rings, or 2 for one after the
   * other. */
  for (int which : {0, 1, 2})
    xmt::add(which < 2 ? xmt::fmt("twogpu/ringee/gpu%d-rings", which)
                       : std::string("twogpu/ringee/both-ring-in-turn"),
             kRing, [=](xmt::Ctx& ctx) {
               Home home;
               auto& ree = xmt::Ringee::get();
               auto& gate = xmt::Gate::get();
               xmt::RegionCfg cfg;
               XMT_REQUIRE(ctx, ree.only(cfg));
               XMT_REQUIRE(ctx, ree.gpu() != nullptr);
               const uint32_t count = 8;
               uint64_t expect = 0;
               for (int gpu : {0, 1}) {
                 if (which < 2 && gpu != which)
                   continue;
                 ON_GPU(ctx, gpu);
                 volatile uint32_t* reg = nullptr;
                 XMT_HIP(ctx, ringee_reg(cfg, gpu, &reg));
                 /* A loop of launches that store to a BAR: Gate::quiet. */
                 gate.quiet();
                 xmt::GateRef g = gate.close();
                 XMT_REQUIRE(ctx, g.words != nullptr);
                 hipLaunchKernelGGL(ring_kernel, dim3(1), dim3(1), 0, 0, reg,
                                    count, g);
                 uint32_t done = gate.open(1);
                 if (!xmt::gate_opened(ctx, done, 1) ||
                     !waited(ctx, __LINE__, nullptr, {}))
                   return;
                 expect += count;
                 XMT_CHECK(ctx, ree.settle(expect));
                 auto k = ree.key(0, gpu);
                 XMT_CHECK_EQ(ctx, k.count, count);
                 XMT_CHECK_EQ(ctx, k.head, count);
               }
               XMT_CHECK_EQ(ctx, ree.total_writes(), expect);
               XMT_CHECK_EQ(ctx, ree.total_bad(), 0);
             });

  /* Both devices ring at once: two kernels held at one gate, each with a
   * register of its own. Each store is a message on its own GPU's socket. */
  for (uint32_t count : {1u, 8u, 64u})
    xmt::add(xmt::fmt("twogpu/ringee/both-ring-at-once/n%u", count), kRing,
             [=](xmt::Ctx& ctx) {
               Home home;
               auto& ree = xmt::Ringee::get();
               auto& gate = xmt::Gate::get();
               xmt::RegionCfg cfg;
               XMT_REQUIRE(ctx, ree.only(cfg));
               XMT_REQUIRE(ctx, ree.gpu() != nullptr);
               volatile uint32_t* reg[2] = {};
               for (int gpu : {0, 1}) {
                 ON_GPU(ctx, gpu);
                 XMT_HIP(ctx, ringee_reg(cfg, gpu, &reg[gpu]));
               }
               xmt::GateRef g = gate.close();
               XMT_REQUIRE(ctx, g.words != nullptr);
               /* A case that cannot go on while a kernel is at the gate
                * has left that kernel running. */
               for (int gpu : {0, 1}) {
                 if (!on_gpu(ctx, __LINE__, gpu)) {
                   ctx.abandon();
                   return;
                 }
                 hipLaunchKernelGGL(ring_kernel, dim3(1), dim3(1), 0, 0,
                                    reg[gpu], count, g);
               }
               uint32_t done = gate.open(2);
               if (!xmt::gate_opened(ctx, done, 2))
                 return;
               for (int gpu : {0, 1})
                 if (!on_gpu(ctx, __LINE__, gpu) ||
                     !waited(ctx, __LINE__, nullptr, {}))
                   return;
               XMT_CHECK(ctx, ree.settle(2ull * count));
               for (int gpu : {0, 1}) {
                 auto k = ree.key(0, gpu);
                 XMT_CHECK_EQ(ctx, k.count, count);
                 XMT_CHECK_EQ(ctx, k.head, count);
                 XMT_CHECK_EQ(ctx, k.regress, 0);
               }
               XMT_CHECK_EQ(ctx, ree.total_writes(), 2ull * count);
               XMT_CHECK_EQ(ctx, ree.total_bad(), 0);
             });

  /* One device rings while a host thread keeps the other busy. Launches,
   * waits and copies on the busy device are guest accesses to that GPU,
   * on that GPU's vfio-user socket, and must not disturb the one that
   * rings. HIP's current device is per thread. */
  for (int ringer : {0, 1})
    xmt::add(xmt::fmt("twogpu/ringee/gpu%d-rings-while-gpu%d-works", ringer,
                      1 - ringer),
             kRing, [=](xmt::Ctx& ctx) {
               Home home;
               const uint32_t count = 256;
               int busy = 1 - ringer;
               auto& ree = xmt::Ringee::get();
               auto& gate = xmt::Gate::get();
               xmt::RegionCfg cfg;
               XMT_REQUIRE(ctx, ree.only(cfg));
               XMT_REQUIRE(ctx, ree.gpu() != nullptr);
               ON_GPU(ctx, ringer);
               volatile uint32_t* reg = nullptr;
               XMT_HIP(ctx, ringee_reg(cfg, 0, &reg));
               xmt::GateRef g = gate.close();
               XMT_REQUIRE(ctx, g.words != nullptr);
               hipLaunchKernelGGL(ring_kernel, dim3(1), dim3(1), 0, 0, reg,
                                  count, g);
               std::atomic<bool> stop{false};
               std::atomic<unsigned> rounds{0}, wrong{0}, errors{0};
               std::thread work([&] {
                 if (hipSetDevice(ordinal(busy)) != hipSuccess) {
                   errors++;
                   return;
                 }
                 do {
                   unsigned bad = 0;
                   if (iota(64, 3, &bad) != hipSuccess)
                     errors++;
                   wrong += bad;
                   rounds++;
                 } while (!stop.load() && !errors.load());
               });
               uint32_t done = gate.open(1, 15000);
               stop = true;
               work.join();
               ctx.note("%u launches on gpu%d while gpu%d rang", rounds.load(),
                        busy, ringer);
               XMT_CHECK_EQ(ctx, errors.load(), 0);
               XMT_CHECK_EQ(ctx, wrong.load(), 0);
               if (!xmt::gate_opened(ctx, done, 1) ||
                   !waited(ctx, __LINE__, nullptr, {}))
                 return;
               XMT_CHECK(ctx, ree.settle(count));
               auto k = ree.key(0, 0);
               XMT_CHECK_EQ(ctx, k.count, count);
               XMT_CHECK_EQ(ctx, k.head, count);
               XMT_CHECK_EQ(ctx, ree.total_bad(), 0);
             });

  /* The round trip on both devices at once, with either launched first:
   * doorbells in memory, which needs no VM; one GPU's on the ringee; and
   * both GPUs' on the ringee. */
  for (int first : {0, 1})
    for (uint32_t threads : {1u, 4u}) {
      add_twin(first, false, false, threads);
      add_twin(first, true, false, threads);
      add_twin(first, true, true, threads);
    }
}

XMT_MAIN()
