/* Copyright (c) Advanced Micro Devices, Inc.
 * All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Shared timing statistics helpers for GPU and CPU.
 * Used by nvme-ep, test-ep, rdma-ep, and any future
 * endpoint that records per-operation durations.
 *
 * Must be included at global scope (not inside a
 * namespace) so the guarded <atomic> include works.
 */

#ifndef XIO_TIMING_H
#define XIO_TIMING_H

#include <hip/hip_runtime.h>

#include "xio.h"

#ifndef __HIP_DEVICE_COMPILE__
#include <atomic>
#endif

/**
 * @brief Atomically add one duration sample to aggregate timing stats.
 * @param stats Timing stats to update; nullptr is ignored.
 * @param duration Duration sample in the caller's time unit.
 */
__host__ __device__ inline void updateTimingStats(
  xio::XioTimingStats* stats, unsigned long long int duration) {
  if (stats == nullptr)
    return;

#ifdef __HIP_DEVICE_COMPILE__
  atomicAdd((unsigned long long int*)&stats->count, 1ULL);
  atomicAdd((unsigned long long int*)&stats->sumDuration, duration);

  unsigned long long int oldMin = stats->minDuration;
  while (duration < oldMin) {
    auto* addr = (unsigned long long int*)&stats->minDuration;
    unsigned long long int result = atomicCAS(addr, oldMin, duration);
    if (result == oldMin)
      break;
    oldMin = result;
  }

  unsigned long long int oldMax = stats->maxDuration;
  while (duration > oldMax) {
    auto* addr = (unsigned long long int*)&stats->maxDuration;
    unsigned long long int result = atomicCAS(addr, oldMax, duration);
    if (result == oldMax)
      break;
    oldMax = result;
  }
#else
  auto* countPtr = reinterpret_cast<std::atomic_ullong*>(&stats->count);
  auto* sumPtr = reinterpret_cast<std::atomic_ullong*>(&stats->sumDuration);
  auto* minPtr = reinterpret_cast<std::atomic_ullong*>(&stats->minDuration);
  auto* maxPtr = reinterpret_cast<std::atomic_ullong*>(&stats->maxDuration);

  countPtr->fetch_add(1);
  sumPtr->fetch_add(duration);

  unsigned long long int oldMin = minPtr->load();
  while (duration < oldMin &&
         !minPtr->compare_exchange_weak(oldMin, duration)) {
  }

  unsigned long long int oldMax = maxPtr->load();
  while (duration > oldMax &&
         !maxPtr->compare_exchange_weak(oldMax, duration)) {
  }
#endif
}

/**
 * @brief Fold timing samples into stats that have exactly one writer.
 *
 * For stats only one thread of one kernel ever updates, such as nvme-ep's
 * per-queue stats, which the completion-polling thread owns. Plain loads and
 * stores: no atomic is needed, and none is issued.
 *
 * @param stats Timing stats to update; nullptr is ignored.
 * @param count Number of samples being folded in.
 * @param sum Sum of those samples.
 * @param minSample Smallest of those samples.
 * @param maxSample Largest of those samples.
 */
__host__ __device__ inline void foldTimingStatsSingleWriter(
  xio::XioTimingStats* stats, unsigned long long int count,
  unsigned long long int sum, unsigned long long int minSample,
  unsigned long long int maxSample) {
  if (stats == nullptr || count == 0)
    return;
  stats->count = stats->count + count;
  stats->sumDuration = stats->sumDuration + sum;
  if (minSample < stats->minDuration)
    stats->minDuration = minSample;
  if (maxSample > stats->maxDuration)
    stats->maxDuration = maxSample;
}

#endif // XIO_TIMING_H
