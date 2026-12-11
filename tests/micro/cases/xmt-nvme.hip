/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * A GPU kernel drives NVMe queues.
 *
 * The controller is QEMU's emulated NVMe, with no kernel driver bound;
 * xmt-nvme.h brings it up from user space. A kernel then does what
 * src/endpoints/nvme-ep/nvme-ep.hip does, with the same helpers: it
 * writes SQEs with xio::XioComEnqueue, rings the SQ tail doorbell in BAR0
 * with xio::ringDoorbell, polls the completion queue with
 * xio::XioComDequeue and rings the CQ head doorbell. The CPU checks the
 * data, through a queue of its own.
 *
 * Every nvme/ case that has a kernel shape of its own has an nvme-sim/
 * twin: the same kernel with a CPU thread playing the drive, so the
 * kernel also runs where there is no VM, under the race detector.
 */

#include <atomic>
#include <mutex>
#include <thread>
#include <vector>

#include "xio-data-pattern.hpp"
#include "xio.h"
#include "xmt-nvme.h"
#ifdef XMT_HAVE_NVME_EP
#include "nvme-ep.h"
static_assert(sizeof(struct nvme_sqe) == sizeof(xmt::NvmeSqe), "SQE size");
static_assert(sizeof(struct nvme_cqe) == sizeof(xmt::NvmeCqe), "CQE size");
#endif

namespace {

#ifdef XMT_HAVE_NVME_EP
constexpr bool kHaveEp = true;
#else
constexpr bool kHaveEp = false;
#endif

/** When a lane rings the CQ head doorbell. */
enum : uint32_t {
  kCqDbNone,  /* never: the CQ holds every completion of the case */
  kCqDbBatch, /* once for each batch reaped, as nvme-ep does */
  kCqDbEach,  /* after every completion */
};

const char* cq_db_name(uint32_t policy) {
  switch (policy) {
    case kCqDbNone:
      return "none";
    case kCqDbBatch:
      return "batch";
    default:
      return "each";
  }
}

/** What a thread keeps between launches, and what it reports. */
struct Lane {
  uint32_t tail;         /* SQ tail */
  uint32_t head;         /* CQ head */
  uint32_t reaped;       /* completions consumed since the CQ was made */
  uint32_t submitted;    /* commands posted since the SQ was made */
  uint32_t completed;    /* this launch, for this lane's SQ */
  uint32_t peer;         /* this launch, for the SQ that shares the CQ */
  uint32_t bad_status;   /* completions with a status, this launch */
  uint32_t first_status; /* the first such status field */
  uint32_t bad_cid;      /* completions for a command not outstanding */
  uint32_t timeouts;     /* 1 when the lane gave up on a completion */
  uint32_t sq_head;      /* the SQ head the last completion reported */
  uint32_t peer_sq_head; /* the same for the SQ that shares the CQ */
  uint32_t ep_not_ok;    /* completions nvme-ep's cqeOk rejected */
  uint32_t bad_data;     /* slots the kernel read back wrong */
};

/** One step of a launch: count commands of one opcode on every lane. */
struct Step {
  uint32_t op, count;
};
constexpr uint32_t kSteps = 3;

struct Job {
  uint8_t* sq;       /* lane t's SQ at sq + t * sq_bytes */
  uint8_t* cq;       /* lane t's CQ at cq + t * cq_bytes */
  uint8_t* bar;      /* BAR0, GPU pointer */
  uint8_t* wr;       /* write data; slot i at i * io_pages * 4096 */
  uint8_t* rd;       /* read data, laid out the same */
  uint64_t* wr_phys; /* per slot: io_pages addresses, then its list's */
  uint64_t* rd_phys;
  uint64_t* lists;   /* a page per slot for a PRP list; else nullptr */
  Lane* lane;        /* one per thread */
  xmt::GateRef gate; /* see xmt-ringee.h */
  uint64_t lba;      /* slot i is at lba + i * nlb */
  Step step[kSteps]; /* run in turn; a count of 0 is no step */
  uint32_t sq_bytes, cq_bytes;
  uint32_t qid0; /* lane t drives SQ qid0 + t */
  uint32_t sq_depth, cq_depth;
  uint32_t batch;      /* SQEs per SQ doorbell */
  uint32_t cq_db;      /* kCqDb* */
  uint32_t share;      /* SQs per CQ: 1 or 2 */
  uint32_t nsid;       /* 1, or a wrong one */
  uint32_t nlb;        /* blocks per command */
  uint32_t lba_size;   /* bytes per block */
  uint32_t io_pages;   /* pages of data per command */
  uint32_t span;       /* slots per lane; lane t has slots t * span on */
  uint32_t threads;    /* lanes */
  uint32_t spin;       /* polls of a CQ slot before a lane gives up */
  uint32_t tail_bias;  /* added to the SQ doorbell value: 0, or a wrong one */
  uint32_t admin_tail; /* rung on the admin SQ when every lane is done */
  uint32_t fill;       /* slots a lane fills with xio::dataPattern first */
  uint32_t verify;     /* slots a lane checks with it afterwards */
  uint32_t seed;       /* of that pattern */
  uint32_t ep;         /* 1: build and check with nvme-ep.h's own helpers */
};

/** xio's data pattern for one slot: its seed comes from the slot's LBA,
 * so a block that landed at the wrong LBA does not verify. */
__host__ __device__ bool slot_pattern(bool verify, uint8_t* data,
                                      uint32_t lba_size, uint32_t nlb,
                                      uint64_t lba, uint32_t seed) {
  xio::DataPatternParams p = {};
  p.buffer = data;
  p.size = (size_t)nlb * lba_size;
  p.offset = lba * lba_size;
  p.blockSize = lba_size;
  p.seed = seed;
  return xio::dataPattern(verify, p);
}

/*
 * The loop of nvme-ep's driveEndpoint: post a batch of SQEs, ring the SQ
 * tail doorbell once, reap the batch, ring the CQ head doorbell. Command
 * k of a step uses data slot k % span, so a write step and the read step
 * after it meet in the same slots. A lane that waits spin polls for a
 * completion gives up and says so: a GPU has no clock to wait by.
 *
 * With share == 2, lanes 2k and 2k+1 complete into the CQ of lane 2k,
 * which reaps for both; lane 2k+1 only posts. A launch is then one step,
 * so that nothing is posted on the strength of a completion the other
 * lane consumed.
 *
 * The launch ends with a store the host can see arrive. A device server
 * may send a kernel's stores posted, so the last of them, a CQ head
 * doorbell, can still be on its way when the kernel has ended; arriving
 * after its queue is deleted, it would be taken for a store to the queue
 * the next case makes under the same id. So the launch has one workgroup
 * more than the lanes need, and its first thread waits for every lane to
 * pass gate_done, whose count is the gate's second word, and then rings
 * the admin SQ tail doorbell for an Identify the CPU has posted. Stores
 * of one GPU arrive in the order they were made: when that command has
 * completed, every earlier store has landed. The thread is in a wave of
 * its own because a lane that waited for the lanes of its own wave would
 * hold them where they are.
 */
__global__ void nvme_kernel(Job j) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t == j.threads) {
    /* Only while the gate is at this launch's generation: the count of a
     * later launch is not this one's to act on. */
    volatile uint32_t* done = j.gate.words + 1;
    volatile uint32_t* gen = j.gate.words + 2;
    for (uint32_t spin = 0;
         *done < j.threads && *gen == j.gate.gen && spin < (1u << 28); spin++) {
    }
    if (*done >= j.threads && *gen == j.gate.gen)
      xio::ringDoorbell(j.bar, xmt::kNvmeDoorbells, j.admin_tail);
    xmt::gate_done(j.gate);
  }
  if (t >= j.threads)
    return;
  uint32_t owner = t - t % j.share;
  bool reaps = t == owner;
  uint8_t* sq = j.sq + (size_t)t * j.sq_bytes;
  uint8_t* cq = j.cq + (size_t)owner * j.cq_bytes;
  uint32_t qid = j.qid0 + t;
  /* nvme-ep's layout: doorbellBase + 2 * qid * doorBellStride, and the
   * CQ head one stride further. */
  uint32_t sq_db = xmt::kNvmeDoorbells + 8 * qid;
  uint32_t cq_db = xmt::kNvmeDoorbells + 8 * (j.qid0 + owner) + 4;
  uint32_t io_bytes = j.nlb * j.lba_size;
  size_t slot_bytes = (size_t)j.io_pages * 4096;
  Lane l = j.lane[t];
  l.completed = l.peer = l.bad_status = l.first_status = l.bad_cid = 0;
  l.timeouts = l.ep_not_ok = l.bad_data = 0;

  xmt::gate_wait(j.gate);
  for (uint32_t s = 0; s < j.fill; s++) {
    size_t i = (size_t)t * j.span + s;
    slot_pattern(false, j.wr + i * slot_bytes, j.lba_size, j.nlb,
                 j.lba + i * j.nlb, j.seed);
  }
  /* The commands a completion may be for: those of the batch, or with a
   * shared CQ those of the launch. */
  uint32_t first = l.submitted;
  for (uint32_t st = 0; st < kSteps && !l.timeouts; st++) {
    uint32_t op = j.step[st].op;
    const uint64_t* phys = op == xmt::kNvmeRead ? j.rd_phys : j.wr_phys;
    for (uint32_t n = 0; n < j.step[st].count && !l.timeouts;) {
      uint32_t b = j.step[st].count - n;
      if (b > j.batch)
        b = j.batch;
      if (j.share == 1)
        first = l.submitted;
      for (uint32_t k = 0; k < b; k++) {
        size_t i = (size_t)t * j.span + (n + k) % j.span;
        uint64_t lba = j.lba + i * j.nlb;
        const uint64_t* pages = phys + i * (j.io_pages + 1);
        uint64_t* list = j.lists ? j.lists + i * 512 : nullptr;
        volatile void* slot = sq + (size_t)l.tail * 64;
#ifdef XMT_HAVE_NVME_EP
        if (j.ep) {
          /* The command the way nvme-ep builds it. */
          struct nvme_sqe e = {};
          e.opcode = (uint8_t)op;
          e.command_id = (uint16_t)l.submitted;
          e.nsid = j.nsid;
          if (op != xmt::kNvmeFlush) {
            xio::nvme_ep::sqeSetup(&e, lba, j.nlb);
            if (j.io_pages == 1)
              xio::nvme_ep::calculatePrps(pages[0], io_bytes, &e);
            else
              xio::nvme_ep::calculatePrps(pages[0], io_bytes, &e, list,
                                          pages[j.io_pages], pages, 0);
          }
          xio::XioComEnqueue<sizeof(e)>(&e, slot);
        } else
#endif
        {
          xmt::NvmeSqe sqe = {};
          sqe.opcode = (uint8_t)op;
          sqe.cid = (uint16_t)l.submitted;
          sqe.nsid = j.nsid;
          if (op != xmt::kNvmeFlush) {
            /* One page: PRP1. Two: PRP2 is the second. More: PRP2 is a
             * list of all but the first. */
            sqe.prp1 = pages[0];
            if (j.io_pages == 2) {
              sqe.prp2 = pages[1];
            } else if (j.io_pages > 2) {
              for (uint32_t p = 1; p < j.io_pages; p++)
                list[p - 1] = pages[p];
              sqe.prp2 = pages[j.io_pages];
            }
            sqe.cdw10 = (uint32_t)lba;
            sqe.cdw11 = (uint32_t)(lba >> 32);
            sqe.cdw12 = j.nlb - 1;
          }
          /* No fence: the doorbell helper fences before its store. */
          xio::XioComEnqueue<sizeof(sqe)>(&sqe, slot);
        }
        l.tail = l.tail + 1 == j.sq_depth ? 0 : l.tail + 1;
        l.submitted++;
      }
      xio::ringDoorbell(j.bar, sq_db, l.tail + j.tail_bias);

      uint32_t want = reaps ? b * j.share : 0;
      for (uint32_t k = 0; k < want; k++) {
        /* The phase of a slot flips each time the CQ wraps; it starts 1.
         * Only the CQE's second word is used, the one the phase is in:
         * the drive may still be writing the first. */
        uint16_t phase = ((l.reaped / j.cq_depth) & 1) ^ 1;
        xmt::NvmeCqe cqe;
        uint32_t polls = 0;
        do {
          xio::XioComDequeue<sizeof(cqe)>(cq + (size_t)l.head * 16, &cqe);
        } while ((cqe.status & 1) != phase && ++polls < j.spin);
        if (polls >= j.spin) {
          l.timeouts = 1;
          break;
        }
        if (cqe.status >> 1) {
          if (!l.bad_status)
            l.first_status = cqe.status >> 1;
          l.bad_status++;
        }
#ifdef XMT_HAVE_NVME_EP
        if (j.ep) {
          struct nvme_cqe e;
          __builtin_memcpy(&e, &cqe, sizeof(e));
          if (!xio::nvme_ep::cqeOk(&e))
            l.ep_not_ok++;
        }
#endif
        /* Completions of one batch may arrive in any order. */
        if (cqe.sq_id == qid) {
          if ((uint16_t)(cqe.cid - first) >= (uint16_t)(l.submitted - first))
            l.bad_cid++;
          l.sq_head = cqe.sq_head;
          l.completed++;
        } else if (j.share == 2 && cqe.sq_id == qid + 1) {
          l.peer_sq_head = cqe.sq_head;
          l.peer++;
        } else {
          l.bad_cid++;
        }
        l.head = l.head + 1 == j.cq_depth ? 0 : l.head + 1;
        l.reaped++;
        if (j.cq_db == kCqDbEach)
          xio::ringDoorbell(j.bar, cq_db, l.head);
      }
      if (want && !l.timeouts && j.cq_db == kCqDbBatch)
        xio::ringDoorbell(j.bar, cq_db, l.head);
      n += b;
    }
  }
  for (uint32_t s = 0; s < j.verify && !l.timeouts; s++) {
    size_t i = (size_t)t * j.span + s;
    if (!slot_pattern(true, j.rd + i * slot_bytes, j.lba_size, j.nlb,
                      j.lba + i * j.nlb, j.seed))
      l.bad_data++;
  }
  j.lane[t] = l;
  xmt::gate_done(j.gate);
}

/** Only the doorbell: the CPU wrote the SQE, the GPU rings for it. */
__global__ void ring_kernel(uint8_t* bar, uint32_t offset, uint32_t value,
                            xmt::GateRef gate) {
  xmt::gate_wait(gate);
  xio::ringDoorbell(bar, offset, value);
  xmt::gate_done(gate);
}

/** The word the CPU writes, and expects back, at word of slot. */
uint64_t pattern(size_t slot, uint32_t word, uint32_t salt) {
  uint64_t x = ((uint64_t)slot << 24) ^ ((uint64_t)salt << 12) ^ word;
  x ^= x >> 33;
  x *= 0xff51afd7ed558ccdull;
  x ^= x >> 33;
  return x | 1;
}

/**
 * The CPU posts an Identify Controller on the admin queue and does not
 * ring for it: a kernel will.
 * @return its command id, for identify_landed
 */
uint16_t post_identify() {
  auto& nv = xmt::Nvme::get();
  memset(nv.identify_page(), 0, 4096);
  xmt::NvmeSqe s = {};
  s.opcode = xmt::kNvmeIdentify;
  s.prp1 = nv.identify_phys();
  s.cdw10 = 1;
  return nv.post(nv.admin_queue(), s);
}

/**
 * Reap that Identify.
 * @param ended  the kernel that rings for it has ended
 * @return false when the kernel did not end, or its ring did not arrive
 *         and the case has failed. The CPU has then rung instead, so
 *         that the admin queue is in step for what follows.
 */
bool identify_landed(xmt::Ctx& ctx, uint16_t cid, bool ended) {
  auto& nv = xmt::Nvme::get();
  auto& aq = nv.admin_queue();
  xmt::NvmeCqe cqe = {};
  uint16_t st = ended ? nv.reap(aq, &cqe, 2000) : xmt::kNvmeNoReply;
  if (st == xmt::kNvmeNoReply) {
    if (ended)
      ctx.fail(__FILE__, __LINE__,
               "the kernel's ring of the admin SQ doorbell did not arrive");
    nv.ring_sq(aq);
    if (nv.reap(aq, &cqe) == xmt::kNvmeNoReply)
      aq.dead = true;
    return false;
  }
  XMT_CHECK_EQ(ctx, st, 0);
  XMT_CHECK_EQ(ctx, cqe.cid, cid);
  /* The serial number the micro VM gives its controller. */
  XMT_CHECK_EQ(ctx, memcmp((char*)nv.identify_page() + 4, "XMT0", 4), 0);
  return !ctx.failed();
}

/**
 * The GPU's path to BAR0 with nothing else involved: a kernel rings the
 * admin SQ tail doorbell for an Identify the CPU posted.
 * @return false when the case must stop: it failed, or left a kernel at
 *         the gate
 */
bool gpu_rings_admin(xmt::Ctx& ctx) {
  auto& nv = xmt::Nvme::get();
  auto& gate = xmt::Gate::get();
  if (!nv.gpu()) {
    ctx.fail(__FILE__, __LINE__, "BAR0 has no GPU mapping: %s",
             hipGetErrorString(nv.gpu_error()));
    return false;
  }
  gate.quiet();
  xmt::GateRef g = gate.close();
  if (!g.words) {
    ctx.fail(__FILE__, __LINE__, "no memory for the gate");
    return false;
  }
  uint16_t cid = post_identify();
  hipLaunchKernelGGL(ring_kernel, dim3(1), dim3(1), 0, 0, nv.gpu(),
                     (uint32_t)xmt::kNvmeDoorbells, nv.admin_queue().tail, g);
  uint32_t done = gate.open(1);
  bool ended = xmt::gate_opened(ctx, done, 1) &&
               xmt::synced(ctx, __FILE__, __LINE__, {});
  return identify_landed(ctx, cid, ended);
}

/**
 * A drive played by a CPU thread, for the tier with no VM: the doorbells
 * are words of host memory laid out as BAR0, a PRP is a host pointer, and
 * the medium is a vector. Enough of NVMe for nvme_kernel to run unchanged
 * under the race detector, with the answers QEMU's controller gives.
 */
struct SimDrive {
  static constexpr uint32_t kLbaSize = 512;
  static constexpr uint32_t kLbas = 2048;
  static constexpr uint32_t kMaxQueues = 128;

  ~SimDrive() {
    finish();
  }

  void start(const Job& job, uint8_t* sq, uint8_t* cq, uint8_t* bar) {
    medium_.assign((size_t)kLbas * kLbaSize, 0);
    thread_ = std::thread([=] {
      serve(job, sq, cq, bar);
    });
  }

  void finish() {
    stop_ = true;
    if (thread_.joinable())
      thread_.join();
  }

  /** Commands completed so far. */
  uint64_t served() const {
    return served_.load();
  }

  /** Zero one block of the medium behind the kernel's back. */
  void zero(uint64_t lba) {
    std::lock_guard<std::mutex> lock(mutex_);
    memset(&medium_[lba * kLbaSize], 0, kLbaSize);
  }

private:
  /* The status field for one command, after doing what it says. The
   * checks are in QEMU's order. */
  uint16_t execute(const xmt::NvmeSqe& sqe) {
    if (sqe.opcode == xmt::kNvmeFlush)
      return 0;
    if (sqe.nsid != 1)
      return xmt::kNvmeBadNsid;
    if (sqe.opcode != xmt::kNvmeWrite && sqe.opcode != xmt::kNvmeRead)
      return xmt::kNvmeBadOpcode;
    uint64_t lba = ((uint64_t)sqe.cdw11 << 32) | sqe.cdw10;
    uint64_t nlb = (sqe.cdw12 & 0xffff) + 1;
    if (lba + nlb > kLbas)
      return xmt::kNvmeLbaRange;
    /* PRP1 is a page. PRP2 is the second page of two, or the list of
     * every page after the first. */
    size_t len = nlb * kLbaSize;
    std::lock_guard<std::mutex> lock(mutex_);
    for (size_t done = 0, page = 0; done < len; done += 4096, page++) {
      uint64_t addr = page == 0     ? sqe.prp1
                      : len <= 8192 ? sqe.prp2
                                    : ((const uint64_t*)sqe.prp2)[page - 1];
      size_t n = len - done < 4096 ? len - done : 4096;
      uint8_t* at = &medium_[lba * kLbaSize + done];
      if (sqe.opcode == xmt::kNvmeWrite)
        memcpy(at, (const void*)addr, n);
      else
        memcpy((void*)addr, at, n);
    }
    return 0;
  }

  void serve(const Job& job, uint8_t* sq, uint8_t* cq, uint8_t* bar) {
    /* Per SQ: the head and the tail last rung. Per CQ: the tail, the
     * head last rung and the completions posted since it was made. */
    std::vector<uint32_t> head(job.threads, 0), tail(job.threads, 0),
      ctail(job.threads, 0), chead(job.threads, 0), posted(job.threads, 0);
    while (!stop_.load(std::memory_order_relaxed)) {
      bool idle = true;
      for (uint32_t t = 0; t < job.threads; t++) {
        uint32_t c = t - t % job.share;
        uint32_t qid = job.qid0 + t;
        /* A doorbell value beyond the queue is ignored. */
        uint32_t v = *(volatile uint32_t*)(bar + xmt::kNvmeDoorbells + 8 * qid);
        if (v < job.sq_depth)
          tail[t] = v;
        v = *(volatile uint32_t*)(bar + xmt::kNvmeDoorbells +
                                  8 * (job.qid0 + c) + 4);
        if (v < job.cq_depth)
          chead[c] = v;
        /* A full CQ takes no more until its head doorbell moves. */
        while (head[t] != tail[t] &&
               (ctail[c] + 1) % job.cq_depth != chead[c]) {
          xmt::NvmeSqe sqe;
          memcpy(&sqe, sq + (size_t)t * job.sq_bytes + (size_t)head[t] * 64,
                 sizeof(sqe));
          uint16_t status = execute(sqe);
          head[t] = (head[t] + 1) % job.sq_depth;
          xmt::NvmeCqe cqe = {};
          cqe.sq_head = (uint16_t)head[t];
          cqe.sq_id = (uint16_t)qid;
          cqe.cid = sqe.cid;
          uint16_t phase = ((posted[c] / job.cq_depth) & 1) ^ 1;
          cqe.status = (uint16_t)(status << 1) | phase;
          uint64_t words[2];
          memcpy(words, &cqe, sizeof(words));
          volatile uint64_t* out = (volatile uint64_t*)(cq +
                                                        (size_t)c *
                                                          job.cq_bytes +
                                                        (size_t)ctail[c] * 16);
          /* The word with the phase bit last: the kernel polls it. */
          out[0] = words[0];
          std::atomic_thread_fence(std::memory_order_seq_cst);
          out[1] = words[1];
          ctail[c] = (ctail[c] + 1) % job.cq_depth;
          posted[c]++;
          served_.fetch_add(1, std::memory_order_relaxed);
          idle = false;
        }
      }
      if (idle)
        std::this_thread::yield();
    }
  }

  std::thread thread_;
  std::atomic<bool> stop_{false};
  std::atomic<uint64_t> served_{0};
  std::mutex mutex_; /* the medium */
  std::vector<uint8_t> medium_;
};

/** The shape of one case. */
struct Plan {
  uint32_t grid = 1, block = 1; /* one lane, and one SQ, per thread */
  uint32_t sq = 64, cq = 64;    /* depths */
  uint32_t n = 8;               /* commands per lane in each step */
  uint32_t batch = 4;           /* SQEs per SQ doorbell */
  uint32_t cq_db = kCqDbBatch;
  uint32_t span = 4;        /* data slots per lane */
  uint32_t io_bytes = 4096; /* per command */
  uint32_t share = 1;       /* SQs per CQ */
  bool top_ids = false;     /* the highest queue ids, not the lowest */
  bool split = false;       /* a launch for each step, not one for all */
  bool ep = false;          /* nvme-ep.h's helpers build and check */
  bool sim = false;         /* the simulated drive */
  xmt::DmaKind queues = xmt::DmaKind::kLocked;
  xmt::DmaKind data = xmt::DmaKind::kLocked;
};

Plan plan(uint32_t grid, uint32_t block, uint32_t sq, uint32_t cq, uint32_t n,
          uint32_t batch) {
  Plan p;
  p.grid = grid;
  p.block = block;
  p.sq = sq;
  p.cq = cq;
  p.n = n;
  p.batch = batch;
  return p;
}

/** What a launch is expected to report, when not plain success. */
struct Expect {
  uint16_t status = 0;   /* the status field of every completion */
  bool timeout = false;  /* every lane gives up, with nothing completed */
  uint32_t bad_data = 0; /* slots a lane's own check rejects */
};

size_t pages_up(size_t bytes) {
  return (bytes + 4095) / 4096 * 4096;
}

/**
 * The queues, data and lanes of one case. They go when it does: the
 * queues are deleted, then the memory is given back. The exception is a
 * kernel that may still be running, whose memory is kept; the runner then
 * ends the process, and the next one resets the controller.
 */
struct Rig {
  xmt::Ctx& ctx;
  Plan plan;
  Job job = {};
  /* Declared before the drive, so that the drive's thread has stopped
   * when the memory it serves goes. */
  xmt::Dma qmem; /* every SQ, then every CQ */
  xmt::Dma dmem; /* data, then what only this process and the GPU read */
  SimDrive drive;
  uint32_t lanes = 0;
  size_t slot_bytes = 0, wr_off = 0, rd_off = 0, lane_off = 0, bar_off = 0;
  std::vector<uint32_t> sqids, cqids; /* queues the controller has */
  /** A kernel may still be running: nothing it was given is freed. */
  bool abandoned = false;

  explicit Rig(xmt::Ctx& c) : ctx(c) {
  }
  Rig(const Rig&) = delete;
  Rig& operator=(const Rig&) = delete;

  ~Rig() {
    drive.finish();
    auto& nv = xmt::Nvme::get();
    for (uint32_t id : sqids)
      if (uint16_t st = nv.delete_sq(id))
        ctx.fail(__FILE__, __LINE__, "delete SQ %u: status 0x%x", id, st);
    for (uint32_t id : cqids)
      if (uint16_t st = nv.delete_cq(id))
        ctx.fail(__FILE__, __LINE__, "delete CQ %u: status 0x%x", id, st);
    if (abandoned) {
      qmem.leak();
      dmem.leak();
    }
  }

  uint32_t lba_size() const {
    return plan.sim ? SimDrive::kLbaSize : xmt::Nvme::get().lba_size();
  }
  uint64_t lbas() const {
    return plan.sim ? SimDrive::kLbas : xmt::Nvme::get().lbas();
  }
  uint32_t max_queues() const {
    return plan.sim ? SimDrive::kMaxQueues : xmt::Nvme::get().max_queues();
  }
  /** A queue id this rig does not use, for the CPU's own pair. */
  uint32_t cpu_qid() const {
    return job.qid0 + lanes <= max_queues() ? job.qid0 + lanes : job.qid0 - 1;
  }
  uint8_t* wr(size_t slot) const {
    return (uint8_t*)dmem.cpu + wr_off + slot * slot_bytes;
  }
  uint8_t* rd(size_t slot) const {
    return (uint8_t*)dmem.cpu + rd_off + slot * slot_bytes;
  }
  uint64_t lba(size_t slot) const {
    return job.lba + slot * job.nlb;
  }
  const Lane& lane(uint32_t t) const {
    return ((const Lane*)((char*)dmem.cpu + lane_off))[t];
  }
  /** The CQ of lane 0, which the CPU can read as well as the GPU. */
  volatile xmt::NvmeCqe* cq0() const {
    return (volatile xmt::NvmeCqe*)((char*)qmem.cpu +
                                    (size_t)lanes * job.sq_bytes);
  }

  bool make(const Plan& p) {
    auto& nv = xmt::Nvme::get();
    plan = p;
    lanes = p.grid * p.block;
    uint32_t io_pages = (p.io_bytes + 4095) / 4096;
    size_t slots = (size_t)lanes * p.span;
    slot_bytes = (size_t)io_pages * 4096;
    /* A batch must fit its SQ with a slot to spare, and what a lane
     * reaps before it rings the CQ head must fit the CQ the same way. */
    if (p.batch >= p.sq || p.batch * p.share >= p.cq || lanes % p.share ||
        p.io_bytes % lba_size() || lanes + 1 > max_queues() ||
        64 + slots * (p.io_bytes / lba_size()) > lbas()) {
      ctx.fail(__FILE__, __LINE__, "the plan does not fit the drive");
      return false;
    }
    uint32_t sq_bytes = (uint32_t)pages_up((size_t)p.sq * 64);
    uint32_t cq_bytes = (uint32_t)pages_up((size_t)p.cq * 16);
    size_t table = pages_up(slots * (io_pages + 1) * 8);
    size_t lists = io_pages > 2 ? slots * 4096 : 0;
    wr_off = 0;
    rd_off = slots * slot_bytes;
    size_t wr_tab = 2 * rd_off, rd_tab = wr_tab + table;
    size_t list_off = rd_tab + table;
    lane_off = list_off + lists;
    bar_off = lane_off + pages_up(lanes * sizeof(Lane));
    qmem = xmt::Dma::make((size_t)lanes * (sq_bytes + cq_bytes), p.queues, true,
                          p.sim);
    dmem = xmt::Dma::make(bar_off + (p.sim ? 0x4000 : 0), p.data, true, p.sim);
    for (const xmt::Dma* d : {&qmem, &dmem})
      if (!d->ok()) {
        ctx.fail(__FILE__, __LINE__, "%s memory: %s", xmt::dma_name(d->kind),
                 d->err.c_str());
        return false;
      }
    if (!p.sim && !nv.gpu()) {
      ctx.fail(__FILE__, __LINE__, "BAR0 has no GPU mapping: %s",
               hipGetErrorString(nv.gpu_error()));
      return false;
    }
    uint64_t* wt = (uint64_t*)((char*)dmem.cpu + wr_tab);
    uint64_t* rt = (uint64_t*)((char*)dmem.cpu + rd_tab);
    for (size_t i = 0; i < slots; i++) {
      size_t row = i * (io_pages + 1);
      for (uint32_t pg = 0; pg < io_pages; pg++) {
        wt[row + pg] = dmem.phys(wr_off + i * slot_bytes + pg * 4096);
        rt[row + pg] = dmem.phys(rd_off + i * slot_bytes + pg * 4096);
      }
      /* A slot's writes and reads are never outstanding together, so
       * one list page serves both. */
      if (lists)
        wt[row + io_pages] = rt[row + io_pages] = dmem.phys(list_off +
                                                            i * 4096);
    }
    uint8_t* dgpu = (uint8_t*)dmem.gpu;
    job.sq = (uint8_t*)qmem.gpu;
    job.cq = job.sq + (size_t)lanes * sq_bytes;
    job.bar = p.sim ? dgpu + bar_off : nv.gpu();
    job.wr = dgpu + wr_off;
    job.rd = dgpu + rd_off;
    job.wr_phys = (uint64_t*)(dgpu + wr_tab);
    job.rd_phys = (uint64_t*)(dgpu + rd_tab);
    job.lists = lists ? (uint64_t*)(dgpu + list_off) : nullptr;
    job.lane = (Lane*)(dgpu + lane_off);
    job.lba = 64;
    job.sq_bytes = sq_bytes;
    job.cq_bytes = cq_bytes;
    job.qid0 = p.top_ids ? max_queues() - lanes + 1 : 1;
    job.sq_depth = p.sq;
    job.cq_depth = p.cq;
    job.batch = p.batch;
    job.cq_db = p.cq_db;
    job.share = p.share;
    job.nsid = 1;
    job.nlb = p.io_bytes / lba_size();
    job.lba_size = lba_size();
    job.io_pages = io_pages;
    job.span = p.span;
    job.threads = lanes;
    job.spin = 1u << 22;
    job.ep = p.ep;
    uint8_t* qcpu = (uint8_t*)qmem.cpu;
    if (p.sim) {
      drive.start(job, qcpu, qcpu + (size_t)lanes * sq_bytes,
                  (uint8_t*)dmem.cpu + bar_off);
      return true;
    }
    /* The controller takes a queue as one contiguous range. */
    for (uint32_t t = 0; t < lanes; t++) {
      size_t sq_at = (size_t)t * sq_bytes;
      size_t cq_at = (size_t)lanes * sq_bytes + (size_t)t * cq_bytes;
      if (!qmem.contiguous(sq_at, sq_bytes) ||
          !qmem.contiguous(cq_at, cq_bytes)) {
        ctx.fail(__FILE__, __LINE__,
                 "%s queue memory is not contiguous: a queue over one page "
                 "needs huge pages",
                 xmt::dma_name(qmem.kind));
        return false;
      }
      uint32_t id = job.qid0 + t, cqid = id - t % p.share;
      uint16_t st = 0;
      if (id == cqid) {
        st = nv.create_cq(id, qmem.phys(cq_at), p.cq);
        if (!st)
          cqids.push_back(id);
      }
      if (!st) {
        st = nv.create_sq(id, qmem.phys(sq_at), p.sq, cqid);
        if (!st)
          sqids.push_back(id);
      }
      if (st) {
        ctx.fail(__FILE__, __LINE__, "create queue %u: status 0x%x", id, st);
        return false;
      }
    }
    return true;
  }

  /**
   * One launch: the steps in turn on every lane, then the lanes' reports
   * against want.
   * @return false when the case must stop
   */
  bool run(std::initializer_list<Step> steps, const Expect& want = {}) {
    auto& gate = xmt::Gate::get();
    uint32_t total = 0, nsteps = 0;
    for (Step s : steps) {
      job.step[nsteps++] = s;
      total += s.count;
    }
    for (uint32_t i = nsteps; i < kSteps; i++)
      job.step[i] = {};
    /* See nvme_kernel on a shared CQ. */
    if (plan.share == 2 && (nsteps != 1 || total >= plan.sq)) {
      ctx.fail(__FILE__, __LINE__, "a shared CQ takes one step a launch");
      return false;
    }
    /* A case launches several times, and each launch stores to a BAR.
     * The simulated drive's doorbells are memory. */
    if (!plan.sim)
      gate.quiet();
    job.gate = gate.close();
    if (!job.gate.words) {
      ctx.fail(__FILE__, __LINE__, "no memory for the gate");
      return false;
    }
    /* What the launch rings last: see nvme_kernel. The simulated drive
     * has no admin queue, and the value is read back from its doorbell. */
    uint16_t cid = 0;
    if (plan.sim) {
      job.admin_tail++;
    } else {
      cid = post_identify();
      job.admin_tail = xmt::Nvme::get().admin_queue().tail;
    }
    /* One workgroup more than the lanes: its first thread rings last. */
    hipLaunchKernelGGL(nvme_kernel, dim3(plan.grid + 1), dim3(plan.block), 0, 0,
                       job);
    uint32_t done = gate.open(lanes + 1, 10000);
    bool ended = xmt::gate_opened(ctx, done, lanes + 1) &&
                 xmt::synced(ctx, __FILE__, __LINE__, {});
    abandoned = !ended;
    if (!(plan.sim ? ended : identify_landed(ctx, cid, ended)))
      return false;
    if (plan.sim)
      XMT_CHECK_EQ(ctx,
                   *(volatile uint32_t*)((char*)dmem.cpu + bar_off +
                                         xmt::kNvmeDoorbells),
                   job.admin_tail);
    for (uint32_t t = 0; t < lanes && ctx.failures() < 6; t++) {
      const Lane& l = lane(t);
      bool reaps = t % plan.share == 0;
      uint32_t own = reaps && !want.timeout ? total : 0;
      uint32_t peer = plan.share == 2 ? own : 0;
      XMT_CHECK_EQ(ctx, l.completed, own);
      XMT_CHECK_EQ(ctx, l.peer, peer);
      XMT_CHECK_EQ(ctx, l.bad_status, want.status ? own + peer : 0);
      XMT_CHECK_EQ(ctx, l.first_status, own ? want.status : 0);
      XMT_CHECK_EQ(ctx, l.ep_not_ok, plan.ep && want.status ? own + peer : 0);
      XMT_CHECK_EQ(ctx, l.bad_cid, 0);
      XMT_CHECK_EQ(ctx, l.timeouts, reaps && want.timeout);
      XMT_CHECK_EQ(ctx, l.bad_data, want.bad_data);
      /* The drive had taken every command when it completed the last. */
      if (own)
        XMT_CHECK_EQ(ctx, l.sq_head, l.tail);
      if (peer)
        XMT_CHECK_EQ(ctx, l.peer_sq_head, lane(t + 1).tail);
    }
    return !ctx.failed();
  }

  /** The CPU's pattern in the write data, and a marker in the read data
   * that no read returns. */
  void fill(uint32_t salt) {
    for (size_t i = 0; i < (size_t)lanes * plan.span; i++)
      for (uint32_t w = 0; w < plan.io_bytes / 8; w++)
        ((uint64_t*)wr(i))[w] = pattern(i, w, salt);
    mark_unread();
  }
  void mark_unread() {
    memset(rd(0), 0xa5, (size_t)lanes * plan.span * slot_bytes);
  }

  /** Slots, of the first used of each lane, whose read data is not the
   * CPU's pattern, or that were written beyond the length of the read. */
  unsigned wrong(uint32_t used, uint32_t salt) const {
    unsigned bad = 0;
    for (uint32_t t = 0; t < lanes; t++)
      for (uint32_t k = 0; k < used; k++) {
        size_t i = (size_t)t * plan.span + k;
        bool ok = true;
        for (uint32_t w = 0; w < plan.io_bytes / 8 && ok; w++)
          ok = ((const uint64_t*)rd(i))[w] == pattern(i, w, salt);
        for (size_t b = plan.io_bytes; b < slot_bytes && ok; b++)
          ok = rd(i)[b] == 0xa5;
        bad += !ok;
      }
    return bad;
  }

  /** The witness: the CPU reads the first page of the first and of the
   * last slot written, through a queue of its own. */
  void witness(uint32_t used) {
    xmt::NvmeCpuPair cpu;
    std::string err = cpu.open(cpu_qid(), 4);
    if (!err.empty()) {
      ctx.fail(__FILE__, __LINE__, "%s", err.c_str());
      return;
    }
    uint32_t bytes = plan.io_bytes < 4096 ? plan.io_bytes : 4096;
    for (size_t i : {(size_t)0, (size_t)(lanes - 1) * plan.span + used - 1}) {
      XMT_CHECK_EQ(ctx, cpu.rw(false, lba(i), bytes / lba_size()), 0);
      XMT_CHECK_EQ(ctx, memcmp(cpu.q.data(1), wr(i), bytes), 0);
    }
    XMT_CHECK_EQ(ctx, cpu.close(), 0);
  }

  /** The CPU writes the first used slots of each lane, straight from the
   * write data, a page a command, through a queue of its own. */
  void cpu_writes(uint32_t used) {
    auto& nv = xmt::Nvme::get();
    xmt::NvmeCpuPair cpu;
    std::string err = cpu.open(cpu_qid(), 4);
    if (!err.empty()) {
      ctx.fail(__FILE__, __LINE__, "%s", err.c_str());
      return;
    }
    for (uint32_t t = 0; t < lanes && !ctx.failed(); t++)
      for (uint32_t k = 0; k < used; k++) {
        size_t i = (size_t)t * plan.span + k;
        for (uint32_t at = 0; at < plan.io_bytes; at += 4096) {
          uint32_t bytes = plan.io_bytes - at < 4096 ? plan.io_bytes - at
                                                     : 4096;
          XMT_CHECK_EQ(ctx,
                       nv.rw(cpu.q, true, lba(i) + at / lba_size(),
                             bytes / lba_size(),
                             dmem.phys(wr_off + i * slot_bytes + at)),
                       0);
        }
      }
    XMT_CHECK_EQ(ctx, cpu.close(), 0);
  }
};

const char* root(bool sim) {
  return sim ? "nvme-sim" : "nvme";
}

unsigned needs(bool sim) {
  return sim ? (unsigned)xmt::kGpu : xmt::kGpu | xmt::kNvme;
}

uint32_t used_slots(const Plan& p) {
  return p.n < p.span ? p.n : p.span;
}

/* Write through the GPU, flush, read back through the GPU, compare on
 * the CPU, and let the CPU read the drive itself as a witness. */
void rw_case(xmt::Ctx& ctx, const Plan& p) {
  if (p.ep && !kHaveEp) {
    ctx.skip("built without nvme-ep-generated.h");
    return;
  }
  /* With no CQ head doorbell the CQ must hold the whole case. */
  XMT_REQUIRE(ctx, p.cq_db != kCqDbNone || 2 * p.n + 1 < p.cq);
  Rig rig(ctx);
  if (!rig.make(p))
    return;
  const uint32_t salt = p.n * 31 + p.batch;
  const Step w = {xmt::kNvmeWrite, p.n}, f = {xmt::kNvmeFlush, 1},
             r = {xmt::kNvmeRead, p.n};
  rig.fill(salt);
  /* Launch by launch, a lane picks its queues up where it left them. */
  bool ok = p.split ? rig.run({w}) && rig.run({f}) && rig.run({r})
                    : rig.run({w, f, r});
  if (!ok)
    return;
  XMT_CHECK_EQ(ctx, rig.wrong(used_slots(p), salt), 0);
  if (p.sim) {
    rig.drive.finish();
    XMT_CHECK_EQ(ctx, rig.drive.served(), (uint64_t)rig.lanes * (2 * p.n + 1));
  } else {
    rig.witness(used_slots(p));
  }
}

/** Register a write-flush-read case, and its twin when it has one. */
void add_rw(const std::string& tail, Plan p, bool twin) {
  for (bool sim : {false, true}) {
    if (sim && !twin)
      continue;
    p.sim = sim;
    xmt::add(root(sim) + ("/" + tail), needs(sim), [=](xmt::Ctx& ctx) {
      rw_case(ctx, p);
    });
  }
}

std::string shape_name(const Plan& p) {
  return xmt::fmt("g%ux%u", p.grid, p.block);
}

/* Depths, with counts that wrap both rings and end part-way round. */
void add_depth(Plan p, bool twin) {
  add_rw(xmt::fmt("depth/sq%u/cq%u/n%u/b%u%s", p.sq, p.cq, p.n, p.batch,
                  p.queues == xmt::DmaKind::kHuge ? "/huge" : ""),
         p, twin);
}

/* The CPU writes through its own queue; the GPU reads. */
void add_cpu_writes(uint32_t io_bytes) {
  Plan p = plan(1, 2, 64, 64, 2, 2);
  p.span = 2;
  p.io_bytes = io_bytes;
  xmt::add(xmt::fmt("nvme/data/cpu-writes-gpu-reads/%ub", io_bytes),
           needs(false), [=](xmt::Ctx& ctx) {
             Rig rig(ctx);
             if (!rig.make(p))
               return;
             rig.fill(io_bytes);
             rig.cpu_writes(p.n);
             if (ctx.failed() || !rig.run({{xmt::kNvmeRead, p.n}}))
               return;
             XMT_CHECK_EQ(ctx, rig.wrong(p.n, io_bytes), 0);
           });
}

/* The GPU fills the write data with xio::dataPattern, writes it, reads it
 * back and verifies it itself; the CPU verifies both buffers as well. */
void add_pattern(uint32_t io_bytes, uint32_t block, uint32_t n, bool sim) {
  Plan p = plan(1, block, 64, 64, n, n);
  p.span = n;
  p.io_bytes = io_bytes;
  p.sim = sim;
  xmt::add(xmt::fmt("%s/data/pattern/%ub", root(sim), io_bytes), needs(sim),
           [=](xmt::Ctx& ctx) {
             Rig rig(ctx);
             if (!rig.make(p))
               return;
             rig.job.seed = 0x5eed;
             rig.job.fill = rig.job.verify = p.n;
             rig.mark_unread();
             if (!rig.run({{xmt::kNvmeWrite, p.n},
                           {xmt::kNvmeFlush, 1},
                           {xmt::kNvmeRead, p.n}}))
               return;
             unsigned bad = 0;
             for (size_t i = 0; i < (size_t)rig.lanes * p.span; i++)
               for (uint8_t* data : {rig.wr(i), rig.rd(i)})
                 bad += !slot_pattern(true, data, rig.job.lba_size, rig.job.nlb,
                                      rig.lba(i), rig.job.seed);
             XMT_CHECK_EQ(ctx, bad, 0);
           });
}

/* The kernel's own verify must be able to fail: one block is zeroed
 * behind its back, and it must reject exactly that slot. */
void add_pattern_detects(bool sim) {
  Plan p = plan(1, 1, 64, 64, 2, 2);
  p.span = 2;
  p.io_bytes = 512;
  p.sim = sim;
  xmt::add(xmt::fmt("%s/data/pattern-detects", root(sim)), needs(sim),
           [=](xmt::Ctx& ctx) {
             Rig rig(ctx);
             if (!rig.make(p))
               return;
             rig.job.seed = 0x5eed;
             rig.job.fill = p.n;
             if (!rig.run({{xmt::kNvmeWrite, p.n}, {xmt::kNvmeFlush, 1}}))
               return;
             rig.job.fill = 0;
             if (sim) {
               rig.drive.zero(rig.lba(1));
             } else {
               xmt::NvmeCpuPair cpu;
               std::string err = cpu.open(rig.cpu_qid(), 4);
               XMT_REQUIRE(ctx, err.empty());
               memset(cpu.q.data(0), 0, 4096);
               XMT_CHECK_EQ(ctx, cpu.rw(true, rig.lba(1), 1), 0);
               XMT_CHECK_EQ(ctx, cpu.close(), 0);
             }
             rig.job.verify = p.n;
             Expect want;
             want.bad_data = 1;
             (void)rig.run({{xmt::kNvmeRead, p.n}}, want);
           });
}

/* A command the drive must refuse: the status comes back in every CQE,
 * nvme-ep's cqeOk rejects it when the build has it, and the queue goes on
 * working. */
void add_refused(const char* what, uint32_t op, uint32_t nsid, bool past_end,
                 uint16_t status, bool sim) {
  Plan p = plan(1, 1, 64, 64, 3, 3);
  p.ep = kHaveEp;
  p.sim = sim;
  xmt::add(xmt::fmt("%s/negative/%s", root(sim), what), needs(sim),
           [=](xmt::Ctx& ctx) {
             Rig rig(ctx);
             if (!rig.make(p))
               return;
             rig.fill(7);
             if (!rig.run({{xmt::kNvmeWrite, p.n}}))
               return;
             rig.job.nsid = nsid;
             if (past_end)
               rig.job.lba = rig.lbas();
             Expect want;
             want.status = status;
             if (!rig.run({{op, p.n}}, want))
               return;
             rig.job.nsid = 1;
             rig.job.lba = 64;
             if (rig.run({{xmt::kNvmeRead, p.n}}))
               XMT_CHECK_EQ(ctx, rig.wrong(p.n, 7), 0);
           });
}

/* An SQ tail doorbell beyond the queue: the drive ignores it, so nothing
 * completes and the lane must give up cleanly. The CPU then rings the
 * true tail, and the commands the kernel posted complete. */
void add_bad_doorbell(bool sim) {
  Plan p = plan(1, 1, 64, 64, 2, 2);
  p.sim = sim;
  xmt::add(xmt::fmt("%s/negative/sq-doorbell-beyond-queue", root(sim)),
           needs(sim), [=](xmt::Ctx& ctx) {
             auto& nv = xmt::Nvme::get();
             Rig rig(ctx);
             if (!rig.make(p))
               return;
             rig.fill(9);
             if (!rig.run({{xmt::kNvmeWrite, p.n}}))
               return;
             rig.job.tail_bias = p.sq;
             rig.job.spin = 1u << 10;
             Expect want;
             want.timeout = true;
             if (!rig.run({{xmt::kNvmeRead, p.n}}, want))
               return;
             volatile xmt::NvmeCqe* cq = rig.cq0();
             XMT_CHECK_EQ(ctx, cq[p.n].status, 0);
             if (!sim)
               XMT_CHECK_EQ(ctx, nv.r32(xmt::kNvmeCsts) & 3, 1);
             uint32_t tail = rig.lane(0).tail;
             uint32_t sq_db = xmt::kNvmeDoorbells + 8 * rig.job.qid0;
             XMT_CHECK_EQ(ctx, tail, 2 * p.n);
             if (sim)
               *(volatile uint32_t*)((char*)rig.dmem.cpu + rig.bar_off +
                                     sq_db) = tail;
             else
               nv.w32(sq_db, tail);
             double deadline = xmt::detail::now_ms() + 2000;
             while (!(cq[2 * p.n - 1].status & 1) &&
                    xmt::detail::now_ms() < deadline)
               usleep(100);
             for (uint32_t k = p.n; k < 2 * p.n; k++) {
               XMT_CHECK_EQ(ctx, cq[k].status, 1);
               XMT_CHECK_EQ(ctx, cq[k].sq_id, rig.job.qid0);
             }
             XMT_CHECK_EQ(ctx, rig.wrong(p.n, 9), 0);
           });
}

/* As a write-flush-read case, while a CPU thread does I/O of its own on
 * the same controller through its own queue, register reads included:
 * guest MMIO to the drive while the GPU rings the drive. */
void add_live(uint32_t grid, uint32_t block, uint32_t n, uint32_t batch,
              uint32_t cq_db) {
  Plan p = plan(grid, block, 64, 256, n, batch);
  p.cq_db = cq_db;
  xmt::add(xmt::fmt("nvme/live/g%ux%u/n%u/b%u/cq-db-%s", grid, block, n, batch,
                    cq_db_name(cq_db)),
           needs(false), [=](xmt::Ctx& ctx) {
             auto& nv = xmt::Nvme::get();
             XMT_REQUIRE(ctx, p.cq_db != kCqDbNone || 2 * p.n + 1 < p.cq);
             Rig rig(ctx);
             if (!rig.make(p))
               return;
             xmt::NvmeCpuPair cpu;
             std::string err = cpu.open(rig.cpu_qid(), 8);
             if (!err.empty()) {
               ctx.fail(__FILE__, __LINE__, "%s", err.c_str());
               return;
             }
             rig.fill(3);
             std::atomic<bool> stop{false};
             std::atomic<uint32_t> ios{0}, bad{0};
             std::thread other([&] {
               uint32_t nlb = 4096 / nv.lba_size();
               for (uint32_t i = 0; !stop.load(); i++) {
                 for (uint32_t w = 0; w < 512; w++)
                   ((uint64_t*)cpu.q.data(0))[w] = pattern(i, w, 77);
                 uint64_t lba = 60000 + (i % 16) * nlb;
                 if (cpu.rw(true, lba, nlb) || cpu.rw(false, lba, nlb) ||
                     memcmp(cpu.q.data(0), cpu.q.data(1), 4096) ||
                     (nv.r32(xmt::kNvmeCsts) & 3) != 1)
                   bad++;
                 ios++;
               }
             });
             bool ok = rig.run({{xmt::kNvmeWrite, p.n},
                                {xmt::kNvmeFlush, 1},
                                {xmt::kNvmeRead, p.n}});
             stop = true;
             other.join();
             if (ok)
               XMT_CHECK_EQ(ctx, rig.wrong(used_slots(p), 3), 0);
             XMT_CHECK_EQ(ctx, bad.load(), 0);
             XMT_CHECK(ctx, ios.load() > 0);
             XMT_CHECK_EQ(ctx, cpu.close(), 0);
             ctx.note("the CPU did %u write+read pairs meanwhile", ios.load());
           });
}

} // namespace

XMT_REGISTER(nvme) {
  xmt::register_gpu_probes();
  xmt::register_nvme_probes();

  xmt::add("nvme/identify", xmt::kNvme, [](xmt::Ctx& ctx) {
    auto& nv = xmt::Nvme::get();
    ctx.note("model '%s' lba %u bytes, %" PRIu64 " blocks, %u queue pairs, "
             "MQES %u, BAR0 0x%" PRIx64 "+0x%zx, VS 0x%x",
             nv.model().c_str(), nv.lba_size(), nv.lbas(), nv.max_queues(),
             nv.mqes(), nv.bar_phys(), nv.bar_size(), nv.r32(xmt::kNvmeVs));
    XMT_CHECK(ctx, nv.lba_size() == 512 || nv.lba_size() == 4096);
    XMT_CHECK(ctx, nv.lbas() >= 65536);
    /* 64 lanes with a queue pair each, and the CPU's own. */
    XMT_CHECK(ctx, nv.max_queues() >= 65);
    /* The deepest queue a case makes. */
    XMT_CHECK(ctx, nv.mqes() >= 2048);
    /* The doorbells of the highest queue id are inside the BAR. */
    XMT_CHECK(ctx,
              xmt::kNvmeDoorbells + 8 * nv.max_queues() + 8 <= nv.bar_size());
  });

  /* The CPU alone: write, read, compare. Proves the driver and the drive
   * before a GPU is involved. */
  xmt::add("nvme/cpu/rw", xmt::kNvme, [](xmt::Ctx& ctx) {
    auto& nv = xmt::Nvme::get();
    xmt::NvmeCpuPair cpu;
    std::string err = cpu.open(1, 8);
    if (!err.empty()) {
      ctx.fail(__FILE__, __LINE__, "%s", err.c_str());
      return;
    }
    uint32_t nlb = 4096 / nv.lba_size();
    /* 20 round trips wrap the 8-deep queue. */
    for (uint32_t i = 0; i < 20 && !ctx.failed(); i++) {
      for (uint32_t w = 0; w < 512; w++)
        ((uint64_t*)cpu.q.data(0))[w] = pattern(i, w, 99);
      XMT_CHECK_EQ(ctx, cpu.rw(true, i * nlb, nlb), 0);
      XMT_CHECK_EQ(ctx, cpu.rw(false, i * nlb, nlb), 0);
      XMT_CHECK_EQ(ctx, memcmp(cpu.q.data(0), cpu.q.data(1), 4096), 0);
    }
    /* The drive refuses, with the status the kernels are held to. */
    XMT_CHECK_EQ(ctx, nv.rw(cpu.q, false, nv.lbas(), nlb, cpu.q.data_phys(1)),
                 xmt::kNvmeLbaRange);
    XMT_CHECK_EQ(ctx, nv.rw(cpu.q, false, 0, nlb, cpu.q.data_phys(1), 0),
                 xmt::kNvmeBadNsid);
    XMT_CHECK_EQ(ctx, cpu.close(), 0);
  });

  xmt::add("nvme/admin/gpu-rings", needs(false), [](xmt::Ctx& ctx) {
    for (int i = 0; i < 3; i++)
      if (!gpu_rings_admin(ctx))
        break;
  });

  /* The twin of ring_kernel: its doorbell is a word of memory. */
  xmt::add("nvme-sim/admin/gpu-rings", needs(true), [](xmt::Ctx& ctx) {
    xmt::Buf bar = xmt::Buf::make(xmt::Place::kRegistered, 0x2000);
    XMT_HIP(ctx, bar.err);
    auto& gate = xmt::Gate::get();
    for (uint32_t i = 1; i <= 3; i++) {
      xmt::GateRef g = gate.close();
      XMT_REQUIRE(ctx, g.words != nullptr);
      hipLaunchKernelGGL(ring_kernel, dim3(1), dim3(1), 0, 0, (uint8_t*)bar.gpu,
                         (uint32_t)xmt::kNvmeDoorbells, i, g);
      uint32_t done = gate.open(1);
      if (!xmt::gate_opened(ctx, done, 1)) {
        bar.leak();
        return;
      }
      XMT_SYNC(ctx, &bar);
      XMT_CHECK_EQ(ctx, *(uint32_t*)((char*)bar.cpu + xmt::kNvmeDoorbells), i);
    }
  });

  /*            grid block sq cq n batch */
  Plan p = plan(1, 1, 2, 2, 5, 1);
  p.split = true;
  add_depth(p, true);
  p = plan(1, 1, 4, 4, 11, 3);
  p.split = true;
  add_depth(p, true);
  p = plan(1, 1, 8, 8, 21, 7);
  p.split = true;
  add_depth(p, false);
  p = plan(1, 1, 16, 16, 41, 5);
  p.split = true;
  add_depth(p, false);
  add_depth(plan(1, 1, 64, 64, 161, 9), false);
  add_depth(plan(1, 1, 8, 256, 40, 7), true); /* CQ deeper than the SQ */
  add_depth(plan(1, 1, 64, 8, 40, 7), true);  /* and shallower */
  p = plan(1, 1, 1024, 1024, 600, 255);
  p.queues = xmt::DmaKind::kHuge;
  add_depth(p, false);
  p = plan(1, 1, 2048, 2048, 1030, 1000);
  p.queues = xmt::DmaKind::kHuge;
  add_depth(p, false);

  /* SQEs per SQ doorbell, under each CQ head doorbell policy. With none,
   * the CQ holds the 2n+1 completions of the case. */
  for (uint32_t batch : {1u, 3u, 7u, 8u, 63u, 511u})
    for (uint32_t policy : {kCqDbBatch, kCqDbEach, kCqDbNone}) {
      p = plan(1, 1, 64, 256, 2 * batch + 1, batch);
      if (batch == 511) {
        p = plan(1, 1, 1024, 2048, 520, batch);
        p.queues = xmt::DmaKind::kHuge;
      }
      p.cq_db = policy;
      bool twin = batch == 1 || (batch == 7 && policy == kCqDbEach) ||
                  (batch == 8 && policy == kCqDbNone) ||
                  (batch == 63 && policy == kCqDbBatch);
      add_rw(xmt::fmt("batch/b%u/cq-db-%s", batch, cq_db_name(policy)), p,
             twin);
    }

  /* Queue pairs, one per lane: a lane, a partial wave, a wave, two. */
  for (uint32_t block : {1u, 4u, 32u}) {
    p = plan(1, block, 16, 16, 9, 4);
    p.span = 2;
    add_rw("queues/" + shape_name(p), p, block != 1);
  }
  p = plan(2, 32, 16, 16, 9, 4);
  p.span = 2;
  add_rw("queues/" + shape_name(p), p, true);
  /* Two SQs to a CQ: one pair of lanes, and a wave of pairs. */
  for (uint32_t block : {2u, 32u}) {
    p = plan(1, block, 16, 16, 9, 4);
    p.span = 2;
    p.share = 2;
    p.split = true;
    add_rw("queues/" + shape_name(p) + "/shared-cq", p, block == 2);
  }
  /* The highest queue ids the controller has, and so the last doorbells
   * of the BAR. */
  for (uint32_t block : {1u, 4u}) {
    p = plan(1, block, 16, 16, 9, 4);
    p.span = 2;
    p.top_ids = true;
    add_rw("queues/" + shape_name(p) + "/top-ids", p, block == 1);
  }

  /* Bytes per command: less than a page, a page, two (PRP2 is the second
   * page), sixteen (PRP2 is a list). */
  for (uint32_t io_bytes : {512u, 4096u, 8192u, 65536u}) {
    p = plan(1, 2, 64, 64, 4, 2);
    p.span = 2;
    p.io_bytes = io_bytes;
    add_rw(xmt::fmt("data/gpu-writes-gpu-reads/%ub", io_bytes), p,
           io_bytes != 4096);
  }
  for (uint32_t io_bytes : {512u, 4096u, 65536u})
    add_cpu_writes(io_bytes);
  add_pattern(512, 2, 2, false);
  add_pattern(512, 2, 2, true);
  add_pattern(4096, 1, 1, false);
  add_pattern_detects(false);
  add_pattern_detects(true);

  /* Where the queues and the data live. Locked memory for both is what
   * every other case uses. */
  struct {
    xmt::DmaKind queues, data;
    bool twin;
  } const places[] = {
    {xmt::DmaKind::kPinned, xmt::DmaKind::kLocked, false},
    {xmt::DmaKind::kLocked, xmt::DmaKind::kPinned, false},
    {xmt::DmaKind::kHuge, xmt::DmaKind::kPinned, false},
    {xmt::DmaKind::kPinned, xmt::DmaKind::kPinned, true},
  };
  for (const auto& place : places) {
    p = plan(1, 4, 64, 64, 9, 4);
    p.queues = place.queues;
    p.data = place.data;
    add_rw(xmt::fmt("place/q-%s/d-%s", xmt::dma_name(p.queues),
                    xmt::dma_name(p.data)),
           p, place.twin);
  }

  for (bool sim : {false, true}) {
    add_refused("bad-opcode", 0x7f, 1, false, xmt::kNvmeBadOpcode, sim);
    add_refused("lba-out-of-range", xmt::kNvmeRead, 1, true, xmt::kNvmeLbaRange,
                sim);
    add_refused("nsid-0", xmt::kNvmeRead, 0, false, xmt::kNvmeBadNsid, sim);
    add_bad_doorbell(sim);
  }

  add_live(1, 1, 100, 10, kCqDbBatch);
  add_live(1, 1, 100, 10, kCqDbNone);
  add_live(1, 32, 60, 6, kCqDbBatch);

  /* The SQE built by nvme-ep.h's sqeSetup and calculatePrps, in both its
   * forms, and the CQE checked by its cqeOk. */
  p = plan(1, 1, 64, 64, 40, 8);
  p.ep = true;
  add_rw("ep-helpers/g1x1/4096b", p, true);
  p = plan(1, 32, 64, 64, 20, 4);
  p.ep = true;
  add_rw("ep-helpers/g1x32/4096b", p, false);
  for (uint32_t io_bytes : {8192u, 65536u}) {
    p = plan(1, 2, 64, 64, 4, 2);
    p.span = 2;
    p.io_bytes = io_bytes;
    p.ep = true;
    add_rw(xmt::fmt("ep-helpers/g1x2/%ub", io_bytes), p, true);
  }
}

XMT_MAIN()
