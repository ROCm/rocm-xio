/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

#include "nvme-ep.h"
#include "xio-data-pattern.hpp"
#include "xio-env.h"
#include "xio-timing.h"

// Host-only includes for IOCTL and file operations
#ifndef __HIP_DEVICE_COMPILE__
#include <errno.h>
#include <limits.h>

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>

#include <fcntl.h>
#include <linux/nvme_ioctl.h>
#include <sched.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>
#endif // __HIP_DEVICE_COMPILE__

namespace xio::nvme_ep {

/**
 * @brief Read an NVMe SQE from a volatile queue slot
 *        using 8-byte wide loads via XioComDequeue.
 *
 * @param sqeAddress  Volatile pointer to the SQE slot.
 * @return Copy of the SQE structure.
 */
__host__ __device__ sqeType sqeRead(volatile sqeType* sqeAddress) {
  sqeType result;
  xio::XioComDequeue<sizeof(sqeType)>(sqeAddress, &result);
  return result;
}

/**
 * @brief Read an NVMe CQE from a volatile queue slot
 *        using 8-byte wide loads via XioComDequeue.
 *
 * @param cqeAddress  Volatile pointer to the CQE slot.
 * @return Copy of the CQE structure.
 */
__host__ __device__ cqeType cqeRead(volatile cqeType* cqeAddress) {
  cqeType result;
  xio::XioComDequeue<sizeof(cqeType)>(cqeAddress, &result);
  return result;
}

/**
 * @brief Write an NVMe SQE to a volatile queue slot
 *        using 8-byte wide stores via XioComEnqueue.
 *
 * Does not fence; the caller is responsible for
 * fencing before the subsequent doorbell write
 * (ringDoorbell provides its own pre-fence).
 *
 * @param sqeData     SQE to write (passed by value).
 * @param sqeAddress  Volatile pointer to the SQE slot.
 */
__host__ __device__ void sqeWrite(sqeType sqeData,
                                  volatile sqeType* sqeAddress) {
  xio::XioComEnqueue<sizeof(sqeType)>(&sqeData, sqeAddress);
}

/**
 * @brief Write an NVMe CQE to a volatile queue slot
 *        using 8-byte wide stores via XioComEnqueue.
 *
 * @param cqeData     CQE to write (passed by value).
 * @param cqeAddress  Volatile pointer to the CQE slot.
 */
__host__ __device__ void cqeWrite(cqeType cqeData,
                                  volatile cqeType* cqeAddress) {
  xio::XioComEnqueue<sizeof(cqeType)>(&cqeData, cqeAddress);
}

// Poll for new SQE - waits for command ID to change
__host__ __device__ sqeType sqePoll(sqeType sqeLast,
                                    volatile sqeType* sqeAddress) {
  sqeType sqeNew;
  while (true) {
    sqeNew = sqeRead(sqeAddress);
    if (sqeNew.command_id != sqeLast.command_id) {
      return sqeNew;
    }
  }
}

__host__ __device__ cqeType cqePoll(cqeType cqeLast,
                                    volatile cqeType* cqeAddress,
                                    uint16_t last_sq_head,
                                    uint16_t* sq_head_out,
                                    const volatile bool* stopRequested) {
  // Check stop flag before entering polling loop
  if (stopRequested != nullptr && xio::XioComLoad(stopRequested)) {
    if (sq_head_out != nullptr) {
      *sq_head_out = last_sq_head;
    }
    return cqeLast;
  }

  cqeType cqeNew;
  unsigned poll_count = 0;
  while (true) {
    // Check stop flag periodically (every 100 polls to balance responsiveness
    // and overhead)
    if (stopRequested != nullptr && poll_count % 100 == 0 &&
        xio::XioComLoad(stopRequested)) {
      // Stop requested - return last known CQE to exit gracefully
      if (sq_head_out != nullptr) {
        *sq_head_out = last_sq_head;
      }
      return cqeLast;
    }

    cqeNew = cqeRead(cqeAddress);
    uint16_t sq_head = cqeNew.sq_head;

    bool sq_head_increased = false;
    if (sq_head > last_sq_head) {
      // Normal case: sq_head increased without wrapping
      sq_head_increased = true;
    } else if (sq_head < last_sq_head) {
      uint16_t diff = last_sq_head - sq_head;
      if (diff > 32768 || (last_sq_head > 32768 && sq_head < 32768)) {
        sq_head_increased = true;
      }
    }

    if (sq_head_increased) {
      // sq_head progressed - this is a new completion
      if (sq_head_out != nullptr) {
        *sq_head_out = sq_head;
      }
      return cqeNew;
    }

    // Fallback: check command ID change (less reliable but still useful)
    if (cqeNew.command_id != cqeLast.command_id) {
      if (sq_head_out != nullptr) {
        *sq_head_out = sq_head;
      }
      return cqeNew;
    }

    poll_count++;
    // Safety: prevent infinite loop if max polls exceeded
    if (poll_count >= NVME_EP_MAX_POLLS) {
      // Max polls reached - return last known CQE
      if (sq_head_out != nullptr) {
        *sq_head_out = last_sq_head;
      }
      return cqeLast;
    }
  }
}

__host__ __device__ void ringDoorbell(uint16_t value,
                                      const nvmeDoorbellParams& doorbellParams,
                                      uint32_t offset_override) {
  uint32_t offset = (offset_override != UINT32_MAX)
                      ? offset_override
                      : doorbellParams.doorbellOffset;
  if (doorbellParams.usePciMmioBridge &&
      doorbellParams.shadowBufferVirt != nullptr) {
#ifdef __HIP_DEVICE_COMPILE__
    // GPU device path (rocjitsu): GPU kernel stores don't reach the memfd
    // that QEMU polls via address_space_read.  Post the doorbell request to
    // the relay ring instead; the CPU relay thread drains it using CPU stores
    // which immediately update the memfd and are visible to QEMU.
    if (doorbellParams.relayRing != nullptr &&
        doorbellParams.relayTail != nullptr) {
      uint32_t tail = *doorbellParams.relayTail;
      uint32_t slot = tail % NVME_RELAY_DEPTH;
      volatile nvmePendingRelay* r = &doorbellParams.relayRing[slot];
      // Wait for slot to be free (CPU relay has consumed previous entry).
      while (r->ready != 0u) { /* spin */
      }
      r->offset = offset;
      r->value = (uint32_t)value;
      __threadfence_system();
      r->ready = 1u;
      __threadfence_system();
      *doorbellParams.relayTail = tail + 1u;
      __threadfence_system();
      // Wait for CPU relay to acknowledge (ready goes back to 0).
      while (r->ready != 0u) { /* spin */
      }
    } else {
      genPciMmioBridgeCmd(doorbellParams.shadowBufferVirt,
                          doorbellParams.nvmeTargetBdf, 0, offset, value,
                          PCI_MMIO_BRIDGE_CMD_WRITE, 4);
    }
#else
    // Host path: CPU store directly to ring — immediately visible to QEMU.
    genPciMmioBridgeCmd(doorbellParams.shadowBufferVirt,
                        doorbellParams.nvmeTargetBdf, 0, offset, value,
                        PCI_MMIO_BRIDGE_CMD_WRITE, 4);
#endif
  } else {
    xio::ringDoorbell(doorbellParams.nvmeBar0Gpu, offset, value);
  }
}

/**
 * Calculate LBA for an I/O operation
 *
 * @param op_index Operation index (0-based)
 * @param cmd_id Command ID for random seed generation
 * @param blocks Number of blocks per I/O operation
 * @param ioParams I/O parameters containing baseLba,
 *                 lbaRangeLbas, useRandomAccess, and
 *                 lfsrSeed. When lfsrSeed is non-zero it
 *                 is mixed into the hash so that different
 *                 seed values produce different LBA
 *                 sequences across runs.
 * @return Calculated LBA address
 */
static __host__ __device__ uint64_t getRandomLba(unsigned op_index,
                                                 uint16_t cmd_id,
                                                 uint32_t blocks,
                                                 const nvmeIoParams& ioParams) {
  if (ioParams.useRandomAccess && ioParams.lbaRangeLbas > 0) {
    uint64_t seed = (uint64_t)op_index * 0x9e3779b9 + cmd_id * 0x85ebca6b +
                    ioParams.lfsrSeed;
    seed ^= seed >> 16;
    seed *= 0xc2b2ae35;
    seed ^= seed >> 13;
    seed *= 0x9e3779b9;
    seed ^= seed >> 16;
    uint64_t max_lba = (blocks > 0 && ioParams.lbaRangeLbas >= blocks)
                         ? (static_cast<uint64_t>(ioParams.lbaRangeLbas) -
                            static_cast<uint64_t>(blocks) + 1U)
                         : 1;
    return ioParams.baseLba + (seed % max_lba);
  } else {
    // Sequential access mode
    if (ioParams.lbaRangeLbas > 0) {
      return ioParams.baseLba + ((op_index * blocks) % ioParams.lbaRangeLbas);
    } else {
      return ioParams.baseLba + (op_index * blocks);
    }
  }
}

/**
 * Single-thread batch path (batch_size <= 1).
 *
 * Thread 0 sequentially prepares all SQEs, rings the
 * doorbell, and polls for completions.  This is the
 * original code path preserved for backward compat.
 */
__device__ static void driveEndpointSingle(
  const XioEndpointConfig& config, const nvmeIoParams& ioParams,
  const nvmeDoorbellParams& doorbellParams,
  const nvmeBufferParams& bufferParams) {
  // --batch-size 0 launches one thread per SQE and still lands here: only
  // thread 0 drives the queue.
  if (threadIdx.x != 0)
    return;

  sqeType* sqeAddr = static_cast<sqeType*>(config.submissionQueue);
  cqeType* cqeAddr = static_cast<cqeType*>(config.completionQueue);

  const unsigned num_read_ops = (unsigned)ioParams.readIo;
  const unsigned num_write_ops = (unsigned)ioParams.writeIo;
  const unsigned total_ops = num_read_ops + num_write_ops;
  const bool infinite_is_read = (num_read_ops > 0);

  uint32_t batch_size = ioParams.batchSize;
  if (batch_size == 0) {
    batch_size = ioParams.infiniteMode ? (uint32_t)(ioParams.queueSize - 1)
                                       : total_ops;
  }
  if (batch_size > (uint32_t)(ioParams.queueSize - 1)) {
    batch_size = ioParams.queueSize - 1;
  }
  if (!ioParams.infiniteMode && batch_size > total_ops) {
    batch_size = total_ops;
  }

  const uint32_t nsid = ioParams.nsid;
  const uint32_t blocks = ioParams.lbasPerIo;
  const size_t transfer_size = (size_t)blocks * ioParams.lbaSize;

  const bool has_write_buffer = (bufferParams.writeBuffer != nullptr &&
                                 bufferParams.bufferSize > 0);
  const bool has_read_buffer = (bufferParams.readBuffer != nullptr &&
                                bufferParams.bufferSize > 0);

  if (has_write_buffer) {
    xio::DataPatternParams pp{
      bufferParams.writeBuffer, bufferParams.bufferSize, 0,
      ioParams.lbaSize,         ioParams.lfsrSeed,       nullptr};
    xio::dataPattern(false, pp);
  }

  uint16_t cq_head = 0;
  uint8_t expected_phase = 1;
  uint16_t sq_tail = 0;

  constexpr unsigned kMaxTimedBatch = 256;
  unsigned long long int batchStartTimes[kMaxTimedBatch];
  const bool useBatchTiming = (config.timingStats != nullptr);
  if (useBatchTiming && batch_size > kMaxTimedBatch) {
    batch_size = kMaxTimedBatch;
  }

  constexpr unsigned kMaxPrecomputedPrps = 256;
  uint64_t readPrp1[kMaxPrecomputedPrps];
  uint64_t readPrp2[kMaxPrecomputedPrps];
  uint64_t writePrp1[kMaxPrecomputedPrps];
  uint64_t writePrp2[kMaxPrecomputedPrps];
  bool prpsPrecomputed = false;

  uint32_t precompute_count = batch_size;
  if (precompute_count > kMaxPrecomputedPrps)
    precompute_count = kMaxPrecomputedPrps;

  if (precompute_count > 0) {
    sqeType tmpSqe = {};
    for (uint32_t b = 0; b < precompute_count; b++) {
      uint64_t buf_off = (uint64_t)b * transfer_size;
      uint32_t pageOff = (uint32_t)(buf_off / NVME_PAGE_SIZE);
      uint64_t intraPageOff = buf_off % NVME_PAGE_SIZE;

      if (has_read_buffer &&
          buf_off + transfer_size <= bufferParams.bufferSize) {
        uint32_t prpOff = nvmePrpListWordOffset(bufferParams, b, false);
        uint64_t* prpSlot = bufferParams.prpListPool
                              ? bufferParams.prpListPool + prpOff
                              : nullptr;
        uint64_t prpSlotDma = prpListDmaForSlot(
          bufferParams, nvmePrpListDmaSlotIndex(bufferParams, b, false));
        uint64_t addr = bufferParams.readPagePhysAddrs
                          ? bufferParams.readPagePhysAddrs[pageOff] +
                              intraPageOff
                        : bufferParams.readBufferDma
                          ? (bufferParams.readBufferDma + buf_off)
                          : (uint64_t)(bufferParams.readBuffer + buf_off);
        calculatePrps(addr, transfer_size, &tmpSqe, prpSlot, prpSlotDma,
                      bufferParams.readPagePhysAddrs, pageOff);
        readPrp1[b] = tmpSqe.dptr.prp.prp1;
        readPrp2[b] = tmpSqe.dptr.prp.prp2;
      }

      if (has_write_buffer &&
          buf_off + transfer_size <= bufferParams.bufferSize) {
        uint32_t prpOff = nvmePrpListWordOffset(bufferParams, b, true);
        uint64_t* prpSlot = bufferParams.prpListPool
                              ? bufferParams.prpListPool + prpOff
                              : nullptr;
        uint64_t prpSlotDma = prpListDmaForSlot(
          bufferParams, nvmePrpListDmaSlotIndex(bufferParams, b, true));
        uint64_t addr = bufferParams.writePagePhysAddrs
                          ? bufferParams.writePagePhysAddrs[pageOff] +
                              intraPageOff
                        : bufferParams.writeBufferDma
                          ? (bufferParams.writeBufferDma + buf_off)
                          : (uint64_t)(bufferParams.writeBuffer + buf_off);
        calculatePrps(addr, transfer_size, &tmpSqe, prpSlot, prpSlotDma,
                      bufferParams.writePagePhysAddrs, pageOff);
        writePrp1[b] = tmpSqe.dptr.prp.prp1;
        writePrp2[b] = tmpSqe.dptr.prp.prp2;
      }
    }
    prpsPrecomputed = true;
  }

  unsigned ops_done = 0;
  while ((ioParams.infiniteMode || ops_done < total_ops) &&
         (config.stopRequested == nullptr ||
          !xio::XioComLoad(config.stopRequested))) {
    unsigned batch_count = batch_size;
    if (!ioParams.infiniteMode && ops_done + batch_count > total_ops) {
      batch_count = total_ops - ops_done;
    }

    for (unsigned b = 0; b < batch_count; b++) {
      unsigned op_idx = ops_done + b;
      uint16_t cmd_id = (uint16_t)((op_idx % 65535) + 1);

      unsigned long long int ss_build0 = 0;
      if (config.substepStats)
        ss_build0 = wall_clock64();

      bool is_read_op;
      if (ioParams.infiniteMode) {
        is_read_op = infinite_is_read;
      } else if (num_write_ops > 0 && num_read_ops > 0) {
        is_read_op = (op_idx >= num_write_ops);
      } else {
        is_read_op = (num_read_ops > 0);
      }

      unsigned lba_idx = op_idx;
      if (is_read_op && num_write_ops > 0)
        lba_idx = op_idx - num_write_ops;
      uint16_t lba_cmd_id = (uint16_t)((lba_idx % 65535) + 1);
      uint64_t lba = getRandomLba(lba_idx, lba_cmd_id, blocks, ioParams);

      sqeType sqeLocal = {};
      sqeType* sqe = &sqeLocal;
      sqe->opcode = is_read_op ? nvme_cmd_read : nvme_cmd_write;
      sqe->command_id = cmd_id;
      sqe->nsid = nsid;

      if (prpsPrecomputed && b < precompute_count) {
        if (is_read_op) {
          sqe->dptr.prp.prp1 = readPrp1[b];
          sqe->dptr.prp.prp2 = readPrp2[b];
        } else {
          sqe->dptr.prp.prp1 = writePrp1[b];
          sqe->dptr.prp.prp2 = writePrp2[b];
        }
      } else {
        uint64_t buf_off = (uint64_t)b * transfer_size;
        const bool is_write_sq = !is_read_op;
        uint32_t prpOff = nvmePrpListWordOffset(bufferParams, b, is_write_sq);
        uint64_t* prpSlot = bufferParams.prpListPool
                              ? bufferParams.prpListPool + prpOff
                              : nullptr;
        uint64_t prpSlotDma = prpListDmaForSlot(
          bufferParams, nvmePrpListDmaSlotIndex(bufferParams, b, is_write_sq));
        uint32_t pageOff = (uint32_t)(buf_off / NVME_PAGE_SIZE);
        uint64_t intraPageOff = buf_off % NVME_PAGE_SIZE;

        if (is_read_op && has_read_buffer) {
          if (buf_off + transfer_size <= bufferParams.bufferSize) {
            uint64_t addr = bufferParams.readPagePhysAddrs
                              ? bufferParams.readPagePhysAddrs[pageOff] +
                                  intraPageOff
                            : bufferParams.readBufferDma
                              ? (bufferParams.readBufferDma + buf_off)
                              : (uint64_t)(bufferParams.readBuffer + buf_off);
            calculatePrps(addr, transfer_size, sqe, prpSlot, prpSlotDma,
                          bufferParams.readPagePhysAddrs, pageOff);
          } else {
            __builtin_trap();
          }
        } else if (!is_read_op && has_write_buffer) {
          if (buf_off + transfer_size <= bufferParams.bufferSize) {
            uint64_t addr = bufferParams.writePagePhysAddrs
                              ? bufferParams.writePagePhysAddrs[pageOff] +
                                  intraPageOff
                            : bufferParams.writeBufferDma
                              ? (bufferParams.writeBufferDma + buf_off)
                              : (uint64_t)(bufferParams.writeBuffer + buf_off);
            calculatePrps(addr, transfer_size, sqe, prpSlot, prpSlotDma,
                          bufferParams.writePagePhysAddrs, pageOff);
          } else {
            __builtin_trap();
          }
        } else {
          __builtin_trap();
        }
      }

      sqeSetup(sqe, lba, blocks);

      if (config.substepStats) {
        unsigned long long int ss_build1 = wall_clock64();
        config.substepStats->sqeBuild += ss_build1 - ss_build0;
        config.substepStats->buildCount++;
      }

      if (!ioParams.infiniteMode && config.startTimes != nullptr) {
        config.startTimes[op_idx] = wall_clock64();
      } else if (useBatchTiming && b < kMaxTimedBatch) {
        batchStartTimes[b] = wall_clock64();
      }

      unsigned long long int ss_t0 = 0, ss_t1 = 0;
      if (config.substepStats)
        ss_t0 = wall_clock64();

      nvme_ep::sqeWrite(sqeLocal, &sqeAddr[sq_tail]);

      if (config.substepStats) {
        ss_t1 = wall_clock64();
        config.substepStats->sqeEnqueue += ss_t1 - ss_t0;
      }

      sq_tail = (sq_tail + 1) % ioParams.queueSize;
    }

    unsigned long long int ss_db0 = 0, ss_db1 = 0;
    if (config.substepStats)
      ss_db0 = wall_clock64();

    nvme_ep::ringDoorbell(sq_tail, doorbellParams);

    if (config.substepStats) {
      ss_db1 = wall_clock64();
      config.substepStats->doorbell += ss_db1 - ss_db0;
    }

    unsigned long long int ss_poll0 = 0;
    if (config.substepStats)
      ss_poll0 = wall_clock64();

    for (unsigned b = 0; b < batch_count; b++) {
      unsigned op_idx = ops_done + b;

      volatile cqeType* cqe_entry = &cqeAddr[cq_head];

      nvme_ep::cqeType cqe_new;
      unsigned poll_count = 0;
      while (true) {
        if (config.stopRequested != nullptr && poll_count % 100 == 0 &&
            xio::XioComLoad(config.stopRequested)) {
          return;
        }
        cqe_new = nvme_ep::cqeRead(cqe_entry);
        uint8_t phase = NVME_CQE_STATUS_PHASE(cqe_new.status);
        if (phase == expected_phase) {
          break;
        }
        poll_count++;
        if (poll_count >= NVME_EP_MAX_POLLS) {
          printf("NVMe CQ poll timeout after %u "
                 "polls (cq_head=%u "
                 "expected_phase=%u)\n",
                 poll_count, (unsigned)cq_head, (unsigned)expected_phase);
          __builtin_trap();
        }
      }

      if (!nvme_ep::cqeOk(&cqe_new)) {
        printf("NVMe CQE error: status=0x%04x "
               "sc=0x%02x sct=0x%02x "
               "cmd_id=%u sq_head=%u\n",
               (unsigned)cqe_new.status,
               (unsigned)nvme_ep::cqeStatusCode(&cqe_new),
               (unsigned)nvme_ep::cqeStatusType(&cqe_new),
               (unsigned)cqe_new.command_id, (unsigned)cqe_new.sq_head);
        __builtin_trap();
      }

      if (!ioParams.infiniteMode && config.endTimes != nullptr) {
        config.endTimes[op_idx] = wall_clock64();
      } else if (useBatchTiming && b < kMaxTimedBatch) {
        unsigned long long int endTime = wall_clock64();
        if (endTime > batchStartTimes[b]) {
          // This thread is the only writer of the queue's stats.
          const unsigned long long int d = endTime - batchStartTimes[b];
          foldTimingStatsSingleWriter(config.timingStats, 1ULL, d, d, d);
        }
      }

      cq_head = (cq_head + 1) % ioParams.queueSize;
      if (cq_head == 0) {
        expected_phase ^= 1;
      }
    }

    if (config.substepStats) {
      unsigned long long int ss_poll1 = wall_clock64();
      config.substepStats->cqPoll += ss_poll1 - ss_poll0;
    }

    unsigned long long int ss_cqdb0 = 0;
    if (config.substepStats)
      ss_cqdb0 = wall_clock64();

    nvme_ep::ringDoorbell(cq_head, doorbellParams,
                          doorbellParams.doorbellOffset +
                            nvme_ep::doorBellStride);

    if (config.substepStats) {
      unsigned long long int ss_cqdb1 = wall_clock64();
      config.substepStats->cqDoorbell += ss_cqdb1 - ss_cqdb0;
      config.substepStats->count += batch_count;
    }

    ops_done += batch_count;
  }
}

/**
 * Cooperative batch path (batch_size > 1).
 *
 * Threads 1..batch_size each prepare one SQE per batch
 * iteration.  Thread 0 is the coordinator: it rings the
 * SQ doorbell, polls CQEs, and rings the CQ doorbell.
 * Threads synchronize via __syncthreads() and may span
 * multiple wavefronts within one thread block.
 */
__device__ static void driveEndpointWavefront(
  const XioEndpointConfig& config, const nvmeIoParams& ioParams,
  const nvmeDoorbellParams& doorbellParams,
  const nvmeBufferParams& bufferParams) {
  const unsigned tid = threadIdx.x;

  sqeType* sqeAddr = static_cast<sqeType*>(config.submissionQueue);
  cqeType* cqeAddr = static_cast<cqeType*>(config.completionQueue);

  const unsigned num_read_ops = (unsigned)ioParams.readIo;
  const unsigned num_write_ops = (unsigned)ioParams.writeIo;
  const unsigned total_ops = num_read_ops + num_write_ops;
  const bool infinite_is_read = (num_read_ops > 0);

  uint32_t batch_size = ioParams.batchSize;
  if (batch_size > (uint32_t)(ioParams.queueSize - 1)) {
    batch_size = ioParams.queueSize - 1;
  }
  if (!ioParams.infiniteMode && batch_size > total_ops) {
    batch_size = total_ops;
  }

  const uint32_t nsid = ioParams.nsid;
  const uint32_t blocks = ioParams.lbasPerIo;
  const size_t transfer_size = (size_t)blocks * ioParams.lbaSize;

  const bool has_write_buffer = (bufferParams.writeBuffer != nullptr &&
                                 bufferParams.bufferSize > 0);
  const bool has_read_buffer = (bufferParams.readBuffer != nullptr &&
                                bufferParams.bufferSize > 0);

  const bool useBatchTiming = (config.timingStats != nullptr);

  // Shared state managed by thread 0, read by all
  __shared__ uint16_t sh_sq_tail;
  __shared__ uint16_t sh_cq_head;
  __shared__ uint8_t sh_expected_phase;
  __shared__ unsigned sh_ops_done;
  __shared__ unsigned sh_batch_count;
  __shared__ bool sh_stop;
  __shared__ bool sh_error;
  extern __shared__ unsigned long long int sh_startTimes[];

  if (tid == 0) {
    sh_sq_tail = 0;
    sh_cq_head = 0;
    sh_expected_phase = 1;
    sh_ops_done = 0;
    sh_stop = false;
    sh_error = false;

    if (has_write_buffer) {
      xio::DataPatternParams pp{
        bufferParams.writeBuffer, bufferParams.bufferSize, 0,
        ioParams.lbaSize,         ioParams.lfsrSeed,       nullptr};
      xio::dataPattern(false, pp);
    }
  }
  __syncthreads();

  // Batch-timing accumulators.  Only thread 0 ever touches these, so they stay
  // in registers and cost nothing; folding them into config.timingStats once
  // at exit keeps four uncached host-memory transactions off the per-completion
  // critical path.
  unsigned long long int tlCount = 0;
  unsigned long long int tlSum = 0;
  unsigned long long int tlMin = ~0ULL;
  unsigned long long int tlMax = 0;

  while (!sh_stop) {
    // --- Phase 1: thread 0 computes batch parameters ---
    if (tid == 0) {
      unsigned bc = batch_size;
      if (!ioParams.infiniteMode && sh_ops_done + bc > total_ops) {
        bc = total_ops - sh_ops_done;
      }
      sh_batch_count = bc;
    }
    __syncthreads();

    const unsigned batch_count = sh_batch_count;
    const unsigned ops_done = sh_ops_done;
    const uint16_t sq_tail_base = sh_sq_tail;

    // --- Phase 2: threads 1..B prepare SQEs ---
    // tid 1 handles SQE index 0, tid 2 handles SQE
    // index 1, etc.
    if (tid >= 1) {
      unsigned b = tid - 1;
      if (b < batch_count) {
        unsigned op_idx = ops_done + b;
        uint16_t cmd_id = (uint16_t)((op_idx % 65535) + 1);

        bool is_read_op;
        if (ioParams.infiniteMode) {
          is_read_op = infinite_is_read;
        } else if (num_write_ops > 0 && num_read_ops > 0) {
          is_read_op = (op_idx >= num_write_ops);
        } else {
          is_read_op = (num_read_ops > 0);
        }

        unsigned lba_idx = op_idx;
        if (is_read_op && num_write_ops > 0)
          lba_idx = op_idx - num_write_ops;
        uint16_t lba_cmd_id = (uint16_t)((lba_idx % 65535) + 1);
        uint64_t lba = getRandomLba(lba_idx, lba_cmd_id, blocks, ioParams);

        sqeType sqeLocal = {};
        sqeType* sqe = &sqeLocal;
        sqe->opcode = is_read_op ? nvme_cmd_read : nvme_cmd_write;
        sqe->command_id = cmd_id;
        sqe->nsid = nsid;

        uint64_t buf_off = (uint64_t)b * transfer_size;
        bool prp_valid = false;

        const bool is_write_sq = !is_read_op;
        uint32_t prpOff = nvmePrpListWordOffset(bufferParams, b, is_write_sq);
        uint64_t* prpSlot = bufferParams.prpListPool
                              ? bufferParams.prpListPool + prpOff
                              : nullptr;
        uint64_t prpSlotDma = prpListDmaForSlot(
          bufferParams, nvmePrpListDmaSlotIndex(bufferParams, b, is_write_sq));
        uint32_t pageOff = (uint32_t)(buf_off / NVME_PAGE_SIZE);
        uint64_t intraPageOff = buf_off % NVME_PAGE_SIZE;

        if (is_read_op && has_read_buffer) {
          if (buf_off + transfer_size <= bufferParams.bufferSize) {
            uint64_t addr = bufferParams.readPagePhysAddrs
                              ? bufferParams.readPagePhysAddrs[pageOff] +
                                  intraPageOff
                            : bufferParams.readBufferDma
                              ? (bufferParams.readBufferDma + buf_off)
                              : (uint64_t)(bufferParams.readBuffer + buf_off);
            calculatePrps(addr, transfer_size, sqe, prpSlot, prpSlotDma,
                          bufferParams.readPagePhysAddrs, pageOff);
            prp_valid = true;
          }
        } else if (!is_read_op && has_write_buffer) {
          if (buf_off + transfer_size <= bufferParams.bufferSize) {
            uint64_t addr = bufferParams.writePagePhysAddrs
                              ? bufferParams.writePagePhysAddrs[pageOff] +
                                  intraPageOff
                            : bufferParams.writeBufferDma
                              ? (bufferParams.writeBufferDma + buf_off)
                              : (uint64_t)(bufferParams.writeBuffer + buf_off);
            calculatePrps(addr, transfer_size, sqe, prpSlot, prpSlotDma,
                          bufferParams.writePagePhysAddrs, pageOff);
            prp_valid = true;
          }
        }

        if (!prp_valid) {
          printf("NVMe PRP setup failed: "
                 "tid=%u op_idx=%u b=%u\n",
                 tid, op_idx, b);
          sh_error = true;
        }

        if (!sh_error) {
          sqeSetup(sqe, lba, blocks);

          if (!ioParams.infiniteMode && config.startTimes != nullptr) {
            config.startTimes[op_idx] = wall_clock64();
          } else if (useBatchTiming) {
            sh_startTimes[b] = wall_clock64();
          }

          uint16_t my_slot = (sq_tail_base + b) % ioParams.queueSize;
          nvme_ep::sqeWrite(sqeLocal, &sqeAddr[my_slot]);
        }
      }
    }
    __syncthreads();

    if (sh_error) {
      sh_stop = true;
      break;
    }

    // --- Phase 3: thread 0 rings doorbell, polls CQEs ---
    if (tid == 0) {
      uint16_t new_tail = (sq_tail_base + batch_count) % ioParams.queueSize;
      sh_sq_tail = new_tail;

      nvme_ep::ringDoorbell(new_tail, doorbellParams);

      uint16_t cq_head = sh_cq_head;
      uint8_t expected_phase = sh_expected_phase;

      for (unsigned b = 0; b < batch_count; b++) {
        unsigned op_idx = ops_done + b;

        volatile cqeType* cqe_entry = &cqeAddr[cq_head];

        nvme_ep::cqeType cqe_new;
        unsigned poll_count = 0;
        while (true) {
          // poll_count is reset for every CQE, so testing "% 100" alone made
          // this uncached host read fire on the first poll of every single
          // completion.  The batch epilogue already checks stopRequested, so
          // only a lane that is genuinely spinning needs to re-check here.
          if (config.stopRequested != nullptr && poll_count != 0 &&
              poll_count % 100 == 0 && xio::XioComLoad(config.stopRequested)) {
            sh_stop = true;
            break;
          }
          cqe_new = nvme_ep::cqeRead(cqe_entry);
          uint8_t phase = NVME_CQE_STATUS_PHASE(cqe_new.status);
          if (phase == expected_phase) {
            break;
          }
          poll_count++;
          if (poll_count >= NVME_EP_MAX_POLLS) {
            printf("NVMe CQ poll timeout after "
                   "%u polls (cq_head=%u "
                   "expected_phase=%u)\n",
                   poll_count, (unsigned)cq_head, (unsigned)expected_phase);
            sh_stop = true;
            break;
          }
        }

        if (sh_stop) {
          break;
        }

        if (!nvme_ep::cqeOk(&cqe_new)) {
          printf("NVMe CQE error: status=0x%04x "
                 "sc=0x%02x sct=0x%02x "
                 "cmd_id=%u sq_head=%u\n",
                 (unsigned)cqe_new.status,
                 (unsigned)nvme_ep::cqeStatusCode(&cqe_new),
                 (unsigned)nvme_ep::cqeStatusType(&cqe_new),
                 (unsigned)cqe_new.command_id, (unsigned)cqe_new.sq_head);
          sh_stop = true;
          break;
        }

        if (!ioParams.infiniteMode && config.endTimes != nullptr) {
          config.endTimes[op_idx] = wall_clock64();
        } else if (useBatchTiming) {
          unsigned long long int endTime = wall_clock64();
          if (endTime > sh_startTimes[b]) {
            unsigned long long int d = endTime - sh_startTimes[b];
            tlCount++;
            tlSum += d;
            if (d < tlMin)
              tlMin = d;
            if (d > tlMax)
              tlMax = d;
          }
        }

        cq_head = (cq_head + 1) % ioParams.queueSize;
        if (cq_head == 0) {
          expected_phase ^= 1;
        }
      }

      if (!sh_stop) {
        nvme_ep::ringDoorbell(cq_head, doorbellParams,
                              doorbellParams.doorbellOffset +
                                nvme_ep::doorBellStride);
      }

      sh_cq_head = cq_head;
      sh_expected_phase = expected_phase;
      sh_ops_done = ops_done + batch_count;

      if (!ioParams.infiniteMode && sh_ops_done >= total_ops) {
        sh_stop = true;
      }
      if (config.stopRequested != nullptr &&
          xio::XioComLoad(config.stopRequested)) {
        sh_stop = true;
      }
    }
    __syncthreads();
  }

  // Thread 0 is the only writer of the queue's stats.
  if (tid == 0 && useBatchTiming && tlCount != 0) {
    foldTimingStatsSingleWriter(config.timingStats, tlCount, tlSum, tlMin,
                                tlMax);
  }
}

/**
 * NVMe Key-Value path (Store / Retrieve), single-thread serial.
 *
 * Issues KV commands against one key, transferring the value through the read
 * buffer (Retrieve, lands in GPU-accessible memory) or the write buffer
 * (Store). Reuses the same queue / doorbell / PRP / CQ-poll machinery as the
 * block path; only the SQE encoding differs (key in CDW2/3/14/15, key length in
 * CDW11, value size in CDW10), and Retrieve reads the returned value length
 * from the completion's DW0. Selected when @c ioParams.kvOpcode != 0.
 */
__device__ static void driveEndpointKv(const XioEndpointConfig& config,
                                       const nvmeIoParams& ioParams,
                                       const nvmeDoorbellParams& doorbellParams,
                                       const nvmeBufferParams& bufferParams) {
  // KV is a serial single-thread routine: it owns the SQ/CQ ring state in
  // locals. If the kernel was launched with more than one thread (e.g.
  // --batch-size > 1), only thread 0 may drive it; the rest would race on the
  // shared queues and doorbells.
  if (threadIdx.x != 0 || blockIdx.x != 0) {
    return;
  }

  sqeType* sqeAddr = static_cast<sqeType*>(config.submissionQueue);
  cqeType* cqeAddr = static_cast<cqeType*>(config.completionQueue);

  const bool is_store = (ioParams.kvOpcode == nvme_kv_cmd_store);

  // Store sources from the write buffer; Retrieve lands in the read buffer.
  uint8_t* valBuf = is_store ? bufferParams.writeBuffer
                             : bufferParams.readBuffer;
  uint64_t valDma = is_store ? bufferParams.writeBufferDma
                             : bufferParams.readBufferDma;
  uint64_t* valPhys = is_store ? bufferParams.writePagePhysAddrs
                               : bufferParams.readPagePhysAddrs;
  uint32_t value_len = ioParams.kvValueLen;
  if (value_len > (uint32_t)bufferParams.bufferSize) {
    value_len = (uint32_t)bufferParams.bufferSize;
  }

  // Seed the value buffer with a deterministic pattern for Store.
  //
  // spdk-5co coherence findings (iGPU-passthrough + qemu-memfd controller):
  //  - The data buffer MUST be coherent/fine-grained (see allocateGpuAccessible
  //    buffer); a non-coherent buffer caps bulk Store at a fixed ~382B prefix.
  //  - Producer stores: NON-TEMPORAL (write-through) beat normal cached stores.
  //    Coherent buffer + NORMAL stores lands mostly ZEROS (cache not flushed to
  //    the DMA-visible point by __threadfence_system); NT stores write through.
  //  - Coherent buffer + NT lands much more (hundreds of KB+) but a RESIDUAL
  //    doorbell<->data race remains (variable prefix). The real fix is host/
  //    bridge-side: observing the doorbell must imply data coherence
  //    (spdk-5co).
  // Emit the pattern with NT stores from the start (block==0 dataPattern).
  if (is_store && valBuf != nullptr && value_len > 0) {
    for (uint32_t i = 0; i < value_len; ++i) {
      uint32_t rng = ioParams.lfsrSeed + i; // block==0 => base_seed 0, seed^0
      rng ^= rng >> 16;
      rng *= 0x85ebca6b;
      rng ^= rng >> 13;
      rng *= 0xc2b2ae35;
      rng ^= rng >> 16;
      __builtin_nontemporal_store((uint8_t)(rng & 0xFFu), &valBuf[i]);
    }
    __threadfence_system();
  }

  // spdk-5co DIAGNOSTIC: optional settle-spin between staging the value and the
  // first doorbell ring. If a delay makes the stored content complete, the bulk
  // Store race is pure drain-timing (data lands given time, the doorbell just
  // beat it); if not, it is lost writes. Swept via --stage-settle-cycles
  // (wall_clock64 ticks). 0 = off (default).
  if (is_store && ioParams.stageSettleCycles > 0) {
    unsigned long long t0 = wall_clock64();
    while ((unsigned long long)(wall_clock64() - t0) <
           ioParams.stageSettleCycles) {
    }
  }

  unsigned total_ops = is_store ? (unsigned)ioParams.writeIo
                                : (unsigned)ioParams.readIo;
  if (!ioParams.infiniteMode && total_ops == 0) {
    total_ops = 1;
  }

  uint16_t cq_head = 0;
  uint8_t expected_phase = 1;
  uint16_t sq_tail = 0;

  unsigned op = 0;
  while ((ioParams.infiniteMode || op < total_ops) &&
         (config.stopRequested == nullptr ||
          !xio::XioComLoad(config.stopRequested))) {
    // ---- build the KV SQE ----
    sqeType sqeLocal = {};
    sqeLocal.opcode = ioParams.kvOpcode;
    sqeLocal.command_id = (uint16_t)(op & 0xFFFFu);
    sqeLocal.nsid = ioParams.nsid;

    // Value buffer -> PRP1/PRP2 (same path as block I/O).
    uint64_t addr = valPhys ? valPhys[0] : valDma ? valDma : (uint64_t)valBuf;
    // PRP-pool sub-slot follows the block convention: write buffer => true,
    // read buffer => false. Store sources the write buffer, Retrieve the read.
    uint32_t prpOff = nvmePrpListWordOffset(bufferParams, 0, is_store);
    uint64_t* prpSlot = bufferParams.prpListPool
                          ? bufferParams.prpListPool + prpOff
                          : nullptr;
    uint32_t prpSlotIdx = nvmePrpListDmaSlotIndex(bufferParams, 0, is_store);
    uint64_t prpSlotDma = prpListDmaForSlot(bufferParams, prpSlotIdx);
    calculatePrps(addr, value_len, &sqeLocal, prpSlot, prpSlotDma, valPhys, 0,
                  prpListPagePhysForSlot(bufferParams, prpSlotIdx),
                  nvmePrpListPagesPerCmdVal(bufferParams));

    // KV key + key length + value size (CDW2/3/10/11/14/15).
    kvSqeSetup(&sqeLocal, ioParams.kvKey, ioParams.kvKeyLen, value_len);

    if (!ioParams.infiniteMode && config.startTimes != nullptr) {
      config.startTimes[op] = wall_clock64();
    }

    nvme_ep::sqeWrite(sqeLocal, &sqeAddr[sq_tail]);
    sq_tail = (sq_tail + 1) % ioParams.queueSize;
    nvme_ep::ringDoorbell(sq_tail, doorbellParams);

    // ---- poll the completion ----
    volatile cqeType* cqe_entry = &cqeAddr[cq_head];
    cqeType cqe_new;
    unsigned poll_count = 0;
    while (true) {
      if (config.stopRequested != nullptr && poll_count % 100 == 0 &&
          xio::XioComLoad(config.stopRequested)) {
        return;
      }
      cqe_new = nvme_ep::cqeRead(cqe_entry);
      if (NVME_CQE_STATUS_PHASE(cqe_new.status) == expected_phase) {
        // Acquire: the phase bit is the CQE last dword, but cqeRead copies
        // cdw0 first — one read can capture a stale cdw0 (0) with the
        // freshly-flipped phase. Fence + re-read so DW0 (KV value length)
        // is coherent before use.
        __threadfence_system();
        cqe_new = nvme_ep::cqeRead(cqe_entry);
        break;
      }
      if (++poll_count >= NVME_EP_MAX_POLLS) {
        printf("NVMe KV CQ poll timeout (cq_head=%u expected_phase=%u)\n",
               (unsigned)cq_head, (unsigned)expected_phase);
        __builtin_trap();
      }
    }

    if (!ioParams.infiniteMode && config.endTimes != nullptr) {
      config.endTimes[op] = wall_clock64();
    }

    uint8_t sc = nvme_ep::cqeStatusCode(&cqe_new);
    uint8_t sct = nvme_ep::cqeStatusType(&cqe_new);
    if (sct == NVME_SCT_GENERIC && sc == NVME_SC_SUCCESS) {
      if (op == 0 && !is_store) {
        // Retrieve completion DW0 carries the TRUE stored value length.
        printf("KV retrieve OK: returned value length = %u bytes\n",
               (unsigned)cqe_new.cdw0);
#ifdef NKVX_DBG
        // spdk-5co axis-2 apparatus: controller->GPU read into this clean,
        // never-GPU-written buffer reads CORRECT content with no invalidate.
        __threadfence_system();
        printf("DBG readbuf[0..11]=%02x %02x %02x %02x %02x %02x %02x %02x "
               "%02x %02x %02x %02x\n",
               valBuf[0], valBuf[1], valBuf[2], valBuf[3], valBuf[4], valBuf[5],
               valBuf[6], valBuf[7], valBuf[8], valBuf[9], valBuf[10],
               valBuf[11]);
#endif
      }
    } else if (sct == NVME_SCT_GENERIC && sc == NVME_KV_SC_KEY_DOES_NOT_EXIST) {
      if (op == 0) {
        printf("KV: key does not exist (sc=0x87)\n");
      }
    } else {
      // sc= is printed via device printf (appears in rocjitsu container log)
      // and also causes __builtin_trap() so the ctest output shows SegFault.
      printf("NVMe KV CQE error: sc=0x%02x sct=0x%02x (op=%u)\n", (unsigned)sc,
             (unsigned)sct, op);
      // Return instead of trap so printf flushes before exit.
      return;
    }

    cq_head = (cq_head + 1) % ioParams.queueSize;
    if (cq_head == 0) {
      expected_phase ^= 1;
    }
    nvme_ep::ringDoorbell(cq_head, doorbellParams,
                          doorbellParams.doorbellOffset +
                            nvme_ep::doorBellStride);
    op++;
  }
}

/**
 * NVMe Key-Value Exec path (vendor opcode 0x83), single-thread serial.
 *
 * Exec is bidirectional over ONE data buffer (ADR-0014): the GPU stages the
 * request [u16 key_len][key][input] at the head of the (GPU-accessible) read
 * buffer, the controller gathers it host->device, runs the op-ID-selected
 * server-side operation, and scatters the result back into the same buffer.
 * The true output length lands in completion DW0 (Retrieve-style truncation).
 *
 * Unlike Store/Retrieve the key does NOT ride the inline CDW slots; it is
 * length-prefixed in the payload head. CDW10 carries the TOTAL request payload
 * length (2 + key_len + input_len), CDW12 the output-buffer cap (osize), CDW13
 * the operation ID. Reuses the same queue / doorbell / PRP / CQ-poll machinery
 * as @ref driveEndpointKv. Selected when @c ioParams.kvOpcode == 0x83.
 */
__device__ static void driveEndpointKvExec(
  const XioEndpointConfig& config, const nvmeIoParams& ioParams,
  const nvmeDoorbellParams& doorbellParams,
  const nvmeBufferParams& bufferParams) {
  // Serial single-thread routine: it owns the SQ/CQ ring state in locals, so
  // only thread 0 may drive it (the rest would race the shared queues).
  if (threadIdx.x != 0 || blockIdx.x != 0) {
    return;
  }

  sqeType* sqeAddr = static_cast<sqeType*>(config.submissionQueue);
  cqeType* cqeAddr = static_cast<cqeType*>(config.completionQueue);

  // The single bidirectional buffer is the WRITE buffer. Exec gathers the
  // staged request host->controller (same direction as Store, which is proven
  // to make GPU-written bytes visible to the controller); the read buffer is
  // set up for the controller->GPU direction only, so GPU writes into it are
  // not visible to the controller's gather (yielding a zeroed key ->
  // INVALID_KEY_SIZE). The controller scatters the response back into this same
  // buffer.
  uint8_t* buf = bufferParams.writeBuffer;
  uint64_t bufDma = bufferParams.writeBufferDma;
  uint64_t* bufPhys = bufferParams.writePagePhysAddrs;

  uint32_t key_len = ioParams.kvKeyLen;
  uint32_t input_len = ioParams.kvInputLen;

  // osize = output-buffer cap (CDW12), bounded by the actual buffer. The PRP
  // transfer length advertised to the controller is osize; the target clamps
  // the scatter-back to it.
  uint32_t osize = ioParams.kvValueLen;
  if (osize > (uint32_t)bufferParams.bufferSize) {
    osize = (uint32_t)bufferParams.bufferSize;
  }

  // Total request payload [u16 key_len][key][input]. The target rejects
  // payload_len > osize, so bound the input to make the request fit.
  uint32_t header_len = (uint32_t)sizeof(uint16_t) + key_len;
  if (header_len > osize) {
    printf("NVMe KV Exec: key_len %u + header exceeds osize %u\n",
           (unsigned)key_len, (unsigned)osize);
    __builtin_trap();
  }
  if (input_len > osize - header_len) {
    input_len = osize - header_len;
  }
  uint32_t payload_len = header_len + input_len;

  // Exec drives off the write buffer, so it is gated on --write-io like Store.
  unsigned total_ops = (unsigned)ioParams.writeIo;
  if (!ioParams.infiniteMode && total_ops == 0) {
    total_ops = 1;
  }

  uint16_t cq_head = 0;
  uint8_t expected_phase = 1;
  uint16_t sq_tail = 0;

  unsigned op = 0;
  while ((ioParams.infiniteMode || op < total_ops) &&
         (config.stopRequested == nullptr ||
          !xio::XioComLoad(config.stopRequested))) {
    // ---- stage the request payload [u16 key_len][key][input] ----
    // Restaged every op: the controller overwrites the buffer with the result,
    // so the next request must be re-laid before resubmission.
    if (buf != nullptr) {
      // Non-temporal (write-through) stores: plain GPU stores linger in L2 and
      // are not flushed to the memfd-backed system memory the host controller
      // DMAs (read works, write does not -- proven asymmetry). Write-through
      // stores bypass the cache so the bytes reach system memory directly.
      const uint8_t* keyBytes = reinterpret_cast<const uint8_t*>(
        ioParams.kvKey);
      __builtin_nontemporal_store((uint8_t)(key_len & 0xFFu), &buf[0]);
      __builtin_nontemporal_store((uint8_t)((key_len >> 8) & 0xFFu), &buf[1]);
      for (uint32_t i = 0; i < key_len; ++i) {
        __builtin_nontemporal_store(keyBytes[i], &buf[sizeof(uint16_t) + i]);
      }
      // Input: deterministic pattern so the server-side op has real bytes.
      // MUST be non-temporal like the key above (and the Store path): a cached
      // xio::dataPattern() store would linger in L2 and the controller's gather
      // would read stale/zero input. Inline xio::dataPattern's block==0 case
      // (offset 0) with write-through stores. NOTE (spdk-5co): this lands small
      // inputs; a BULK input still races the pci-mmio-bridge doorbell.
      for (uint32_t i = 0; i < input_len; ++i) {
        uint32_t rng = ioParams.lfsrSeed + i;
        rng ^= rng >> 16;
        rng *= 0x85ebca6b;
        rng ^= rng >> 13;
        rng *= 0xc2b2ae35;
        rng ^= rng >> 16;
        __builtin_nontemporal_store((uint8_t)(rng & 0xFFu),
                                    &buf[header_len + i]);
      }
      // Publish the staged request to system memory BEFORE the controller
      // gathers it: the raw byte stores above otherwise linger in GPU cache and
      // the controller reads stale (zero) bytes from the DPTR IOVA -> klp=0 ->
      // INVALID_KEY_SIZE. System-scope fence makes them globally visible.
      __threadfence_system();
    }
#ifdef NKVX_DBG
    // spdk-5co reproduction apparatus: dump the staged request + SQE so the
    // GPU-side encoding can be verified byte-for-byte against ADR-0014. Build
    // with -DNKVX_DBG to re-demonstrate the coherence bug.
    if (op == 0) {
      printf("DBG exec stage: buf=%p bufPhys=%p bufDma=0x%llx key_len=%u "
             "input_len=%u payload_len=%u osize=%u bytes[0..4]=%02x %02x %02x "
             "%02x %02x\n",
             (void*)buf, (void*)bufPhys, (unsigned long long)bufDma,
             (unsigned)key_len, (unsigned)input_len, (unsigned)payload_len,
             (unsigned)osize, buf ? buf[0] : 0xEE, buf ? buf[1] : 0xEE,
             buf ? buf[2] : 0xEE, buf ? buf[3] : 0xEE, buf ? buf[4] : 0xEE);
    }
#endif

    // ---- build the KV Exec SQE ----
    sqeType sqeLocal = {};
    sqeLocal.opcode = nvme_kv_cmd_exec;
    sqeLocal.command_id = (uint16_t)(op & 0xFFFFu);
    sqeLocal.nsid = ioParams.nsid;

    // Bidirectional buffer -> PRP1/PRP2; the transfer length is osize. Use the
    // write-buffer PRP sub-slot (is_store == true), same convention as Store.
    uint64_t addr = bufPhys ? bufPhys[0] : bufDma ? bufDma : (uint64_t)buf;
    uint32_t prpOff = nvmePrpListWordOffset(bufferParams, 0, true);
    uint64_t* prpSlot = bufferParams.prpListPool
                          ? bufferParams.prpListPool + prpOff
                          : nullptr;
    uint32_t prpSlotIdx = nvmePrpListDmaSlotIndex(bufferParams, 0, true);
    uint64_t prpSlotDma = prpListDmaForSlot(bufferParams, prpSlotIdx);
    calculatePrps(addr, osize, &sqeLocal, prpSlot, prpSlotDma, bufPhys, 0,
                  prpListPagePhysForSlot(bufferParams, prpSlotIdx),
                  nvmePrpListPagesPerCmdVal(bufferParams));

    // CDW10 = payload_len, CDW12 = osize, CDW13 = op_id; key rides the payload.
    kvExecSqeSetup(&sqeLocal, payload_len, osize, ioParams.kvOpId);
#ifdef NKVX_DBG
    if (op == 0) {
      printf("DBG exec sqe: opcode=0x%02x nsid=%u prp1=0x%llx prp2=0x%llx "
             "addr=0x%llx cdw10=%u cdw12=%u cdw13=%u\n",
             (unsigned)sqeLocal.opcode, (unsigned)sqeLocal.nsid,
             (unsigned long long)sqeLocal.dptr.prp.prp1,
             (unsigned long long)sqeLocal.dptr.prp.prp2,
             (unsigned long long)addr, (unsigned)sqeLocal.cdw10,
             (unsigned)sqeLocal.cdw12, (unsigned)sqeLocal.cdw13);
    }
#endif

    if (!ioParams.infiniteMode && config.startTimes != nullptr) {
      config.startTimes[op] = wall_clock64();
    }

    nvme_ep::sqeWrite(sqeLocal, &sqeAddr[sq_tail]);
    sq_tail = (sq_tail + 1) % ioParams.queueSize;
    nvme_ep::ringDoorbell(sq_tail, doorbellParams);

    // ---- poll the completion ----
    volatile cqeType* cqe_entry = &cqeAddr[cq_head];
    cqeType cqe_new;
    unsigned poll_count = 0;
    while (true) {
      if (config.stopRequested != nullptr && poll_count % 100 == 0 &&
          xio::XioComLoad(config.stopRequested)) {
        return;
      }
      cqe_new = nvme_ep::cqeRead(cqe_entry);
      if (NVME_CQE_STATUS_PHASE(cqe_new.status) == expected_phase) {
        // Fence + re-read so DW0 (true output length) is coherent (same torn-
        // read guard as the Retrieve path).
        __threadfence_system();
        cqe_new = nvme_ep::cqeRead(cqe_entry);
        break;
      }
      if (++poll_count >= NVME_EP_MAX_POLLS) {
        printf("NVMe KV Exec CQ poll timeout (cq_head=%u expected_phase=%u)\n",
               (unsigned)cq_head, (unsigned)expected_phase);
        __builtin_trap();
      }
    }

    if (!ioParams.infiniteMode && config.endTimes != nullptr) {
      config.endTimes[op] = wall_clock64();
    }

    uint8_t sc = nvme_ep::cqeStatusCode(&cqe_new);
    uint8_t sct = nvme_ep::cqeStatusType(&cqe_new);
    if (sct == NVME_SCT_GENERIC && sc == NVME_SC_SUCCESS) {
      if (op == 0) {
        // Exec completion DW0 carries the TRUE output length (may exceed osize:
        // BUFFER_TOO_SMALL semantics, the buffer holds the first osize bytes).
        printf("KV exec OK: op_id=%u returned output length = %u bytes%s\n",
               (unsigned)ioParams.kvOpId, (unsigned)cqe_new.cdw0,
               cqe_new.cdw0 > osize ? " (truncated to osize)" : "");
#ifdef NKVX_DBG
        // spdk-5co axis-3 apparatus: the scattered-back result lives in system
        // memory; reading it via this same buffer the GPU just staged returns
        // STALE L2 (nontemporal_load is insufficient) -- demonstrates the
        // self-written-buffer read hazard. A real consumer needs a cache
        // invalidate or a fresh buffer.
        __threadfence_system();
        uint8_t r[8];
        for (int i = 0; i < 8; ++i) {
          r[i] = __builtin_nontemporal_load(&buf[i]);
        }
        printf(
          "DBG exec result[0..7]=%02x %02x %02x %02x %02x %02x %02x %02x\n",
          r[0], r[1], r[2], r[3], r[4], r[5], r[6], r[7]);
#endif
      }
    } else {
      // Report and stop gracefully (no __builtin_trap): a trap raises an HSA
      // hardware exception that wedges the queue and masks the real status. The
      // non-zero status above is the diagnostic.
      printf("NVMe KV Exec CQE error: sc=0x%02x sct=0x%02x (op=%u)\n",
             (unsigned)sc, (unsigned)sct, op);
      return;
    }

    cq_head = (cq_head + 1) % ioParams.queueSize;
    if (cq_head == 0) {
      expected_phase ^= 1;
    }
    nvme_ep::ringDoorbell(cq_head, doorbellParams,
                          doorbellParams.doorbellOffset +
                            nvme_ep::doorBellStride);
    op++;
  }
}

/**
 * NVMe Key-Value cooperative batch path (Store / Retrieve, batch_size > 1).
 *
 * The wavefront sibling of @ref driveEndpointKv. Fetches/stores a manifest of
 * keys (@c ioParams.kvKeysPacked, @c ioParams.kvNumKeys) one doorbell ring at a
 * time: threads 1..B each encode the KV SQE for one key into its own value-
 * buffer slot (offset b * value_len), thread 0 rings the SQ doorbell, polls the
 * B completions, and rings the CQ doorbell — the same coordination as
 * @ref driveEndpointWavefront, with KV SQE encoding (@ref kvSqeSetupPacked) and
 * a homogeneous opcode in place of the block read/write mix. One key is
 * processed per op; in infinite mode the manifest is cycled. Selected when
 * @c ioParams.kvOpcode != 0 && batch_size > 1.
 */
__device__ static void driveEndpointKvWavefront(
  const XioEndpointConfig& config, const nvmeIoParams& ioParams,
  const nvmeDoorbellParams& doorbellParams,
  const nvmeBufferParams& bufferParams) {
  const unsigned tid = threadIdx.x;

  sqeType* sqeAddr = static_cast<sqeType*>(config.submissionQueue);
  cqeType* cqeAddr = static_cast<cqeType*>(config.completionQueue);

  const bool is_store = (ioParams.kvOpcode == nvme_kv_cmd_store);

  // Store sources the write buffer; Retrieve lands in the read buffer.
  uint8_t* valBuf = is_store ? bufferParams.writeBuffer
                             : bufferParams.readBuffer;
  uint64_t valDma = is_store ? bufferParams.writeBufferDma
                             : bufferParams.readBufferDma;
  uint64_t* valPhys = is_store ? bufferParams.writePagePhysAddrs
                               : bufferParams.readPagePhysAddrs;

  uint32_t value_len = ioParams.kvValueLen;

  const unsigned num_keys = ioParams.kvNumKeys;
  if (num_keys == 0 || ioParams.kvKeysPacked == nullptr) {
    return;
  }

  // Each in-flight slot needs its own value_len bytes of buffer. Bound the
  // batch by the queue depth and by how many slots fit in the value buffer.
  uint32_t batch_size = ioParams.batchSize;
  if (batch_size > (uint32_t)(ioParams.queueSize - 1)) {
    batch_size = ioParams.queueSize - 1;
  }
  if (value_len > 0) {
    uint32_t max_slots = (uint32_t)(bufferParams.bufferSize / value_len);
    if (max_slots == 0)
      max_slots = 1;
    if (batch_size > max_slots)
      batch_size = max_slots;
  }
  if (!ioParams.infiniteMode && batch_size > num_keys) {
    batch_size = num_keys;
  }

  const bool useBatchTiming = (config.timingStats != nullptr);

  // Shared state managed by thread 0, read by all.
  __shared__ uint16_t sh_sq_tail;
  __shared__ uint16_t sh_cq_head;
  __shared__ uint8_t sh_expected_phase;
  __shared__ unsigned sh_ops_done;
  __shared__ unsigned sh_batch_count;
  __shared__ bool sh_stop;
  __shared__ bool sh_error;
  extern __shared__ unsigned long long int sh_startTimes[];

  if (tid == 0) {
    sh_sq_tail = 0;
    sh_cq_head = 0;
    sh_expected_phase = 1;
    sh_ops_done = 0;
    sh_stop = false;
    sh_error = false;

    // Seed the value buffer (all slots) with a deterministic pattern for Store.
    if (is_store && valBuf != nullptr && value_len > 0) {
      size_t seedBytes = (size_t)batch_size * value_len;
      if (seedBytes > bufferParams.bufferSize)
        seedBytes = bufferParams.bufferSize;
      xio::DataPatternParams pp{valBuf,           seedBytes,         0,
                                ioParams.lbaSize, ioParams.lfsrSeed, nullptr};
      xio::dataPattern(false, pp);
    }
  }
  __syncthreads();

  while (!sh_stop) {
    // --- Phase 1: thread 0 computes the batch size for this ring ---
    if (tid == 0) {
      unsigned bc = batch_size;
      if (!ioParams.infiniteMode && sh_ops_done + bc > num_keys) {
        bc = num_keys - sh_ops_done;
      }
      sh_batch_count = bc;
    }
    __syncthreads();

    const unsigned batch_count = sh_batch_count;
    const unsigned ops_done = sh_ops_done;
    const uint16_t sq_tail_base = sh_sq_tail;

    // --- Phase 2: threads 1..B each encode one key's SQE ---
    if (tid >= 1) {
      unsigned b = tid - 1;
      if (b < batch_count) {
        unsigned op_idx = ops_done + b;
        unsigned key_idx = op_idx % num_keys; // cycle in infinite mode
        uint16_t cmd_id = (uint16_t)((op_idx % 65535) + 1);

        sqeType sqeLocal = {};
        sqeType* sqe = &sqeLocal;
        sqe->opcode = ioParams.kvOpcode;
        sqe->command_id = cmd_id;
        sqe->nsid = ioParams.nsid;

        uint64_t buf_off = (uint64_t)b * value_len;
        uint32_t pageOff = (uint32_t)(buf_off / NVME_PAGE_SIZE);
        uint64_t intraPageOff = buf_off % NVME_PAGE_SIZE;

        uint32_t prpOff = nvmePrpListWordOffset(bufferParams, b, is_store);
        uint64_t* prpSlot = bufferParams.prpListPool
                              ? bufferParams.prpListPool + prpOff
                              : nullptr;
        uint32_t prpSlotIdx = nvmePrpListDmaSlotIndex(bufferParams, b,
                                                      is_store);
        uint64_t prpSlotDma = prpListDmaForSlot(bufferParams, prpSlotIdx);

        bool prp_valid = false;
        if (valBuf != nullptr && value_len > 0 &&
            buf_off + value_len <= bufferParams.bufferSize) {
          uint64_t addr = valPhys  ? valPhys[pageOff] + intraPageOff
                          : valDma ? (valDma + buf_off)
                                   : (uint64_t)(valBuf + buf_off);
          calculatePrps(addr, value_len, sqe, prpSlot, prpSlotDma, valPhys,
                        pageOff,
                        prpListPagePhysForSlot(bufferParams, prpSlotIdx),
                        nvmePrpListPagesPerCmdVal(bufferParams));
          prp_valid = true;
        }

        if (!prp_valid) {
          printf("NVMe KV PRP setup failed: tid=%u op_idx=%u b=%u\n", tid,
                 op_idx, b);
          sh_error = true;
        }

        if (!sh_error) {
          // Key + key length (from the packed manifest) + value size.
          kvSqeSetupPacked(sqe,
                           ioParams.kvKeysPacked +
                             (size_t)key_idx * NVME_KV_PACKED_WORDS_PER_KEY,
                           value_len);

          if (!ioParams.infiniteMode && config.startTimes != nullptr) {
            config.startTimes[op_idx] = wall_clock64();
          } else if (useBatchTiming) {
            sh_startTimes[b] = wall_clock64();
          }

          uint16_t my_slot = (sq_tail_base + b) % ioParams.queueSize;
          nvme_ep::sqeWrite(sqeLocal, &sqeAddr[my_slot]);
        }
      }
    }
    __syncthreads();

    if (sh_error) {
      sh_stop = true;
      break;
    }

    // --- Phase 3: thread 0 rings the doorbell and polls completions ---
    if (tid == 0) {
      uint16_t new_tail = (sq_tail_base + batch_count) % ioParams.queueSize;
      sh_sq_tail = new_tail;

      nvme_ep::ringDoorbell(new_tail, doorbellParams);

      uint16_t cq_head = sh_cq_head;
      uint8_t expected_phase = sh_expected_phase;

      for (unsigned b = 0; b < batch_count; b++) {
        unsigned op_idx = ops_done + b;
        unsigned key_idx = op_idx % num_keys;

        volatile cqeType* cqe_entry = &cqeAddr[cq_head];

        nvme_ep::cqeType cqe_new;
        unsigned poll_count = 0;
        while (true) {
          if (config.stopRequested != nullptr && poll_count % 100 == 0 &&
              xio::XioComLoad(config.stopRequested)) {
            sh_stop = true;
            break;
          }
          cqe_new = nvme_ep::cqeRead(cqe_entry);
          if (NVME_CQE_STATUS_PHASE(cqe_new.status) == expected_phase) {
            // Acquire: the phase bit is the CQE last dword, but cqeRead copies
            // cdw0 first — one read can capture a stale cdw0 (0) with the
            // freshly-flipped phase. Fence + re-read so DW0 (KV value length)
            // is coherent before use.
            __threadfence_system();
            cqe_new = nvme_ep::cqeRead(cqe_entry);
            break;
          }
          poll_count++;
          if (poll_count >= NVME_EP_MAX_POLLS) {
            printf("NVMe KV CQ poll timeout after %u polls (cq_head=%u "
                   "expected_phase=%u)\n",
                   poll_count, (unsigned)cq_head, (unsigned)expected_phase);
            sh_stop = true;
            break;
          }
        }

        if (sh_stop) {
          break;
        }

        uint8_t sc = nvme_ep::cqeStatusCode(&cqe_new);
        uint8_t sct = nvme_ep::cqeStatusType(&cqe_new);
        // Only report per-key status on the first pass over the manifest; in
        // infinite mode the keys cycle and would otherwise printf-flood the
        // very path being measured. Errors below are always reported.
        const bool first_pass = (op_idx < num_keys);
        if (sct == NVME_SCT_GENERIC && sc == NVME_SC_SUCCESS) {
          if (!is_store && first_pass) {
            // Retrieve completion DW0 carries the TRUE stored value length.
            printf("KV retrieve OK: key_idx=%u returned value length = %u "
                   "bytes\n",
                   key_idx, (unsigned)cqe_new.cdw0);
          }
        } else if (sct == NVME_SCT_GENERIC &&
                   sc == NVME_KV_SC_KEY_DOES_NOT_EXIST) {
          if (first_pass) {
            printf("KV: key_idx=%u does not exist (sc=0x87)\n", key_idx);
          }
        } else {
          printf("NVMe KV CQE error: sc=0x%02x sct=0x%02x (key_idx=%u)\n",
                 (unsigned)sc, (unsigned)sct, key_idx);
          sh_stop = true;
          break;
        }

        if (!ioParams.infiniteMode && config.endTimes != nullptr) {
          config.endTimes[op_idx] = wall_clock64();
        } else if (useBatchTiming) {
          unsigned long long int endTime = wall_clock64();
          if (endTime > sh_startTimes[b]) {
            // Thread 0 is the only writer of the queue's stats.
            const unsigned long long int d = endTime - sh_startTimes[b];
            foldTimingStatsSingleWriter(config.timingStats, 1ULL, d, d, d);
          }
        }

        cq_head = (cq_head + 1) % ioParams.queueSize;
        if (cq_head == 0) {
          expected_phase ^= 1;
        }
      }

      if (!sh_stop) {
        nvme_ep::ringDoorbell(cq_head, doorbellParams,
                              doorbellParams.doorbellOffset +
                                nvme_ep::doorBellStride);
      }

      sh_cq_head = cq_head;
      sh_expected_phase = expected_phase;
      sh_ops_done = ops_done + batch_count;

      if (!ioParams.infiniteMode && sh_ops_done >= num_keys) {
        sh_stop = true;
      }
      if (config.stopRequested != nullptr &&
          xio::XioComLoad(config.stopRequested)) {
        sh_stop = true;
      }
    }
    __syncthreads();
  }
}

__device__ void driveEndpoint(const XioEndpointConfig& config,
                              const nvmeIoParams& ioParams,
                              const nvmeDoorbellParams& doorbellParams,
                              const nvmeBufferParams& bufferParams) {
  if (ioParams.kvOpcode != 0) {
    if (ioParams.kvOpcode == nvme_kv_cmd_exec) {
      // Exec is serial single-thread (one bidirectional buffer); no wavefront.
      driveEndpointKvExec(config, ioParams, doorbellParams, bufferParams);
    } else if (ioParams.batchSize > 1) {
      driveEndpointKvWavefront(config, ioParams, doorbellParams, bufferParams);
    } else {
      driveEndpointKv(config, ioParams, doorbellParams, bufferParams);
    }
  } else if (ioParams.batchSize > 1) {
    driveEndpointWavefront(config, ioParams, doorbellParams, bufferParams);
  } else {
    driveEndpointSingle(config, ioParams, doorbellParams, bufferParams);
  }
}

/**
 * GPU kernel entry point for NVMe endpoint operations
 *
 * This kernel function is launched from host code to execute NVMe I/O
 * operations on the GPU. It calls driveEndpoint with the provided struct
 * parameters.
 *
 * @param config Base endpoint configuration (endpointConfig field set to
 * nullptr)
 * @param ioParams NVMe I/O parameters struct
 * @param doorbellParams Doorbell configuration parameters struct
 * @param bufferParams Data buffer parameters struct
 */
__global__ void gpuKernel(XioEndpointConfig config, nvmeIoParams ioParams,
                          nvmeDoorbellParams doorbellParams,
                          nvmeBufferParams bufferParams) {
  config.endpointConfig = nullptr;
  driveEndpoint(config, ioParams, doorbellParams, bufferParams);
}

/**
 * One-shot GPU kernel: writes N SQEs, rings SQ doorbell, pauses, rings CQ
 * head doorbell, then exits.  Used to test the vfu_mmio_write doorbell path
 * without a persistent CQE-polling loop.  hipDeviceSynchronize() flushes all
 * deferred stores so QEMU sees both doorbells.  Check SMART for N completions.
 */
/* One-shot GPU kernel:
 *  1. Write N SQEs to the SQ buffer (GPU stores → shared memfd → QEMU reads)
 *  2. Ring SQ tail doorbell   (GPU store → vfu_mmio_write → QEMU NVMe handler)
 *  3. Ring CQ head doorbell   (GPU store → vfu_mmio_write → QEMU marks done)
 *  4. Exit — rocjitsu flushes all deferred stores on kernel exit
 * hipDeviceSynchronize() ensures all stores reach QEMU before returning. */
__global__ void gpuKernelOneShot(nvmeIoParams ioParams,
                                 nvmeDoorbellParams doorbellParams,
                                 nvmeBufferParams bufferParams,
                                 volatile sqeType* sq_base, uint32_t q_depth,
                                 uint32_t N) {
  const bool is_kv = (ioParams.kvOpcode != 0);
  const bool is_read = !is_kv && (bufferParams.readBufferDma != 0);
  for (uint32_t i = 0; i < N; i++) {
    sqeType sqe = {};
    sqe.nsid = ioParams.nsid;
    sqe.command_id = (uint16_t)i;
    if (is_kv) {
      sqe.opcode = ioParams.kvOpcode;
      kvSqeSetup(&sqe, ioParams.kvKey, ioParams.kvKeyLen, ioParams.kvValueLen);
      if (ioParams.kvOpcode == nvme_kv_cmd_store && bufferParams.writeBufferDma)
        sqe.dptr.prp.prp1 = bufferParams.writeBufferDma;
      else if (bufferParams.readBufferDma)
        sqe.dptr.prp.prp1 = bufferParams.readBufferDma;
    } else {
      sqe.opcode = is_read ? nvme_cmd_read : nvme_cmd_write;
      const uint64_t slba = (uint64_t)ioParams.baseLba +
                            (uint64_t)i * (uint64_t)ioParams.lbasPerIo;
      sqeSetup(&sqe, slba, ioParams.lbasPerIo);
      if (bufferParams.readBufferDma)
        sqe.dptr.prp.prp1 = bufferParams.readBufferDma;
      else if (bufferParams.writeBufferDma)
        sqe.dptr.prp.prp1 = bufferParams.writeBufferDma;
    }
    sqeWrite(sqe, &sq_base[i % q_depth]);
  }
  __threadfence_system();
  ringDoorbell((uint16_t)N, doorbellParams, UINT32_MAX);
  __threadfence_system();
  ringDoorbell((uint16_t)N, doorbellParams,
               doorbellParams.doorbellOffset + doorBellStride);
  __threadfence_system();
}

/**
 * One-shot SQE submit kernel for pci-mmio-bridge (rocjitsu emulated GPU).
 * Writes ONE NVMe read SQE to the SQ and rings the SQ tail doorbell via the
 * bridge ring.  The kernel then EXITS so hipDeviceSynchronize() flushes all
 * deferred GPU stores to the memfd that QEMU polls.
 */
__global__ void gpuSubmitOneSqe(volatile sqeType* sq, uint32_t sq_tail,
                                uint32_t queue_size, nvmeIoParams ioParams,
                                nvmeBufferParams bufferParams,
                                nvmeDoorbellParams doorbellParams) {
  uint32_t slot = sq_tail % queue_size;
  volatile sqeType* entry = &sq[slot];

  sqeType sqe = {};
  sqe.opcode = 0x02; // NVMe read
  sqe.nsid = ioParams.nsid;
  sqe.command_id = (uint16_t)(sq_tail & 0xFFFFu);

  const uint64_t slba = (uint64_t)ioParams.baseLba +
                        (uint64_t)sq_tail * (uint64_t)ioParams.lbasPerIo;
  nvme_ep::sqeSetup(&sqe, slba, ioParams.lbasPerIo);

  if (bufferParams.readBufferDma) {
    sqe.dptr.prp.prp1 = bufferParams.readBufferDma;
  }

  nvme_ep::sqeWrite(sqe, entry);
  __threadfence_system();

  // Ring SQ tail doorbell via bridge — kernel exits after this so
  // hipDeviceSynchronize() will flush the ring command to the memfd.
  nvme_ep::ringDoorbell((uint16_t)(sq_tail + 1u), doorbellParams, UINT32_MAX);
}

/**
 * One-shot CQ head doorbell kernel for pci-mmio-bridge.
 * Rings the CQ head doorbell then exits so stores reach QEMU.
 */
__global__ void gpuAckOneCqe(uint32_t cq_head, uint32_t queue_size,
                             nvmeDoorbellParams doorbellParams) {
  nvme_ep::ringDoorbell((uint16_t)(cq_head + 1u), doorbellParams,
                        doorbellParams.doorbellOffset +
                          nvme_ep::doorBellStride);
}

/**
 * Stateful multi-op kernel — submit N NVMe commands per call, preserving
 * queue state across calls.
 *
 * N = ioParams.readIo (for reads) or ioParams.writeIo (for writes).
 * All N ops share the same LBA stride (sequential), block count, and
 * buffer layout.  Per-slot buffer offset = slot * transfer_size.
 *
 * State encoding in state[2]:
 *   state[0] = sq_tail (bits 15:0) | cq_head (bits 31:16)
 *   state[1] = expected_phase (0 or 1)
 * Initialise to zero before the first call on a fresh queue; pass the
 * same pointer unchanged to every subsequent call.
 *
 * PRP handling supports both single-page (≤4KB) and multi-page transfers:
 * for slot b, PRP list slot = prpListPool + b * prpEntriesPerCmd, and the
 * corresponding DMA base = prpListPoolDma + b * NVME_PAGE_SIZE.
 */
__global__ void gpuKernelStateful(XioEndpointConfig config,
                                  nvmeIoParams ioParams,
                                  nvmeDoorbellParams doorbellParams,
                                  nvmeBufferParams bufferParams,
                                  volatile uint32_t* state) {
  config.endpointConfig = nullptr;

  uint32_t w0 = state[0];
  uint16_t sq_tail = (uint16_t)(w0 & 0xFFFFu);
  uint16_t cq_head = (uint16_t)(w0 >> 16);
  uint8_t expected_phase = (uint8_t)(state[1] & 0x1u);

  sqeType* sqeAddr = static_cast<sqeType*>(config.submissionQueue);
  cqeType* cqeAddr = static_cast<cqeType*>(config.completionQueue);

  const bool is_read_op = (ioParams.readIo > 0);
  const unsigned n_ops = is_read_op ? (unsigned)ioParams.readIo
                                    : (unsigned)ioParams.writeIo;
  const uint32_t blocks = ioParams.lbasPerIo;
  const size_t transfer_size = (size_t)blocks * ioParams.lbaSize;
  const uint64_t base_lba = ioParams.baseLba;
  const uint8_t opcode = is_read_op ? nvme_cmd_read : nvme_cmd_write;

  const bool has_buf = is_read_op ? (bufferParams.readBuffer &&
                                     bufferParams.bufferSize > 0)
                                  : (bufferParams.writeBuffer &&
                                     bufferParams.bufferSize > 0);

  /* ── Phase 1: submit all N SQEs ─────────────────────────────── */
  for (unsigned b = 0; b < n_ops; b++) {
    sqeType sqeLocal = {};
    sqeLocal.opcode = opcode;
    sqeLocal.command_id = (uint16_t)((sq_tail % 65535) + 1);
    sqeLocal.nsid = ioParams.nsid;

    if (has_buf) {
      size_t buf_off = (size_t)b * transfer_size;

      /* Base DMA address for this slot */
      uint64_t addr;
      if (is_read_op) {
        addr = bufferParams.readPagePhysAddrs
                 ? bufferParams.readPagePhysAddrs[buf_off / NVME_PAGE_SIZE]
               : bufferParams.readBufferDma
                 ? (bufferParams.readBufferDma + buf_off)
                 : (uint64_t)(bufferParams.readBuffer + buf_off);
      } else {
        addr = bufferParams.writePagePhysAddrs
                 ? bufferParams.writePagePhysAddrs[buf_off / NVME_PAGE_SIZE]
               : bufferParams.writeBufferDma
                 ? (bufferParams.writeBufferDma + buf_off)
                 : (uint64_t)(bufferParams.writeBuffer + buf_off);
      }

      /* Per-slot PRP list entry and DMA address */
      uint64_t* prpSlot = nullptr;
      uint64_t prpDma = 0;
      if (bufferParams.prpListPool && bufferParams.prpEntriesPerCmd > 0) {
        uint32_t prp_per = bufferParams.prpEntriesPerCmd;
        prpSlot = bufferParams.prpListPool + (size_t)b * prp_per;
        prpDma = bufferParams.prpListPoolDma + (uint64_t)b * NVME_PAGE_SIZE;
      }

      uint64_t* physAddrs = is_read_op ? bufferParams.readPagePhysAddrs
                                       : bufferParams.writePagePhysAddrs;
      uint32_t pageOff = (uint32_t)(buf_off / NVME_PAGE_SIZE);
      calculatePrps(addr, transfer_size, &sqeLocal, prpSlot, prpDma, physAddrs,
                    pageOff);
    }

    sqeSetup(&sqeLocal, base_lba + (uint64_t)b * blocks, blocks);
    nvme_ep::sqeWrite(sqeLocal, &sqeAddr[sq_tail]);
    sq_tail = (sq_tail + 1) % ioParams.queueSize;
  }

  /* ── Phase 2: ring SQ doorbell once ──────────────────────────── */
  nvme_ep::ringDoorbell(sq_tail, doorbellParams);

  /* ── Phase 3: poll N CQEs ────────────────────────────────────── */
  for (unsigned b = 0; b < n_ops; b++) {
    volatile cqeType* cqe_entry = &cqeAddr[cq_head];
    unsigned poll_count = 0;
    while (true) {
      cqeType cqe_new = nvme_ep::cqeRead(cqe_entry);
      if (NVME_CQE_STATUS_PHASE(cqe_new.status) == expected_phase)
        break;
      if (++poll_count >= NVME_EP_MAX_POLLS) {
        printf("gpuKernelStateful: CQ timeout b=%u sq_tail=%u cq_head=%u\n", b,
               (unsigned)sq_tail, (unsigned)cq_head);
        __builtin_trap();
      }
    }
    cq_head = (cq_head + 1) % ioParams.queueSize;
    if (cq_head == 0)
      expected_phase ^= 1;
  }

  /* ── Phase 4: ring CQ doorbell, write back state ─────────────── */
  nvme_ep::ringDoorbell(cq_head, doorbellParams,
                        doorbellParams.doorbellOffset +
                          nvme_ep::doorBellStride);

  state[0] = ((uint32_t)cq_head << 16) | (uint32_t)sq_tail;
  state[1] = (uint32_t)expected_phase;
}

/**
 * Persistent NVMe GPU kernel — runs for the lifetime of a fio job.
 *
 * Each iteration collects up to batch_depth ready work items from the ring,
 * submits their SQEs in one burst, rings the SQ doorbell once, then drains
 * the CQEs.  This pipelined batching hides NVMe RTT latency: at batch_depth=8
 * the effective per-op latency collapses from ~14 µs to ~2-3 µs (device can
 * service 8 in-flight commands in parallel), yielding ~8× IOPS per queue vs
 * QD=1.
 *
 * The first work item is always waited on (blocks until CPU posts something or
 * stop_flag is set).  Additional items (2..batch_depth) are collected only if
 * they are already ready; the kernel never stalls waiting for items beyond the
 * first, so single-depth callers are unaffected.
 *
 * @param config        Endpoint config (SQ/CQ GPU pointers).
 * @param ioParams      Template I/O params (nsid, lbaSize, queueSize, …).
 * @param doorbellParams  Doorbell routing.
 * @param bufParams     Buffer layout (readBuffer/writeBuffer base pointers).
 * @param state         Persistent queue state (same encoding as
 *                      gpuKernelStateful: state[0]=sq_tail|cq_head,
 *                      state[1]=expected_phase).
 * @param work_ring     CPU→GPU work item array (depth = ring_depth).
 * @param ring_depth    Number of slots in the work ring.
 * @param stop_flag     CPU writes non-zero to request clean exit.
 * @param batch_depth   Max ops to pipeline per iteration (1 = original QD1).
 *                      Must be <= ring_depth.
 */
__global__ void gpuKernelPersistent(
  XioEndpointConfig config, nvmeIoParams ioParams,
  nvmeDoorbellParams doorbellParams, nvmeBufferParams bufParams,
  volatile uint32_t* state, volatile nvmeWorkItem* work_ring,
  uint32_t ring_depth, volatile uint32_t* stop_flag, uint32_t batch_depth) {
  config.endpointConfig = nullptr;

  uint32_t w0 = state[0];
  uint16_t sq_tail = (uint16_t)(w0 & 0xFFFFu);
  uint16_t cq_head = (uint16_t)(w0 >> 16);
  uint8_t expected_phase = (uint8_t)(state[1] & 0x1u);

  sqeType* sqeAddr = static_cast<sqeType*>(config.submissionQueue);
  cqeType* cqeAddr = static_cast<cqeType*>(config.completionQueue);

  const uint32_t blocks = ioParams.lbasPerIo;
  const size_t xfer_size = (size_t)blocks * ioParams.lbaSize;

  if (batch_depth < 1)
    batch_depth = 1;
  if (batch_depth > ring_depth)
    batch_depth = ring_depth;

  uint32_t index = 0; /* monotonic op counter */

  while (true) {
    if (*stop_flag)
      break;

    /* ── Wait for first work item (blocking) ─────────── */
    volatile nvmeWorkItem* first_item = &work_ring[index % ring_depth];
    uint32_t first_seq = index * 2 + 1;
    {
      unsigned spin = 0;
      while (first_item->seq != first_seq) {
        if (*stop_flag)
          goto done;
        if (++spin > NVME_EP_MAX_POLLS_BEFORE_BACKOFF) {
          __threadfence_system();
          __builtin_amdgcn_s_sleep(1);
          spin = 0;
        }
      }
    }

    /* ── Count additional ready items (non-blocking peek) ─ */
    uint32_t n = 1;
    while (n < batch_depth) {
      uint32_t next_idx = index + n;
      volatile nvmeWorkItem* next = &work_ring[next_idx % ring_depth];
      if (next->seq != next_idx * 2 + 1)
        break;
      n++;
    }
    /* Record the base index for this batch */
    uint32_t batch_base = index;
    index += n;

    /* ── Submit n SQEs ────────────────────────────────── */
    for (uint32_t i = 0; i < n; i++) {
      uint32_t bi = batch_base + i;
      volatile nvmeWorkItem* item = &work_ring[bi % ring_depth];
      uint64_t lba = item->lba;
      uint32_t lbas_op = item->lbas ? item->lbas : blocks;
      uint32_t slot = item->slot;
      bool is_write = (item->is_write != 0);
      size_t buf_off = (size_t)slot * xfer_size;
      uint8_t opcode = is_write ? nvme_cmd_write : nvme_cmd_read;

      sqeType sqeLocal = {};
      sqeLocal.opcode = opcode;
      sqeLocal.command_id = (uint16_t)((sq_tail % 65535) + 1);
      sqeLocal.nsid = ioParams.nsid;

      bool has_buf = is_write
                       ? (bufParams.writeBuffer && bufParams.bufferSize > 0)
                       : (bufParams.readBuffer && bufParams.bufferSize > 0);

      if (has_buf) {
        uint64_t base_addr;
        uint64_t* phys_addrs;
        if (is_write) {
          base_addr = bufParams.writePagePhysAddrs
                        ? bufParams.writePagePhysAddrs[buf_off / NVME_PAGE_SIZE]
                      : bufParams.writeBufferDma
                        ? (bufParams.writeBufferDma + buf_off)
                        : (uint64_t)(bufParams.writeBuffer + buf_off);
          phys_addrs = bufParams.writePagePhysAddrs;
        } else {
          base_addr = bufParams.readPagePhysAddrs
                        ? bufParams.readPagePhysAddrs[buf_off / NVME_PAGE_SIZE]
                      : bufParams.readBufferDma
                        ? (bufParams.readBufferDma + buf_off)
                        : (uint64_t)(bufParams.readBuffer + buf_off);
          phys_addrs = bufParams.readPagePhysAddrs;
        }

        uint64_t* prpSlot = nullptr;
        uint64_t prpDma = 0;
        if (bufParams.prpEntriesPerCmd > 0 &&
            (bufParams.prpListPool || bufParams.prpListPoolDma)) {
          /* prpListPool=nullptr means PRP list is pre-populated (by the
           * rxio_prp_prefill setup kernel); skip GPU writes, just set PRP2. */
          prpSlot = bufParams.prpListPool
                      ? (bufParams.prpListPool +
                         (size_t)slot * bufParams.prpEntriesPerCmd)
                      : nullptr;
          prpDma = prpListDmaForSlot(bufParams, slot);
        }
        uint32_t pageOff = (uint32_t)(buf_off / NVME_PAGE_SIZE);
        calculatePrps(base_addr, (size_t)lbas_op * ioParams.lbaSize, &sqeLocal,
                      prpSlot, prpDma, phys_addrs, pageOff);
      }

      sqeSetup(&sqeLocal, lba, lbas_op);
      nvme_ep::sqeWrite(sqeLocal, &sqeAddr[sq_tail]);
      sq_tail = (sq_tail + 1) % ioParams.queueSize;
    }

    /* ── SQ doorbell ──────────────────────────────────── */
    nvme_ep::ringDoorbell(sq_tail, doorbellParams);

    /* ── Poll n CQEs ─────────────────────────────────── */
    for (uint32_t i = 0; i < n; i++) {
      volatile cqeType* cqe_entry = &cqeAddr[cq_head];
      unsigned poll_count = 0;
      while (true) {
        if (poll_count % 4096 == 0 && *stop_flag)
          goto done;
        cqeType cqe = nvme_ep::cqeRead(cqe_entry);
        if (NVME_CQE_STATUS_PHASE(cqe.status) == expected_phase)
          break;
        poll_count++;
        if (poll_count % NVME_EP_MAX_POLLS_BEFORE_BACKOFF == 0) {
          // On rocjitsu, QEMU writes CQEs to memfd but the GPU L1 may hold
          // stale zeros. global_inv (from __threadfence_system) flushes the
          // L1 so the next cqeRead sees the fresh CQE written by QEMU.
          __threadfence_system();
          __builtin_amdgcn_s_sleep(1);
        }
      }
      cq_head = (cq_head + 1) % ioParams.queueSize;
      if (cq_head == 0)
        expected_phase ^= 1;
    }

    /* ── CQ doorbell (once for the whole batch) ──────── */
    nvme_ep::ringDoorbell(cq_head, doorbellParams,
                          doorbellParams.doorbellOffset +
                            nvme_ep::doorBellStride);

    /* ── Signal all completions — recompute pointers from base index ─ */
    for (uint32_t i = 0; i < n; i++) {
      uint32_t bi = batch_base + i;
      volatile nvmeWorkItem* item = &work_ring[bi % ring_depth];
      item->seq = bi * 2 + 2; /* even: done */
    }

    state[0] = ((uint32_t)cq_head << 16) | (uint32_t)sq_tail;
    state[1] = (uint32_t)expected_phase;
  }

done:
  state[0] = ((uint32_t)cq_head << 16) | (uint32_t)sq_tail;
  state[1] = (uint32_t)expected_phase;
}

/**
 * Multi-queue persistent kernel — drives N independent NVMe queues in one
 * kernel launch.
 *
 * Launch with dim3(n_queues) blocks, dim3(1) threads.  blockIdx.x selects
 * the queue; each block is entirely independent (no cross-block sync).
 * This increases GPU occupancy proportional to n_queues while still
 * requiring only one HIP stream and one kernel dispatch.
 *
 * Queues may span multiple NVMe controllers (e.g. nvme1 queue 32 as block 0,
 * nvme2 queue 32 as block 1).  The caller sets up per-queue arrays.
 *
 * @param configs         Device pointer to n_queues XioEndpointConfig structs.
 * @param io_params       Device pointer to n_queues nvmeIoParams structs.
 * @param doorbell_params Device pointer to n_queues nvmeDoorbellParams structs.
 * @param buf_params      Device pointer to n_queues nvmeBufferParams structs.
 * @param queue_states    Pinned host memory: n_queues × 2 uint32_t words
 *                        (state[qid*2+0]=sq_tail|cq_head,
 * state[qid*2+1]=phase).
 * @param work_ring       Pinned host memory: n_queues × ring_depth items.
 *                        Block qid uses work_ring + qid * ring_depth.
 * @param ring_depth      Slots per queue in the work ring.
 * @param stop_flag       CPU writes non-zero to stop all queues.
 * @param batch_depth     Max in-flight ops per queue iteration (≤ ring_depth).
 */
__global__ void gpuKernelMultiQueuePersistent(
  const XioEndpointConfig* configs, const nvmeIoParams* io_params,
  const nvmeDoorbellParams* doorbell_params, const nvmeBufferParams* buf_params,
  volatile uint32_t* queue_states, volatile nvmeWorkItem* work_ring,
  uint32_t ring_depth, volatile uint32_t* stop_flag, uint32_t batch_depth) {
  const uint32_t qid = (uint32_t)blockIdx.x;

  XioEndpointConfig config = configs[qid];
  config.endpointConfig = nullptr;
  nvmeIoParams ioParams = io_params[qid];
  nvmeDoorbellParams doorbellParams = doorbell_params[qid];
  nvmeBufferParams bufParams = buf_params[qid];

  volatile uint32_t* state = queue_states + qid * 2;
  volatile nvmeWorkItem* my_ring = work_ring + (uint64_t)qid * ring_depth;

  uint32_t w0 = state[0];
  uint16_t sq_tail = (uint16_t)(w0 & 0xFFFFu);
  uint16_t cq_head = (uint16_t)(w0 >> 16);
  uint8_t expected_phase = (uint8_t)(state[1] & 0x1u);

  sqeType* sqeAddr = static_cast<sqeType*>(config.submissionQueue);
  cqeType* cqeAddr = static_cast<cqeType*>(config.completionQueue);

  const uint32_t blocks = ioParams.lbasPerIo;
  const size_t xfer_size = (size_t)blocks * ioParams.lbaSize;

  if (batch_depth < 1)
    batch_depth = 1;
  if (batch_depth > ring_depth)
    batch_depth = ring_depth;

  uint32_t index = 0;

  while (true) {
    if (*stop_flag)
      break;

    volatile nvmeWorkItem* first_item = &my_ring[index % ring_depth];
    uint32_t first_seq = index * 2 + 1;
    {
      unsigned spin = 0;
      while (first_item->seq != first_seq) {
        if (*stop_flag)
          goto done;
        if (++spin > NVME_EP_MAX_POLLS_BEFORE_BACKOFF) {
          __threadfence_system();
          __builtin_amdgcn_s_sleep(1);
          spin = 0;
        }
      }
    }

    uint32_t n = 1;
    while (n < batch_depth) {
      uint32_t next_idx = index + n;
      if (my_ring[next_idx % ring_depth].seq != next_idx * 2 + 1)
        break;
      n++;
    }
    uint32_t batch_base = index;
    index += n;

    for (uint32_t i = 0; i < n; i++) {
      uint32_t bi = batch_base + i;
      volatile nvmeWorkItem* item = &my_ring[bi % ring_depth];
      uint64_t lba = item->lba;
      uint32_t lbas_op = item->lbas ? item->lbas : blocks;
      uint32_t slot = item->slot;
      bool is_write = (item->is_write != 0);
      size_t buf_off = (size_t)slot * xfer_size;
      uint8_t opcode = is_write ? nvme_cmd_write : nvme_cmd_read;

      sqeType sqeLocal = {};
      sqeLocal.opcode = opcode;
      sqeLocal.command_id = (uint16_t)((sq_tail % 65535) + 1);
      sqeLocal.nsid = ioParams.nsid;

      bool has_buf = is_write
                       ? (bufParams.writeBuffer && bufParams.bufferSize > 0)
                       : (bufParams.readBuffer && bufParams.bufferSize > 0);

      if (has_buf) {
        uint64_t base_addr;
        uint64_t* phys_addrs;
        if (is_write) {
          base_addr = bufParams.writePagePhysAddrs
                        ? bufParams.writePagePhysAddrs[buf_off / NVME_PAGE_SIZE]
                      : bufParams.writeBufferDma
                        ? (bufParams.writeBufferDma + buf_off)
                        : (uint64_t)(bufParams.writeBuffer + buf_off);
          phys_addrs = bufParams.writePagePhysAddrs;
        } else {
          base_addr = bufParams.readPagePhysAddrs
                        ? bufParams.readPagePhysAddrs[buf_off / NVME_PAGE_SIZE]
                      : bufParams.readBufferDma
                        ? (bufParams.readBufferDma + buf_off)
                        : (uint64_t)(bufParams.readBuffer + buf_off);
          phys_addrs = bufParams.readPagePhysAddrs;
        }
        uint64_t* prpSlot = nullptr;
        uint64_t prpDma = 0;
        if (bufParams.prpListPool && bufParams.prpEntriesPerCmd > 0) {
          prpSlot = bufParams.prpListPool +
                    (size_t)slot * bufParams.prpEntriesPerCmd;
          prpDma = bufParams.prpListPoolDma + (uint64_t)slot * NVME_PAGE_SIZE;
        }
        uint32_t pageOff = (uint32_t)(buf_off / NVME_PAGE_SIZE);
        calculatePrps(base_addr, (size_t)lbas_op * ioParams.lbaSize, &sqeLocal,
                      prpSlot, prpDma, phys_addrs, pageOff);
      }

      sqeSetup(&sqeLocal, lba, lbas_op);
      nvme_ep::sqeWrite(sqeLocal, &sqeAddr[sq_tail]);
      sq_tail = (sq_tail + 1) % ioParams.queueSize;
    }

    nvme_ep::ringDoorbell(sq_tail, doorbellParams);

    for (uint32_t i = 0; i < n; i++) {
      volatile cqeType* cqe_entry = &cqeAddr[cq_head];
      unsigned poll_count = 0;
      while (true) {
        if (poll_count % 4096 == 0 && *stop_flag)
          goto done;
        cqeType cqe = nvme_ep::cqeRead(cqe_entry);
        if (NVME_CQE_STATUS_PHASE(cqe.status) == expected_phase)
          break;
        poll_count++;
        if (poll_count % NVME_EP_MAX_POLLS_BEFORE_BACKOFF == 0) {
          // On rocjitsu, QEMU writes CQEs to memfd but the GPU L1 may hold
          // stale zeros. global_inv (from __threadfence_system) flushes the
          // L1 so the next cqeRead sees the fresh CQE written by QEMU.
          __threadfence_system();
          __builtin_amdgcn_s_sleep(1);
        }
      }
      cq_head = (cq_head + 1) % ioParams.queueSize;
      if (cq_head == 0)
        expected_phase ^= 1;
    }

    nvme_ep::ringDoorbell(cq_head, doorbellParams,
                          doorbellParams.doorbellOffset +
                            nvme_ep::doorBellStride);

    for (uint32_t i = 0; i < n; i++) {
      uint32_t bi = batch_base + i;
      my_ring[bi % ring_depth].seq = bi * 2 + 2;
    }

    state[0] = ((uint32_t)cq_head << 16) | (uint32_t)sq_tail;
    state[1] = (uint32_t)expected_phase;
  }

done:
  state[0] = ((uint32_t)cq_head << 16) | (uint32_t)sq_tail;
  state[1] = (uint32_t)expected_phase;
}

} // namespace xio::nvme_ep

#ifndef __HIP_DEVICE_COMPILE__

#include <fcntl.h>

namespace xio::nvme_ep {

static int ioctlEintrSafe(int fd, unsigned long request, void* arg) {
  int ret;
  do {
    ret = ioctl(fd, request, arg);
  } while (ret < 0 && errno == EINTR);
  return ret;
}

static bool cpuRangeIntersectsAffinity(unsigned start_cpu, unsigned end_cpu,
                                       const cpu_set_t* affinity) {
  if (!affinity)
    return false;

  if (start_cpu > end_cpu) {
    unsigned tmp = start_cpu;
    start_cpu = end_cpu;
    end_cpu = tmp;
  }

  if (start_cpu >= CPU_SETSIZE)
    return false;
  if (end_cpu >= CPU_SETSIZE)
    end_cpu = CPU_SETSIZE - 1;

  for (unsigned cpu = start_cpu; cpu <= end_cpu; cpu++) {
    if (CPU_ISSET(cpu, affinity))
      return true;
  }
  return false;
}

static bool cpuListIntersectsAffinity(const char* cpu_list,
                                      const cpu_set_t* affinity) {
  if (!cpu_list || !*cpu_list || !affinity)
    return false;

  char list_copy[256];
  strncpy(list_copy, cpu_list, sizeof(list_copy) - 1);
  list_copy[sizeof(list_copy) - 1] = '\0';

  char* saveptr = nullptr;
  for (char* token = strtok_r(list_copy, ",", &saveptr); token;
       token = strtok_r(nullptr, ",", &saveptr)) {
    while (*token == ' ' || *token == '\t')
      token++;
    size_t token_len = strlen(token);
    while (token_len > 0 &&
           (token[token_len - 1] == '\n' || token[token_len - 1] == '\r' ||
            token[token_len - 1] == ' ' || token[token_len - 1] == '\t')) {
      token[--token_len] = '\0';
    }
    if (*token == '\0')
      continue;

    char* dash = strchr(token, '-');
    if (dash) {
      *dash = '\0';
      char* endptr = nullptr;
      unsigned long start_cpu = strtoul(token, &endptr, 10);
      if (endptr == token || *endptr != '\0')
        continue;
      unsigned long end_cpu = strtoul(dash + 1, &endptr, 10);
      if (endptr == dash + 1 || *endptr != '\0')
        continue;
      if (cpuRangeIntersectsAffinity(static_cast<unsigned>(start_cpu),
                                     static_cast<unsigned>(end_cpu),
                                     affinity)) {
        return true;
      }
      continue;
    }

    char* endptr = nullptr;
    unsigned long cpu = strtoul(token, &endptr, 10);
    if (endptr == token || *endptr != '\0')
      continue;
    if (cpuRangeIntersectsAffinity(static_cast<unsigned>(cpu),
                                   static_cast<unsigned>(cpu), affinity)) {
      return true;
    }
  }

  return false;
}

static int selectQueueIdOutsideCurrentAffinity(const NvmeDevicePath& nvme_path,
                                               uint16_t max_queue_id,
                                               uint16_t num_queues,
                                               uint16_t* selected_queue_id) {
  if (!selected_queue_id)
    return -EINVAL;
  if (max_queue_id == 0 || num_queues == 0)
    return -EINVAL;

  cpu_set_t affinity;
  CPU_ZERO(&affinity);
  if (sched_getaffinity(0, sizeof(affinity), &affinity) != 0) {
    ROCXIO_LOG_WARN("sched_getaffinity failed while auto-selecting queue ID: "
                    "%s. Falling back to queue %u.\n",
                    strerror(errno), max_queue_id);
    *selected_queue_id = max_queue_id;
    return 0;
  }

  char ns_real[PATH_MAX] = {};
  const char* ns_compare = nvme_path.namespacePath.c_str();
  if (realpath(ns_compare, ns_real) != nullptr)
    ns_compare = ns_real;

  const char* ns_name = strrchr(ns_compare, '/');
  if (!ns_name || *(ns_name + 1) == '\0') {
    *selected_queue_id = max_queue_id;
    return 0;
  }
  ns_name++;

  bool saw_cpu_mapping = false;
  for (int end_qid = max_queue_id; end_qid >= static_cast<int>(num_queues);
       end_qid--) {
    bool range_conflicts = false;
    bool range_has_mapping = true;

    for (uint16_t qid = static_cast<uint16_t>(end_qid - num_queues + 1);
         qid <= static_cast<uint16_t>(end_qid); qid++) {
      char cpu_list_path[PATH_MAX];
      snprintf(cpu_list_path, sizeof(cpu_list_path),
               "/sys/block/%s/mq/%u/cpu_list", ns_name,
               static_cast<unsigned>(qid - 1));

      FILE* f = fopen(cpu_list_path, "r");
      if (!f) {
        range_has_mapping = false;
        break;
      }

      saw_cpu_mapping = true;
      char cpu_list[256] = {};
      if (!fgets(cpu_list, sizeof(cpu_list), f)) {
        fclose(f);
        range_has_mapping = false;
        break;
      }
      fclose(f);

      if (cpuListIntersectsAffinity(cpu_list, &affinity)) {
        range_conflicts = true;
        break;
      }
    }

    if (range_has_mapping && !range_conflicts) {
      *selected_queue_id = static_cast<uint16_t>(end_qid);
      return 0;
    }
  }

  *selected_queue_id = max_queue_id;
  if (saw_cpu_mapping) {
    ROCXIO_LOG_WARN(
      "No NVMe queue range was found outside current CPU affinity. "
      "Using queue ID %u; consider setting --queue-id (or "
      "ROCXIO_NVME_QUEUE_ID) "
      "to a queue not mapped to active CPUs.\n",
      max_queue_id);
  }
  return 0;
}

//
// NVMe Endpoint CLI Options
//

/**
 * Validate NVMe endpoint configuration
 *
 * This function also auto-detects LBA size from the controller.
 * --controller is required and LBA size is always queried from it.
 *
 * @param config Pointer to nvmeEpConfig structure
 * @return Empty string if valid, error message otherwise
 */
__host__ std::string validateConfig(nvmeEpConfig* config) {
  // Callers that set the legacy scalar --controller directly (unit tests,
  // examples) still work: treat it as a single-target list.
  if (config->controllers.empty() && !config->controller.empty()) {
    config->controllers.push_back(config->controller);
  }
  if (config->controllers.empty()) {
    return "--controller must be specified";
  }

  const size_t numTargets = config->controllers.size();
  const bool explicitQueueId = (config->queueId != 0);

  if (numTargets > 1) {
    if (config->doorbellParams.usePciMmioBridge) {
      return "--pci-mmio-bridge supports only one --controller (the bridge "
             "shadow buffer is scoped to a single target BDF)";
    }
    if (explicitQueueId) {
      return "--queue-id cannot be combined with more than one --controller "
             "(queue IDs are per controller; omit --queue-id to auto-detect "
             "the top queue on each target)";
    }
  }

  config->targets.clear();
  config->targets.reserve(numTargets);

  for (size_t t = 0; t < numTargets; t++) {
    const std::string& requested = config->controllers[t];
    if (requested.empty()) {
      return "--controller must not be empty";
    }

    NvmeTarget target;

    NvmeDevicePath nvme_path;
    int path_ret = xio::resolveNvmeDevicePath(requested.c_str(),
                                              config->ioParams.nsid,
                                              &nvme_path);
    if (path_ret != 0) {
      return "Failed to resolve NVMe device path " + requested + ": " +
             std::string(strerror(-path_ret));
    }
    target.controller = nvme_path.controllerPath;
    target.nsid = config->ioParams.nsid;
    if (requested != target.controller) {
      ROCXIO_LOG_INFO("Resolved NVMe path %s to controller %s "
                      "(namespace %s)\n",
                      requested.c_str(), nvme_path.controllerPath.c_str(),
                      nvme_path.namespacePath.c_str());
    }

    // Compare resolved paths, not the strings as typed: /dev/nvme3 and a
    // /dev/disk/by-id/ symlink to it are the same controller, and hijacking
    // the same queue IDs twice would corrupt both sets of queues.
    for (const NvmeTarget& seen : config->targets) {
      if (seen.controller == target.controller) {
        return "--controller " + requested + " resolves to " +
               target.controller + ", which was already specified";
      }
    }

    if (explicitQueueId) {
      target.topQueueId = config->queueId;
    } else {
      uint16_t max_queue_id = 0;
      int ret = queryMaxQueueId(target.controller.c_str(), &max_queue_id);
      if (ret != 0) {
        return "Failed to detect maximum queue ID on " + target.controller +
               ". Please specify --queue-id manually.";
      }
      // Prefer a queue range whose hardware contexts are not mapped to the
      // CPUs this process can run on, so hijacking them does not steal the
      // queues the kernel would use to serve our own filesystem I/O. Selected
      // per target: the CPU-to-hctx mapping is a property of each namespace.
      uint16_t selected_queue_id = max_queue_id;
      uint16_t requested_queues = config->numQueues == 0 ? 1
                                                         : config->numQueues;
      ret = selectQueueIdOutsideCurrentAffinity(nvme_path, max_queue_id,
                                                requested_queues,
                                                &selected_queue_id);
      if (ret == 0) {
        target.topQueueId = selected_queue_id;
        ROCXIO_LOG_INFO("%s: auto-selected queue ID: %u (max available queue "
                        "ID: %u)\n",
                        target.controller.c_str(), target.topQueueId,
                        max_queue_id);
      } else {
        target.topQueueId = max_queue_id;
        ROCXIO_LOG_WARN("%s: failed to auto-select queue ID outside current "
                        "CPU affinity: %s. Falling back to queue ID %u.\n",
                        target.controller.c_str(), strerror(-ret),
                        target.topQueueId);
      }
    }

    // Multi-queue validation: ensure enough I/O queues
    // are available for the requested --num-queues count.
    // Queue IDs are allocated as a contiguous range
    // ending at topQueueId (i.e. topQueueId - numQueues + 1
    // through topQueueId).
    if (config->numQueues > 1) {
      if (target.topQueueId < config->numQueues) {
        char buf[320];
        snprintf(buf, sizeof(buf),
                 "--num-queues %u requires at least %u "
                 "IO queue IDs but %s has queueId %u "
                 "(queue 0 is the admin queue)",
                 config->numQueues, config->numQueues,
                 target.controller.c_str(), target.topQueueId);
        return std::string(buf);
      }
      // Each queue in the range is deleted from the kernel NVMe driver and
      // recreated pointing at GPU memory. The driver keeps using its remaining
      // queues for ordinary filesystem I/O; hijacking nearly all of them has
      // been observed to hard-crash the host. Leave at least half of them
      // alone unless the caller explicitly opts out. The cap is evaluated per
      // target so a controller with fewer queues cannot be over-hijacked.
      uint16_t maxHijack = target.topQueueId / 2;
      if (maxHijack < 1)
        maxHijack = 1;
      if (!config->forceQueueHijack && config->numQueues > maxHijack) {
        char buf[384];
        snprintf(buf, sizeof(buf),
                 "--num-queues %u would hijack %u of %s's %u I/O "
                 "queues from the kernel NVMe driver, which can crash the "
                 "host. Use at most %u, or pass --force-queue-hijack to "
                 "override",
                 config->numQueues, config->numQueues,
                 target.controller.c_str(), target.topQueueId, maxHijack);
        return std::string(buf);
      }

      uint16_t baseQid = target.topQueueId - (config->numQueues - 1);
      ROCXIO_LOG_INFO("%s: multi-queue mode: %u queues (IDs %u..%u)\n",
                      target.controller.c_str(), config->numQueues, baseQid,
                      target.topQueueId);
    }

    // Detect LBA size from controller/namespace. Skip for KV ops: the
    // namespace has no LBA format, queryLbaSize would I/O-error against a
    // KV-only controller, and the nominal value (512) is filled in by the
    // KV validation block below.
    if (config->ioParams.kvOp.empty()) {
      unsigned detected_lba_size = 0;
      int lba_ret = queryLbaSize(target.controller.c_str(), target.nsid,
                                 &detected_lba_size);
      if (lba_ret != 0) {
        return "Failed to obtain LBA size from " + target.controller + ": " +
               std::string(strerror(-lba_ret));
      }
      target.lbaSize = detected_lba_size;
    }

    // Transfer size, PRP list geometry and data buffer sizing are computed
    // once and shared by every lane, so a mixed-format set of controllers
    // would silently mis-size the PRP pools.
    if (!config->targets.empty() &&
        target.lbaSize != config->targets.front().lbaSize) {
      char buf[320];
      snprintf(buf, sizeof(buf),
               "%s reports %u byte LBAs but %s reports %u; all --controller "
               "targets must share one LBA size",
               target.controller.c_str(), target.lbaSize,
               config->targets.front().controller.c_str(),
               config->targets.front().lbaSize);
      return std::string(buf);
    }

    // Detect NVMe target BDF from controller device path
    uint32_t detected_nvme_bdf = 0;
    int nvme_bdf_ret = detectBdfFromDevice(target.controller.c_str(),
                                           &detected_nvme_bdf);
    if (nvme_bdf_ret != 0) {
      return "Failed to detect NVMe target BDF for " + target.controller +
             ": " + std::string(strerror(-nvme_bdf_ret));
    }
    target.nvmeTargetBdf = detected_nvme_bdf;

    config->targets.push_back(target);
  }

  // Mirror target 0 into the legacy scalars so single-controller callers and
  // the reporting paths keep seeing what they always did.
  config->controller = config->targets[0].controller;
  config->queueId = config->targets[0].topQueueId;
  config->ioParams.lbaSize = config->targets[0].lbaSize;
  config->doorbellParams.nvmeTargetBdf = config->targets[0].nvmeTargetBdf;

  // Validate that access pattern is valid
  if (config->ioParams.accessPattern != "sequential" &&
      config->ioParams.accessPattern != "random") {
    return "Access pattern must be 'sequential' or 'random'";
  }

  // Backward compatibility: convert negative readIo/writeIo
  // to positive. Negative values previously meant "sequential
  // mode" which is now the default (batch-size 1).
  if (config->ioParams.readIo < 0) {
    config->ioParams.readIo = -config->ioParams.readIo;
  }
  if (config->ioParams.writeIo < 0) {
    config->ioParams.writeIo = -config->ioParams.writeIo;
  }

  // Validate infinite mode requirements
  if (config->ioParams.infiniteMode) {
    bool has_read = (config->ioParams.readIo != 0);
    bool has_write = (config->ioParams.writeIo != 0);
    if (has_read && has_write) {
      return "--infinite requires exactly one of --read-io "
             "or --write-io to be non-zero, not both";
    }
    if (!has_read && !has_write) {
      return "--infinite requires exactly one of --read-io "
             "or --write-io to be non-zero";
    }
  } else {
    if (config->ioParams.readIo == 0 && config->ioParams.writeIo == 0) {
      return "At least one of --read-io or --write-io "
             "must be non-zero";
    }
  }

  // Validate --verify constraints
  if (config->verify) {
    const bool verifyKvMode = !config->ioParams.kvOp.empty();
    if (!verifyKvMode) {
      // LBA mode: write-then-read in one pass
      if (config->ioParams.writeIo == 0)
        return "--verify requires --write-io (reads cannot be "
               "verified without a preceding write phase)";
      if (config->ioParams.readIo == 0)
        return "--verify requires --read-io (nothing to verify "
               "without a read phase)";
      if (config->ioParams.readIo > config->ioParams.writeIo)
        return "--verify requires --read-io <= --write-io "
               "(reads beyond the written range hit LBAs "
               "that were never seeded with the LFSR pattern)";
      if (config->ioParams.batchSize > 1)
        return "--verify requires --batch-size 1 (wavefront "
               "batching intermixes write and read ops, "
               "preventing correct read-back verification)";
    } else {
      // KV mode: retrieve-only pass; the store was a preceding invocation.
      // The LFSR seed must match what the store used.
      if (config->ioParams.kvOp != "retrieve")
        return "--verify in KV mode requires --kv-op retrieve "
               "(run a store first with the same --lfsr-seed)";
    }
    if (config->ioParams.infiniteMode)
      return "--verify is incompatible with --infinite";
  }

  // ---- KV mode validation ----
  // In KV mode the LBA format doesn't apply; supply a nominal lbaSize so the
  // buffer-sizing and pattern-seeding code doesn't hit divide-by-zero.
  if (!config->ioParams.kvOp.empty()) {
    if (config->ioParams.kvOp != "store" &&
        config->ioParams.kvOp != "retrieve" &&
        config->ioParams.kvOp != "exec") {
      return "--kv-op must be 'store', 'retrieve', or 'exec'";
    }
    if (config->ioParams.kvOp == "exec") {
      if (config->ioParams.kvKey.empty()) {
        return "--kv-op exec requires --key";
      }
      if (config->ioParams.kvKey.size() > NVME_KV_KEY_MAX_LEN) {
        return "--key must be 1..16 bytes for --kv-op exec";
      }
      if (!config->ioParams.kvKeys.empty()) {
        return "--kv-op exec does not support --keys (manifest)";
      }
      if (config->ioParams.batchSize > 1) {
        return "--kv-op exec does not support --batch-size > 1";
      }
      if (config->ioParams.writeIo == 0) {
        return "--kv-op exec requires --write-io > 0";
      }
      if (config->ioParams.lbaSize == 0)
        config->ioParams.lbaSize = 512;
    } else {
      const bool haveSingle = !config->ioParams.kvKey.empty();
      const bool haveManifest = !config->ioParams.kvKeys.empty();
      if (!haveSingle && !haveManifest)
        return "KV mode requires --key or --keys";
      if (haveSingle && config->ioParams.kvKey.size() > NVME_KV_KEY_MAX_LEN)
        return "--key must be 1..16 bytes for KV mode";
      for (const std::string& k : config->ioParams.kvKeys) {
        if (k.empty() || k.size() > NVME_KV_KEY_MAX_LEN)
          return "each --keys entry must be 1..16 bytes for KV mode";
      }
      if (config->ioParams.kvKeys.size() > 1 && config->ioParams.batchSize <= 1)
        return "--keys (multiple) requires --batch-size > 1 (wavefront KV)";
      if (config->ioParams.kvOp == "store" && config->ioParams.writeIo == 0)
        return "--kv-op store requires --write-io > 0";
      if (config->ioParams.kvOp == "retrieve" && config->ioParams.readIo == 0)
        return "--kv-op retrieve requires --read-io > 0";
      if (config->ioParams.lbaSize == 0)
        config->ioParams.lbaSize = 512;
    }
    // Override per-target lbaSize with the nominal value for KV namespaces.
    for (auto& target : config->targets)
      if (target.lbaSize == 0)
        target.lbaSize = 512;
  }

  // Detect PCI MMIO bridge BDF if --pci-mmio-bridge is set.
  // NOTE: --pci-mmio-bridge is deprecated.  It is only needed for older
  // rocjitsu images without QEMU vram-dev wiring.  When hipHostRegisterIoMemory
  // succeeds on the NVMe BAR (path 1 — GPU VMID wiring), the bridge is
  // redundant and rejected.  --pci-mmio-bridge will be removed once all
  // supported rocjitsu images have vram-dev support.
  if (config->doorbellParams.usePciMmioBridge) {
    // Probe whether path 1 (hipHostRegisterIoMemory) would succeed on the
    // NVMe BAR.  If it does, the bridge is unnecessary.
    if (!config->targets.empty()) {
      void* probe_cpu = nullptr;
      void* probe_gpu = nullptr;
      int probe_ret = mapPciBar(config->targets[0].nvmeTargetBdf, 0, &probe_cpu,
                                &probe_gpu, 4096);
      if (probe_ret == 0 && probe_gpu != nullptr) {
        /* mapPciBar succeeded; check if path 1 gave us a GPU pointer
         * distinct from the raw BAR GPA (path 1 gives a HIP-mapped VA). */
        uint64_t bar_gpa = 0;
        {
          char res_path[256];
          uint32_t bdf = config->targets[0].nvmeTargetBdf;
          snprintf(res_path, sizeof(res_path),
                   "/sys/bus/pci/devices/%04x:%02x:%02x.%x/resource",
                   (bdf >> 16) & 0xffff, (bdf >> 8) & 0xff, (bdf >> 3) & 0x1f,
                   bdf & 0x7);
          FILE* rf = fopen(res_path, "r");
          if (rf) {
            unsigned long s = 0, e = 0, f = 0;
            if (fscanf(rf, "0x%lx 0x%lx 0x%lx\n", &s, &e, &f) == 3)
              bar_gpa = s;
            fclose(rf);
          }
        }
        bool path1_worked = (bar_gpa != 0 &&
                             reinterpret_cast<uint64_t>(probe_gpu) != bar_gpa);
        if (path1_worked) {
          return "--pci-mmio-bridge is not allowed: GPU-direct BAR0 doorbell "
                 "access is available via QEMU vram-dev wiring "
                 "(hipHostRegisterIoMemory succeeded).  Remove "
                 "--pci-mmio-bridge.  Note: the bridge is deprecated and will "
                 "be removed when older rocjitsu images without vram-dev are "
                 "retired.";
        }
      }
    }
    uint32_t detected_bdf = 0;
    int bdf_ret = detectPciMmioBridgeBdf(&detected_bdf);
    if (bdf_ret != 0) {
      return "Failed to detect PCI MMIO bridge BDF";
    }
    config->doorbellParams.mmioBridgeBdf = detected_bdf;
  }

  // Query wavefront size and validate batch_size.
  // When batch_size > 1 the kernel uses batch_size + 1
  // threads (threads 1..B write SQEs, thread 0 rings the
  // doorbell and polls CQEs).  The batch_size is capped
  // by queueSize - 1 (max in-flight SQEs).  It may span
  // multiple wavefronts within one thread block.
  if (config->ioParams.batchSize > 1) {
    // Skip GPU device queries on rocjitsu emulated GPU: hipGetDevice triggers
    // lazy hipInit → amdgpu_vm_make_compute WARN_ON → page cache corruption.
    // The CPU-only kmod relay path doesn't use GPU kernels so the waveSize and
    // maxBlockSize constraints don't apply; use safe sentinel values instead.
    uint32_t waveSize = 64;
    uint32_t maxBlockSize = 1024;
    {
      int emu_mode = 0;
      FILE* f = fopen("/sys/module/amdgpu/parameters/emu_mode", "r");
      if (f) {
        (void)fscanf(f, "%d", &emu_mode);
        fclose(f);
      }
      if (!emu_mode) {
        int deviceId = 0;
        hipError_t hip_err = hipGetDevice(&deviceId);
        if (hip_err != hipSuccess)
          return "Failed to query current HIP device";
        hipDeviceProp_t deviceProp;
        hip_err = hipGetDeviceProperties(&deviceProp, deviceId);
        if (hip_err != hipSuccess)
          return "Failed to query HIP device properties";
        waveSize = (uint32_t)deviceProp.warpSize;
        maxBlockSize = (uint32_t)deviceProp.maxThreadsPerBlock;
      }
    }

    // batch_size + 1 threads must fit in one block
    if (config->ioParams.batchSize + 1 > maxBlockSize) {
      char buf[256];
      snprintf(buf, sizeof(buf),
               "--batch-size %u + 1 coordinator "
               "exceeds max block size %u",
               config->ioParams.batchSize, maxBlockSize);
      return std::string(buf);
    }

    config->wavefrontSize = waveSize;
    unsigned wavefronts = (config->ioParams.batchSize + 1 + waveSize - 1) /
                          waveSize;
    ROCXIO_LOG_INFO("Wavefront batch mode: batch_size=%u, "
                    "wavefront_size=%u, kernel_threads=%u"
                    " (%u wavefront%s)\n",
                    config->ioParams.batchSize, waveSize,
                    config->ioParams.batchSize + 1, wavefronts,
                    wavefronts > 1 ? "s" : "");
  }

  return std::string();
}

/**
 * @brief Optional host-side PRP dump for debugging (env ROCXIO_NVME_DUMP_PRP).
 *
 * When @c ROCXIO_NVME_DUMP_PRP is set (any non-empty value), logs PRP1/PRP2
 * and PRP list slot contents for the first @c N batch indices (@c N from
 * @c ROCXIO_NVME_DUMP_PRP_BATCH, default 4). Uses the same @c calculatePrps()
 * path as the device kernel with host-writable scratch for list entries.
 * PRP2 addresses use @c prpListDmaForSlot and @c nvmePrpListDmaSlotIndex so
 * read vs write list pages match the device when @p bp.prpSlotsPerBatch is 2.
 *
 * @param queue_id        I/O queue id (for log lines).
 * @param bp              Per-queue buffer and PRP parameters. When
 *                        @c prpListPageDmas is set, it must point to
 *                        host-readable memory (values are read on the
 *                        CPU); do not pass the device alias from
 *                        @c hipHostGetDevicePointer.
 * @param lbas_per_io     LBAs per NVMe command.
 * @param lba_size        Namespace logical block size in bytes.
 * @param eff_batch       Effective batch size for this launch.
 * @param prp_stride_per_cmd  PRP list stride in @c uint64_t entries per slot.
 * @param dump_reads      Log read-buffer PRPs when true.
 * @param dump_writes     Log write-buffer PRPs when true.
 */
static __host__ void dumpNvmeDataPrpIfRequested(
  uint16_t queue_id, const nvme_ep::nvmeBufferParams& bp, uint32_t lbas_per_io,
  uint32_t lba_size, uint32_t eff_batch, uint32_t prp_stride_per_cmd,
  bool dump_reads, bool dump_writes) {
  const char* flag = getenv("ROCXIO_NVME_DUMP_PRP");
  if (!flag || !flag[0])
    return;

  int max_b = xio::getEnvInt("ROCXIO_NVME_DUMP_PRP_BATCH", 4);
  if (max_b < 1)
    max_b = 1;
  if (max_b > 256)
    max_b = 256;

  const uint64_t xfer64 = (uint64_t)lbas_per_io * (uint64_t)lba_size;
  if (xfer64 > 0xffffffffULL) {
    ROCXIO_LOG_WARN("ROCXIO_NVME_DUMP_PRP: transfer size > 4GiB, "
                    "skipping PRP dump for queue %u\n",
                    (unsigned)queue_id);
    return;
  }
  const uint32_t xfer_u32 = (uint32_t)xfer64;

  constexpr uint32_t kMaxList = NVME_PAGE_SIZE / sizeof(uint64_t);
  uint64_t scratch[kMaxList];

  ROCXIO_LOG_INFO("ROCXIO_NVME_DUMP_PRP queue=%u xfer=%u bytes "
                  "prp_stride=%u prp_pool_dma=0x%016llx eff_batch=%u "
                  "prp_slots_per_batch=%u\n",
                  (unsigned)queue_id, xfer_u32, prp_stride_per_cmd,
                  (unsigned long long)bp.prpListPoolDma, eff_batch,
                  (unsigned)nvmePrpSlotsPerBatchVal(bp));

  auto list_entry_count = [](uint64_t buffer_addr,
                             uint32_t buffer_size) -> uint32_t {
    constexpr uint32_t kMax = NVME_PAGE_SIZE / sizeof(uint64_t);
    uint64_t offset_in_page = buffer_addr & (NVME_PAGE_SIZE - 1);
    uint64_t first_page_size = NVME_PAGE_SIZE - offset_in_page;
    if (buffer_size <= first_page_size)
      return 0;
    uint32_t remaining = (uint32_t)(buffer_size - first_page_size);
    uint32_t num_remaining = (remaining + NVME_PAGE_SIZE - 1) / NVME_PAGE_SIZE;
    if (num_remaining > kMax)
      num_remaining = kMax;
    if (num_remaining <= 1)
      return 0;
    return num_remaining;
  };

  auto dump_direction = [&](const char* label, bool active, uint64_t buf_dma,
                            const uint64_t* page_addrs, bool is_write) {
    if (!active)
      return;
    uint32_t limit_b = eff_batch;
    if (limit_b > (uint32_t)max_b)
      limit_b = (uint32_t)max_b;
    for (uint32_t b = 0; b < limit_b; b++) {
      uint64_t buf_off = (uint64_t)b * xfer64;
      if (buf_off + xfer64 > bp.bufferSize)
        break;
      const uint64_t prp_slot_dma =
        prp_stride_per_cmd != 0
          ? prpListDmaForSlot(bp, nvmePrpListDmaSlotIndex(bp, b, is_write))
          : 0ULL;
      const uint32_t page_off = (uint32_t)(buf_off / (uint64_t)NVME_PAGE_SIZE);
      const uint64_t intra_page_off = buf_off % (uint64_t)NVME_PAGE_SIZE;

      uint64_t addr = 0;
      if (page_addrs) {
        addr = page_addrs[page_off] + intra_page_off;
      } else if (buf_dma) {
        addr = buf_dma + buf_off;
      } else {
        ROCXIO_LOG_WARN("ROCXIO_NVME_DUMP_PRP %s b=%u: no DMA base for "
                        "PRP dump\n",
                        label, b);
        continue;
      }

      nvme_ep::sqeType tmp = {};
      memset(scratch, 0, sizeof(scratch));
      nvme_ep::calculatePrps(addr, xfer_u32, &tmp,
                             (prp_stride_per_cmd != 0) ? scratch : nullptr,
                             prp_slot_dma, page_addrs, page_off);

      const uint32_t list_entries = list_entry_count(addr, xfer_u32);
      ROCXIO_LOG_INFO("  %s b=%u buf_off=0x%llx data_addr=0x%016llx "
                      "prp1=0x%016llx prp2=0x%016llx list_entries=%u\n",
                      label, b, (unsigned long long)buf_off,
                      (unsigned long long)addr,
                      (unsigned long long)tmp.dptr.prp.prp1,
                      (unsigned long long)tmp.dptr.prp.prp2, list_entries);

      if (list_entries > 0 && prp_stride_per_cmd != 0) {
        for (uint32_t i = 0; i < list_entries; i++) {
          ROCXIO_LOG_INFO("    prp_list[%u]=0x%016llx\n", i,
                          (unsigned long long)scratch[i]);
        }
      }
    }
  };

  dump_direction("read", dump_reads, bp.readBufferDma, bp.readPagePhysAddrs,
                 false);
  dump_direction("write", dump_writes, bp.writeBufferDma, bp.writePagePhysAddrs,
                 true);
}

/**
 * Run NVMe endpoint operations
 *
 * Sets up queues, allocates buffers, and launches GPU
 * kernels.  Supports multi-queue mode where each queue
 * gets its own kernel on a separate HIP stream.
 *
 * @param config Base endpoint configuration
 * @return hipSuccess on success, error code on failure
 */
__host__ hipError_t run(XioEndpointConfig* config) {
  if (!config || !config->endpointConfig) {
    ROCXIO_LOG_ERROR("nvme-ep requires endpoint "
                     "configuration\n");
    return hipErrorInvalidValue;
  }

  nvme_ep::nvmeEpConfig* nvmeConfig = static_cast<nvme_ep::nvmeEpConfig*>(
    config->endpointConfig);

  ROCXIO_LOG_DEBUG("oneShot=%d readIo=%d\n", (int)nvmeConfig->ioParams.oneShot,
                   nvmeConfig->ioParams.readIo);
  /* Debug: show the targetIoParams that will be passed to GPU */

  if (nvmeConfig->targets.empty()) {
    ROCXIO_LOG_ERROR("No NVMe targets resolved. "
                     "--controller is required.\n");
    return hipErrorInvalidValue;
  }

  if (config->numThreads > 1) {
    ROCXIO_LOG_ERROR("nvme-ep does not support "
                     "--threads > 1. Use --batch-size > 1 "
                     "for cooperative batching.\n");
    return hipErrorNotSupported;
  }

  const uint16_t numQueues = nvmeConfig->numQueues;
  const size_t numTargets = nvmeConfig->targets.size();

  // A lane is one (target, queue) pair: one HIP stream, one kernel launch.
  // Every per-queue resource below is really per-lane.
  const size_t numLanes = numTargets * (size_t)numQueues;

  // ---- Enforce less-timing mode ----
  // When batch_size > 1 or num-queues > 1, per-op
  // timing arrays (startTimes/endTimes) are not
  // meaningful.  Force the lightweight stats path.
  bool forcedLessTiming = false;
  if (nvmeConfig->ioParams.batchSize > 1 || numLanes > 1) {
    if (config->startTimes != nullptr) {
      ROCXIO_LOG_INFO("Forcing less-timing mode "
                      "(batch_size=%u, lanes=%zu)\n",
                      nvmeConfig->ioParams.batchSize, numLanes);
      forcedLessTiming = true;
    }
  }

  // Compute the kernel thread count locally.  Do NOT
  // mutate config->numThreads -- the caller sized
  // timing arrays based on numThreads=1.
  uint16_t queue_size = nvmeConfig->queueLength;

  // KV mode op count is the number of keys in the manifest (each processed
  // once). A single --key counts as a one-entry manifest. Device key buffer is
  // allocated later, in the goto-cleanup region.
  const bool kvMode = !nvmeConfig->ioParams.kvOp.empty();
  const unsigned kvNumKeys =
    !kvMode ? 0u
            : (nvmeConfig->ioParams.kvKeys.empty()
                 ? 1u
                 : (unsigned)nvmeConfig->ioParams.kvKeys.size());
  uint32_t* kvKeysDev = nullptr;

  // Compute effective batch size matching the device-side
  // logic: batchSize 0 means "all at once" (total_ops in
  // finite mode, queueSize-1 in infinite mode). In KV mode total_ops is the
  // key count rather than readIo + writeIo.
  uint32_t effBatch = nvmeConfig->ioParams.batchSize;
  if (effBatch == 0) {
    unsigned total_ops = kvMode ? kvNumKeys
                                : (unsigned)nvmeConfig->ioParams.readIo +
                                    (unsigned)nvmeConfig->ioParams.writeIo;
    effBatch = nvmeConfig->ioParams.infiniteMode ? (uint32_t)(queue_size - 1)
                                                 : total_ops;
  }
  if (effBatch > (uint32_t)(queue_size - 1))
    effBatch = queue_size - 1;
  {
    unsigned total_ops = kvMode ? kvNumKeys
                                : (unsigned)nvmeConfig->ioParams.readIo +
                                    (unsigned)nvmeConfig->ioParams.writeIo;
    if (!nvmeConfig->ioParams.infiniteMode && effBatch > total_ops)
      effBatch = total_ops;
  }

  unsigned kernelThreads = 1;
  if (effBatch > 1) {
    kernelThreads = effBatch + 1;
    ROCXIO_LOG_INFO("Batch mode: launching %u threads "
                    "(1 coordinator + %u SQE writers)\n",
                    kernelThreads, effBatch);
  }
  ROCXIO_LOG_INFO("Using queue length: %u entries\n", queue_size);

  // ---- Doorbell access setup (shared) ----
  void* shadow_virt = nullptr;
  bool is_rocjitsu_shadow = false;
  if (nvmeConfig->doorbellParams.usePciMmioBridge) {
    const size_t shadow_size = 8192;

    bool is_emulated_top = false;
    if (!nvmeConfig->controllers.empty()) {
      detectEmulatedNvme(nvmeConfig->controllers[0].c_str(), &is_emulated_top);
    }
    if (is_emulated_top) {
      is_rocjitsu_shadow = true;
      int ret_alloc = allocMmioBridgeShadowBufferRocjitsu(
        nvmeConfig->doorbellParams.mmioBridgeBdf, shadow_size, &shadow_virt);
      if (ret_alloc < 0) {
        ROCXIO_LOG_ERROR("Failed to allocate rocjitsu shadow buffer.\n");
        return hipErrorInvalidValue;
      }
      // Start kmod relay: polls the ring from guest kernel space and writes
      // NVMe doorbell via ioremap — bypasses rocjitsu's deferred store delay.
      uint64_t ring_gpa = getPhysAddr(shadow_virt);
      if (ring_gpa) {
        int relay_ret = startKmodNvmeRelay(
          ring_gpa, nvmeConfig->doorbellParams.nvmeTargetBdf);
        if (relay_ret < 0) {
          ROCXIO_LOG_WARN(
            "kmod relay unavailable (err %d); falling back to QEMU bridge\n",
            relay_ret);
        }
      }
    } else {
      int ret_shadow = mapMmioBridgeShadowBuffer(
        nvmeConfig->doorbellParams.mmioBridgeBdf, &shadow_virt);
      if (ret_shadow < 0) {
        ROCXIO_LOG_ERROR("Failed to map PCI MMIO bridge shadow buffer.\n");
        return hipErrorInvalidValue;
      }
    }
    ROCXIO_LOG_INFO("PCI MMIO bridge shadow buffer at %p.\n", shadow_virt);

    void* shadow_gpu_ptr = nullptr;
    if (is_rocjitsu_shadow) {
      // Ring buffer is posix_memalign (guest memfd-backed guest RAM).
      // CPU writes go to the memfd pages → kmod relay sees them immediately.
      // The GPU ptr is the same VA for CPU use; the GPU kernel doesn't write
      // to the ring in the CPU-only one-shot path.
      shadow_gpu_ptr = shadow_virt;
      ROCXIO_LOG_INFO("rocjitsu: shadow ring at cpu=%p (posix_memalign)\n",
                      shadow_virt);
    } else {
      int ret_reg = registerMmioBridgeShadowBufferForGpu(shadow_virt,
                                                         shadow_size,
                                                         &shadow_gpu_ptr);
      if (ret_reg < 0) {
        ROCXIO_LOG_ERROR("Failed to register PCI MMIO bridge shadow buffer.\n");
        return hipErrorInvalidValue;
      }
    }
    ROCXIO_LOG_INFO("pci-mmio-bridge shadow buffer: cpu=%p gpu=%p\n",
                    shadow_virt, shadow_gpu_ptr);
    nvmeConfig->doorbellParams.shadowBufferVirt = shadow_gpu_ptr;
  } else {
    // One BAR0 mapping per controller. validateConfig() rejects the MMIO
    // bridge path with more than one target, so only this branch fans out.
    for (size_t t = 0; t < numTargets; t++) {
      nvme_ep::NvmeTarget& target = nvmeConfig->targets[t];
      void* bar0_cpu = nullptr;
      void* bar0_gpu = nullptr;
      int ret_bar0 = mapPciBar(target.nvmeTargetBdf, 0, &bar0_cpu, &bar0_gpu,
                               8192);
      if (ret_bar0 < 0) {
        ROCXIO_LOG_WARN("Failed to map NVMe BAR0 for direct doorbell "
                        "on %s: %s\n"
                        "  GPU-direct doorbell access requires that the GPU "
                        "can access the NVMe controller BAR0 (MMIO) directly.\n"
                        "  This is known to fail on some GPU architectures.\n"
                        "  See https://github.com/ROCm/rocm-xio/issues/167\n",
                        target.controller.c_str(), strerror(-ret_bar0));
        return hipErrorInvalidValue;
      }
      if (!validateGpuPointer(bar0_gpu, "BAR0", false)) {
        ROCXIO_LOG_ERROR("NVMe BAR0 for %s is not GPU-accessible.\n",
                         target.controller.c_str());
        return hipErrorInvalidValue;
      }
      // On rocjitsu (emu_mode=1) bar0_gpu is the BAR GPA so GPU stores
      // trigger vfu_mmio_write → QEMU address_space_write → NVMe handler.
      ROCXIO_LOG_INFO("%s: NVMe BAR0 mapped for direct doorbell access "
                      "at %p.\n",
                      target.controller.c_str(), bar0_gpu);
      target.bar0Gpu = bar0_gpu;
      target.bar0Cpu = bar0_cpu; /* CPU MMIO VA for one-shot CQ doorbell */
    }
    nvmeConfig->doorbellParams.nvmeBar0Gpu = nvmeConfig->targets[0].bar0Gpu;
  }

  bool usePciMmioBridge = nvmeConfig->doorbellParams.usePciMmioBridge;
  void* shadowBufferVirt = nvmeConfig->doorbellParams.shadowBufferVirt;

  if (shadowBufferVirt != nullptr) {
    if (!validateGpuPointer(shadowBufferVirt, "Shadow buffer", false)) {
      ROCXIO_LOG_ERROR("Shadow buffer is not "
                       "GPU-accessible.\n");
      return hipErrorInvalidValue;
    }
  }

  // ---- Namespace capacity query (block mode only) ----
  // KV namespaces have no block LBA capacity; skip the query in KV mode.
  if (nvmeConfig->ioParams.kvOp.empty()) {
    for (size_t t = 0; t < numTargets; t++) {
      nvme_ep::NvmeTarget& target = nvmeConfig->targets[t];
      uint64_t namespace_capacity = 0;
      int cap_ret = queryNamespaceCapacity(target.controller.c_str(),
                                           target.nsid, &namespace_capacity);
      if (cap_ret != 0 || namespace_capacity == 0) {
        ROCXIO_LOG_ERROR("Failed to query namespace capacity on %s\n",
                         target.controller.c_str());
        return hipErrorInvalidValue;
      }
      target.lbaRangeLbas = namespace_capacity;
      ROCXIO_LOG_INFO("%s: using full namespace capacity: %llu LBAs\n",
                      target.controller.c_str(),
                      (unsigned long long)target.lbaRangeLbas);
    }
  }

  bool useRandomAccess = (nvmeConfig->ioParams.accessPattern == "random");

  // ---- Build per-target ioParams ----
  // Every field except lbaSize, lbaRangeLbas and nsid is shared; those three
  // are properties of the controller the lane is bound to.
  nvme_ep::nvmeIoParams ioParams;
  ioParams.lbaSize = nvmeConfig->ioParams.lbaSize;
  ioParams.baseLba = nvmeConfig->ioParams.baseLba;
  ioParams.lbaRangeLbas = nvmeConfig->targets[0].lbaRangeLbas;
  ioParams.useRandomAccess = useRandomAccess;
  ioParams.readIo = nvmeConfig->ioParams.readIo;
  ioParams.writeIo = nvmeConfig->ioParams.writeIo;
  ioParams.lfsrSeed = nvmeConfig->ioParams.lfsrSeed;
  ioParams.nsid = nvmeConfig->ioParams.nsid;
  ioParams.lbasPerIo = nvmeConfig->ioParams.lbasPerIo;
  ioParams.queueSize = queue_size;
  ioParams.infiniteMode = nvmeConfig->ioParams.infiniteMode;
  // In KV mode the device dispatch and the host thread/PRP/buffer sizing must
  // agree on the batch: pass the already-clamped effBatch (clamped to key count
  // and queue depth) so a single-key request with --batch-size > 1 collapses to
  // the serial path instead of launching a worker-less wavefront over a zeroed
  // SQE. The block path keeps the raw value (unchanged).
  ioParams.batchSize = kvMode ? effBatch
                              : (uint32_t)nvmeConfig->ioParams.batchSize;
  ioParams.wavefrontSize = nvmeConfig->wavefrontSize;
  ioParams.stageSettleCycles = nvmeConfig->ioParams.stageSettleCycles;

  // ---- NVMe Key-Value mode (kvOpcode == 0 => normal block mode) ----
  ioParams.kvOpcode = 0;
  ioParams.kvKeyLen = 0;
  ioParams.kvValueLen = 0;
  ioParams.kvKey[0] = ioParams.kvKey[1] = ioParams.kvKey[2] =
    ioParams.kvKey[3] = 0;
  ioParams.kvKeysPacked = nullptr;
  ioParams.kvNumKeys = 0;
  ioParams.kvOpId = 0;
  ioParams.kvInputLen = 0;
  if (!nvmeConfig->ioParams.kvOp.empty()) {
    if (nvmeConfig->ioParams.kvOp == "store") {
      ioParams.kvOpcode = (uint8_t)nvme_kv_cmd_store;
    } else if (nvmeConfig->ioParams.kvOp == "exec") {
      ioParams.kvOpcode = (uint8_t)nvme_kv_cmd_exec;
      ioParams.kvOpId = nvmeConfig->ioParams.kvOpId;
      ioParams.kvInputLen = nvmeConfig->ioParams.kvInputLen;
    } else {
      ioParams.kvOpcode = (uint8_t)nvme_kv_cmd_retrieve;
    }
    // Single-key serial path uses kvKey[]; if only --keys was given, seed it
    // from the first manifest entry so batch-size 1 still works.
    const std::string& kstr = (!nvmeConfig->ioParams.kvKey.empty() ||
                               nvmeConfig->ioParams.kvKeys.empty())
                                ? nvmeConfig->ioParams.kvKey
                                : nvmeConfig->ioParams.kvKeys.front();
    uint32_t klen = (uint32_t)kstr.size();
    if (klen > NVME_KV_KEY_MAX_LEN) {
      klen = NVME_KV_KEY_MAX_LEN;
    }
    // Pack the key as a flat little-endian 16-byte image (host is LE).
    uint8_t kb[NVME_KV_KEY_MAX_LEN] = {0};
    memcpy(kb, kstr.data(), klen);
    memcpy(ioParams.kvKey, kb, NVME_KV_KEY_MAX_LEN);
    ioParams.kvKeyLen = klen;
    ioParams.kvValueLen = nvmeConfig->ioParams.kvValueLen
                            ? nvmeConfig->ioParams.kvValueLen
                            : (uint32_t)nvmeConfig->bufferParams.bufferSize;
  }

  std::vector<nvme_ep::nvmeIoParams> targetIoParams(numTargets, ioParams);
  for (size_t t = 0; t < numTargets; t++) {
    targetIoParams[t].lbaSize = nvmeConfig->targets[t].lbaSize;
    targetIoParams[t].lbaRangeLbas = nvmeConfig->targets[t].lbaRangeLbas;
    targetIoParams[t].nsid = nvmeConfig->targets[t].nsid;
  }

  // ---- Validate batch buffer sizing ----
  {
    uint32_t eff_batch = ioParams.batchSize;
    if (eff_batch == 0) {
      eff_batch = ioParams.infiniteMode
                    ? (uint32_t)(queue_size - 1)
                    : (uint32_t)(ioParams.readIo + ioParams.writeIo);
    }
    if (eff_batch > (uint32_t)(queue_size - 1)) {
      eff_batch = queue_size - 1;
    }
    // KV gives each in-flight key its own value_len slot; block gives each SQE
    // an lbasPerIo * lbaSize transfer.
    uint64_t xfer = kvMode ? (uint64_t)ioParams.kvValueLen
                           : (uint64_t)ioParams.lbasPerIo * ioParams.lbaSize;
    uint64_t needed = (uint64_t)eff_batch * xfer;
    if (needed > nvmeConfig->bufferParams.bufferSize) {
      ROCXIO_LOG_ERROR("batch-size %u * "
                       "transfer-size %llu = %llu exceeds "
                       "data-buffer-size %zu. Increase "
                       "--data-buffer-size or reduce "
                       "--batch-size.\n",
                       eff_batch, (unsigned long long)xfer,
                       (unsigned long long)needed,
                       nvmeConfig->bufferParams.bufferSize);
      return hipErrorInvalidValue;
    }
  }

  // Dynamic shared memory for batch timing
  size_t dynShmemBytes = 0;
  if (effBatch > 1) {
    dynShmemBytes = effBatch * sizeof(unsigned long long int);
  }

  // ---- Lane table ----
  // Target-major: lanes [t*numQueues .. t*numQueues+numQueues) belong to
  // target t, with queue IDs counting up to that target's top queue.
  struct Lane {
    size_t target;
    uint16_t queueId;
  };
  std::vector<Lane> lanes;
  lanes.reserve(numLanes);
  for (size_t t = 0; t < numTargets; t++) {
    nvme_ep::NvmeTarget& target = nvmeConfig->targets[t];
    if (target.topQueueId < numQueues) {
      ROCXIO_LOG_ERROR("%s: queueId %u too low for %u queues "
                       "(need queueId >= numQueues)\n",
                       target.controller.c_str(), target.topQueueId, numQueues);
      return hipErrorInvalidValue;
    }
    uint16_t base = target.topQueueId - (numQueues - 1);
    target.queueIds.clear();
    target.queueInfos.clear();
    target.queueIds.reserve(numQueues);
    target.queueInfos.reserve(numQueues);
    for (uint16_t q = 0; q < numQueues; q++) {
      lanes.push_back(Lane{t, (uint16_t)(base + q)});
    }
  }

  nvmeConfig->queueIds.clear();
  nvmeConfig->queueInfos.clear();
  nvmeConfig->queueIds.reserve(numQueues);
  nvmeConfig->queueInfos.reserve(numQueues);

  hipError_t result = hipSuccess;
  size_t launchedLanes = 0;
  std::vector<struct xioBufferInfo> readBufs(numLanes);
  std::vector<struct xioBufferInfo> writeBufs(numLanes);
  std::vector<hipStream_t> streams(numLanes, nullptr);
  std::vector<XioTimingStats*> perQueueStats(numLanes, nullptr);

  // Block-layer quiesce state: see the comment near the
  // QUIESCE_NS call below for the rationale. Each entry pairs the namespace
  // whose hctx was stopped with the queue ID, since a run can span several
  // controllers and each has its own namespace path.
  int quiesce_kmod_fd = -1;
  std::vector<std::pair<std::string, uint32_t>> quiesced_qids;

  // KV transfers a value of kvValueLen bytes per command; block transfers
  // lbasPerIo * lbaSize. The PRP pool must be sized from whichever applies, or
  // a multi-page value gets a null PRP list on the device (memory fault).
  uint64_t xfer_size = kvMode ? (uint64_t)ioParams.kvValueLen
                              : (uint64_t)nvmeConfig->ioParams.lbasPerIo *
                                  nvmeConfig->ioParams.lbaSize;
  const uint32_t kEntriesPerPage = NVME_PAGE_SIZE / sizeof(uint64_t);
  uint32_t xfer_pages = (uint32_t)((xfer_size + NVME_PAGE_SIZE - 1) /
                                   NVME_PAGE_SIZE);
  // Pages described by the PRP list (everything beyond PRP1). 0 or 1 such pages
  // need no list page (PRP1, or PRP1 + a direct PRP2).
  uint32_t prp_list_entries = (xfer_pages > 1u) ? (xfer_pages - 1u) : 0u;
  // Physical PRP-list pages needed, with chaining: each non-final list page
  // spends one of its entriesPerPage slots on a chain pointer to the next page
  // (so it carries entriesPerPage-1 data entries), the final page carries up
  // to entriesPerPage. Capacity(L) = (L-1)*(entriesPerPage-1) + entriesPerPage.
  uint32_t listPagesPerCmd = 0;
  if (prp_list_entries >= 2u) {
    listPagesPerCmd = 1u;
    while ((uint64_t)(listPagesPerCmd - 1u) * (kEntriesPerPage - 1u) +
             kEntriesPerPage <
           prp_list_entries) {
      listPagesPerCmd++;
    }
  }
  // Bound PRP-pool memory. 128 list pages (chained) ~= up to ~256 MiB of value
  // per command; the pool is sized to the *actual* listPagesPerCmd, so this is
  // only a rejection threshold. 64 MiB needs 33 list pages.
  const uint32_t kMaxListPagesPerCmd = 128u;
  if (listPagesPerCmd > kMaxListPagesPerCmd) {
    ROCXIO_LOG_ERROR(
      "Transfer size %llu bytes (%u pages) needs %u PRP list "
      "pages, exceeds max %u. Reduce --value-size/--lbas-per-io.\n",
      (unsigned long long)xfer_size, xfer_pages, listPagesPerCmd,
      kMaxListPagesPerCmd);
    return hipErrorInvalidValue;
  }
  // Reserve whole list pages per command so each slot is page-aligned and its
  // pages can be chained by physical address.
  uint32_t prpEntriesPerCmd = listPagesPerCmd * kEntriesPerPage;
  uint32_t prpStridePerCmd = prpEntriesPerCmd;
  uint32_t prpSlotsPerBatch = (nvmeConfig->ioParams.readIo != 0 &&
                               nvmeConfig->ioParams.writeIo != 0)
                                ? 2u
                                : 1u;
  if (prpStridePerCmd == 0)
    prpSlotsPerBatch = 1u;
  uint32_t prpPoolEntriesPerQueue = prpStridePerCmd * effBatch *
                                    prpSlotsPerBatch;
  size_t prpPoolBytes = (size_t)prpPoolEntriesPerQueue * sizeof(uint64_t);
  long sys_page_sz = sysconf(_SC_PAGESIZE);
  size_t host_page = (sys_page_sz > 0) ? (size_t)sys_page_sz : 4096;
  if (prpPoolBytes > 0) {
    prpPoolBytes = (prpPoolBytes + host_page - 1) & ~(host_page - 1);
  }

  struct PrpPool {
    void* ptr = nullptr;
    void* gpuPtr = nullptr;
    uint64_t* pageDmas = nullptr;
    uint64_t* pageDmasGpu = nullptr;
    uint64_t dma = 0;
    size_t size = 0;
    bool hipAllocated = false;
  };
  std::vector<PrpPool> prpPools(numLanes);

  // Kernel arguments staged during setup and consumed by the launch loop.
  std::vector<nvme_ep::nvmeDoorbellParams> pendingDoorbell(numLanes);
  std::vector<nvme_ep::nvmeBufferParams> pendingBufParams(numLanes);
  std::vector<XioEndpointConfig> pendingKernelConfig(numLanes);

  // Allocate per-queue timing stats when forcing
  // less-timing or when the caller already set up
  // less-timing mode (timingStats != null).
  bool useLessTiming = forcedLessTiming || config->timingStats != nullptr;
  if (useLessTiming) {
    for (size_t q = 0; q < numLanes; q++) {
      hipError_t ts_err = xio::allocHostMemory(sizeof(XioTimingStats),
                                               (void**)&perQueueStats[q],
                                               "NVMe queue stats",
                                               XIO_HOST_MEM_MAPPED);
      if (ts_err != hipSuccess || !perQueueStats[q]) {
        ROCXIO_LOG_ERROR("Failed to allocate timing "
                         "stats for lane %zu\n",
                         q);
        result = hipErrorMemoryAllocation;
        goto cleanup;
      }
      perQueueStats[q]->minDuration = ULLONG_MAX;
      perQueueStats[q]->maxDuration = 0;
      perQueueStats[q]->sumDuration = 0;
      perQueueStats[q]->count = 0;
    }
  }

  // ---- Check GPU lockup timeout for infinite mode ----
  // Multi-wavefront kernels with __syncthreads() barriers cannot be
  // preempted, so a finite amdgpu lockup_timeout triggers a GPU reset.
  if (ioParams.infiniteMode && kernelThreads > nvmeConfig->wavefrontSize) {
    const char* sysfs_path = "/sys/module/amdgpu/parameters/lockup_timeout";
    FILE* f = fopen(sysfs_path, "r");
    if (f) {
      char buf[64] = {};
      bool timeout_ok = false;
      if (fgets(buf, sizeof(buf), f)) {
        char* comma1 = strchr(buf, ',');
        if (comma1) {
          char* compute_str = comma1 + 1;
          char* comma2 = strchr(compute_str, ',');
          if (comma2)
            *comma2 = '\0';
          int compute_val = atoi(compute_str);
          timeout_ok = (compute_val < 0);
        } else {
          int val = atoi(buf);
          timeout_ok = (val < 0);
        }
      }
      fclose(f);

      if (!timeout_ok) {
        fprintf(stderr, "Error: amdgpu lockup_timeout is not "
                        "set to infinity.\n"
                        "  Multi-wavefront infinite kernels "
                        "cannot be preempted and will "
                        "trigger a GPU reset.\n"
                        "  Fix: add to /etc/modprobe.d/"
                        "amdgpu-lockup.conf:\n"
                        "    options amdgpu "
                        "lockup_timeout=-1\n"
                        "  Then: sudo update-initramfs -u "
                        "&& sudo reboot\n");
        return hipErrorNotSupported;
      }
    }
    // ---- Wavefront/batched KV: upload the key manifest to the device ----
    // Only the cooperative path consumes kvKeysPacked; the serial path uses the
    // inline kvKey[] packed above. Pack each key as
    // NVME_KV_PACKED_WORDS_PER_KEY uint32 (16-byte LE image + length) and copy
    // the array to device memory.
    if (kvMode && nvmeConfig->ioParams.batchSize > 1) {
      std::vector<uint32_t> packed((size_t)kvNumKeys *
                                     NVME_KV_PACKED_WORDS_PER_KEY,
                                   0);
      auto packKey = [&](unsigned i, const std::string& k) {
        uint32_t klen = (uint32_t)k.size();
        if (klen > NVME_KV_KEY_MAX_LEN)
          klen = NVME_KV_KEY_MAX_LEN;
        uint8_t kb[NVME_KV_KEY_MAX_LEN] = {0};
        memcpy(kb, k.data(), klen);
        uint32_t* slot = packed.data() +
                         (size_t)i * NVME_KV_PACKED_WORDS_PER_KEY;
        memcpy(slot, kb, NVME_KV_KEY_MAX_LEN); // words 0..3 = LE key image
        slot[4] = klen;                        // word 4 = key length
      };
      if (nvmeConfig->ioParams.kvKeys.empty()) {
        packKey(0, nvmeConfig->ioParams.kvKey);
      } else {
        for (unsigned i = 0; i < kvNumKeys; i++) {
          packKey(i, nvmeConfig->ioParams.kvKeys[i]);
        }
      }
      size_t kvBytes = packed.size() * sizeof(uint32_t);
      hipError_t kvErr = hipMalloc((void**)&kvKeysDev, kvBytes);
      if (kvErr != hipSuccess || kvKeysDev == nullptr) {
        ROCXIO_LOG_ERROR("Failed to allocate device KV key buffer "
                         "(%zu bytes): %s\n",
                         kvBytes, hipGetErrorString(kvErr));
        result = hipErrorMemoryAllocation;
        goto cleanup;
      }
      kvErr = hipMemcpy(kvKeysDev, packed.data(), kvBytes,
                        hipMemcpyHostToDevice);
      if (kvErr != hipSuccess) {
        ROCXIO_LOG_ERROR("Failed to copy KV key manifest to device: %s\n",
                         hipGetErrorString(kvErr));
        result = kvErr;
        goto cleanup;
      }
      ioParams.kvKeysPacked = kvKeysDev;
      ioParams.kvNumKeys = kvNumKeys;
      ROCXIO_LOG_INFO("Wavefront KV: %u key%s uploaded, value_len=%u, "
                      "batch=%u\n",
                      kvNumKeys, kvNumKeys > 1 ? "s" : "", ioParams.kvValueLen,
                      effBatch);
    }
  }

  // ---- Isolate the rocm-xio-owned NVMe queue IDs from the
  // ---- in-kernel block dispatcher.
  //
  // If the kernel keeps dispatching to a hardware queue that
  // rocm-xio has reclaimed, the two tail pointers diverge and
  // cause NVMe I/O timeouts or a panic. QUIESCE_NS stops only the
  // matching hctx so other queues keep serving kernel I/O.
  //
  // Each target is isolated against its own namespace: the hctx set belongs to
  // the namespace, so quiescing only the first controller would leave every
  // other controller's kernel dispatcher running against queues this process
  // has already reclaimed.
  quiesce_kmod_fd = open(ROCM_XIO_DEVICE_PATH, O_RDWR | O_CLOEXEC);
  if (quiesce_kmod_fd < 0) {
    ROCXIO_LOG_WARN("Could not open %s for namespace quiesce: %s; "
                    "continuing without block-layer quiesce.\n",
                    ROCM_XIO_DEVICE_PATH, strerror(errno));
  } else {
    bool kmod_too_old = false;
    bool any_isolated = false;
    for (size_t t = 0; t < numTargets && !kmod_too_old; t++) {
      nvme_ep::NvmeTarget& target = nvmeConfig->targets[t];

      NvmeDevicePath nvme_path;
      int path_ret = xio::resolveNvmeDevicePath(target.controller.c_str(),
                                                target.nsid, &nvme_path);
      if (path_ret != 0 || nvme_path.namespacePath.empty()) {
        ROCXIO_LOG_WARN("Could not resolve namespace path for %s "
                        "(ret=%d); skipping block-layer quiesce on this "
                        "target.\n",
                        target.controller.c_str(), path_ret);
        continue;
      }
      const std::string& ns = nvme_path.namespacePath;

      uint16_t base = target.topQueueId - (numQueues - 1);
      for (uint16_t q = 0; q < numQueues; q++) {
        uint32_t qid = static_cast<uint32_t>(base + q);
        int qret = xioQuiesceNvmeNamespace(quiesce_kmod_fd, ns.c_str(), qid);
        if (qret == 0) {
          quiesced_qids.emplace_back(ns, qid);
          any_isolated = true;
        } else if (qret == -ENOTTY) {
          kmod_too_old = true;
          break;
        } else {
          ROCXIO_LOG_WARN("Failed to isolate namespace %s qid %u (%s); "
                          "continuing anyway.\n",
                          ns.c_str(), qid, strerror(-qret));
        }
      }
    }
    if (kmod_too_old && !any_isolated) {
      ROCXIO_LOG_INFO(
        "kernel module lacks per-hctx QUIESCE_NS; running without "
        "block-layer isolation.\n");
    }
  }

  // ---- Create queues, then launch kernels ----
  // Setup and launch are deliberately in separate loops. Per-queue setup
  // calls hipHostMalloc() and allocateGpuAccessibleBuffer(), both of which
  // implicitly synchronize the device; launching inside the setup loop
  // therefore blocks on the previously launched kernel running to
  // completion, serializing every queue and making --num-queues a no-op.
  for (size_t q = 0; q < numLanes; q++) {
    nvme_ep::NvmeTarget& target = nvmeConfig->targets[lanes[q].target];
    const uint16_t qid = lanes[q].queueId;

    struct nvme_queue_info queueInfo = {};
    int ret = createQueue(target.controller.c_str(), ROCM_XIO_DEVICE_PATH, qid,
                          queue_size, target.nvmeTargetBdf, config->memoryMode,
                          &queueInfo);

    if (ret < 0) {
      ROCXIO_LOG_ERROR("Failed to create NVMe "
                       "queue %u on %s: %s\n",
                       qid, target.controller.c_str(), strerror(-ret));
      result = hipErrorInvalidValue;
      goto cleanup;
    }

    target.queueIds.push_back(qid);
    target.queueInfos.push_back(queueInfo);
    target.queuesCreated = true;
    nvmeConfig->queuesCreated = true;
    struct nvme_queue_info& qi = target.queueInfos.back();

    ROCXIO_LOG_INFO("%s queue %u created: SQ=0x%llx, "
                    "CQ=0x%llx\n",
                    target.controller.c_str(), qid,
                    (unsigned long long)qi.sq_phys,
                    (unsigned long long)qi.cq_phys);

    void* sq_ptr = qi.sq_gpu ? qi.sq_gpu : qi.sq_virt;
    void* cq_ptr = qi.cq_gpu ? qi.cq_gpu : qi.cq_virt;
    if (!sq_ptr || !cq_ptr) {
      ROCXIO_LOG_ERROR("Queue %u pointers are "
                       "null\n",
                       qid);
      result = hipErrorInvalidValue;
      goto cleanup;
    }
    if (!validateGpuPointer(sq_ptr, "SQ", false) ||
        !validateGpuPointer(cq_ptr, "CQ", false)) {
      ROCXIO_LOG_ERROR("Queue %u not "
                       "GPU-accessible\n",
                       qid);
      result = hipErrorInvalidValue;
      goto cleanup;
    }

    // Allocate per-queue data buffers
    if (nvmeConfig->ioParams.readIo != 0) {
      hipError_t buf_err = allocateGpuAccessibleBuffer(
        nvmeConfig->bufferParams.bufferSize, config->memoryMode,
        target.nvmeTargetBdf, target.controller.c_str(), &readBufs[q]);
      if (buf_err != hipSuccess) {
        ROCXIO_LOG_ERROR("Failed to allocate read "
                         "buffer for queue %u: %s\n",
                         qid, hipGetErrorString(buf_err));
        result = buf_err;
        goto cleanup;
      }
    }
    if (nvmeConfig->ioParams.writeIo != 0) {
      hipError_t buf_err = allocateGpuAccessibleBuffer(
        nvmeConfig->bufferParams.bufferSize, config->memoryMode,
        target.nvmeTargetBdf, target.controller.c_str(), &writeBufs[q]);
      if (buf_err != hipSuccess) {
        ROCXIO_LOG_ERROR("Failed to allocate write "
                         "buffer for queue %u: %s\n",
                         qid, hipGetErrorString(buf_err));
        result = buf_err;
        goto cleanup;
      }
    }

    if (prpPoolBytes > 0) {
      void* pool = nullptr;
      /* Use hipHostMalloc(hipHostMallocMapped) for the PRP pool so it is:
       *   (a) GPU-accessible: the GPU kernel indexes prpListPool directly.
       *   (b) pagemap-visible: getPhysAddr() returns the correct guest GPA
       *       that SPDK uses for DMA (not the HIP VA, not a wrong HMM GPA).
       * The emu_mode PLAIN redirect that used to corrupt pagemap GPAs was
       * removed in b9c250b; hipHostMallocMapped now gives correct GPAs. */
      bool pool_from_memalign = false;
      hipError_t pool_err = hipHostMalloc(&pool, prpPoolBytes,
                                          hipHostMallocMapped);
      if (pool_err != hipSuccess || !pool) {
        /* Fallback: posix_memalign + hipHostRegister (may fail on some GPUs) */
        pool_from_memalign = (posix_memalign(&pool, NVME_PAGE_SIZE,
                                             prpPoolBytes) == 0);
      }
      if (!pool) {
        ROCXIO_LOG_ERROR("Failed to allocate PRP list pool "
                         "for queue %u\n",
                         qid);
        result = hipErrorMemoryAllocation;
        goto cleanup;
      }
      if ((reinterpret_cast<uintptr_t>(pool) & (NVME_PAGE_SIZE - 1)) != 0) {
        ROCXIO_LOG_ERROR("PRP list pool for queue %u is not "
                         "page-aligned\n",
                         qid);
        if (pool_from_memalign)
          free(pool);
        else
          (void)hipHostFree(pool);
        result = hipErrorInvalidValue;
        goto cleanup;
      }
      memset(pool, 0, prpPoolBytes);

      uint64_t pool_dma = getPhysAddr(pool);
      if (pool_dma == 0) {
        ROCXIO_LOG_ERROR("Failed to get PRP pool phys addr "
                         "for queue %u\n",
                         qid);
        if (pool_from_memalign)
          free(pool);
        else
          (void)hipHostFree(pool);
        result = hipErrorInvalidValue;
        goto cleanup;
      }

      void* gpu_pool = nullptr;
      (void)hipHostGetDevicePointer(&gpu_pool, pool, 0);
      if (!gpu_pool) {
        gpu_pool = pool;
      }

      uint64_t* page_dmas = nullptr;
      const uint32_t prp_cmd_slots = effBatch * prpSlotsPerBatch;
      // A command slot reserves listPagesPerCmd physically-distinct list pages;
      // the device chains them by physical address, so record every page.
      const uint32_t list_pages_per_cmd = (prpStridePerCmd > 0u)
                                            ? (prpStridePerCmd /
                                               kEntriesPerPage)
                                            : 1u;
      const uint32_t prp_dma_entries = prp_cmd_slots * list_pages_per_cmd;
      // The GPU kernel reads this table (prpListPageDmas), so it has to be
      // memory the GPU can reach.
      if (hipHostMalloc(reinterpret_cast<void**>(&page_dmas),
                        (size_t)prp_dma_entries * sizeof(*page_dmas),
                        hipHostMallocMapped) != hipSuccess)
        page_dmas = nullptr;
      if (page_dmas)
        memset(page_dmas, 0, (size_t)prp_dma_entries * sizeof(*page_dmas));
      if (!page_dmas) {
        ROCXIO_LOG_ERROR("Failed to allocate PRP list DMA "
                         "table for queue %u\n",
                         qid);
        if (pool_from_memalign)
          free(pool);
        else
          (void)hipHostFree(pool);
        result = hipErrorMemoryAllocation;
        goto cleanup;
      }
      for (uint32_t s = 0; s < prp_cmd_slots; s++) {
        for (uint32_t p = 0; p < list_pages_per_cmd; p++) {
          uint8_t* listPage = static_cast<uint8_t*>(pool) +
                              ((size_t)s * prpStridePerCmd +
                               (size_t)p * kEntriesPerPage) *
                                sizeof(uint64_t);
          uint64_t pa = getPhysAddr(listPage);
          if (!pa || (pa & (NVME_PAGE_SIZE - 1)) != 0) {
            ROCXIO_LOG_ERROR("Failed to get PRP list page "
                             "phys addr for queue %u slot %u page %u\n",
                             qid, s, p);
            (void)hipHostFree(page_dmas);
            if (pool_from_memalign)
              free(pool);
            else
              (void)hipHostFree(pool);
            result = hipErrorInvalidValue;
            goto cleanup;
          }
          page_dmas[s * list_pages_per_cmd + p] = pa;
        }
      }
      void* gpu_page_dmas = nullptr;
      (void)hipHostGetDevicePointer(&gpu_page_dmas, page_dmas, 0);
      if (!gpu_page_dmas)
        gpu_page_dmas = page_dmas;
      pool_dma = page_dmas[0];

      prpPools[q].ptr = pool;
      prpPools[q].gpuPtr = gpu_pool;
      prpPools[q].pageDmas = page_dmas;
      prpPools[q].pageDmasGpu = static_cast<uint64_t*>(gpu_page_dmas);
      prpPools[q].dma = pool_dma;
      prpPools[q].size = prpPoolBytes;
      /* pool_from_memalign: use free() not hipHostFree() on teardown */
      prpPools[q].hipAllocated = !pool_from_memalign;

      ROCXIO_LOG_INFO("  PRP pool queue %u: virt=%p "
                      "gpu=%p phys=0x%016llx (%zu bytes, "
                      "%u entries/cmd)\n",
                      qid, pool, gpu_pool, (unsigned long long)pool_dma,
                      prpPoolBytes, prpEntriesPerCmd);
    }

    // Create HIP stream for this lane
    if (numLanes > 1) {
      hipError_t s_err = hipStreamCreate(&streams[q]);
      if (s_err != hipSuccess) {
        ROCXIO_LOG_ERROR("Failed to create HIP "
                         "stream for queue %u: %s\n",
                         qid, hipGetErrorString(s_err));
        result = s_err;
        goto cleanup;
      }
    }

    // Build per-queue kernel parameters
    uint32_t qDoorbell = nvme_ep::doorbellBase +
                         (2 * qid * nvme_ep::doorBellStride);

    nvme_ep::nvmeDoorbellParams qDoorbellParams;
    qDoorbellParams.doorbellOffset = qDoorbell;
    qDoorbellParams.nvmeTargetBdf = target.nvmeTargetBdf;
    qDoorbellParams.shadowBufferVirt = shadowBufferVirt;
    qDoorbellParams.nvmeBar0Gpu = target.bar0Gpu;
    qDoorbellParams.usePciMmioBridge = usePciMmioBridge;
    qDoorbellParams.relayRing = nullptr;
    qDoorbellParams.relayHead = nullptr;
    qDoorbellParams.relayTail = nullptr;

    // Allocate CPU relay ring when pci-mmio-bridge is active.  GPU kernel
    // stores (flat_store via rocjitsu) don't reach the memfd that QEMU polls;
    // the relay ring lets the GPU post requests for the CPU to write using
    // normal CPU stores which DO update the memfd immediately.
    if (usePciMmioBridge) {
      auto* relay = static_cast<nvme_ep::nvmePendingRelay*>(
        std::aligned_alloc(64, NVME_RELAY_DEPTH *
                                 sizeof(nvme_ep::nvmePendingRelay)));
      auto* head = new uint32_t(0);
      auto* tail = new uint32_t(0);
      if (relay && head && tail) {
        memset(relay, 0, NVME_RELAY_DEPTH * sizeof(nvme_ep::nvmePendingRelay));
        qDoorbellParams.relayRing = relay;
        qDoorbellParams.relayHead = head;
        qDoorbellParams.relayTail = tail;
        ROCXIO_LOG_INFO("CPU relay ring allocated for queue %u\n", qid);
      }
    }

    nvme_ep::nvmeBufferParams qBufParams = {};
    qBufParams.readBuffer = readBufs[q].gpuPtr
                              ? static_cast<uint8_t*>(readBufs[q].gpuPtr)
                              : static_cast<uint8_t*>(readBufs[q].hostPtr);
    qBufParams.writeBuffer = writeBufs[q].gpuPtr
                               ? static_cast<uint8_t*>(writeBufs[q].gpuPtr)
                               : static_cast<uint8_t*>(writeBufs[q].hostPtr);
    qBufParams.bufferSize = nvmeConfig->bufferParams.bufferSize;
    qBufParams.readBufferDma = readBufs[q].dmaAddr;
    qBufParams.writeBufferDma = writeBufs[q].dmaAddr;
    qBufParams.readPagePhysAddrs = readBufs[q].pagePhysAddrs;
    qBufParams.writePagePhysAddrs = writeBufs[q].pagePhysAddrs;
    qBufParams.readNumPages = readBufs[q].numPages;
    qBufParams.writeNumPages = writeBufs[q].numPages;
    qBufParams.prpListPool = prpPools[q].gpuPtr
                               ? static_cast<uint64_t*>(prpPools[q].gpuPtr)
                               : static_cast<uint64_t*>(prpPools[q].ptr);
    qBufParams.prpListPageDmas = prpPools[q].pageDmasGpu;
    qBufParams.prpListPoolDma = prpPools[q].dma;
    qBufParams.prpEntriesPerCmd = prpStridePerCmd;
    qBufParams.prpSlotsPerBatch = prpSlotsPerBatch;
    qBufParams.prpListPagesPerCmd = (prpStridePerCmd > 0u)
                                      ? (prpStridePerCmd / kEntriesPerPage)
                                      : 1u;

    XioEndpointConfig kernelConfig = *config;
    kernelConfig.endpointConfig = nullptr;
    kernelConfig.submissionQueue = sq_ptr;
    kernelConfig.completionQueue = cq_ptr;

    if (forcedLessTiming) {
      kernelConfig.startTimes = nullptr;
      kernelConfig.endTimes = nullptr;
    }
    if (useLessTiming) {
      kernelConfig.timingStats = perQueueStats[q];
    }

    /* Translate timing buffer CPU VAs to GPU-accessible VAs.
     * hipHostMallocMapped pointers may not be GPU-accessible at the CPU VA
     * on GPUs with a separate address space (e.g. gfx1250 on rocjitsu).
     * hipHostGetDevicePointer returns the correct GPU VA; fall back to the
     * CPU VA if not registered with HIP (e.g. forcedLessTiming path). */
    if (kernelConfig.startTimes) {
      void* gpu_va = nullptr;
      if (hipHostGetDevicePointer(&gpu_va, kernelConfig.startTimes, 0) ==
            hipSuccess &&
          gpu_va)
        kernelConfig.startTimes =
          reinterpret_cast<decltype(kernelConfig.startTimes)>(gpu_va);
    }
    if (kernelConfig.endTimes) {
      void* gpu_va = nullptr;
      if (hipHostGetDevicePointer(&gpu_va, kernelConfig.endTimes, 0) ==
            hipSuccess &&
          gpu_va)
        kernelConfig.endTimes =
          reinterpret_cast<decltype(kernelConfig.endTimes)>(gpu_va);
    }
    if (kernelConfig.timingStats) {
      void* gpu_va = nullptr;
      if (hipHostGetDevicePointer(&gpu_va, kernelConfig.timingStats, 0) ==
            hipSuccess &&
          gpu_va)
        kernelConfig.timingStats = static_cast<XioTimingStats*>(gpu_va);
    }

    auto failMissingKernelArg = [&](const char* arg_name) -> bool {
      ROCXIO_LOG_ERROR("Missing required NVMe kernel argument "
                       "'%s' for queue %u\n",
                       arg_name, qid);
      result = hipErrorInvalidValue;
      return true;
    };

    auto failZeroKernelArg = [&](const char* arg_name) -> bool {
      ROCXIO_LOG_ERROR("Required NVMe kernel argument '%s' "
                       "is zero for queue %u\n",
                       arg_name, qid);
      result = hipErrorInvalidValue;
      return true;
    };

    if (!kernelConfig.submissionQueue &&
        failMissingKernelArg("submissionQueue"))
      goto cleanup;
    if (!kernelConfig.completionQueue &&
        failMissingKernelArg("completionQueue"))
      goto cleanup;
    if (useLessTiming && !kernelConfig.timingStats &&
        failMissingKernelArg("timingStats"))
      goto cleanup;
    if (nvmeConfig->ioParams.readIo != 0) {
      if (!qBufParams.readBuffer && failMissingKernelArg("readBuffer"))
        goto cleanup;
      if (qBufParams.readBufferDma == 0 && failZeroKernelArg("readBufferDma"))
        goto cleanup;
    }
    if (nvmeConfig->ioParams.writeIo != 0) {
      if (!qBufParams.writeBuffer && failMissingKernelArg("writeBuffer"))
        goto cleanup;
      if (qBufParams.writeBufferDma == 0 && failZeroKernelArg("writeBufferDma"))
        goto cleanup;
    }
    if (prpStridePerCmd > 0) {
      if (!qBufParams.prpListPool && failMissingKernelArg("prpListPool"))
        goto cleanup;
      if (qBufParams.prpListPoolDma == 0 && failZeroKernelArg("prpListPoolDma"))
        goto cleanup;
    }
    if (qDoorbellParams.usePciMmioBridge) {
      if (!qDoorbellParams.shadowBufferVirt &&
          failMissingKernelArg("shadowBufferVirt"))
        goto cleanup;
    } else if (!qDoorbellParams.nvmeBar0Gpu &&
               failMissingKernelArg("nvmeBar0Gpu")) {
      goto cleanup;
    }

    // PRP dump runs on the host: prpListDmaForSlot() indexes
    // prpListPageDmas[], so use the hipHostMalloc mapping, not the
    // hipHostGetDevicePointer() alias passed to the kernel.
    nvme_ep::nvmeBufferParams qBufParamsForDump = qBufParams;
    if (prpPools[q].pageDmas != nullptr)
      qBufParamsForDump.prpListPageDmas = prpPools[q].pageDmas;
    dumpNvmeDataPrpIfRequested(qid, qBufParamsForDump,
                               nvmeConfig->ioParams.lbasPerIo,
                               nvmeConfig->ioParams.lbaSize, effBatch,
                               prpStridePerCmd,
                               nvmeConfig->ioParams.readIo != 0,
                               nvmeConfig->ioParams.writeIo != 0);

    // Keep backward compat: mirror target 0's queues into the legacy scalars
    // and vectors so single-controller callers see what they always did.
    // queueInfos is deliberately not mirrored: it owns the queue PRP list
    // allocations, and a second copy would be double-freed on cleanup.
    if (lanes[q].target == 0) {
      nvmeConfig->queueIds.push_back(qid);
    }
    if (q == 0) {
      nvmeConfig->queueInfo = queueInfo;
      nvmeConfig->sqBaseAddr = qi.sq_phys;
      nvmeConfig->cqBaseAddr = qi.cq_phys;
      nvmeConfig->sqSize = qi.sq_size;
      nvmeConfig->cqSize = qi.cq_size;
      config->submissionQueue = sq_ptr;
      config->completionQueue = cq_ptr;
    }

    pendingKernelConfig[q] = kernelConfig;
    pendingDoorbell[q] = qDoorbellParams;
    pendingBufParams[q] = qBufParams;
  }

  // All allocation is done; no further implicit device sync can occur between
  // launches, so the lanes now actually run concurrently.
  // CPU-side NVMe I/O path for pci-mmio-bridge (rocjitsu emulated GPU).
  // rocjitsu's deferred store model means GPU ring writes only flush to the
  // guest memfd after kernel exit.  The persistent kernel would stall waiting
  // for CQEs that QEMU cannot see.  Instead the CPU writes SQEs and rings the
  // SQ doorbell via the kmod relay; it then polls the CQ until the NVMe device
  // posts a completion and rings the CQ head doorbell.
  if (numLanes == 1 && pendingDoorbell[0].usePciMmioBridge &&
      pendingDoorbell[0].shadowBufferVirt != nullptr) {
    result = [&]() -> hipError_t {
      const nvmeIoParams& io = targetIoParams[lanes[0].target];
      const nvmeDoorbellParams& db = pendingDoorbell[0];
      const nvmeBufferParams& bp = pendingBufParams[0];
      const XioEndpointConfig& cfg = pendingKernelConfig[0];
      const uint32_t qsize = (uint32_t)io.queueSize;
      const int num_ops = (io.readIo > 0) ? (int)io.readIo : (int)io.writeIo;

      uint32_t sq_tail = 0;
      uint32_t cq_head = 0;
      uint8_t expected_phase = 1;

      // CPU-side SQ base pointer (posix_memalign → guest RAM → memfd-backed)
      // CPU writes go directly to guest physical pages that QEMU DMA-reads.
      auto* sq_cpu = static_cast<nvme_ep::sqeType*>(cfg.submissionQueue);
      auto* cq_cpu = static_cast<volatile nvme_ep::cqeType*>(
        cfg.completionQueue);

      const bool is_kv = (io.kvOpcode != 0);

      for (int op = 0; op < num_ops; op++) {
        // Write SQE from CPU thread (not GPU kernel).
        // CPU stores go to guest RAM (memfd-backed posix_memalign memory).
        // QEMU's NVMe device DMA-reads the SQE from those pages immediately.
        nvme_ep::sqeType sqe = {};
        sqe.nsid = io.nsid;
        sqe.command_id = (uint16_t)(sq_tail & 0xFFFFu);

        if (is_kv) {
          // KV store (0x81) or retrieve (0x82): build KV-specific SQE.
          sqe.opcode = io.kvOpcode;
          const uint32_t value_len = (uint32_t)io.kvValueLen;
          kvSqeSetup(&sqe, io.kvKey, io.kvKeyLen, value_len);
          if (io.kvOpcode == nvme_kv_cmd_store && bp.writeBufferDma)
            sqe.dptr.prp.prp1 = bp.writeBufferDma;
          else if (io.kvOpcode != nvme_kv_cmd_store && bp.readBufferDma)
            sqe.dptr.prp.prp1 = bp.readBufferDma;
        } else {
          // LBA read
          sqe.opcode = 0x02;
          const uint64_t slba = (uint64_t)io.baseLba +
                                (uint64_t)sq_tail * (uint64_t)io.lbasPerIo;
          nvme_ep::sqeSetup(&sqe, slba, io.lbasPerIo);
          if (bp.readBufferDma)
            sqe.dptr.prp.prp1 = bp.readBufferDma;
        }
        sq_cpu[sq_tail % qsize] = sqe;
        __sync_synchronize(); // CPU fence before ring command
        sq_tail++;

        // Write ring command from CPU — CPU store goes to guest RAM that kmod
        // reads.
        genPciMmioBridgeCmd(db.shadowBufferVirt, (uint16_t)db.nvmeTargetBdf, 0,
                            db.doorbellOffset, (uint64_t)sq_tail,
                            PCI_MMIO_BRIDGE_CMD_WRITE, 4);
        __sync_synchronize();

        // CPU polls CQ until kmod-relayed NVMe CQE arrives (max 10s).
        bool got_cqe = false;
        for (int w = 0; w < 10000; w++) {
          usleep(1000); // 1ms
          if ((cq_cpu[cq_head % qsize].status & 0x1u) == expected_phase) {
            got_cqe = true;
            break;
          }
        }
        if (!got_cqe) {
          ROCXIO_LOG_ERROR("CQE timeout on op %d (10s)\n", op);
          return hipErrorUnknown;
        }
        // Clear the consumed CQE slot to avoid stale phase bits on next run.
        cq_cpu[cq_head % qsize].status = 0;
        cq_head++;
        if (cq_head % qsize == 0)
          expected_phase ^= 1;

        // CPU writes CQ head doorbell via kmod relay ring.
        genPciMmioBridgeCmd(db.shadowBufferVirt, (uint16_t)db.nvmeTargetBdf, 0,
                            db.doorbellOffset + nvme_ep::doorBellStride,
                            (uint64_t)cq_head, PCI_MMIO_BRIDGE_CMD_WRITE, 4);
        __sync_synchronize();
      }
      return hipSuccess;
    }();
    launchedLanes = 1;
    // One-shot path complete.  Clean up relay and return directly — no
    // normal kernel launch, sync, or verify needed.
    stopKmodNvmeRelay();
    if (nvmeConfig->doorbellParams.usePciMmioBridge && shadow_virt) {
      writeBridgeOverrideGpa(nvmeConfig->doorbellParams.mmioBridgeBdf, 0);
      free(shadow_virt); // posix_memalign, not hipHostMalloc
      shadow_virt = nullptr;
    }
    for (size_t qi = 0; qi < numLanes; qi++) {
      freeGpuAccessibleBuffer(&readBufs[qi]);
      freeGpuAccessibleBuffer(&writeBufs[qi]);
    }
    return result;
  }

  for (size_t q = 0; q < numLanes; q++) {
    const uint16_t qid = lanes[q].queueId;

    ROCXIO_LOG_INFO("Launching kernel for %s queue %u "
                    "(stream %p)\n",
                    nvmeConfig->targets[lanes[q].target].controller.c_str(),
                    qid, (void*)streams[q]);

    (void)xio::clearHipLaunchError("nvme-ep", "gpuKernel", qid);

    if (nvmeConfig->ioParams.oneShot) {
      /* One-shot mode: write N SQEs, ring SQ doorbell, pause, ring CQ doorbell,
       * exit.  Use hipDeviceSynchronize() after; check SMART for completions.
       */
      const nvmeIoParams& io = targetIoParams[lanes[q].target];
      const uint32_t N = (io.readIo > 0) ? (uint32_t)io.readIo
                                         : (uint32_t)io.writeIo;
      volatile nvme_ep::sqeType* sq_base =
        reinterpret_cast<volatile nvme_ep::sqeType*>(
          pendingKernelConfig[q].submissionQueue);
      fprintf(stderr,
              "one-shot launch: N=%u nsid=%u lbasPerIo=%u "
              "readBufferDma=0x%llx baseLba=%llu\n",
              N, io.nsid, io.lbasPerIo,
              (unsigned long long)pendingBufParams[q].readBufferDma,
              (unsigned long long)io.baseLba);
      fprintf(stderr,
              "  sq_base=%p queueSize=%u "
              "sq_base[0] before launch: opc=0x%02x nsid=%u\n",
              (void*)sq_base, io.queueSize,
              ((nvme_ep::sqeType*)sq_base)[0].opcode,
              ((nvme_ep::sqeType*)sq_base)[0].nsid);
      hipLaunchKernelGGL(nvme_ep::gpuKernelOneShot, dim3(1), dim3(1), 0,
                         streams[q], io, pendingDoorbell[q],
                         pendingBufParams[q], sq_base, (uint32_t)io.queueSize,
                         N);
    } else {
      ROCXIO_LOG_DEBUG("gpuKernel ptrs q%u: sq=%p cq=%p start=%p end=%p "
                       "timing=%p substep=%p stop=%p bar0=%p shadow=%p "
                       "relay=%p/%p/%p rd=%p wr=%p rdPages=%p wrPages=%p "
                       "prpPool=%p prpDmas=%p kvKeys=%p\n",
                       qid, (void*)pendingKernelConfig[q].submissionQueue,
                       (void*)pendingKernelConfig[q].completionQueue,
                       (void*)pendingKernelConfig[q].startTimes,
                       (void*)pendingKernelConfig[q].endTimes,
                       (void*)pendingKernelConfig[q].timingStats,
                       (void*)pendingKernelConfig[q].substepStats,
                       (void*)pendingKernelConfig[q].stopRequested,
                       pendingDoorbell[q].nvmeBar0Gpu,
                       pendingDoorbell[q].shadowBufferVirt,
                       (void*)pendingDoorbell[q].relayRing,
                       (void*)pendingDoorbell[q].relayHead,
                       (void*)pendingDoorbell[q].relayTail,
                       (void*)pendingBufParams[q].readBuffer,
                       (void*)pendingBufParams[q].writeBuffer,
                       (void*)pendingBufParams[q].readPagePhysAddrs,
                       (void*)pendingBufParams[q].writePagePhysAddrs,
                       (void*)pendingBufParams[q].prpListPool,
                       (void*)pendingBufParams[q].prpListPageDmas,
                       (void*)targetIoParams[lanes[q].target].kvKeysPacked);
      hipLaunchKernelGGL(nvme_ep::gpuKernel, dim3(1), dim3(kernelThreads),
                         dynShmemBytes, streams[q], pendingKernelConfig[q],
                         targetIoParams[lanes[q].target], pendingDoorbell[q],
                         pendingBufParams[q]);
    }

    hipError_t launchErr = xio::checkHipLaunchError("nvme-ep", "gpuKernel", qid,
                                                    1, kernelThreads,
                                                    dynShmemBytes, streams[q]);
    if (launchErr != hipSuccess) {
      result = launchErr;
      goto cleanup;
    }
    launchedLanes = q + 1;
  }

  ROCXIO_LOG_INFO("%zu kernel%s launched across %zu controller%s.\n", numLanes,
                  numLanes > 1 ? "s" : "", numTargets,
                  numTargets > 1 ? "s" : "");

  // Start CPU relay threads for queues that use the pci-mmio-bridge relay.
  // Each thread drains the relayRing posted by the GPU kernel and writes the
  // doorbell to the bridge ring using CPU stores (immediately visible to QEMU).
  {
    std::vector<std::thread> relayThreads(numLanes);
    std::vector<std::atomic<bool>> relayStop(numLanes);
    for (size_t q = 0; q < numLanes; q++) {
      relayStop[q].store(false);
      if (!pendingDoorbell[q].relayRing)
        continue;
      auto* ring = pendingDoorbell[q].relayRing;
      auto* head = pendingDoorbell[q].relayHead;
      auto* tail = pendingDoorbell[q].relayTail;
      auto* sbuf = pendingDoorbell[q].shadowBufferVirt;
      uint32_t bdf = pendingDoorbell[q].nvmeTargetBdf;
      relayThreads[q] = std::thread([ring, head, tail, sbuf, bdf, &relayStop,
                                     q]() {
        while (!relayStop[q].load(std::memory_order_relaxed)) {
          uint32_t h = *head;
          uint32_t t = __atomic_load_n(tail, __ATOMIC_ACQUIRE);
          if (h == t) {
            sched_yield();
            continue;
          }
          uint32_t slot = h % NVME_RELAY_DEPTH;
          volatile nvme_ep::nvmePendingRelay* r = &ring[slot];
          // Wait for GPU to fill this slot
          while (__atomic_load_n((const uint32_t*)&r->ready,
                                 __ATOMIC_ACQUIRE) == 0u) {
            if (relayStop[q].load(std::memory_order_relaxed))
              return;
            sched_yield();
          }
          // CPU store to bridge ring — immediately reaches QEMU's
          // address_space_read
          genPciMmioBridgeCmd(sbuf, (uint16_t)bdf, 0, r->offset,
                              (uint64_t)r->value, PCI_MMIO_BRIDGE_CMD_WRITE, 4);
          // Acknowledge: clear ready so GPU can reuse the slot
          __atomic_store_n((uint32_t*)&r->ready, 0u, __ATOMIC_RELEASE);
          *head = h + 1u;
        }
      });
    }

    // Wait for all GPU kernels to complete, then stop relay threads.
    for (size_t q = 0; q < numLanes; q++) {
      result = xio::syncHipKernel("nvme-ep", "gpuKernel", lanes[q].queueId,
                                  streams[q]);
      relayStop[q].store(true, std::memory_order_relaxed);
      if (relayThreads[q].joinable())
        relayThreads[q].join();
      if (result != hipSuccess)
        goto cleanup;

      if (nvmeConfig->ioParams.oneShot) {
        /* Print SQE contents so we can see what the GPU wrote */
        auto* sq = static_cast<nvme_ep::sqeType*>(
          pendingKernelConfig[q].submissionQueue);
        const nvmeIoParams& io2 = targetIoParams[lanes[q].target];
        const uint32_t N2 = (io2.readIo > 0) ? (uint32_t)io2.readIo
                                             : (uint32_t)io2.writeIo;
        fprintf(stderr, "one-shot SQ dump (N=%u):\n", N2);
        for (uint32_t i = 0; i < N2; i++) {
          const auto& s = sq[i % io2.queueSize];
          fprintf(stderr,
                  "  SQE[%u]: opc=0x%02x cid=%u nsid=%u "
                  "prp1=0x%llx cdw10=0x%x cdw12=0x%x\n",
                  i, s.opcode, s.command_id, s.nsid,
                  (unsigned long long)s.dptr.prp.prp1, s.cdw10, s.cdw12);
        }
        fprintf(stderr, "  doorbell addr (nvmeBar0Gpu): %p\n",
                pendingDoorbell[q].nvmeBar0Gpu);
        fprintf(stderr, "  doorbell offset: 0x%x\n",
                pendingDoorbell[q].doorbellOffset);
      }
    }
  }

  // ---- Verify read buffers ----
  // Only verify when the run included writes: the LFSR pattern is
  // seeded into the write buffer and DMA'd to disk.  Read-only runs
  // pull whatever data is already on disk at random LBAs, which
  // won't match the LFSR pattern and would always fail.
  //
  // Additionally, only verify the bytes actually DMA'd by reads
  // (effBatch * transfer_size), not the full bufferSize; bytes
  // beyond that region were never populated by NVMe and would
  // produce false mismatches.
  if (result == hipSuccess && nvmeConfig->verify &&
      (kvMode ? nvmeConfig->ioParams.kvOp == "retrieve"
              : (nvmeConfig->ioParams.readIo > 0 &&
                 nvmeConfig->ioParams.writeIo > 0))) {
    uint64_t xfer = kvMode ? (uint64_t)ioParams.kvValueLen
                           : (uint64_t)ioParams.lbasPerIo * ioParams.lbaSize;
    size_t verifyBytes = (size_t)(effBatch * xfer);
    if (verifyBytes > nvmeConfig->bufferParams.bufferSize)
      verifyBytes = nvmeConfig->bufferParams.bufferSize;

    for (size_t q = 0; q < numLanes; q++) {
      uint8_t* rbuf = readBufs[q].gpuPtr
                        ? static_cast<uint8_t*>(readBufs[q].gpuPtr)
                        : static_cast<uint8_t*>(readBufs[q].hostPtr);
      if (!rbuf)
        continue;
      uint8_t* host_rb = nullptr;
      if (readBufs[q].gpuPtr) {
        host_rb = static_cast<uint8_t*>(malloc(verifyBytes));
        if (host_rb)
          (void)hipMemcpy(host_rb, rbuf, verifyBytes, hipMemcpyDeviceToHost);
        rbuf = host_rb;
      }
      if (rbuf) {
        xio::DataPatternParams vp{
          rbuf, verifyBytes, 0, ioParams.lbaSize, ioParams.lfsrSeed, nullptr};
        if (xio::dataPattern(true, vp))
          config->verifyPass += static_cast<uint32_t>(
            nvmeConfig->ioParams.readIo);
        else
          config->verifyFail += static_cast<uint32_t>(
            nvmeConfig->ioParams.readIo);
      }
      free(host_rb);
    }
  }

  // ---- Per-controller summary ----
  // config->timingStats stays the global aggregate the tester reports; this
  // just breaks the completed-command count down per controller so a slow or
  // stalled drive in a multi-target run is visible.
  if (useLessTiming && numTargets > 1) {
    for (size_t t = 0; t < numTargets; t++) {
      unsigned long long tCompleted = 0;
      unsigned long long tSum = 0;
      for (size_t q = 0; q < numLanes; q++) {
        if (lanes[q].target != t || !perQueueStats[q])
          continue;
        tCompleted += perQueueStats[q]->count;
        tSum += perQueueStats[q]->sumDuration;
      }
      ROCXIO_LOG_INFO("%s: %u queue%s, %llu I/O completed, "
                      "mean %llu ns/op\n",
                      nvmeConfig->targets[t].controller.c_str(), numQueues,
                      numQueues > 1 ? "s" : "", tCompleted,
                      tCompleted ? tSum / tCompleted : 0ULL);
    }
  }

  // ---- Aggregate per-queue timing stats ----
  // A caller that asked for per-op timing supplied no aggregate. A single
  // lane hands its own stats over below; several lanes need one to fold into.
  // Either way the caller owns config->timingStats from here on.
  if (forcedLessTiming && numLanes > 1 && config->timingStats == nullptr) {
    XioTimingStats* agg = nullptr;
    if (xio::allocHostMemory(sizeof(XioTimingStats), (void**)&agg,
                             "NVMe timing stats",
                             XIO_HOST_MEM_MAPPED) == hipSuccess)
      config->timingStats = agg;
  }
  if (useLessTiming && numLanes > 1 && config->timingStats != nullptr) {
    XioTimingStats* agg = config->timingStats;
    agg->minDuration = ULLONG_MAX;
    agg->maxDuration = 0;
    agg->sumDuration = 0;
    agg->count = 0;
    for (size_t q = 0; q < numLanes; q++) {
      if (!perQueueStats[q])
        continue;
      if (perQueueStats[q]->minDuration < agg->minDuration) {
        agg->minDuration = perQueueStats[q]->minDuration;
      }
      if (perQueueStats[q]->maxDuration > agg->maxDuration) {
        agg->maxDuration = perQueueStats[q]->maxDuration;
      }
      agg->sumDuration += perQueueStats[q]->sumDuration;
      agg->count += perQueueStats[q]->count;
    }
    ROCXIO_LOG_INFO("Aggregated timing across %zu lanes: "
                    "%llu ops\n",
                    numLanes, (unsigned long long)agg->count);
  } else if (useLessTiming && numLanes == 1 && config->timingStats != nullptr &&
             perQueueStats[0] != nullptr) {
    *config->timingStats = *perQueueStats[0];
  } else if (useLessTiming && numLanes == 1 && config->timingStats == nullptr &&
             perQueueStats[0] != nullptr) {
    config->timingStats = perQueueStats[0];
    perQueueStats[0] = nullptr;
  }

  // ---- Sanity check: did the drive actually complete the requested I/O? ----
  // The device-side loop stops on the first bad CQE and unwinds without any
  // host-visible error, so a run that submitted nothing (or stopped after one
  // batch) used to be indistinguishable from success. Every less-timing run
  // counts CQEs per queue, whether the caller asked for less-timing or it was
  // forced; the full-timing path records into endTimes instead and leaves
  // count at zero. The serial KV kernels do not count, so a KV run is checked
  // only when its batch forced less-timing. A run the caller stopped is short
  // by design.
  if (result == hipSuccess &&
      (forcedLessTiming || (useLessTiming && !kvMode)) &&
      !(config->stopRequested != nullptr && *config->stopRequested) &&
      !nvmeConfig->ioParams.infiniteMode) {
    unsigned long long expected = static_cast<unsigned long long>(numLanes) *
                                  static_cast<unsigned long long>(
                                    nvmeConfig->ioParams.readIo +
                                    nvmeConfig->ioParams.writeIo);
    unsigned long long completed = 0;
    for (size_t q = 0; q < numLanes; q++) {
      if (perQueueStats[q])
        completed += perQueueStats[q]->count;
    }
    // A single lane with no caller-supplied stats hands its per-queue stats
    // to config->timingStats above, leaving perQueueStats[0] null.
    if (numLanes == 1 && perQueueStats[0] == nullptr &&
        config->timingStats != nullptr)
      completed = config->timingStats->count;
    if (expected > 0 && completed < expected) {
      ROCXIO_LOG_ERROR("Only %llu of %llu requested I/Os completed "
                       "(memory mode %u). The run did not do the work it "
                       "was asked to do; treating as failure.\n",
                       completed, expected, config->memoryMode);
      result = hipErrorRuntimeOther;
    }
  }

cleanup:
  if (result != hipSuccess && launchedLanes > 0) {
    ROCXIO_LOG_WARN("nvme-ep: error after launching %zu lane kernel%s; "
                    "requesting stop before cleanup\n",
                    launchedLanes, launchedLanes > 1 ? "s" : "");
    if (config->stopRequested != nullptr) {
      *config->stopRequested = true;
    }
    for (size_t q = 0; q < launchedLanes; q++) {
      uint16_t qid = lanes[q].queueId;
      hipError_t sync_err = xio::syncHipKernel("nvme-ep", "gpuKernel", qid,
                                               streams[q]);
      if (sync_err != hipSuccess) {
        ROCXIO_LOG_WARN("nvme-ep: kernel sync during error cleanup "
                        "failed for queue %u: %s (code: %d)\n",
                        qid, hipGetErrorString(sync_err), sync_err);
      }
    }
  }

  // The device-side KV key manifest (wavefront KV only). Every kernel that
  // read it has been synchronised by now, on either path here.
  if (kvKeysDev != nullptr) {
    (void)hipFree(kvKeysDev);
    kvKeysDev = nullptr;
  }

  // ---- Cleanup: delete successfully created NVMe queues ----
  // Every target is attempted even if an earlier one fails: a controller left
  // with queues deleted from the kernel driver but not recreated is how this
  // takes a host down.
  for (size_t t = 0; t < numTargets; t++) {
    nvme_ep::NvmeTarget& target = nvmeConfig->targets[t];
    if (!target.queuesCreated || target.queueIds.empty())
      continue;
    ROCXIO_LOG_INFO("\nCleaning up %zu NVMe queue%s on %s...\n",
                    target.queueIds.size(),
                    target.queueIds.size() > 1 ? "s" : "",
                    target.controller.c_str());
    int cleanup_fd = openDeviceWithRetry(target.controller.c_str(), O_RDWR,
                                         "NVMe device", 3, 50);
    if (cleanup_fd >= 0) {
      for (size_t q = 0; q < target.queueIds.size(); q++) {
        deleteQueue(cleanup_fd, target.queueIds[q]);
      }
      close(cleanup_fd);
      target.queuesCreated = false;
    } else {
      ROCXIO_LOG_WARN("Could not reopen %s "
                      "for queue cleanup: %s\n",
                      target.controller.c_str(), strerror(errno));
    }
  }
  {
    bool anyLeft = false;
    for (size_t t = 0; t < numTargets; t++)
      anyLeft = anyLeft || nvmeConfig->targets[t].queuesCreated;
    nvmeConfig->queuesCreated = anyLeft;
  }

  // ---- Restart each isolated hctx now that the NVMe queues
  // ---- have been deleted (or the run aborted before the
  // ---- queues were created). The kernel module's fd-close
  // ---- auto-restart is a belt-and-braces fallback.
  if (quiesce_kmod_fd >= 0) {
    for (const auto& entry : quiesced_qids) {
      int uret = xioUnquiesceNvmeNamespace(quiesce_kmod_fd, entry.first.c_str(),
                                           entry.second);
      if (uret != 0 && uret != -ENOTTY) {
        ROCXIO_LOG_WARN("Failed to restart namespace %s qid %u (%s); "
                        "the kernel module will auto-restart on fd "
                        "close.\n",
                        entry.first.c_str(), entry.second, strerror(-uret));
      }
    }
    quiesced_qids.clear();
    close(quiesce_kmod_fd);
    quiesce_kmod_fd = -1;
  }

  // Free per-lane PRP list pools
  for (size_t q = 0; q < numLanes; q++) {
    if (prpPools[q].pageDmas) {
      (void)hipHostFree(prpPools[q].pageDmas);
    }
    if (prpPools[q].ptr) {
      if (prpPools[q].hipAllocated)
        (void)hipHostFree(prpPools[q].ptr);
      else
        free(prpPools[q].ptr);
    }
  }

  // Free per-lane data buffers
  for (size_t q = 0; q < numLanes; q++) {
    freeGpuAccessibleBuffer(&readBufs[q]);
    freeGpuAccessibleBuffer(&writeBufs[q]);
  }

  // Destroy non-default HIP streams
  for (size_t q = 0; q < numLanes; q++) {
    if (streams[q] != nullptr) {
      (void)hipStreamDestroy(streams[q]);
    }
  }

  for (size_t q = 0; q < numLanes; q++) {
    if (perQueueStats[q] != nullptr)
      xio::freeHostMemory(perQueueStats[q], XIO_HOST_MEM_MAPPED);
  }

  if (is_rocjitsu_shadow && shadow_virt) {
    /* Zero the ring so QEMU sees producer_idx=0, then clear the override. */
    auto* meta = static_cast<volatile struct pci_mmio_bridge_ring_meta*>(
      shadow_virt);
    meta->producer_idx = 0;
    meta->consumer_idx = 0;
    stopKmodNvmeRelay();
    writeBridgeOverrideGpa(nvmeConfig->doorbellParams.mmioBridgeBdf, 0);
    /* hipHostMalloc — no munmap, no munlock needed */
    hipHostFree(shadow_virt);
    shadow_virt = nullptr;
  }

  return result;
}

// Host helper function
__host__ int queryLbaSize(const char* nvme_device, uint32_t nsid,
                          unsigned* lba_size) {
  int nvme_fd = -1;
  int ret = 0;
  struct nvme_passthru_cmd cmd;
  struct nvme_id_ns* id_ns = nullptr;

  if (!nvme_device || !lba_size) {
    return -EINVAL;
  }

  NvmeDevicePath nvme_path;
  ret = xio::resolveNvmeDevicePath(nvme_device, nsid, &nvme_path);
  if (ret != 0)
    return ret;

  {
    hipError_t herr = xio::allocHostMemory(nvme_ep::nvmeAdminRespSize,
                                           (void**)&id_ns, "Identify Namespace",
                                           XIO_HOST_MEM_PLAIN);
    if (herr != hipSuccess || !id_ns)
      return -ENOMEM;
  }

  nvme_fd = openDeviceWithRetry(nvme_path.controllerPath.c_str(), O_RDONLY,
                                "NVMe device", 5, 100);
  if (nvme_fd < 0) {
    ret = -errno;
    goto cleanup;
  }

  // Retry Identify Namespace on status errors and invalid response
  // data (e.g. lbads=0 from transient post-teardown controller state).
  for (int attempt = 0; attempt < 5; attempt++) {
    memset(&cmd, 0, sizeof(cmd));
    cmd.opcode = nvme_admin_identify;
    cmd.nsid = nsid;
    cmd.cdw10 = 0; // CNS=0 (Identify Namespace)
    cmd.addr = reinterpret_cast<uint64_t>(id_ns);
    cmd.data_len = nvme_ep::nvmeAdminRespSize;
    cmd.timeout_ms = 0;

    ret = ioctlEintrSafe(nvme_fd, NVME_IOCTL_ADMIN_CMD, &cmd);
    if (ret < 0) {
      ROCXIO_LOG_INFO("Failed to identify namespace: %s\n", strerror(errno));
      ret = -errno;
      goto cleanup;
    }

    if (cmd.result & 0xFFFE) {
      uint16_t status = (cmd.result >> 1) & 0xFF;
      if (attempt < 4) {
        int delay_ms = 100 * (1 << attempt);
        ROCXIO_LOG_INFO("Identify Namespace returned status "
                        "0x%02x, retrying in %d ms "
                        "(attempt %d/5)...\n",
                        status, delay_ms, attempt + 1);
        usleep(delay_ms * 1000);
        memset(id_ns, 0, nvme_ep::nvmeAdminRespSize);
        continue;
      }
      ROCXIO_LOG_INFO("Identify Namespace failed with status "
                      "0x%02x after 5 attempts\n",
                      status);
      ret = -EIO;
      goto cleanup;
    }

    // Command succeeded -- validate response data
    uint8_t flbas = id_ns->flbas;
    uint8_t lba_format_idx = flbas & 0x0F;

    if (lba_format_idx > id_ns->nlbaf) {
      if (attempt < 4) {
        int delay_ms = 100 * (1 << attempt);
        ROCXIO_LOG_INFO("Invalid LBA format index %u "
                        "(max %u), retrying in %d ms "
                        "(attempt %d/5)...\n",
                        lba_format_idx, id_ns->nlbaf, delay_ms, attempt + 1);
        usleep(delay_ms * 1000);
        memset(id_ns, 0, nvme_ep::nvmeAdminRespSize);
        continue;
      }
      ROCXIO_LOG_INFO("Invalid LBA format index %u "
                      "(max supported: %u) after "
                      "5 attempts\n",
                      lba_format_idx, id_ns->nlbaf);
      ret = -EINVAL;
      goto cleanup;
    }

    uint8_t lbads = id_ns->lbaf[lba_format_idx].ds;

    // NVMe spec mandates lbads >= 9 (512-byte minimum)
    if (lbads < 9) {
      if (attempt < 4) {
        int delay_ms = 100 * (1 << attempt);
        ROCXIO_LOG_INFO("Identify Namespace returned "
                        "lbads=%u (expected >= 9), "
                        "retrying in %d ms "
                        "(attempt %d/5)...\n",
                        lbads, delay_ms, attempt + 1);
        usleep(delay_ms * 1000);
        memset(id_ns, 0, nvme_ep::nvmeAdminRespSize);
        continue;
      }
      ROCXIO_LOG_INFO("Identify Namespace returned invalid "
                      "lbads=%u after 5 attempts\n",
                      lbads);
      ret = -EIO;
      goto cleanup;
    }

    *lba_size = 1U << lbads;
    ROCXIO_LOG_INFO("Selected LBA size: %u bytes (lbads=%u)\n", *lba_size,
                    lbads);
    ret = 0;
    goto cleanup;
  }

  ret = -EIO;

cleanup:
  if (nvme_fd >= 0) {
    close(nvme_fd);
  }
  if (id_ns) {
    xio::freeHostMemory(id_ns, XIO_HOST_MEM_PLAIN);
  }
  return ret;
}

__host__ int queryNamespaceCapacity(const char* nvme_device, uint32_t nsid,
                                    uint64_t* capacity_lbas) {
  int nvme_fd = -1;
  int ret = 0;
  struct nvme_passthru_cmd cmd;
  struct nvme_id_ns* id_ns = nullptr;

  if (!nvme_device || !capacity_lbas) {
    return -EINVAL;
  }

  NvmeDevicePath nvme_path;
  ret = xio::resolveNvmeDevicePath(nvme_device, nsid, &nvme_path);
  if (ret != 0)
    return ret;

  {
    hipError_t herr = xio::allocHostMemory(nvme_ep::nvmeAdminRespSize,
                                           (void**)&id_ns,
                                           "Identify Namespace capacity",
                                           XIO_HOST_MEM_PLAIN);
    if (herr != hipSuccess || !id_ns)
      return -ENOMEM;
  }

  nvme_fd = openDeviceWithRetry(nvme_path.controllerPath.c_str(), O_RDONLY,
                                "NVMe device", 5, 100);
  if (nvme_fd < 0) {
    ret = -errno;
    goto cleanup;
  }

  // Retry Identify Namespace on status errors and invalid response
  // data (nsze=0 from transient post-teardown controller state).
  for (int attempt = 0; attempt < 5; attempt++) {
    memset(&cmd, 0, sizeof(cmd));
    cmd.opcode = nvme_admin_identify;
    cmd.nsid = nsid;
    cmd.cdw10 = 0; // CNS=0 (Identify Namespace)
    cmd.addr = reinterpret_cast<uint64_t>(id_ns);
    cmd.data_len = nvme_ep::nvmeAdminRespSize;
    cmd.timeout_ms = 0;

    ret = ioctlEintrSafe(nvme_fd, NVME_IOCTL_ADMIN_CMD, &cmd);
    if (ret < 0) {
      ROCXIO_LOG_INFO("Failed to identify namespace: %s\n", strerror(errno));
      ret = -errno;
      goto cleanup;
    }

    if (cmd.result & 0xFFFE) {
      uint16_t status = (cmd.result >> 1) & 0xFF;
      if (attempt < 4) {
        int delay_ms = 100 * (1 << attempt);
        ROCXIO_LOG_INFO("Identify Namespace returned status "
                        "0x%02x, retrying in %d ms "
                        "(attempt %d/5)...\n",
                        status, delay_ms, attempt + 1);
        usleep(delay_ms * 1000);
        memset(id_ns, 0, nvme_ep::nvmeAdminRespSize);
        continue;
      }
      ROCXIO_LOG_INFO("Identify Namespace failed with status "
                      "0x%02x after 5 attempts\n",
                      status);
      ret = -EIO;
      goto cleanup;
    }

    // Command succeeded -- validate response data
    if (id_ns->nsze == 0) {
      if (attempt < 4) {
        int delay_ms = 100 * (1 << attempt);
        ROCXIO_LOG_INFO("Identify Namespace returned "
                        "nsze=0, retrying in %d ms "
                        "(attempt %d/5)...\n",
                        delay_ms, attempt + 1);
        usleep(delay_ms * 1000);
        memset(id_ns, 0, nvme_ep::nvmeAdminRespSize);
        continue;
      }
      ROCXIO_LOG_INFO("Identify Namespace returned "
                      "nsze=0 after 5 attempts\n");
      ret = -EIO;
      goto cleanup;
    }

    *capacity_lbas = id_ns->nsze;
    ROCXIO_LOG_INFO("Namespace capacity: %llu LBAs\n",
                    (unsigned long long)*capacity_lbas);
    ret = 0;
    goto cleanup;
  }

  ret = -EIO;

cleanup:
  if (nvme_fd >= 0) {
    close(nvme_fd);
  }
  if (id_ns) {
    xio::freeHostMemory(id_ns, XIO_HOST_MEM_PLAIN);
  }
  return ret;
}

__host__ int checkRootfs(const char* nvme_device) {
  NvmeDevicePath nvme_path;
  int resolve_ret = xio::resolveNvmeDevicePath(nvme_device, 1, &nvme_path);
  if (resolve_ret != 0) {
    ROCXIO_LOG_WARN("Failed to resolve NVMe path %s for rootfs check: %s\n",
                    nvme_device, strerror(-resolve_ret));
    return 0;
  }

  char ns_real[PATH_MAX] = {};
  const char* ns_device = nvme_path.namespacePath.c_str();
  const char* ns_compare = ns_device;
  if (realpath(ns_device, ns_real) != nullptr)
    ns_compare = ns_real;

  // Check /proc/mounts for root mount
  FILE* f = fopen("/proc/mounts", "r");
  if (!f) {
    ROCXIO_LOG_WARN("Failed to open /proc/mounts\n");
    return 0;
  }

  char line[512];
  bool is_rootfs = false;
  while (fgets(line, sizeof(line), f)) {
    // Format: device mount_point filesystem ...
    char device[256], mount_point[256];
    if (sscanf(line, "%255s %255s", device, mount_point) == 2) {
      if (strcmp(mount_point, "/") == 0) {
        // Check if this device matches our NVMe device
        if (strstr(device, ns_device) != nullptr ||
            strstr(device, ns_compare) != nullptr ||
            strstr(device, nvme_path.controllerPath.c_str()) != nullptr) {
          is_rootfs = true;
          break;
        }
      }
    }
  }
  fclose(f);

  if (is_rootfs) {
    ROCXIO_LOG_ERROR("NVMe device %s appears to be the root filesystem!\n",
                     ns_device);
    ROCXIO_LOG_ERROR("This operation will NOT proceed on rootfs to prevent "
                     "data corruption.\n");
    ROCXIO_LOG_ERROR("Please specify a different NVMe device.\n");
    return -1;
  }

  return 0;
}

__host__ int readSmartLog(const char* nvme_device,
                          struct nvme_smart_log* smart_log) {
  int nvme_fd = -1;
  NvmeDevicePath nvme_path;
  int resolve_ret = xio::resolveNvmeDevicePath(nvme_device, 1, &nvme_path);
  if (resolve_ret != 0)
    return resolve_ret;

  // Open NVMe device with retry (device may be temporarily busy)
  nvme_fd = openDeviceWithRetry(nvme_path.controllerPath.c_str(), O_RDONLY,
                                "NVMe device", 5, 100);
  if (nvme_fd < 0) {
    return -errno;
  }

  uint8_t* buffer = nullptr;
  {
    hipError_t herr = xio::allocHostMemory(nvme_ep::nvmeLogPageSize,
                                           (void**)&buffer, "SMART log buffer",
                                           XIO_HOST_MEM_PLAIN);
    if (herr != hipSuccess || !buffer) {
      ROCXIO_LOG_INFO("Failed to allocate SMART log buffer\n");
      close(nvme_fd);
      return -ENOMEM;
    }
  }

  // Use NVME_IOCTL_ADMIN64_CMD with nvme_passthru_cmd64
  struct nvme_passthru_cmd64 cmd;
  memset(&cmd, 0, sizeof(cmd));
  cmd.opcode = nvme_admin_get_log_page;
  cmd.nsid = 0xFFFFFFFF;
  cmd.cdw10 = (((nvme_ep::nvmeLogPageSize / 4) - 1) << 16) | 0x02;
  cmd.cdw11 = 0x00000000;
  cmd.cdw12 = 0x00000000;
  cmd.addr = reinterpret_cast<uint64_t>(buffer);
  cmd.data_len = nvme_ep::nvmeLogPageSize;
  cmd.timeout_ms = 0;

  int ret = ioctlEintrSafe(nvme_fd, NVME_IOCTL_ADMIN64_CMD, &cmd);
  if (ret < 0) {
    ROCXIO_LOG_INFO("Failed to read SMART log: %s\n", strerror(errno));
    xio::freeHostMemory(buffer, XIO_HOST_MEM_PLAIN);
    close(nvme_fd);
    return -errno;
  }

  // Check completion status
  if (cmd.result & 0xFFFE) {
    uint16_t status = (cmd.result >> 1) & 0xFF;
    ROCXIO_LOG_INFO("SMART log read failed with status 0x%02x\n", status);
    xio::freeHostMemory(buffer, XIO_HOST_MEM_PLAIN);
    close(nvme_fd);
    return -EIO;
  }

  memcpy(smart_log, buffer, nvme_ep::nvmeLogPageSize);

  xio::freeHostMemory(buffer, XIO_HOST_MEM_PLAIN);
  close(nvme_fd);
  return 0;
}

__host__ int queryMaxQueueId(const char* nvme_device, uint16_t* max_queue_id) {
  if (!nvme_device || !max_queue_id) {
    return -EINVAL;
  }

  NvmeDevicePath nvme_path;
  int resolve_ret = xio::resolveNvmeDevicePath(nvme_device, 1, &nvme_path);
  if (resolve_ret != 0)
    return resolve_ret;

  // Build sysfs path: /sys/class/nvme/nvme1/queue_count
  char sysfs_path[256];
  snprintf(sysfs_path, sizeof(sysfs_path), "/sys/class/nvme/%s/queue_count",
           nvme_path.controllerName.c_str());

  FILE* f = fopen(sysfs_path, "r");
  if (!f) {
    ROCXIO_LOG_ERROR("Failed to open %s: %s\n"
                     "Cannot determine maximum queue ID. Please specify "
                     "--queue-id manually.\n",
                     sysfs_path, strerror(errno));
    return -errno;
  }

  unsigned int queue_count = 0;
  if (fscanf(f, "%u", &queue_count) != 1) {
    ROCXIO_LOG_ERROR("Failed to parse queue count from %s\n"
                     "Cannot determine maximum queue ID. Please specify "
                     "--queue-id manually.\n",
                     sysfs_path);
    fclose(f);
    return -EIO;
  }
  fclose(f);

  if (queue_count == 0) {
    ROCXIO_LOG_ERROR("Queue count is 0 in %s\n"
                     "Cannot determine maximum queue ID. Please specify "
                     "--queue-id manually.\n",
                     sysfs_path);
    return -EINVAL;
  }

  // queue_count includes 1 admin queue (QID 0) + N I/O queues (QID 1-N)
  // So the last I/O queue ID is queue_count - 1
  // But we need at least 1 I/O queue, so queue_count must be >= 2
  if (queue_count < 2) {
    ROCXIO_LOG_ERROR("Only %u queue(s) available (need at least 2: 1 admin + 1 "
                     "I/O)\n"
                     "Cannot use any I/O queues. Please check device "
                     "configuration.\n",
                     queue_count);
    return -EINVAL;
  }

  *max_queue_id = static_cast<uint16_t>(queue_count - 1);
  ROCXIO_LOG_INFO(
    "Detected %u total queues (1 admin + %u I/O). Using last I/O queue "
    "ID: %u\n",
    queue_count, queue_count - 1, *max_queue_id);

  return 0;
}

__host__ int deleteQueue(int nvme_fd, uint16_t queue_id) {
  struct nvme_passthru_cmd cmd;
  int ret = 0;
  bool controller_reset_detected = false;

  if (nvme_fd < 0) {
    return -EINVAL;
  }

  // Delete SQ before CQ (NVMe spec: CQ cannot be deleted while its SQ
  // exists). Errors are ignored since the queue may not exist.
  // DELETE_SQ may block on pending commands or a non-existent QID.
  ROCXIO_LOG_INFO(
    "Sending DELETE_SQ command for queue_id=%u (this may take time if "
    "queue has pending commands or doesn't exist)...\n",
    queue_id);
  memset(&cmd, 0, sizeof(cmd));
  cmd.opcode = nvme_admin_delete_sq;
  cmd.nsid = 0;           // Admin commands use NSID 0
  cmd.cdw10 = queue_id;   // QID
  cmd.data_len = 0;       // No data transfer for DELETE_SQ
  cmd.timeout_ms = 30000; // 30 second timeout (DELETE_SQ can take time)

  ret = ioctlEintrSafe(nvme_fd, NVME_IOCTL_ADMIN_CMD, &cmd);
  if (ret == 0) {
    ROCXIO_LOG_INFO("DELETE_SQ completed successfully.\n");
    // Check status code even if ioctl succeeded
    if (cmd.result & 0xFFFE) {
      uint16_t status_field = cmd.result & 0xFFFF;
      uint8_t sc = NVME_CQE_STATUS_SC(status_field);
      ROCXIO_LOG_INFO("Note: DELETE_SQ returned status code 0x%02x (queue may "
                      "not exist)\n",
                      sc);
    }
  } else {
    // ioctl failed - could be timeout or other error
    if (errno == ETIMEDOUT) {
      ROCXIO_LOG_WARN("DELETE_SQ timed out for queue_id=%u. This may "
                      "indicate the queue ID is invalid or the controller is "
                      "busy. The controller may have been reset.\n",
                      queue_id);
      controller_reset_detected = true;
    } else {
      ROCXIO_LOG_INFO("Note: DELETE_SQ failed (queue may not exist): %s "
                      "(errno=%d)\n",
                      strerror(errno), errno);
    }
  }

  // If controller was reset, wait for it to stabilize before proceeding
  if (controller_reset_detected) {
    ROCXIO_LOG_INFO(
      "Waiting 2 seconds for controller to stabilize after reset...\n");
    sleep(2);
  }

  // Delete Completion Queue (DELETE_CQ)
  ROCXIO_LOG_INFO("Sending DELETE_CQ command for queue_id=%u...\n", queue_id);
  memset(&cmd, 0, sizeof(cmd));
  cmd.opcode = nvme_admin_delete_cq;
  cmd.nsid = 0;           // Admin commands use NSID 0
  cmd.cdw10 = queue_id;   // QID
  cmd.data_len = 0;       // No data transfer for DELETE_CQ
  cmd.timeout_ms = 30000; // 30 second timeout

  ret = ioctlEintrSafe(nvme_fd, NVME_IOCTL_ADMIN_CMD, &cmd);
  if (ret == 0) {
    ROCXIO_LOG_INFO("DELETE_CQ completed successfully.\n");
  } else {
    ROCXIO_LOG_INFO("DELETE_CQ ioctl returned: %d\n", ret);
  }
  if (ret < 0) {
    // Ignore errors - queue may not exist
    ROCXIO_LOG_INFO("Note: DELETE_CQ failed (queue may not exist): %s\n",
                    strerror(errno));
  } else if (cmd.result & 0xFFFE) {
    // Check status code, but don't fail - queue may not exist
    uint16_t status_field = cmd.result & 0xFFFF;
    uint8_t sc = NVME_CQE_STATUS_SC(status_field);
    // Ignore errors - queue may not exist or may have already been deleted
    ROCXIO_LOG_INFO("Note: DELETE_CQ returned status code 0x%02x (queue may "
                    "not exist)\n",
                    sc);
  }

  return 0;
}

__host__ int createQueueCommands(int nvme_fd, uint16_t queue_id,
                                 uint16_t queue_size, void* sq_virt,
                                 void* cq_virt, bool sq_pc, bool cq_pc) {
  struct nvme_passthru_cmd cmd;
  int ret = 0;

  if (nvme_fd < 0 || !sq_virt || !cq_virt || queue_size == 0) {
    return -EINVAL;
  }

  // Create Completion Queue first (CREATE_CQ)
  memset(&cmd, 0, sizeof(cmd));
  cmd.opcode = nvme_admin_create_cq;
  cmd.nsid = 0;
  cmd.cdw10 = (queue_size - 1) << 16 | queue_id;
  cmd.cdw11 = cq_pc ? 0x00000001 : 0x00000000;
  cmd.addr = reinterpret_cast<uint64_t>(cq_virt);
  cmd.data_len = 0;

  ROCXIO_LOG_INFO("CREATE_CQ: queue_id=%u, queue_size=%u, "
                  "cdw10=0x%08x, PC=%d\n",
                  queue_id, queue_size, cmd.cdw10, cq_pc ? 1 : 0);

  ret = ioctlEintrSafe(nvme_fd, NVME_IOCTL_ADMIN_CMD, &cmd);
  // NVME_IOCTL_ADMIN_CMD returns 0 on NVMe success, a positive NVMe status
  // code when the controller rejects the command, and a negative errno for
  // system errors.  Only checking ret < 0 silently ignores controller
  // rejections (e.g. SPDK refusing the physical address in PRP1).
  if (ret != 0) {
    if (ret < 0) {
      if (errno == EACCES || errno == EPERM) {
        ROCXIO_LOG_ERROR("Failed to create completion queue: %s\n",
                         strerror(errno));
        ROCXIO_LOG_INFO("Note: CREATE_CQ IOCTL requires root permissions.\n");
        ROCXIO_LOG_ERROR("Please ensure you have CAP_SYS_ADMIN capability or "
                         "run with sudo.\n");
      } else {
        ROCXIO_LOG_ERROR("Failed to create completion queue: %s\n",
                         strerror(errno));
      }
      ROCXIO_LOG_ERROR("Cannot proceed - queue creation failed.\n");
      return -errno;
    }
    // ret > 0: NVMe status code from the controller
    uint8_t sc = (uint8_t)((ret >> 1) & 0xFF);
    uint8_t sct = (uint8_t)((ret >> 9) & 0x7);
    ROCXIO_LOG_ERROR("CREATE_CQ rejected by controller: NVMe status "
                     "0x%x (sc=0x%02x sct=0x%02x, queue_id=%u)\n",
                     ret, sc, sct, queue_id);
    ROCXIO_LOG_ERROR("Cannot proceed - queue creation failed.\n");
    return -EIO;
  }

  ROCXIO_LOG_INFO("Successfully created completion queue (queue_id=%u, "
                  "size=%u)\n",
                  queue_id, queue_size);

  // Re-zero completion queue after creation to clear any stale entries
  // This is especially important after a controller reset
  memset(cq_virt, 0, queue_size * NVME_EP_CQE_SIZE);
  ROCXIO_LOG_INFO("Re-zeroed completion queue to clear any stale entries.\n");

  // Small delay to allow controller to stabilize after CQ creation
  usleep(100000); // 100ms delay

  // Create Submission Queue (CREATE_SQ)
  memset(&cmd, 0, sizeof(cmd));
  cmd.opcode = nvme_admin_create_sq;
  cmd.nsid = 0;
  cmd.cdw10 = (queue_size - 1) << 16 | queue_id;
  cmd.cdw11 = (queue_id << 16) | (sq_pc ? 0x0001 : 0x0000);
  cmd.addr = reinterpret_cast<uint64_t>(sq_virt);
  cmd.data_len = 0;

  ROCXIO_LOG_INFO("CREATE_SQ: queue_id=%u, queue_size=%u, "
                  "cdw10=0x%08x, cdw11=0x%08x, PC=%d\n",
                  queue_id, queue_size, cmd.cdw10, cmd.cdw11, sq_pc ? 1 : 0);

  ret = ioctlEintrSafe(nvme_fd, NVME_IOCTL_ADMIN_CMD, &cmd);
  if (ret != 0) {
    if (ret < 0) {
      ROCXIO_LOG_ERROR("Failed to create submission queue: %s\n",
                       strerror(errno));
      ROCXIO_LOG_ERROR("Cannot proceed - queue creation failed.\n");
      return -errno;
    }
    uint8_t sc = (uint8_t)((ret >> 1) & 0xFF);
    uint8_t sct = (uint8_t)((ret >> 9) & 0x7);
    ROCXIO_LOG_ERROR("CREATE_SQ rejected by controller: NVMe status "
                     "0x%x (sc=0x%02x sct=0x%02x, queue_id=%u)\n",
                     ret, sc, sct, queue_id);
    ROCXIO_LOG_ERROR("Cannot proceed - queue creation failed.\n");
    return -EIO;
  }

  // Check completion status (DW0 command-specific result)
  if (cmd.result & 0xFFFE) {
    uint16_t status_field = cmd.result & 0xFFFF;
    uint8_t sc = NVME_CQE_STATUS_SC(status_field);
    uint8_t sct = NVME_CQE_STATUS_SCT(status_field);
    ROCXIO_LOG_ERROR("CREATE_SQ failed with status code 0x%02x (SCT=%u)\n", sc,
                     sct);
    if (sc == NVME_SC_INVALID_FIELD) {
      ROCXIO_LOG_ERROR("Invalid field in command (queue_id=%u, "
                       "queue_size=%u, CQID=%u)\n",
                       queue_id, queue_size, queue_id);
    } else if (sc == NVME_SC_CAP_EXCEEDED) {
      ROCXIO_LOG_ERROR("Queue size exceeds controller capabilities "
                       "(queue_size=%u)\n",
                       queue_size);
    }
    ROCXIO_LOG_ERROR("Cannot proceed - queue creation failed.\n");
    return -EIO;
  }

  ROCXIO_LOG_INFO("Successfully created submission queue (queue_id=%u, "
                  "size=%u)\n",
                  queue_id, queue_size);

  return 0;
}

static void freeQueueSetup(struct xioQueueSetup* s, bool is_device,
                           const char* name, size_t size = 0) {
  if (!s || !s->virt)
    return;
  if (s->prp_list) {
#ifndef __HIP_DEVICE_COMPILE__
    long page_sz = sysconf(_SC_PAGESIZE);
    if (page_sz > 0) {
      int rc = munlock(s->prp_list, static_cast<size_t>(page_sz));
      if (rc != 0) {
        ROCXIO_LOG_WARN("munlock failed for PRP list '%s': %s\n",
                        (name != nullptr) ? name : "unknown", strerror(errno));
      }
    } else {
      ROCXIO_LOG_WARN("failed to get page size for munlock of PRP list '%s'\n",
                      (name != nullptr) ? name : "unknown");
    }
#endif // __HIP_DEVICE_COMPILE__
    free(s->prp_list);
    s->prp_list = nullptr;
    s->prp_list_phys = 0;
  }
  if (s->uses_contig) {
    freeContigQueue(s, size, name);
  } else if (s->uses_coherent) {
    (void)hipHostFree(s->virt);
  } else {
    freeQueue(s->virt, is_device, name);
  }
  s->virt = nullptr;
  s->gpu = nullptr;
}

__host__ int createQueue(const char* nvme_device,
                         const char* kernel_module_device, uint16_t queue_id,
                         uint16_t queue_size, uint32_t nvme_bdf,
                         unsigned memory_mode, struct nvme_queue_info* info) {
  int kmod_fd = -1;
  int nvme_fd = -1;
  int ret = 0;
  struct xioQueueSetup sq_setup = {};
  struct xioQueueSetup cq_setup = {};
  bool sq_is_device = (memory_mode & XIO_MEM_MODE_SQ_DEVICE) != 0;
  bool cq_is_device = (memory_mode & XIO_MEM_MODE_CQ_DEVICE) != 0;

  if (!nvme_device || !kernel_module_device || !info)
    return -EINVAL;

  if (queue_size == 0 || (queue_size & (queue_size - 1)) != 0)
    return -EINVAL;

  const size_t sq_size_bytes = queue_size * NVME_EP_SQE_SIZE;
  const size_t cq_size_bytes = queue_size * NVME_EP_CQE_SIZE;

  memset(info, 0, sizeof(*info));
  info->sq_size = sq_size_bytes;
  info->cq_size = cq_size_bytes;

  kmod_fd = open(kernel_module_device, O_RDWR);
  if (kmod_fd < 0) {
    ROCXIO_LOG_INFO("Failed to open kernel module device "
                    "%s: %s\n",
                    kernel_module_device, strerror(errno));
    return -errno;
  }

  bool is_emulated = false;
  int detect_ret = detectEmulatedNvme(nvme_device, &is_emulated);
  if (detect_ret != 0) {
    ROCXIO_LOG_ERROR("Failed to detect NVMe type "
                     "for %s: %s.\n",
                     nvme_device, strerror(-detect_ret));
    close(kmod_fd);
    return -detect_ret;
  }
  ROCXIO_LOG_INFO("NVMe device %s detected as: %s.\n", nvme_device,
                  is_emulated ? "EMULATED" : "REAL");

  // For vfio-user SPDK NVMe (is_emulated=true, VID=0x4e58) the contig DMA
  // path (setupContigQueueForGpu -> dma_alloc_coherent + mmap) produces memory
  // whose GPU pointer does not share physical pages with the host virtual
  // address: the GPU writes SQEs to the wrong location and SPDK reads zeros.
  // exportRegVramBuf (the VRAM/DMA-BUF path) fails for this BDF class.
  // Instead, keep sq/cq in host memory (sq_is_device/cq_is_device remain
  // false) and bypass the contig path — hipHostMalloc-backed memory obtained
  // via setupQueueForGpu IS visible in pagemap and getPhysAddr() returns a
  // correct GPA that the kprobe can inject into SPDK's CREATE_SQ/CQ PRP1.

  nvme_fd = openDeviceWithRetry(nvme_device, O_RDWR, "NVMe device", 5, 100);
  if (nvme_fd < 0) {
    ROCXIO_LOG_ERROR("Failed to open NVMe device %s: %s.\n", nvme_device,
                     strerror(errno));
    close(kmod_fd);
    return -errno;
  }

  // Read CQR before allocation so we can choose the
  // right allocation path.
  bool cqr = false;
  {
    int cqr_ret = readNvmeCapCqr(nvme_bdf, &cqr);
    if (cqr_ret < 0) {
      ROCXIO_LOG_WARN("Could not read CQR, "
                      "assuming contiguous required "
                      "(PC=1).\n");
      cqr = true;
    }
  }

  // HIP allocators (hipMalloc, hipHostMalloc) always return
  // page-aligned memory, so size > NVME_PAGE_SIZE is sufficient
  // to determine multi-page spanning.
  bool sq_multi_page = !sq_is_device && sq_size_bytes > NVME_PAGE_SIZE;
  bool cq_multi_page = !cq_is_device && cq_size_bytes > NVME_PAGE_SIZE;

  // CQR=1 + multi-page: use contiguous DMA path.
  // Exception: emulated controllers (QEMU VID=0x1b36, SPDK vfio-user
  // VID=0x4e58) cannot use dma_alloc_coherent-backed memory for GPU queues
  // because the rocjitsu GPU emulator does not map that memory correctly via
  // hipHostGetDevicePointer -- writes from the GPU kernel go to the wrong
  // physical location, so SPDK reads zeros from the SQ.  Use setupQueueForGpu
  // instead, which takes a multi-page queue from a transparent huge page: that
  // is contiguous, as PC=1 below claims, and the GPU can write through it.
  if (cqr && sq_multi_page && !is_emulated) {
    ROCXIO_LOG_INFO("CQR=1: using contiguous DMA for "
                    "submission queue (%zu bytes)\n",
                    sq_size_bytes);
    ret = setupContigQueueForGpu(sq_size_bytes, nvme_bdf, "submission queue",
                                 &sq_setup);
    if (ret < 0) {
      size_t max_sq = NVME_PAGE_SIZE / NVME_EP_SQE_SIZE;
      ROCXIO_LOG_ERROR("Contiguous alloc failed for "
                       "SQ. Try --queue-length %zu or "
                       "smaller.\n",
                       max_sq);
      goto cleanup;
    }
  } else {
    ret = setupQueueForGpu(sq_size_bytes, sq_is_device, nvme_bdf,
                           kernel_module_device, is_emulated,
                           "submission queue", &sq_setup);
    if (ret < 0) {
      if (is_emulated && sq_multi_page) {
        size_t max_sq = NVME_PAGE_SIZE / NVME_EP_SQE_SIZE;
        ROCXIO_LOG_ERROR("No contiguous memory for the "
                         "SQ. Try --queue-length %zu or "
                         "smaller.\n",
                         max_sq);
      }
      goto cleanup;
    }
  }

  if (cqr && cq_multi_page && !is_emulated) {
    ROCXIO_LOG_INFO("CQR=1: using contiguous DMA for "
                    "completion queue (%zu bytes)\n",
                    cq_size_bytes);
    ret = setupContigQueueForGpu(cq_size_bytes, nvme_bdf, "completion queue",
                                 &cq_setup);
    if (ret < 0) {
      size_t max_cq = NVME_PAGE_SIZE / NVME_EP_CQE_SIZE;
      ROCXIO_LOG_ERROR("Contiguous alloc failed for "
                       "CQ. Try --queue-length %zu or "
                       "smaller.\n",
                       max_cq);
      freeQueueSetup(&sq_setup, sq_is_device, "submission queue",
                     sq_size_bytes);
      goto cleanup;
    }
  } else {
    ret = setupQueueForGpu(cq_size_bytes, cq_is_device, nvme_bdf,
                           kernel_module_device, is_emulated,
                           "completion queue", &cq_setup);
    if (ret < 0) {
      if (is_emulated && cq_multi_page) {
        size_t max_cq = NVME_PAGE_SIZE / NVME_EP_CQE_SIZE;
        ROCXIO_LOG_ERROR("No contiguous memory for the "
                         "CQ. Try --queue-length %zu or "
                         "smaller.\n",
                         max_cq);
      }
      freeQueueSetup(&sq_setup, sq_is_device, "submission queue",
                     sq_size_bytes);
      goto cleanup;
    }
  }

  // PC flags: contiguous allocs always use PC=1
  {
    bool sq_pc = cqr || !sq_multi_page;
    bool cq_pc = cqr || !cq_multi_page;

    ROCXIO_LOG_INFO("Queue PC flags: SQ PC=%d (%zu bytes, "
                    "%s%s), CQ PC=%d (%zu bytes, %s%s)\n",
                    sq_pc ? 1 : 0, sq_size_bytes,
                    sq_is_device ? "device" : "host",
                    sq_setup.uses_contig ? ", contig" : "", cq_pc ? 1 : 0,
                    cq_size_bytes, cq_is_device ? "device" : "host",
                    cq_setup.uses_contig ? ", contig" : "");

    // Build PRP lists for multi-page host queues
    // (only when CQR=0 allows non-contiguous)
    if (!cqr && sq_multi_page) {
      ret = buildQueuePrpList(&sq_setup, sq_size_bytes, sq_is_device,
                              "submission queue");
      if (ret < 0) {
        freeQueueSetup(&sq_setup, sq_is_device, "submission queue",
                       sq_size_bytes);
        freeQueueSetup(&cq_setup, cq_is_device, "completion queue",
                       cq_size_bytes);
        goto cleanup;
      }
    }
    if (!cqr && cq_multi_page) {
      ret = buildQueuePrpList(&cq_setup, cq_size_bytes, cq_is_device,
                              "completion queue");
      if (ret < 0) {
        freeQueueSetup(&sq_setup, sq_is_device, "submission queue",
                       sq_size_bytes);
        freeQueueSetup(&cq_setup, cq_is_device, "completion queue",
                       cq_size_bytes);
        goto cleanup;
      }
    }

    // The kprobe injects the registered address as PRP1. When a PRP list was
    // built the controller must be handed the list, not the queue base.
    uint64_t sq_prp1 = sq_setup.prp_list_phys ? sq_setup.prp_list_phys
                                              : sq_setup.phys;
    uint64_t cq_prp1 = cq_setup.prp_list_phys ? cq_setup.prp_list_phys
                                              : cq_setup.phys;

    ret = kmodRegQueue(kmod_fd, sq_setup.virt, sq_prp1, sq_size_bytes, 0,
                       nvme_bdf, sq_setup.prp2, "submission queue");
    if (ret < 0) {
      freeQueueSetup(&sq_setup, sq_is_device, "submission queue",
                     sq_size_bytes);
      freeQueueSetup(&cq_setup, cq_is_device, "completion queue",
                     cq_size_bytes);
      goto cleanup;
    }

    ret = kmodRegQueue(kmod_fd, cq_setup.virt, cq_prp1, cq_size_bytes, 1,
                       nvme_bdf, cq_setup.prp2, "completion queue");
    if (ret < 0) {
      freeQueueSetup(&sq_setup, sq_is_device, "submission queue",
                     sq_size_bytes);
      freeQueueSetup(&cq_setup, cq_is_device, "completion queue",
                     cq_size_bytes);
      goto cleanup;
    }

    ROCXIO_LOG_INFO("Deleting existing queues (queue_id=%u) "
                    "if they exist...\n",
                    queue_id);
    deleteQueue(nvme_fd, queue_id);
    ROCXIO_LOG_INFO("Queue deletion completed.\n");

    ROCXIO_LOG_INFO("Waiting 500ms before creating "
                    "queues...\n");
    usleep(500000);

    ROCXIO_LOG_INFO("Creating NVMe queues (queue_id=%u, "
                    "queue_size=%u)...\n",
                    queue_id, queue_size);
    ret = createQueueCommands(nvme_fd, queue_id, queue_size, sq_setup.virt,
                              cq_setup.virt, sq_pc, cq_pc);
    if (ret < 0) {
      freeQueueSetup(&sq_setup, sq_is_device, "submission queue",
                     sq_size_bytes);
      freeQueueSetup(&cq_setup, cq_is_device, "completion queue",
                     cq_size_bytes);
      goto cleanup;
    }
  }

  info->doorbell = 0;
  info->sq_virt = sq_setup.virt;
  info->cq_virt = cq_setup.virt;
  info->sq_gpu = sq_setup.gpu;
  info->cq_gpu = cq_setup.gpu;
  info->sq_phys = sq_setup.phys;
  info->cq_phys = cq_setup.phys;
  info->sq_dmabuf_fd = -1;
  info->cq_dmabuf_fd = -1;
  info->sq_prp_list = sq_setup.prp_list;
  info->cq_prp_list = cq_setup.prp_list;
  info->sq_contig_id = sq_setup.contig_id;
  info->cq_contig_id = cq_setup.contig_id;

  close(nvme_fd);
  close(kmod_fd);
  return 0;

cleanup:
  if (sq_setup.virt)
    freeQueueSetup(&sq_setup, sq_is_device, "submission queue", sq_size_bytes);
  if (cq_setup.virt)
    freeQueueSetup(&cq_setup, cq_is_device, "completion queue", cq_size_bytes);
  if (nvme_fd >= 0)
    close(nvme_fd);
  if (kmod_fd >= 0)
    close(kmod_fd);
  return ret;
}

// C-compatible cleanup function for signal handlers.
// Iterates over all queues that were created by run().
extern "C" __host__ int nvme_ep_cleanup_queues(void* endpointConfig) {
  if (!endpointConfig) {
    return -EINVAL;
  }

  nvme_ep::nvmeEpConfig* nvmeConfig = static_cast<nvme_ep::nvmeEpConfig*>(
    endpointConfig);

  if (!nvmeConfig->queuesCreated) {
    return 0;
  }

  // Delete queues on every target. A failure on one controller must not stop
  // the others: queues deleted from the kernel driver but never recreated are
  // what takes a host down.
  int ret = 0;
  bool anyLeft = false;

  auto deleteTargetQueues = [&](const char* controller,
                                const std::vector<uint16_t>& queueIds,
                                uint16_t fallbackQid) -> int {
    int fd = openDeviceWithRetry(controller, O_RDWR, "NVMe device", 3, 50);
    if (fd < 0) {
      ROCXIO_LOG_WARN("Failed to reopen %s for queue cleanup: %s\n", controller,
                      strerror(errno));
      return -errno;
    }
    int r = 0;
    if (!queueIds.empty()) {
      ROCXIO_LOG_INFO("\nSIGINT received: Deleting %zu NVMe queue%s on %s...\n",
                      queueIds.size(), queueIds.size() > 1 ? "s" : "",
                      controller);
      for (size_t q = 0; q < queueIds.size(); q++) {
        int one = deleteQueue(fd, queueIds[q]);
        if (one != 0)
          r = one;
      }
    } else {
      ROCXIO_LOG_INFO("\nSIGINT received: Deleting NVMe queue %u on %s...\n",
                      fallbackQid, controller);
      r = deleteQueue(fd, fallbackQid);
    }
    close(fd);
    return r;
  };

  if (!nvmeConfig->targets.empty()) {
    for (auto& target : nvmeConfig->targets) {
      if (!target.queuesCreated)
        continue;
      int r = deleteTargetQueues(target.controller.c_str(), target.queueIds,
                                 target.topQueueId);
      if (r != 0) {
        ret = r;
        anyLeft = true;
      } else {
        target.queuesCreated = false;
      }
    }
  } else {
    if (nvmeConfig->controller.empty()) {
      return -EINVAL;
    }
    ret = deleteTargetQueues(nvmeConfig->controller.c_str(),
                             nvmeConfig->queueIds, nvmeConfig->queueId);
    anyLeft = (ret != 0);
  }

  if (ret == 0) {
    ROCXIO_LOG_INFO("NVMe queues deleted successfully.\n");
  } else {
    ROCXIO_LOG_WARN("Failed to delete NVMe "
                    "queues: %s\n",
                    strerror(-ret));
  }
  nvmeConfig->queuesCreated = anyLeft;

#ifndef __HIP_DEVICE_COMPILE__
  {
    long page_sz = sysconf(_SC_PAGESIZE);
    auto cleanupQinfo = [&](nvme_queue_info* qi) {
      if (qi->sq_prp_list) {
        if (page_sz > 0)
          munlock(qi->sq_prp_list, static_cast<size_t>(page_sz));
        free(qi->sq_prp_list);
        qi->sq_prp_list = nullptr;
      }
      if (qi->cq_prp_list) {
        if (page_sz > 0)
          munlock(qi->cq_prp_list, static_cast<size_t>(page_sz));
        free(qi->cq_prp_list);
        qi->cq_prp_list = nullptr;
      }
      if (qi->sq_virt && qi->sq_contig_id) {
        struct xioQueueSetup sq_s = {};
        sq_s.virt = qi->sq_virt;
        sq_s.gpu = qi->sq_gpu;
        sq_s.phys = qi->sq_phys;
        sq_s.uses_contig = true;
        sq_s.contig_id = qi->sq_contig_id;
        freeContigQueue(&sq_s, qi->sq_size, "submission queue");
        qi->sq_virt = nullptr;
        qi->sq_gpu = nullptr;
        qi->sq_contig_id = 0;
      }
      if (qi->cq_virt && qi->cq_contig_id) {
        struct xioQueueSetup cq_s = {};
        cq_s.virt = qi->cq_virt;
        cq_s.gpu = qi->cq_gpu;
        cq_s.phys = qi->cq_phys;
        cq_s.uses_contig = true;
        cq_s.contig_id = qi->cq_contig_id;
        freeContigQueue(&cq_s, qi->cq_size, "completion queue");
        qi->cq_virt = nullptr;
        qi->cq_gpu = nullptr;
        qi->cq_contig_id = 0;
      }
      if (qi->sq_dmabuf_fd >= 0) {
        close(qi->sq_dmabuf_fd);
        qi->sq_dmabuf_fd = -1;
      }
      if (qi->cq_dmabuf_fd >= 0) {
        close(qi->cq_dmabuf_fd);
        qi->cq_dmabuf_fd = -1;
      }
    };

    // targets own the queue allocations; nvmeConfig->queueInfo/queueInfos are
    // non-owning mirrors of target 0, so free through targets when present.
    if (!nvmeConfig->targets.empty()) {
      for (auto& target : nvmeConfig->targets) {
        for (auto& qi : target.queueInfos) {
          cleanupQinfo(&qi);
        }
      }
    } else if (!nvmeConfig->queueInfos.empty()) {
      for (auto& qi : nvmeConfig->queueInfos) {
        cleanupQinfo(&qi);
      }
    } else {
      cleanupQinfo(&nvmeConfig->queueInfo);
    }
  }
#endif // __HIP_DEVICE_COMPILE__

  return ret;
}

} // namespace xio::nvme_ep

#endif // __HIP_DEVICE_COMPILE__
