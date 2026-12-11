/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * GPU kernels ring the vfu-doorbell ringee, and the ringee's counters say
 * what arrived.
 *
 * This is the doorbell half of every rocm-xio endpoint with the device
 * taken away: a kernel stores a value to a register in another PCI
 * device's BAR. The ringee decodes each store the way a real device would
 * (an NVMe tail index, an ionic-style keyed register, an event) and keeps
 * per-key counters, so a lost, duplicated, reordered, mis-sized or
 * misplaced write shows up as a number.
 *
 * The matrix is doorbell model x register width x register spacing x the
 * way the kernel stores (the xio.h helpers and the stores the endpoints
 * write out themselves) x thread shape.
 *
 * Each index and keyed case also has a "memory" twin: the same kernel
 * storing to plain host memory. It needs no ringee, so the kernel runs
 * with no VM too, which is where rocjitsu records what it executed. Memory
 * keeps only the last value of each register, so the twin checks where
 * the stores landed and how wide they were: the whole buffer, the gaps
 * between registers and the guard bytes round them included, must be
 * exactly the last values and nothing else. It says nothing about fences:
 * each thread has a register of its own, or, keyed, the threads store to
 * one register on purpose, as the queues of an ionic device do.
 */

#include "xio.h"
#include "xmt-ringee.h"

namespace {

/** How the kernel performs the store. */
enum Writer : uint32_t {
  kPlain,       /* a volatile store */
  kFenced,      /* __threadfence_system, then the store */
  kXioDoorbell, /* xio::XioComDoorbell<T>: a fence and a RELEASE store */
  /* A fence and a SEQ_CST system-scope atomic store, written out. This is
   * what the RDMA endpoints execute, none of which calls an xio.h helper:
   * bnxt::Ops::ring_doorbell (64-bit, bnxt-queue-pair.hip),
   * ionic::Ops::ring_doorbell, ring_doorbell_single and poll_wave_cqes
   * (64-bit, ionic-queue-pair.hip) and ernic::Ops::ring_doorbell (32-bit,
   * ernic-queue-pair.hip). */
  kAtomicSeqCst,
  kXioRing,       /* xio::ringDoorbell(addr, value) */
  kXioRingFenced, /* xio::ringDoorbellFenced(addr, value) */
  kXioRingOffset, /* xio::ringDoorbell(base, offset, value), as nvme-ep */
  kWriters,
};

const char* writer_name(uint32_t w) {
  static const char* names[] = {"plain",          "fenced",   "xio-doorbell",
                                "atomic-seq-cst", "xio-ring", "xio-ring-fenced",
                                "xio-ring-offset"};
  return names[w];
}

/** Whether a writer exists for a register of width bytes. */
bool writer_fits(uint32_t writer, uint32_t width) {
  if (writer >= kXioRing)
    return width == 4;
  if (writer >= kXioDoorbell)
    return width >= 4;
  return true;
}

/** One launch: every thread is a writer with a key of its own. */
struct Job {
  uint8_t* base;     /* GPU address of slot 0 */
  uint8_t* base2;    /* a second window, rung after each store to the first */
  xmt::GateRef gate; /* wait here, report here: see xmt-ringee.h */
  uint32_t width;    /* store width in bytes */
  uint32_t stride;   /* bytes between slots */
  uint32_t count;    /* stores per thread */
  uint32_t writer;   /* Writer */
  uint32_t threads;  /* threads that write; the rest of the grid idles */
  uint32_t start;    /* the index of the first store */
  uint32_t down;     /* the index falls by one a store: a deliberate fault */
  uint32_t seq_step; /* the sequence number rises by this; 1 is correct */
  uint32_t keyed;    /* one register, the queue id in the value */
  uint32_t ring;     /* keyed: the ring field */
  uint32_t qid0;     /* keyed: the queue id of thread 0 */
  uint32_t seq;      /* put a sequence number above the index */
  uint32_t shared;   /* every thread stores to slot 0 */
  uint32_t fixed;    /* store this value every time, not the index */
  uint32_t value;    /* the fixed value */
  uint32_t skew;     /* added to the address: a deliberately bad store */
};

/** The value of thread qid's store number i, laid out as vfu-doorbell.h. */
__host__ __device__ inline uint64_t pack(const Job& j, uint32_t i,
                                         uint32_t qid) {
  if (j.fixed)
    return j.value;
  uint32_t idx = j.down ? j.start - i : j.start + i;
  if (j.width == 1)
    return idx & 0xffu;
  uint64_t v = idx & 0xffffu;
  uint64_t seq = (j.start + i * j.seq_step) & 0xffffu;
  if (j.keyed) {
    v |= (uint64_t)(j.ring & 7u) << 16;
    v |= (uint64_t)((j.qid0 + qid) & 0xffffffu) << 24;
    if (j.seq)
      v |= seq << 48;
    return v;
  }
  if (j.seq && j.width >= 4)
    v |= seq << (j.width * 8u - 16u);
  return v;
}

template <typename T>
__device__ inline void store(uint8_t* p, uint64_t v, uint32_t writer) {
  volatile T* reg = reinterpret_cast<volatile T*>(p);
  if (writer == kFenced)
    __threadfence_system();
  *reg = (T)v;
}

/** The writers a 4-byte and an 8-byte register share. */
template <typename T>
__device__ inline void store_wide(uint8_t* p, uint64_t v, uint32_t writer) {
  switch (writer) {
    case kXioDoorbell:
      xio::XioComDoorbell<T>(reinterpret_cast<T*>(p), (T)v);
      break;
    case kAtomicSeqCst:
      __threadfence_system();
      __hip_atomic_store(reinterpret_cast<T*>(p), (T)v, __ATOMIC_SEQ_CST,
                         __HIP_MEMORY_SCOPE_SYSTEM);
      break;
    default:
      store<T>(p, v, writer);
  }
}

/** One store of j's width to slot of the window at base. */
__device__ inline void put(const Job& j, uint8_t* base, uint32_t slot,
                           uint64_t v) {
  uint32_t off = slot * j.stride + j.skew;
  uint8_t* p = base + off;
  switch (j.width) {
    case 1:
      store<uint8_t>(p, v, j.writer);
      break;
    case 2:
      store<uint16_t>(p, v, j.writer);
      break;
    case 4:
      switch (j.writer) {
        case kXioRing:
          xio::ringDoorbell(reinterpret_cast<volatile uint32_t*>(p),
                            (uint32_t)v);
          break;
        case kXioRingFenced:
          xio::ringDoorbellFenced(reinterpret_cast<volatile uint32_t*>(p),
                                  (uint32_t)v);
          break;
        case kXioRingOffset:
          xio::ringDoorbell(base, off, (uint32_t)v);
          break;
        default:
          store_wide<uint32_t>(p, v, j.writer);
      }
      break;
    default:
      store_wide<uint64_t>(p, v, j.writer);
  }
}

__global__ void ring_kernel(Job j) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= j.threads)
    return;
  uint32_t slot = (j.shared || j.keyed) ? 0 : t;
  xmt::gate_wait(j.gate);
  for (uint32_t i = 0; i < j.count; i++) {
    uint64_t v = pack(j, i, t);
    put(j, j.base, slot, v);
    if (j.base2)
      put(j, j.base2, slot, v);
  }
  xmt::gate_done(j.gate);
}

/** Grid and block size, and how many of the threads write. */
struct Shape {
  uint32_t grid, block, threads;
};

/* One thread; a partial wave; one full wave (wave32); two waves in one
 * workgroup; several workgroups. */
const Shape kShapes[] = {
  {1, 1, 1}, {1, 4, 4}, {1, 32, 32}, {1, 64, 64}, {4, 16, 64}};

/** A job with the fields every case sets, and the index starting at 1. */
Job job_of(uint32_t width, uint32_t stride, uint32_t count, uint32_t writer,
           uint32_t threads) {
  Job j = {};
  j.width = width;
  j.stride = stride;
  j.count = count;
  j.writer = writer;
  j.threads = threads;
  j.start = 1;
  j.seq_step = 1;
  return j;
}

/**
 * Run the job and wait for it. live names the buffers the kernel stores
 * to, which are leaked when the kernel cannot be waited for.
 */
bool launch(xmt::Ctx& ctx, const Shape& s, Job j,
            std::initializer_list<xmt::Buf*> live = {}) {
  auto& gate = xmt::Gate::get();
  j.gate = gate.close();
  if (!j.gate.words) {
    ctx.fail(__FILE__, __LINE__, "no memory for the gate");
    return false;
  }
  hipLaunchKernelGGL(ring_kernel, dim3(s.grid), dim3(s.block), 0, 0, j);
  uint32_t done = gate.open(j.threads);
  if (!xmt::gate_opened(ctx, done, j.threads)) {
    for (xmt::Buf* b : live)
      b->leak();
    return false;
  }
  return xmt::synced(ctx, __FILE__, __LINE__, live);
}

/**
 * launch() for a job that stores to the ringee: wait as well until the
 * ringee has seen every store, and writes more since its last reset.
 */
bool ring(xmt::Ctx& ctx, const Shape& s, const Job& j, uint64_t before = 0) {
  /* Every launch here stores to the ringee, and some cases launch twice
   * in a row, which is what wedges the vfio-user socket. Waiting here
   * covers them all; it costs nothing when the case did other work
   * since its last wait. */
  xmt::Gate::get().quiet();
  if (!launch(ctx, s, j))
    return false;
  uint64_t stores = (uint64_t)j.threads * j.count * (j.base2 ? 2 : 1);
  (void)xmt::Ringee::get().settle(before + stores);
  return true;
}

/** The ringee, with region 0 set to cfg and counters cleared. */
uint8_t* arm(xmt::Ctx& ctx, const xmt::RegionCfg& cfg) {
  auto& ree = xmt::Ringee::get();
  if (!ree.only(cfg)) {
    ctx.fail(__FILE__, __LINE__, "the ringee refused the region");
    return nullptr;
  }
  uint8_t* gpu = ree.gpu();
  if (!gpu)
    ctx.fail(__FILE__, __LINE__, "the ringee BAR has no GPU mapping: %s",
             hipGetErrorString(ree.gpu_error()));
  return gpu;
}

/** The low width bytes of v. */
uint64_t low(uint64_t v, uint32_t width) {
  return width == 8 ? v : v & ((1ull << (width * 8)) - 1);
}

/* Every thread owns one key and stores count values to it, the index
 * rising by one from j.start. Each key of the region must have seen
 * exactly those stores, in order, and hold the last of them whole. */
void check_keys(xmt::Ctx& ctx, const Job& j, const xmt::RegionCfg& cfg,
                unsigned region = 0) {
  auto& ree = xmt::Ringee::get();
  uint64_t total = (uint64_t)j.threads * j.count;
  auto rs = ree.region(region);
  XMT_CHECK_EQ(ctx, rs.writes, total);
  XMT_CHECK_EQ(ctx, rs.bad, 0);
  /* The ringee counts a gap or a late write only where the writer puts
   * a sequence number in the value; without one these say nothing. */
  if (cfg.flags & VFU_DB_FLAG_SEQ) {
    XMT_CHECK_EQ(ctx, rs.gaps, 0);
    XMT_CHECK_EQ(ctx, rs.ooo, 0);
  }
  uint32_t last = j.start + j.count - 1;
  for (uint32_t t = 0; t < j.threads; t++) {
    /* A keyed register's key is slot * 2048 + (queue id & 0xff) * 8 +
     * ring: the ringee keeps the low byte of the queue id only. */
    unsigned key = j.keyed ? ((j.qid0 + t) & 0xffu) * 8u + (j.ring & 7u) : t;
    auto k = ree.key(region, key);
    XMT_CHECK_EQ(ctx, k.count, j.count);
    XMT_CHECK_EQ(ctx, k.last, low(pack(j, j.count - 1, t), j.width));
    if (cfg.model != VFU_DB_MODEL_EVENT) {
      XMT_CHECK_EQ(ctx, k.head, last & (j.width == 1 ? 0xffu : 0xffffu));
      XMT_CHECK_EQ(ctx, k.regress, 0);
    }
    if (cfg.flags & VFU_DB_FLAG_SEQ)
      XMT_CHECK_EQ(ctx, k.last_seq, last & 0xffffu);
    if (ctx.failures() > 4)
      break;
  }
}

/* The memory twin of an ordered case. Guard bytes on both sides of the
 * registers; afterwards the buffer must be the image of the last values:
 * a store of the wrong width, or to the wrong place, changes a byte the
 * image has as zero. */
void run_twin(xmt::Ctx& ctx, const Shape& s, Job j) {
  const size_t guard = 64;
  uint32_t slots = j.keyed ? 1 : s.threads;
  size_t bytes = guard + (size_t)slots * j.stride + guard;
  xmt::Buf reg = xmt::Buf::make(xmt::Place::kRegistered, bytes);
  XMT_HIP(ctx, reg.err);
  j.base = (uint8_t*)reg.gpu + guard;
  if (!launch(ctx, s, j, {&reg}))
    return;
  const uint8_t* got = (const uint8_t*)reg.cpu;
  std::vector<uint8_t> want(bytes, 0);
  if (j.keyed) {
    /* The threads share the register, so it holds the last value of one
     * of them, whole: its index, its sequence number and its queue id. */
    uint64_t v = 0;
    memcpy(&v, got + guard, 8);
    uint32_t t = (uint32_t)((v >> 24) & 0xffffffu) - j.qid0;
    XMT_CHECK(ctx, t < s.threads);
    XMT_CHECK_EQ(ctx, v, pack(j, j.count - 1, t));
    memcpy(want.data() + guard, &v, 8);
  } else {
    for (uint32_t t = 0; t < s.threads; t++) {
      uint64_t v = pack(j, j.count - 1, t);
      memcpy(want.data() + guard + (size_t)t * j.stride, &v, j.width);
    }
  }
  size_t wrong = 0, first = 0;
  for (size_t i = bytes; i-- > 0;)
    if (got[i] != want[i]) {
      wrong++;
      first = i;
    }
  if (wrong)
    ctx.fail(__FILE__, __LINE__,
             "%zu bytes differ from the image, the first at byte %zu: 0x%02x, "
             "not 0x%02x (register 0 is at byte %zu, stride %u)",
             wrong, first, got[first], want[first], guard, j.stride);
}

/** What add_ordered varies beyond the region and the shape. */
struct Order {
  uint32_t writer = kPlain;
  uint32_t count = 4;
  uint32_t start = 1;
  uint32_t ring = 0, qid0 = 0; /* keyed only */
  bool twin = true;
};

void add_ordered(const char* model_name, xmt::RegionCfg cfg, const Shape& s,
                 const Order& o) {
  bool seq = cfg.flags & VFU_DB_FLAG_SEQ;
  std::string tail = xmt::fmt("%s/w%u%s/s%u/%s/g%ux%u/n%u", model_name,
                              cfg.width, seq ? "-seq" : "", cfg.stride,
                              writer_name(o.writer), s.grid, s.block, o.count);
  if (o.start != 1)
    tail += xmt::fmt("/from%u", o.start);
  Job job = job_of(cfg.width, cfg.stride, o.count, o.writer, s.threads);
  job.start = o.start;
  job.keyed = cfg.model == VFU_DB_MODEL_KEYED;
  job.ring = o.ring;
  job.qid0 = o.qid0;
  job.seq = seq;

  xmt::add("doorbell/" + tail, xmt::kGpu | xmt::kRingee, [=](xmt::Ctx& ctx) {
    uint8_t* gpu = arm(ctx, cfg);
    if (!gpu)
      return;
    Job j = job;
    j.base = gpu + cfg.base;
    if (!ring(ctx, s, j))
      return;
    XMT_CHECK_EQ(ctx, xmt::Ringee::get().total_bad(), 0);
    check_keys(ctx, j, cfg);
  });
  if (o.twin)
    xmt::add("doorbell-memory/" + tail, xmt::kGpu, [=](xmt::Ctx& ctx) {
      run_twin(ctx, s, job);
    });
}

/* A job the ringer runs against region 0 of the ringee: count writes of
 * size bytes dealt round nslots registers stride bytes apart. */
void add_ringer(uint32_t size, uint32_t stride, uint32_t nslots,
                uint32_t count) {
  xmt::add(xmt::fmt("doorbell/baseline/ringer-rings-ringee/w%u/s%u/x%u", size,
                    stride, nslots),
           xmt::kRingee | xmt::kRinger, [=](xmt::Ctx& ctx) {
             auto& ree = xmt::Ringee::get();
             xmt::RegionCfg cfg;
             cfg.width = size;
             cfg.stride = stride;
             XMT_REQUIRE(ctx, ree.only(cfg));
             xmt::Ringer ringer;
             std::string why;
             if (!ringer.open_bar(why)) {
               ctx.fail(__FILE__, __LINE__, "%s", why.c_str());
               return;
             }
             XMT_REQUIRE(ctx, ree.phys() != 0);
             xmt::Ringer::Job job;
             job.gpa = ree.phys() + cfg.base;
             job.count = count;
             job.size = size;
             job.stride = stride;
             job.nslots = nslots;
             auto r = ringer.ring(job);
             if (!r.finished) {
               ctx.fail(__FILE__, __LINE__, "%s", r.why);
               return;
             }
             if (r.errors)
               ctx.note("ringer: %llu errors, errno %u",
                        (unsigned long long)r.errors, r.err_no);
             /* The ringer signals it is done by storing into guest RAM,
              * which needs no message, while its stores to the ringee
              * are messages QEMU has still to perform. The cookie can
              * therefore arrive first, as it does under load with the
              * posted shim. */
             if (!ree.settle(count)) {
               ctx.fail(__FILE__, __LINE__,
                        "only %llu of %u writes reached the ringee",
                        (unsigned long long)ree.total_writes(), count);
               return;
             }
             XMT_CHECK_EQ(ctx, r.sent, count);
             XMT_CHECK_EQ(ctx, r.errors, 0);
             XMT_CHECK_EQ(ctx, ree.total_writes(), count);
             XMT_CHECK_EQ(ctx, ree.total_bad(), 0);
             for (uint32_t slot = 0; slot < nslots; slot++) {
               auto k = ree.key(0, slot);
               XMT_CHECK_EQ(ctx, k.count, count / nslots);
               XMT_CHECK_EQ(ctx, k.head, count / nslots);
               XMT_CHECK_EQ(ctx, k.regress, 0);
             }
           });
}

} // namespace

XMT_REGISTER(doorbell) {
  xmt::register_gpu_probes();
  xmt::register_ringee_probes();

  /* The CPU rings first. If this fails the fault is in the VM or the
   * ringee, not in anything a GPU did. */
  xmt::add("doorbell/baseline/cpu-rings-ringee", xmt::kRingee,
           [](xmt::Ctx& ctx) {
             auto& ree = xmt::Ringee::get();
             xmt::RegionCfg cfg;
             XMT_REQUIRE(ctx, ree.only(cfg));
             for (uint32_t i = 1; i <= 8; i++)
               xmt::mmio_w32(ree.cpu() + cfg.base + 4, i);
             XMT_CHECK_EQ(ctx, ree.total_writes(), 8);
             XMT_CHECK_EQ(ctx, ree.total_bad(), 0);
             auto k = ree.key(0, 1);
             XMT_CHECK_EQ(ctx, k.count, 8);
             XMT_CHECK_EQ(ctx, k.head, 8);
           });

  /* The ringer rings next: another device writing the ringee's BAR, as
   * the GPU will, with no GPU. If this fails and the CPU baseline passed,
   * the fault is in device-to-device delivery (QEMU's x-peer-mmio). Every
   * width, then several registers in turn: adjacent ones, which the GPU
   * cannot yet store to from several lanes (known-issues.txt), and ones
   * 8 bytes apart. */
  for (uint32_t size : {1u, 2u, 4u, 8u})
    add_ringer(size, size, 1, 100);
  add_ringer(4, 4, 8, 96);
  add_ringer(4, 8, 8, 96);

  /* index: one register per queue, as NVMe. The registers of a real
   * device are adjacent (stride = width for 4 and 8 bytes), which the
   * emulator cannot yet take from several lanes at once: those cases are
   * in known-issues.txt, and the same sweep runs with the registers
   * spaced, every writer over every shape. That sweep carries sequence
   * numbers, which is the stronger check; without them the value is the
   * one a real device gets, and one thread and two waves are enough. The
   * narrow widths take the two generic writers on the same two shapes. */
  for (uint32_t width : {1u, 2u, 4u, 8u}) {
    for (uint32_t seq : {0u, 1u}) {
      if (seq && width < 4)
        continue;
      for (uint32_t stride : {width, width < 4 ? 4 : 2 * width}) {
        if (width < 4 && stride == width)
          continue;
        xmt::RegionCfg cfg;
        cfg.model = VFU_DB_MODEL_INDEX;
        cfg.flags = seq ? VFU_DB_FLAG_SEQ : 0;
        cfg.width = width;
        cfg.stride = stride;
        for (uint32_t writer = kPlain; writer < kWriters; writer++) {
          if (!writer_fits(writer, width))
            continue;
          for (const Shape& s : kShapes) {
            bool sweep = width >= 4 && stride > width && seq;
            /* Adjacent: every shape for the stores nvme-ep uses. */
            bool core = width == 4 && stride == width &&
                        (writer == kXioDoorbell || writer == kXioRing ||
                         writer == kPlain);
            if (!sweep && !core &&
                !(s.grid == 1 && (s.threads == 1 || s.threads == 64)))
              continue;
            Order o;
            o.writer = writer;
            add_ordered("index", cfg, s, o);
          }
        }
      }
    }
  }

  /* keyed: one 8-byte register shared by many queues, the queue id in the
   * value, as ionic. Every thread is a queue ringing the same register. */
  for (uint32_t seq : {0u, 1u}) {
    xmt::RegionCfg cfg;
    cfg.model = VFU_DB_MODEL_KEYED;
    cfg.flags = seq ? VFU_DB_FLAG_SEQ : 0;
    cfg.width = 8;
    cfg.stride = 8;
    for (uint32_t writer = kPlain; writer <= kAtomicSeqCst; writer++)
      for (const Shape& s : kShapes) {
        /* As for index: every shape with sequence numbers. */
        if (!seq && !(s.grid == 1 && (s.threads == 1 || s.threads == 64)))
          continue;
        Order o;
        o.writer = writer;
        add_ordered("keyed", cfg, s, o);
      }
    /* The fields a real value has and the cases above leave zero: a ring
     * type, and queue ids that need all 24 bits. The ringee keys on the
     * low byte of the queue id, which here runs through 0xff into 0. */
    for (uint32_t writer : {(uint32_t)kXioDoorbell, (uint32_t)kAtomicSeqCst})
      for (const Shape& s : {kShapes[0], kShapes[2], kShapes[4]}) {
        Order o;
        o.writer = writer;
        o.ring = 3;
        o.qid0 = 0x1234f0;
        add_ordered("keyed-ring3-qid1234f0", cfg, s, o);
      }
  }

  /* The index is 16 bits wide (8 for a 1-byte register, which is left
   * out: the ringee compares in 16 bits and would call 255 to 0 a step
   * back). Start 8 short of 65536, so the index and the sequence number
   * wrap half-way: the head must go round, not regress. */
  struct Wrap {
    const char* model_name;
    uint32_t model, width, stride, flags, writer;
  };
  for (const Wrap& w :
       {Wrap{"index", VFU_DB_MODEL_INDEX, 2, 4, 0, kPlain},
        Wrap{"index", VFU_DB_MODEL_INDEX, 4, 8, VFU_DB_FLAG_SEQ, kXioRing},
        Wrap{"index", VFU_DB_MODEL_INDEX, 4, 8, VFU_DB_FLAG_SEQ, kAtomicSeqCst},
        Wrap{"index", VFU_DB_MODEL_INDEX, 8, 16, VFU_DB_FLAG_SEQ, kXioDoorbell},
        Wrap{"index", VFU_DB_MODEL_INDEX, 8, 16, VFU_DB_FLAG_SEQ,
             kAtomicSeqCst},
        Wrap{"keyed", VFU_DB_MODEL_KEYED, 8, 8, VFU_DB_FLAG_SEQ, kXioDoorbell},
        Wrap{"keyed", VFU_DB_MODEL_KEYED, 8, 8, VFU_DB_FLAG_SEQ,
             kAtomicSeqCst}}) {
    xmt::RegionCfg cfg;
    cfg.model = w.model;
    cfg.flags = w.flags;
    cfg.width = w.width;
    cfg.stride = w.stride;
    for (const Shape& s : {kShapes[0], kShapes[2]}) {
      Order o;
      o.writer = w.writer;
      o.count = 16;
      o.start = 0xfff8;
      add_ordered(w.model_name, cfg, s, o);
    }
  }

  /* One long run on a single queue, which wraps on the way. */
  for (uint32_t writer : {(uint32_t)kPlain, (uint32_t)kXioRing}) {
    xmt::RegionCfg cfg;
    cfg.flags = VFU_DB_FLAG_SEQ;
    cfg.stride = 8;
    Order o;
    o.writer = writer;
    o.count = 1000;
    o.start = 65000;
    add_ordered("index", cfg, kShapes[0], o);
  }

  /* event: every store counts, whatever the value. The memory twin would
   * be the index twin again, so there is none. An 8-byte register at
   * stride 8 is the adjacent layout again; stride 16 is the one that
   * runs. */
  for (uint32_t width : {1u, 2u, 4u, 8u}) {
    for (uint32_t stride : {8u, 16u}) {
      if (stride == 16 && width != 8)
        continue;
      xmt::RegionCfg cfg;
      cfg.model = VFU_DB_MODEL_EVENT;
      cfg.width = width;
      cfg.stride = stride;
      for (const Shape& s : {kShapes[0], kShapes[3]}) {
        Order o;
        o.twin = false;
        add_ordered("event", cfg, s, o);
      }
    }
  }

  /* Many writers, one register. No store may be lost. */
  for (const Shape& s : kShapes) {
    if (s.threads == 1)
      continue;
    for (uint32_t writer :
         {(uint32_t)kPlain, (uint32_t)kXioDoorbell, (uint32_t)kAtomicSeqCst}) {
      std::string name = xmt::fmt("doorbell/contended/%s/g%ux%u/n8",
                                  writer_name(writer), s.grid, s.block);
      xmt::add(name, xmt::kGpu | xmt::kRingee, [=](xmt::Ctx& ctx) {
        xmt::RegionCfg cfg;
        cfg.model = VFU_DB_MODEL_EVENT;
        uint8_t* gpu = arm(ctx, cfg);
        if (!gpu)
          return;
        Job j = job_of(4, 4, 8, writer, s.threads);
        j.base = gpu + cfg.base;
        j.shared = 1;
        if (!ring(ctx, s, j))
          return;
        auto& ree = xmt::Ringee::get();
        XMT_CHECK_EQ(ctx, ree.key(0, 0).count, (uint64_t)s.threads * 8);
        XMT_CHECK_EQ(ctx, ree.total_bad(), 0);
      });
    }
  }

  /* match: only one value is a doorbell, as a device with a datamatch
   * register. The right value counts; a wrong one is seen and ignored,
   * and so is the right value with a bit set above it, which a store of
   * the wrong width or a comparison of too few bits would let through.
   * Last, the right value from a whole wave to one 8-byte register. */
  struct Match {
    const char* name;
    uint32_t width, value;
    Shape shape;
  };
  for (const Match& m : {Match{"matching", 1, 0xfa, kShapes[0]},
                         Match{"other-value", 1, 0xfb, kShapes[0]},
                         Match{"matching", 2, 0xfa, kShapes[0]},
                         Match{"other-value", 2, 0xfb, kShapes[0]},
                         Match{"high-bits", 2, 0x1fa, kShapes[0]},
                         Match{"matching", 4, 0xfa, kShapes[0]},
                         Match{"other-value", 4, 0xfb, kShapes[0]},
                         Match{"high-bits", 4, 0x100fa, kShapes[0]},
                         Match{"matching", 8, 0xfa, kShapes[0]},
                         Match{"contended", 8, 0xfa, kShapes[2]}}) {
    std::string name = xmt::fmt("doorbell/match/w%u/%s", m.width, m.name);
    xmt::add(name, xmt::kGpu | xmt::kRingee, [=](xmt::Ctx& ctx) {
      xmt::RegionCfg cfg;
      cfg.model = VFU_DB_MODEL_EVENT;
      cfg.flags = VFU_DB_FLAG_MATCH;
      cfg.width = m.width;
      cfg.stride = 8;
      cfg.match = 0xfa;
      uint8_t* gpu = arm(ctx, cfg);
      if (!gpu)
        return;
      Job j = job_of(m.width, 8, 10, kPlain, m.shape.threads);
      j.base = gpu + cfg.base;
      j.shared = 1;
      j.fixed = 1;
      j.value = m.value;
      if (!ring(ctx, m.shape, j))
        return;
      uint64_t stores = (uint64_t)m.shape.threads * 10;
      bool right = m.value == cfg.match;
      auto rs = xmt::Ringee::get().region(0);
      XMT_CHECK_EQ(ctx, rs.writes, right ? stores : 0);
      XMT_CHECK_EQ(ctx, rs.nomatch, right ? 0 : stores);
      XMT_CHECK_EQ(ctx, rs.bad, 0);
    });
  }

  /* Stores a device must reject, to prove the checks above can fail: the
   * wrong width for the register, an address between two registers, and
   * an address outside every window. */
  struct Bad {
    const char* name;
    uint32_t width, skew;
    bool in_region;
  };
  for (const Bad& b :
       {Bad{"narrow-store", 2, 0, true}, Bad{"wide-store", 8, 0, true},
        Bad{"between-registers", 4, 2, true},
        Bad{"outside-window", 4, 0x4000, false}}) {
    xmt::add(xmt::fmt("doorbell/rejected/%s", b.name), xmt::kGpu | xmt::kRingee,
             [=](xmt::Ctx& ctx) {
               xmt::RegionCfg cfg;
               uint8_t* gpu = arm(ctx, cfg);
               if (!gpu)
                 return;
               Job j = job_of(b.width, 8, 5, kPlain, 1);
               j.base = gpu + cfg.base;
               j.skew = b.skew;
               if (!ring(ctx, kShapes[0], j))
                 return;
               auto& ree = xmt::Ringee::get();
               XMT_CHECK_EQ(ctx, ree.total_writes(), 0);
               XMT_CHECK_EQ(ctx, ree.total_bad(), 5);
               XMT_CHECK_EQ(ctx, ree.region(0).bad, b.in_region ? 5 : 0);
             });
  }

  /* Stores in the wrong order, to prove the order checks can fail. Ten
   * stores to one register: the first sets the key, each of the other
   * nine is one fault of the kind the case is named for. */
  struct Fault {
    const char* name;
    uint32_t down, seq_step;
    uint64_t regress, gaps, ooo;
  };
  for (const Fault& f : {Fault{"index-goes-back", 1, 1, 9, 0, 0},
                         Fault{"sequence-skips", 0, 2, 0, 9, 0},
                         Fault{"sequence-repeats", 0, 0, 0, 0, 9}}) {
    xmt::add(xmt::fmt("doorbell/detected/%s", f.name), xmt::kGpu | xmt::kRingee,
             [=](xmt::Ctx& ctx) {
               xmt::RegionCfg cfg;
               cfg.flags = VFU_DB_FLAG_SEQ;
               cfg.stride = 8;
               uint8_t* gpu = arm(ctx, cfg);
               if (!gpu)
                 return;
               Job j = job_of(4, 8, 10, kPlain, 1);
               j.base = gpu + cfg.base;
               j.start = 100;
               j.seq = 1;
               j.down = f.down;
               j.seq_step = f.seq_step;
               if (!ring(ctx, kShapes[0], j))
                 return;
               auto k = xmt::Ringee::get().key(0, 0);
               XMT_CHECK_EQ(ctx, k.count, 10);
               XMT_CHECK_EQ(ctx, k.regress, f.regress);
               XMT_CHECK_EQ(ctx, k.gaps, f.gaps);
               XMT_CHECK_EQ(ctx, k.ooo, f.ooo);
               auto rs = xmt::Ringee::get().region(0);
               XMT_CHECK_EQ(ctx, rs.gaps, f.gaps);
               XMT_CHECK_EQ(ctx, rs.ooo, f.ooo);
             });
  }

  /* Two regions at once, as a device with an SQ and a CQ doorbell page:
   * a store to one must not be counted by the other. First one launch
   * for each region, with different counts. */
  xmt::add("doorbell/two-regions/no-crosstalk", xmt::kGpu | xmt::kRingee,
           [](xmt::Ctx& ctx) {
             auto& ree = xmt::Ringee::get();
             xmt::RegionCfg a, b;
             b.base = 0x3000;
             b.model = VFU_DB_MODEL_EVENT;
             XMT_REQUIRE(ctx, ree.only(a));
             XMT_REQUIRE(ctx, ree.configure(1, b));
             ree.reset();
             uint8_t* gpu = ree.gpu();
             XMT_REQUIRE(ctx, gpu != nullptr);
             Job j = job_of(4, 4, 7, kPlain, 1);
             j.base = gpu + a.base;
             if (!ring(ctx, kShapes[0], j))
               return;
             j.base = gpu + b.base;
             j.count = 3;
             if (!ring(ctx, kShapes[0], j, 7))
               return;
             XMT_CHECK_EQ(ctx, ree.region(0).writes, 7);
             XMT_CHECK_EQ(ctx, ree.region(1).writes, 3);
             XMT_CHECK_EQ(ctx, ree.total_bad(), 0);
           });

  /* Then both regions from one kernel, each thread ringing its register
   * in the first and then in the second, as a queue that moves its SQ
   * tail and its CQ head in one pass. */
  for (uint32_t writer : {(uint32_t)kXioRing, (uint32_t)kAtomicSeqCst}) {
    for (const Shape& s : {kShapes[0], kShapes[1], kShapes[2]}) {
      std::string name = xmt::fmt("doorbell/two-regions/one-kernel/%s/g%ux%u",
                                  writer_name(writer), s.grid, s.block);
      xmt::add(name, xmt::kGpu | xmt::kRingee, [=](xmt::Ctx& ctx) {
        auto& ree = xmt::Ringee::get();
        xmt::RegionCfg a, b;
        a.stride = b.stride = 8;
        b.base = 0x3000;
        XMT_REQUIRE(ctx, ree.only(a));
        XMT_REQUIRE(ctx, ree.configure(1, b));
        ree.reset();
        uint8_t* gpu = ree.gpu();
        XMT_REQUIRE(ctx, gpu != nullptr);
        Job j = job_of(4, 8, 8, writer, s.threads);
        j.base = gpu + a.base;
        j.base2 = gpu + b.base;
        if (!ring(ctx, s, j))
          return;
        XMT_CHECK_EQ(ctx, ree.total_bad(), 0);
        check_keys(ctx, j, a, 0);
        check_keys(ctx, j, b, 1);
      });
    }
  }
}

XMT_MAIN()
