/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * The queue primitives every rocm-xio endpoint is built from, on their
 * own: xio::XioComEnqueue, xio::XioComDequeue and xio::XioComDoorbell.
 *
 *   enqueue    a kernel writes entries into a ring; the CPU checks them
 *   dequeue    the CPU writes entries; a kernel reads and checksums them
 *   roundtrip  the whole protocol, live: each GPU thread posts an entry,
 *              rings a doorbell and waits for its completion, while a CPU
 *              thread plays the device
 *   windowed   the same, several entries posted for each ring of the
 *              doorbell and reaped together, so that more than one entry
 *              is outstanding and, with a window as deep as the ring, the
 *              ring is full
 *   batch      the same protocol in turns: a kernel posts a batch and
 *              rings, the CPU completes what the doorbell says was
 *              posted, a second kernel reaps the completions
 *
 * The doorbell is a word of memory or, in a micro VM, a register of the
 * vfu-doorbell ringee, whose own count of the rings is checked too. In the
 * live cases the CPU thread reads the ringee's registers all the time the
 * kernel rings it.
 *
 * The matrix is entry size x fence x where the queues live x thread shape
 * x ring depth, so wrap-around and the phase bit are exercised, and the
 * doorbell index is started near 65536 so that it wraps as well.
 */

#include <atomic>
#include <thread>
#include <vector>

#include "xio.h"
#include "xmt-ringee.h"

namespace {

/** The word a slot holds: a function of the thread, slot and position. */
__host__ __device__ inline uint64_t word_at(uint32_t thread, uint32_t slot,
                                            uint32_t word) {
  uint64_t x = ((uint64_t)thread << 40) ^ ((uint64_t)slot << 16) ^ word;
  x ^= x >> 33;
  x *= 0xff51afd7ed558ccdull;
  x ^= x >> 33;
  return x | 1;
}

/* ---- enqueue ----------------------------------------------------------- */

template <uint32_t Size, bool Fence>
__global__ void enqueue_kernel(uint8_t* ring, uint32_t depth,
                               uint32_t threads) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= threads)
    return;
  uint64_t entry[Size / 8];
  for (uint32_t slot = 0; slot < depth; slot++) {
    for (uint32_t w = 0; w < Size / 8; w++)
      entry[w] = word_at(t, slot, w);
    xio::XioComEnqueue<Size, Fence>(entry,
                                    ring + ((size_t)t * depth + slot) * Size);
  }
}

template <uint32_t Size, bool Fence>
void add_enqueue(xmt::Place place, uint32_t threads, uint32_t depth) {
  std::string name = xmt::fmt("queue/enqueue/s%u/%s/%s/t%u/d%u", Size,
                              Fence ? "fence" : "nofence",
                              xmt::place_name(place), threads, depth);
  xmt::add(name, xmt::kGpu, [=](xmt::Ctx& ctx) {
    size_t bytes = (size_t)threads * depth * Size;
    xmt::Buf ring = xmt::Buf::make(place, bytes);
    XMT_HIP(ctx, ring.err);
    hipLaunchKernelGGL((enqueue_kernel<Size, Fence>), dim3(1), dim3(threads), 0,
                       0, (uint8_t*)ring.gpu, depth, threads);
    XMT_SYNC(ctx, &ring);
    std::vector<uint64_t> got(bytes / 8);
    XMT_HIP(ctx, ring.get(got.data(), bytes));
    unsigned wrong = 0;
    for (uint32_t t = 0; t < threads; t++)
      for (uint32_t slot = 0; slot < depth; slot++)
        for (uint32_t w = 0; w < Size / 8; w++)
          wrong += got[((size_t)t * depth + slot) * (Size / 8) + w] !=
                   word_at(t, slot, w);
    XMT_CHECK_EQ(ctx, wrong, 0);
  });
}

/* ---- dequeue ----------------------------------------------------------- */

template <uint32_t Size>
__global__ void dequeue_kernel(const uint8_t* ring, uint64_t* sums,
                               uint32_t depth, uint32_t threads) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= threads)
    return;
  uint64_t entry[Size / 8];
  uint64_t sum = 0;
  for (uint32_t slot = 0; slot < depth; slot++) {
    xio::XioComDequeue<Size>(ring + ((size_t)t * depth + slot) * Size, entry);
    for (uint32_t w = 0; w < Size / 8; w++)
      sum += entry[w] * (slot * 131u + w + 1);
  }
  sums[t] = sum;
}

template <uint32_t Size>
void add_dequeue(xmt::Place place, uint32_t threads, uint32_t depth) {
  std::string name = xmt::fmt("queue/dequeue/s%u/%s/t%u/d%u", Size,
                              xmt::place_name(place), threads, depth);
  xmt::add(name, xmt::kGpu, [=](xmt::Ctx& ctx) {
    size_t bytes = (size_t)threads * depth * Size;
    xmt::Buf ring = xmt::Buf::make(place, bytes);
    XMT_HIP(ctx, ring.err);
    xmt::Buf sums = xmt::Buf::make(xmt::Place::kDevice, threads * 8);
    XMT_HIP(ctx, sums.err);
    std::vector<uint64_t> fill(bytes / 8);
    std::vector<uint64_t> want(threads, 0);
    for (uint32_t t = 0; t < threads; t++)
      for (uint32_t slot = 0; slot < depth; slot++)
        for (uint32_t w = 0; w < Size / 8; w++) {
          uint64_t v = word_at(t, slot, w);
          fill[((size_t)t * depth + slot) * (Size / 8) + w] = v;
          want[t] += v * (slot * 131u + w + 1);
        }
    XMT_HIP(ctx, ring.put(fill.data(), bytes));
    hipLaunchKernelGGL((dequeue_kernel<Size>), dim3(1), dim3(threads), 0, 0,
                       (const uint8_t*)ring.gpu, (uint64_t*)sums.gpu, depth,
                       threads);
    XMT_SYNC(ctx, &ring, &sums);
    std::vector<uint64_t> got(threads);
    XMT_HIP(ctx, sums.get(got.data(), threads * 8));
    unsigned wrong = 0;
    for (uint32_t t = 0; t < threads; t++)
      wrong += got[t] != want[t];
    XMT_CHECK_EQ(ctx, wrong, 0);
  });
}

/* ---- roundtrip --------------------------------------------------------- */

constexpr uint32_t kSqeSize = 64;
constexpr uint32_t kCqeSize = 16;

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
  uint8_t* sq;        /* threads * depth submission slots */
  uint8_t* cq;        /* threads * depth completion slots */
  uint8_t* doorbell;  /* slot 0 of the doorbell registers */
  uint32_t db_stride; /* bytes between two queues' doorbell registers */
  uint32_t db_base;   /* the doorbell index every queue starts from */
  uint32_t first;     /* batch: ring position of this turn's first entry */
  xmt::GateRef gate;  /* see xmt-ringee.h */
  Report* report;
  uint32_t depth;
  uint32_t count;  /* entries each thread posts */
  uint32_t window; /* live: entries posted for each ring of the doorbell */
  uint32_t threads;
  uint32_t spin; /* polls before a completion counts as timed out */
};

/* The live protocol. A window of 1 is lock-step: post, ring, wait. */
__global__ void roundtrip_kernel(Trip trip) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= trip.threads)
    return;
  uint8_t* sq = trip.sq + (size_t)t * trip.depth * kSqeSize;
  uint8_t* cq = trip.cq + (size_t)t * trip.depth * kCqeSize;
  uint32_t* doorbell = reinterpret_cast<uint32_t*>(trip.doorbell +
                                                   t * trip.db_stride);
  Report r = {};
  xmt::gate_wait(trip.gate);
  for (uint32_t i = 0; i < trip.count && !r.timeouts; i += trip.window) {
    uint32_t n = trip.count - i < trip.window ? trip.count - i : trip.window;
    for (uint32_t k = 0; k < n; k++) {
      Sqe sqe = {};
      sqe.cid = i + k;
      sqe.thread = t;
      sqe.payload = payload_of(t, i + k);
      xio::XioComEnqueue<kSqeSize>(&sqe, sq + (size_t)((i + k) % trip.depth) *
                                                kSqeSize);
    }
    xio::XioComDoorbell<uint32_t>(doorbell, (trip.db_base + i + n) & 0xffffu);

    for (uint32_t k = 0; k < n; k++) {
      uint32_t slot = (i + k) % trip.depth;
      /* The phase flips each time the ring wraps, starting at 1. */
      uint16_t phase = (((i + k) / trip.depth) & 1) ^ 1;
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
      if (cqe.cid != i + k || cqe.thread != t ||
          cqe.result != result_of(payload_of(t, i + k)))
        r.mismatches++;
      r.completed++;
    }
  }
  trip.report[t] = r;
  xmt::gate_done(trip.gate);
}

/** One turn of the batch protocol: post trip.count entries and ring. */
__global__ void post_kernel(Trip trip) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= trip.threads)
    return;
  uint8_t* sq = trip.sq + (size_t)t * trip.depth * kSqeSize;
  uint32_t* doorbell = reinterpret_cast<uint32_t*>(trip.doorbell +
                                                   t * trip.db_stride);
  xmt::gate_wait(trip.gate);
  for (uint32_t n = 0; n < trip.count; n++) {
    uint32_t i = trip.first + n;
    Sqe sqe = {};
    sqe.cid = i;
    sqe.thread = t;
    sqe.payload = payload_of(t, i);
    xio::XioComEnqueue<kSqeSize>(&sqe,
                                 sq + (size_t)(i % trip.depth) * kSqeSize);
    xio::XioComDoorbell<uint32_t>(doorbell, (trip.db_base + i + 1) & 0xffffu);
  }
  xmt::gate_done(trip.gate);
}

/** The other turn: read trip.count completions and check each. */
__global__ void reap_kernel(Trip trip) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= trip.threads)
    return;
  uint8_t* cq = trip.cq + (size_t)t * trip.depth * kCqeSize;
  Report r = trip.report[t];
  for (uint32_t n = 0; n < trip.count; n++) {
    uint32_t i = trip.first + n;
    Cqe cqe;
    xio::XioComDequeue<kCqeSize>(cq + (size_t)(i % trip.depth) * kCqeSize,
                                 &cqe);
    uint16_t phase = ((i / trip.depth) & 1) ^ 1;
    if ((cqe.status & 1) != phase) {
      r.timeouts++;
      continue;
    }
    if (cqe.cid != i || cqe.thread != t ||
        cqe.result != result_of(payload_of(t, i)))
      r.mismatches++;
    r.completed++;
  }
  trip.report[t] = r;
}

/** Grid, block and writing threads. */
struct Shape {
  uint32_t grid, block, threads;
};
const Shape kShapes[] = {{1, 1, 1}, {1, 4, 4}, {1, 32, 32}, {2, 32, 64}};

/** One case of the protocol: where, how wide, how deep, how long. */
struct Plan {
  xmt::Place sq_place, cq_place;
  bool ringee; /* the doorbell is a ringee register, not memory */
  Shape shape;
  uint32_t depth;
  uint32_t count;   /* entries each queue carries in all */
  uint32_t db_base; /* the doorbell index every queue starts from */
};

/** The queues and doorbells of one case; they go when it does. */
struct Rig {
  xmt::Buf sq, cq, db, rep;
  Trip trip = {};
  bool ringee = false;
  uint32_t threads = 0, depth = 0;

  bool make(xmt::Ctx& ctx, const Plan& p) {
    ringee = p.ringee;
    threads = p.shape.threads;
    depth = p.depth;
    sq = xmt::Buf::make(p.sq_place, (size_t)threads * depth * kSqeSize);
    cq = xmt::Buf::make(p.cq_place, (size_t)threads * depth * kCqeSize);
    db = xmt::Buf::make(xmt::Place::kRegistered, 4096);
    rep = xmt::Buf::make(xmt::Place::kRegistered, threads * sizeof(Report));
    for (const xmt::Buf* b : {&sq, &cq, &db, &rep})
      if (!b->ok()) {
        ctx.fail(__FILE__, __LINE__, "%s buffer: %s", xmt::place_name(b->place),
                 hipGetErrorString(b->err));
        return false;
      }
    trip.sq = (uint8_t*)sq.gpu;
    trip.cq = (uint8_t*)cq.gpu;
    trip.report = (Report*)rep.gpu;
    trip.depth = depth;
    trip.threads = threads;
    trip.db_base = p.db_base;
    trip.window = 1;
    trip.spin = 1u << 24;
    /* Doorbell registers 8 bytes apart: see known-issues.txt on stores
     * by several lanes to adjacent registers of a BAR. */
    trip.db_stride = 8;
    if (ringee) {
      auto& ree = xmt::Ringee::get();
      xmt::RegionCfg cfg;
      cfg.stride = trip.db_stride;
      if (!ree.only(cfg)) {
        ctx.fail(__FILE__, __LINE__, "the ringee refused the region");
        return false;
      }
      if (!ree.gpu()) {
        ctx.fail(__FILE__, __LINE__, "the ringee BAR has no GPU mapping: %s",
                 hipGetErrorString(ree.gpu_error()));
        return false;
      }
      trip.doorbell = ree.gpu() + cfg.base;
    } else {
      trip.doorbell = (uint8_t*)db.gpu;
    }
    /* A queue that starts part-way holds that index in its doorbell
     * already: the CPU puts it there, as the owner of a live queue has. */
    for (uint32_t t = 0; t < threads && p.db_base; t++) {
      if (ringee)
        xmt::mmio_w32(xmt::Ringee::get().cpu() + VFU_DB_RE_WINDOW_BASE +
                        t * trip.db_stride,
                      tail_after(0));
      else
        *(uint32_t*)((char*)db.cpu + t * trip.db_stride) = tail_after(0);
    }
    return true;
  }

  /** Close the gate for the next launch; false when there is none. */
  bool close_gate(xmt::Ctx& ctx) {
    trip.gate = xmt::Gate::get().close();
    if (!trip.gate.words)
      ctx.fail(__FILE__, __LINE__, "no memory for the gate");
    return trip.gate.words != nullptr;
  }

  /** A kernel may still be using the queues: keep them. */
  void leak() {
    for (xmt::Buf* b : {&sq, &cq, &db, &rep})
      b->leak();
  }

  bool synced(xmt::Ctx& ctx, int line) {
    return xmt::synced(ctx, __FILE__, line, {&sq, &cq, &db, &rep});
  }

  /** Wait for the ringee to have seen rings rings of every queue's
   * doorbell, the CPU's in make() apart. */
  void settle(uint32_t rings) {
    if (ringee)
      (void)xmt::Ringee::get().settle((uint64_t)threads *
                                      (rings + (trip.db_base != 0)));
  }

  /** The doorbell value of one queue, as the device reads it. A read of
   * a ringee register returns the last value stored to it. */
  uint32_t tail(uint32_t t) {
    if (ringee)
      return xmt::mmio_r32(xmt::Ringee::get().cpu() + VFU_DB_RE_WINDOW_BASE +
                           t * trip.db_stride) &
             0xffffu;
    return *(volatile uint32_t*)((char*)db.cpu + t * trip.db_stride);
  }

  /** The doorbell value that says entries [0, n) of a queue are posted. */
  uint32_t tail_after(uint32_t n) const {
    return (trip.db_base + n) & 0xffffu;
  }

  /** The device completes entry i of queue t. */
  void complete(uint32_t t, uint32_t i) {
    uint32_t slot = i % depth;
    Sqe sqe;
    memcpy(&sqe, (char*)sq.cpu + ((size_t)t * depth + slot) * kSqeSize,
           sizeof(sqe));
    Cqe cqe = {};
    cqe.result = result_of(sqe.payload);
    cqe.cid = sqe.cid;
    cqe.thread = (uint16_t)sqe.thread;
    cqe.status = ((i / depth) & 1) ^ 1;
    volatile uint64_t* out = (volatile uint64_t*)((char*)cq.cpu +
                                                  ((size_t)t * depth + slot) *
                                                    kCqeSize);
    uint64_t words[2];
    memcpy(words, &cqe, sizeof(words));
    out[0] = words[0];
    std::atomic_thread_fence(std::memory_order_seq_cst);
    out[1] = words[1];
  }

  /** Each queue carried count entries and rang its doorbell rings
   * times; the device completed served entries over all the queues. */
  void check(xmt::Ctx& ctx, uint32_t count, uint64_t served, uint32_t rings) {
    const Report* r = (const Report*)rep.cpu;
    uint64_t completed = 0, mismatches = 0, timeouts = 0;
    for (uint32_t t = 0; t < threads; t++) {
      completed += r[t].completed;
      mismatches += r[t].mismatches;
      timeouts += r[t].timeouts;
    }
    uint64_t total = (uint64_t)threads * count;
    XMT_CHECK_EQ(ctx, completed, total);
    XMT_CHECK_EQ(ctx, mismatches, 0);
    XMT_CHECK_EQ(ctx, timeouts, 0);
    XMT_CHECK_EQ(ctx, served, total);
    if (ringee) {
      /* The ringee saw every ring, each queue's in order, and the last
       * one carried the index after the last entry. */
      auto& ree = xmt::Ringee::get();
      rings += trip.db_base != 0; /* the CPU's, in make() */
      XMT_CHECK_EQ(ctx, ree.total_writes(), (uint64_t)threads * rings);
      XMT_CHECK_EQ(ctx, ree.total_bad(), 0);
      for (uint32_t t = 0; t < threads && ctx.failures() < 4; t++) {
        auto k = ree.key(0, t);
        XMT_CHECK_EQ(ctx, k.count, rings);
        XMT_CHECK_EQ(ctx, k.head, tail_after(count));
        XMT_CHECK_EQ(ctx, k.regress, 0);
      }
    }
  }
};

std::string trip_name(const char* kind, const Plan& p) {
  std::string name = xmt::fmt("queue/%s/db-%s/sq-%s/cq-%s/g%ux%u/d%u/n%u", kind,
                              p.ringee ? "ringee" : "memory",
                              xmt::place_name(p.sq_place),
                              xmt::place_name(p.cq_place), p.shape.grid,
                              p.shape.block, p.depth, p.count);
  if (p.db_base)
    name += xmt::fmt("/from%u", p.db_base);
  return name;
}

unsigned trip_needs(const Plan& p) {
  return xmt::kGpu | (p.ringee ? (unsigned)xmt::kRingee : 0u);
}

/* The live protocol, window entries for each ring of the doorbell. */
void add_live(const Plan& p, uint32_t window) {
  std::string name = window == 1
                       ? trip_name("roundtrip", p)
                       : trip_name("windowed", p) + xmt::fmt("/w%u", window);
  xmt::add(name, trip_needs(p), [=](xmt::Ctx& ctx) {
    Rig rig;
    if (!rig.make(ctx, p) || !rig.close_gate(ctx))
      return;
    rig.trip.count = p.count;
    rig.trip.window = window;
    const uint32_t threads = p.shape.threads;

    /* The device: for each queue, read the doorbell and complete every
     * entry up to it. */
    std::atomic<bool> stop{false};
    std::atomic<uint64_t> served{0};
    std::thread device([&] {
      std::vector<uint32_t> head(threads, 0);
      while (!stop.load(std::memory_order_relaxed)) {
        bool idle = true;
        for (uint32_t t = 0; t < threads; t++) {
          uint32_t tail = rig.tail(t);
          while (rig.tail_after(head[t]) != tail) {
            rig.complete(t, head[t]++);
            served.fetch_add(1, std::memory_order_relaxed);
            idle = false;
          }
        }
        if (idle)
          std::this_thread::yield();
      }
    });

    hipLaunchKernelGGL(roundtrip_kernel, dim3(p.shape.grid),
                       dim3(p.shape.block), 0, 0, rig.trip);
    uint32_t done = xmt::Gate::get().open(threads, 10000);
    stop = true;
    device.join();
    if (!xmt::gate_opened(ctx, done, threads)) {
      rig.leak();
      return;
    }
    if (!rig.synced(ctx, __LINE__))
      return;
    uint32_t rings = (p.count + window - 1) / window;
    rig.settle(rings);
    rig.check(ctx, p.count, served.load(), rings);
  });
}

void add_batch(const Plan& p, uint32_t batch) {
  xmt::add(trip_name("batch", p) + xmt::fmt("/b%u", batch), trip_needs(p),
           [=](xmt::Ctx& ctx) {
             Rig rig;
             if (!rig.make(ctx, p))
               return;
             rig.trip.count = batch;
             const uint32_t threads = p.shape.threads;
             std::vector<uint32_t> head(threads, 0);
             uint64_t served = 0;
             for (uint32_t turn = 0; turn < p.count / batch; turn++) {
               rig.trip.first = turn * batch;
               /* A loop of launches that store to a BAR: Gate::quiet. */
               if (turn && rig.ringee)
                 xmt::Gate::get().quiet();
               if (!rig.close_gate(ctx))
                 return;
               hipLaunchKernelGGL(post_kernel, dim3(p.shape.grid),
                                  dim3(p.shape.block), 0, 0, rig.trip);
               uint32_t done = xmt::Gate::get().open(threads);
               if (!xmt::gate_opened(ctx, done, threads)) {
                 rig.leak();
                 return;
               }
               if (!rig.synced(ctx, __LINE__))
                 return;
               rig.settle((turn + 1) * batch);
               for (uint32_t t = 0; t < threads; t++) {
                 uint32_t tail = rig.tail(t);
                 XMT_CHECK_EQ(ctx, tail, rig.tail_after((turn + 1) * batch));
                 while (rig.tail_after(head[t]) != tail && head[t] < p.count) {
                   rig.complete(t, head[t]++);
                   served++;
                 }
               }
               hipLaunchKernelGGL(reap_kernel, dim3(p.shape.grid),
                                  dim3(p.shape.block), 0, 0, rig.trip);
               if (!rig.synced(ctx, __LINE__))
                 return;
               if (ctx.failed())
                 break;
             }
             rig.check(ctx, p.count, served, p.count);
           });
}

} // namespace

XMT_REGISTER(queue) {
  xmt::register_gpu_probes();
  xmt::register_ringee_probes();

  for (xmt::Place place : xmt::kAllPlaces) {
    add_enqueue<8, false>(place, 1, 16);
    add_enqueue<16, false>(place, 32, 8);
    add_enqueue<16, true>(place, 32, 8);
    add_enqueue<24, false>(place, 4, 4);
    add_enqueue<32, true>(place, 4, 4);
    add_enqueue<40, false>(place, 4, 4);
    add_enqueue<48, true>(place, 4, 4);
    add_enqueue<64, false>(place, 1, 16);
    add_enqueue<64, true>(place, 1, 16);
    add_enqueue<64, false>(place, 64, 4);
    add_enqueue<64, true>(place, 64, 4);
    add_enqueue<128, true>(place, 4, 4);
    add_enqueue<256, false>(place, 4, 4);
    add_enqueue<256, true>(place, 32, 2);

    add_dequeue<8>(place, 1, 16);
    add_dequeue<16>(place, 32, 8);
    add_dequeue<24>(place, 4, 4);
    add_dequeue<32>(place, 4, 4);
    add_dequeue<40>(place, 4, 4);
    add_dequeue<48>(place, 4, 4);
    add_dequeue<64>(place, 1, 16);
    add_dequeue<64>(place, 64, 4);
    add_dequeue<256>(place, 32, 2);
  }

  const xmt::Place reg = xmt::Place::kRegistered;
  for (xmt::Place sq_place : xmt::kSharedPlaces) {
    for (xmt::Place cq_place : xmt::kSharedPlaces) {
      for (const Shape& s : kShapes) {
        for (bool ringee : {false, true}) {
          auto plan = [&](uint32_t depth, uint32_t count) {
            return Plan{sq_place, cq_place, ringee, s, depth, count, 0};
          };
          /* Depth 2 wraps every other entry; the deeper ring wraps twice
           * and ends mid-ring. A store to the ringee costs far more than
           * one to memory, so its runs are the shorter. */
          add_live(plan(2, ringee ? 5 : 9), 1);
          add_live(plan(ringee ? 8 : 16, ringee ? 20 : 40), 1);
          /* Batches of 3 into a ring of 4: the second and the third turn
           * wrap part-way through the batch. */
          add_batch(plan(4, 9), 3);
          /* A batch as deep as the ring fills it every turn. */
          add_batch(plan(4, 8), 4);
        }
        /* Four entries outstanding in a ring of 8, and a full ring. */
        add_live(Plan{sq_place, cq_place, false, s, 8, 20, 0}, 4);
        add_live(Plan{sq_place, cq_place, false, s, 4, 12, 0}, 4);
      }
    }
  }
  /* The windows again with the ringee as the doorbell. */
  for (const Shape& s : kShapes) {
    add_live(Plan{reg, reg, true, s, 8, 20, 0}, 4);
    add_live(Plan{reg, reg, true, s, 4, 12, 0}, 4);
  }

  /* One long run on a single queue, each way. */
  add_live(Plan{reg, reg, false, kShapes[0], 64, 1000, 0}, 1);
  for (bool ringee : {false, true})
    add_batch(Plan{reg, reg, ringee, kShapes[0], 64, 1000, 0}, 50);

  /* The doorbell index is 16 bits wide and a queue that has been up for a
   * while is past 65536: start 6 short of it, so every queue's index
   * wraps to 0 while entries are outstanding. */
  for (bool ringee : {false, true}) {
    for (const Shape& s : {kShapes[0], kShapes[2]}) {
      add_live(Plan{reg, reg, ringee, s, 8, 20, 65530}, 1);
      add_live(Plan{reg, reg, ringee, s, 8, 20, 65530}, 4);
      add_batch(Plan{reg, reg, ringee, s, 4, 9, 65530}, 3);
    }
  }
}

XMT_MAIN()
