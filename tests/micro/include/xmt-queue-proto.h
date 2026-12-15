/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * The queue protocol the micro tests run, for every test binary that
 * runs it: the entries, what a slot holds, and the kernels that write a
 * ring, read one, and carry the live round trip. xmt-queue.hip is the
 * matrix over it; xmt-twogpu.hip runs it on two GPUs at once.
 *
 * One copy, so that a change to the phase bit or to how the doorbell
 * index wraps is made once. The CPU side, the thread that plays the
 * device, is each binary's own: where the queues live differs.
 */

#pragma once

#include <stdint.h>

#include "xio.h"
#include "xmt-ringee.h"

namespace xmt {

/** The word a slot holds: a function of the thread, slot and position. */
__host__ __device__ inline uint64_t word_at(uint32_t thread, uint32_t slot,
                                            uint32_t word) {
  uint64_t x = ((uint64_t)thread << 40) ^ ((uint64_t)slot << 16) ^ word;
  x ^= x >> 33;
  x *= 0xff51afd7ed558ccdull;
  x ^= x >> 33;
  return x | 1;
}

/* ---- enqueue and dequeue ---------------------------------------------- */

template <uint32_t Size, bool Fence>
__global__ inline void enqueue_kernel(uint8_t* ring, uint32_t depth,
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

template <uint32_t Size>
__global__ inline void dequeue_kernel(const uint8_t* ring, uint64_t* sums,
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
  GateRef gate;       /* see xmt-ringee.h */
  Report* report;
  uint32_t depth;
  uint32_t count;  /* entries each thread posts */
  uint32_t window; /* live: entries posted for each ring of the doorbell */
  uint32_t threads;
  uint32_t spin; /* polls before a completion counts as timed out */
};

/* The live protocol. A window of 1 is lock-step: post, ring, wait. */
__global__ inline void roundtrip_kernel(Trip trip) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= trip.threads)
    return;
  uint8_t* sq = trip.sq + (size_t)t * trip.depth * kSqeSize;
  uint8_t* cq = trip.cq + (size_t)t * trip.depth * kCqeSize;
  uint32_t* doorbell = reinterpret_cast<uint32_t*>(trip.doorbell +
                                                   t * trip.db_stride);
  Report r = {};
  gate_wait(trip.gate);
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
  gate_done(trip.gate);
}

} // namespace xmt
