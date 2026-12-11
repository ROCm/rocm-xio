/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

#ifndef NVME_EP_H
#define NVME_EP_H

#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

#include <hip/hip_runtime.h>

#include "xio-export.h"
#include "xio.h"
/*
 * NVMe Definitions for rocm-xio nvme-ep Endpoint
 */
#include "nvme-ep-generated.h"
#include "nvme-kv.h"

namespace xio::nvme_ep {

/**
 * Polling limits for completion queue operations
 */
/** @brief Maximum completion-queue polls before an NVMe timeout (GPU path). */
#define NVME_EP_MAX_POLLS 1000000000U
/** @brief Completion polls before issuing a GPU sleep backoff. */
#define NVME_EP_MAX_POLLS_BEFORE_BACKOFF 1000U

/**
 * Doorbell register constants
 */
constexpr uint32_t doorbellBase = 0x1000U; // Base offset in BAR0
constexpr uint32_t doorBellStride = 4U;    // Bytes per doorbell register

/**
 * NVMe Admin command response size
 */
constexpr size_t nvmeAdminRespSize = 4096U; // Size of NVMe Identify response
                                            // (bytes)

/**
 * NVMe log page size
 */
constexpr size_t nvmeLogPageSize = 512U; // Size of NVMe log pages (e.g., SMART
                                         // log)

/**
 * Type aliases for queue entries
 */
typedef struct nvme_sqe sqeType;
typedef struct nvme_cqe cqeType;

/**
 * NVMe I/O parameters for device function execution
 *
 * Contains all NVMe-specific I/O configuration parameters needed for
 * driveEndpoint execution. This POD struct can be safely passed to GPU
 * device code.
 */
struct nvmeIoParams {
  uint32_t lbaSize;       /**< Logical block size in bytes. */
  uint64_t baseLba;       /**< Starting LBA for I/O operations. */
  uint64_t lbaRangeLbas;  /**< LBA range limit; 0 means no limit. */
  bool useRandomAccess;   /**< true for random, false for sequential. */
  int readIo;             /**< Number of read operations. */
  int writeIo;            /**< Number of write operations. */
  uint32_t lfsrSeed;      /**< LFSR seed; 0 derives seed from LBA. */
  uint16_t queueSize;     /**< Queue depth in entries. */
  uint32_t nsid;          /**< NVMe namespace ID; must be nonzero. */
  uint32_t lbasPerIo;     /**< Number of LBAs per I/O operation. */
  bool infiniteMode;      /**< Run until stopRequested is set. */
  uint32_t batchSize;     /**< SQEs per doorbell; 1=serial, 0=all. */
  uint32_t wavefrontSize; /**< Hardware wavefront size in threads. */

  /* --- NVMe Key-Value mode (kvOpcode == 0 selects normal block mode) --- */
  uint8_t kvOpcode;    /**< KV opcode (store/retrieve/exec); 0 = block mode. */
  uint32_t kvKeyLen;   /**< KV key length in bytes (1..16). */
  uint32_t kvValueLen; /**< KV value / host-buffer size (SQE CDW10). */
  uint32_t kvKey[4];   /**< KV key bytes, packed little-endian (16 B). */
  uint32_t kvOpId;     /**< KV Exec operation ID (SQE CDW13). */
  uint32_t kvInputLen; /**< KV Exec input length in bytes. */
  uint32_t stageSettleCycles;   /**< Settle-spin ticks after Store stage. 0=off.
                                 */
  const uint32_t* kvKeysPacked; /**< Device ptr to packed key array, or null. */
  uint32_t kvNumKeys; /**< Number of keys in kvKeysPacked (0 = none). */
};

/**
 * NVMe doorbell parameters for controller notification
 *
 * Contains doorbell configuration supporting both PCI MMIO bridge mode
 * and direct BAR0 access. At least one mode must be configured.
 */
/**
 * One pending doorbell request posted by the GPU kernel for the CPU relay.
 * The GPU writes this from device code; the CPU relay thread reads it and
 * writes to the pci-mmio-bridge ring using a CPU store (which immediately
 * reaches the memfd that QEMU polls).
 */
struct nvmePendingRelay {
  volatile uint32_t offset; /**< BAR0 register offset (e.g. 0x1008 = SQ1TDBL).
                             */
  volatile uint32_t value;  /**< New doorbell value. */
  volatile uint32_t ready;  /**< 1 = GPU filled this slot, 0 = consumed. */
  volatile uint32_t _pad;
};

/** Depth of the pending relay ring (must be power of two). */
#define NVME_RELAY_DEPTH 64U

struct nvmeDoorbellParams {
  uint32_t doorbellOffset; /**< Doorbell register offset within BAR0. */
  uint32_t nvmeTargetBdf;  /**< NVMe target device in ROCM_XIO_BDF encoding. */
  void* shadowBufferVirt;  /**< PCI MMIO bridge shadow buffer pointer. */
  void* nvmeBar0Gpu;       /**< GPU-accessible BAR0 pointer. */
  bool usePciMmioBridge;   /**< Use bridge mode instead of direct BAR0. */
  /** CPU relay ring: GPU posts here; CPU relay thread drains it. */
  nvmePendingRelay* relayRing;  /**< NVME_RELAY_DEPTH entries (posix_memalign).
                                 */
  volatile uint32_t* relayHead; /**< CPU-side consumer index (posix_memalign).
                                 */
  volatile uint32_t* relayTail; /**< GPU-side producer index (posix_memalign).
                                 */
};

/**
 * NVMe data buffer parameters for read/write operations
 *
 * Contains buffer pointers and DMA addresses for data transfer operations.
 * Buffers must be GPU-accessible. DMA addresses are used for PRP entries.
 */
struct nvmeBufferParams {
  uint8_t* readBuffer;          /**< Read destination buffer, or nullptr. */
  uint8_t* writeBuffer;         /**< Write source buffer, or nullptr. */
  size_t bufferSize;            /**< Size of each data buffer in bytes. */
  uint64_t readBufferDma;       /**< DMA address for readBuffer. */
  uint64_t writeBufferDma;      /**< DMA address for writeBuffer. */
  uint64_t* readPagePhysAddrs;  /**< Physical address per read page. */
  uint64_t* writePagePhysAddrs; /**< Physical address per write page. */
  uint32_t readNumPages;        /**< Entries in readPagePhysAddrs. */
  uint32_t writeNumPages;       /**< Entries in writePagePhysAddrs. */
  uint64_t* prpListPool;        /**< PRP list backing storage for commands. */
  uint64_t* prpListPageDmas;    /**< DMA address per PRP list command slot. */
  uint64_t prpListPoolDma;      /**< DMA address of prpListPool. */
  uint32_t prpListPagesPerCmd;  /**< PRP list pages per command slot (0=1). */
  uint32_t prpEntriesPerCmd;    /**< PRP entries reserved per command. */
  /**
   * 1 for a single PRP list per batch, or 2 when read and write both use PRP
   * lists so each batch reserves separate list pages for each direction.
   */
  uint32_t prpSlotsPerBatch;
};

/**
 * @brief Number of @c uint64_t PRP list entries that fit in one NVMe page.
 * @return @c NVME_PAGE_SIZE / sizeof(uint64_t).
 */
__host__ __device__ static inline uint32_t prpListEntriesPerPage() {
  return NVME_PAGE_SIZE / sizeof(uint64_t);
}

/**
 * @brief DMA base address of the PRP list for command slot @p slot.
 *
 * Uses @p prpListPageDmas[slot] when populated (one DMA per slot). Otherwise
 * derives the address from @p prpListPoolDma using @p prpEntriesPerCmd stride,
 * padded to at least one full list page when the stride is smaller.
 *
 * @param params Buffer and PRP pool parameters.
 * @param slot   Linear slot index (pair read/write slots when
 *               @c prpSlotsPerBatch is 2; see nvmePrpListDmaSlotIndex()).
 * @return List DMA base for @p slot, or 0 when lists are not configured.
 */
__host__ __device__ static inline uint64_t prpListDmaForSlot(
  const nvmeBufferParams& params, uint32_t slot) {
  if (params.prpListPageDmas)
    return params.prpListPageDmas[slot];
  if (params.prpListPoolDma && params.prpEntriesPerCmd) {
    uint32_t stride = params.prpEntriesPerCmd;
    if (stride < prpListEntriesPerPage())
      stride = prpListEntriesPerPage();
    return params.prpListPoolDma + (uint64_t)slot * stride * sizeof(uint64_t);
  }
  return 0;
}

/**
 * @brief Effective PRP list slots reserved per batch (1 or 2).
 * @param p Buffer parameters; @c prpSlotsPerBatch == 2 selects dual lists.
 * @return 2 when @p p.prpSlotsPerBatch is 2, otherwise 1.
 */
__host__ __device__ static inline uint32_t nvmePrpSlotsPerBatchVal(
  const nvmeBufferParams& p) {
  return p.prpSlotsPerBatch == 2u ? 2u : 1u;
}

/**
 * @brief Word offset into @c prpListPool for batch @p batchIdx.
 *
 * When @c nvmePrpSlotsPerBatchVal(p) is 2, write lists follow read lists for
 * the same batch inside the pool.
 *
 * @param p         Buffer parameters (stride @c prpEntriesPerCmd).
 * @param batchIdx  Batch index within the doorbell group.
 * @param isWrite   @c true for the write SQE list, @c false for read.
 * @return Index in @c uint64_t words from the start of @c prpListPool.
 */
__host__ __device__ static inline uint32_t nvmePrpListWordOffset(
  const nvmeBufferParams& p, uint32_t batchIdx, bool isWrite) {
  const uint32_t mul = nvmePrpSlotsPerBatchVal(p);
  uint32_t off = batchIdx * mul * p.prpEntriesPerCmd;
  if (mul > 1u && isWrite)
    off += p.prpEntriesPerCmd;
  return off;
}

/**
 * @brief Linear PRP list slot index for DMA lookup with prpListDmaForSlot().
 *
 * @param p         Buffer parameters.
 * @param batchIdx  Batch index within the doorbell group.
 * @param isWrite   @c true for the write path when dual lists are enabled.
 * @return Slot index into @c prpListPageDmas or the derived pool layout.
 */
__host__ __device__ static inline uint32_t nvmePrpListDmaSlotIndex(
  const nvmeBufferParams& p, uint32_t batchIdx, bool isWrite) {
  const uint32_t mul = nvmePrpSlotsPerBatchVal(p);
  if (mul > 1u)
    return batchIdx * mul + (isWrite ? 1u : 0u);
  return batchIdx;
}

/**
 * @brief Physical PRP-list pages reserved per command slot (>=1).
 */
__host__ __device__ static inline uint32_t nvmePrpListPagesPerCmdVal(
  const nvmeBufferParams& p) {
  return p.prpListPagesPerCmd ? p.prpListPagesPerCmd : 1u;
}

/**
 * @brief Per-list-page physical-address table for command slot @p slot.
 */
__host__ __device__ static inline const uint64_t* prpListPagePhysForSlot(
  const nvmeBufferParams& params, uint32_t slot) {
  if (!params.prpListPageDmas)
    return nullptr;
  return params.prpListPageDmas +
         (uint64_t)slot * nvmePrpListPagesPerCmdVal(params);
}

/**
 * Drive NVMe endpoint I/O operations from GPU device code
 *
 * Executes NVMe read/write operations directly from GPU kernels
 * using a unified batched loop. The batchSize parameter controls
 * how many SQEs are submitted before ringing the doorbell:
 *   batchSize 1 — one SQE per doorbell (sequential)
 *   batchSize 0 — all ops at once (fills queue)
 *   batchSize N — N SQEs per doorbell ring
 *
 * @param config Base endpoint configuration containing queue
 *               pointers, timing arrays, and common parameters.
 * @param ioParams NVMe-specific I/O parameters including LBA
 *                 configuration, operation counts, access pattern,
 *                 test pattern seed, and batchSize.
 * @param doorbellParams Doorbell configuration for notifying the
 *                       NVMe controller. Supports PCI MMIO bridge
 *                       and direct BAR0 access.
 * @param bufferParams Data buffer configuration for read/write
 *                     operations. Each SQE in a batch uses a
 *                     separate buffer region (offset b*xfer_size)
 *                     to avoid data races between in-flight I/Os.
 *
 * @note Device function — must be called from GPU kernels.
 * @note Writes execute before reads when both are requested.
 */
__device__ void driveEndpoint(const XioEndpointConfig& config,
                              const nvmeIoParams& ioParams,
                              const nvmeDoorbellParams& doorbellParams,
                              const nvmeBufferParams& bufferParams);

/**
 * Query LBA size from NVMe controller
 *
 * This function queries the NVMe controller to determine the logical block
 * size (LBA size) of namespace 1 using the Identify Namespace command.
 *
 * @param nvme_device Path to NVMe device (e.g., "/dev/nvme0")
 * @param nsid Namespace ID (default: 1)
 * @param lba_size Output parameter for LBA size in bytes
 * @return 0 on success, negative error code on failure
 */
XIO_API __host__ int queryLbaSize(const char* nvme_device, uint32_t nsid,
                                  unsigned* lba_size);

/**
 * Query namespace capacity in LBAs from NVMe controller
 *
 * This function queries the NVMe controller to determine the namespace
 * capacity (NSZE - Namespace Size) of namespace 1 using the Identify
 * Namespace command.
 *
 * @param nvme_device Path to NVMe device (e.g., "/dev/nvme0")
 * @param nsid Namespace ID (default: 1)
 * @param capacity_lbas Output parameter for namespace capacity in LBAs
 * @return 0 on success, negative error code on failure
 */

XIO_API __host__ int queryNamespaceCapacity(const char* nvme_device,
                                            uint32_t nsid,
                                            uint64_t* capacity_lbas);

/**
 * Check if NVMe device is the root filesystem
 *
 * This function checks /proc/mounts to determine if the specified NVMe
 * device is mounted as the root filesystem. This is useful to prevent
 * accidental data corruption during testing.
 *
 * @param nvme_device Path to NVMe device (e.g., "/dev/nvme0")
 * @return 0 if device is not rootfs (safe to use), -1 if device is rootfs
 *         (unsafe), or 0 if check cannot be performed (allows to proceed)
 */
__host__ int checkRootfs(const char* nvme_device);

/**
 * Read NVMe SMART/Health Information log page
 *
 * This function reads the SMART log page (Log Identifier 0x02) from the
 * NVMe controller. The SMART log contains various device statistics including
 * data units read/written, host commands completed, power cycles, etc.
 *
 * @param nvme_device Path to NVMe device (e.g., "/dev/nvme0")
 * @param smart_log Output structure to hold SMART log data (512 bytes)
 * @return 0 on success, negative error code on failure
 */
__host__ int readSmartLog(const char* nvme_device,
                          struct nvme_smart_log* smart_log);

/**
 * Query maximum number of queues supported by NVMe controller
 *
 * This function reads the queue count from sysfs to determine the maximum
 * number of queues. The sysfs queue_count represents the total number of
 * queues (1 admin queue + N I/O queues).
 *
 * @param nvme_device Path to NVMe device (e.g., "/dev/nvme1")
 * @param max_queue_id Output parameter for maximum queue ID (last I/O queue)
 * @return 0 on success, negative error code on failure
 *
 * @note Returns the last I/O queue ID (max_queue_id). Queue 0 is admin,
 *       queues 1-N are I/O queues, so if queue_count=33, max_queue_id=32.
 */
XIO_API __host__ int queryMaxQueueId(const char* nvme_device,
                                     uint16_t* max_queue_id);

/**
 * Create NVMe IO queue pair via IOCTL interface using kernel module
 *
 * This function:
 * 1. Allocates VRAM buffers for SQ and CQ using HIP
 * 2. Gets physical addresses via kernel module IOCTL
 * 3. Registers queue addresses with kernel module for kprobe injection
 * 4. Creates queues via NVMe IOCTL (CREATE_CQ and CREATE_SQ)
 * 5. The kprobe automatically injects the correct physical addresses
 *
 * @param nvme_device Path to NVMe device (e.g., "/dev/nvme0")
 * @param kernel_module_device Path to kernel module device
 *                            (e.g., "/dev/rocm-xio")
 * @param queue_id Queue ID to create (0=admin, 1+=IO queues)
 * @param queue_size Queue size in entries (must be power of 2, max 65536)
 * @param nvme_bdf NVMe device BDF in ROCM_XIO_BDF encoding (for kernel module)
 * @param memory_mode Memory allocation mode (bits: 0=GPU write location, 1=CPU
 * write location)
 * @param info Output structure to hold queue information
 * @return 0 on success, negative error code on failure
 */
XIO_API __host__ int createQueue(const char* nvme_device,
                                 const char* kernel_module_device,
                                 uint16_t queue_id, uint16_t queue_size,
                                 uint32_t nvme_bdf, unsigned memory_mode,
                                 struct nvme_queue_info* info);

/**
 * Delete NVMe queues (SQ and CQ) for a given queue ID
 *
 * Deletes both the Submission Queue (SQ) and Completion Queue (CQ) for the
 * specified queue ID. The queues are deleted in the correct order: SQ first,
 * then CQ, as required by the NVMe specification (CQ cannot be deleted while
 * an associated SQ exists).
 *
 * Errors are logged but not fatal, as the queues may not exist. This function
 * is typically called before creating new queues to ensure a clean state.
 *
 * @param nvme_fd File descriptor for NVMe device (opened with open())
 * @param queue_id Queue ID to delete (0=admin, 1+=IO queues)
 *
 * @return 0 on success (or if queues don't exist), negative error code on
 *         fatal failure
 *
 * @note This function ignores errors from DELETE_SQ and DELETE_CQ commands,
 *       as the queues may not exist. Only fatal errors (e.g., invalid file
 *       descriptor) will cause a non-zero return value.
 */
XIO_API __host__ int deleteQueue(int nvme_fd, uint16_t queue_id);

/**
 * Cleanup NVMe queues from signal handler
 *
 * This function attempts to delete NVMe queues when called from a signal
 * handler (e.g., SIGINT). It reopens the device and calls deleteQueue.
 *
 * @param endpointConfig Opaque pointer to nvmeEpConfig structure
 * @return 0 on success, negative error code on failure
 *
 * @note This function is safe to call from signal handlers (async-signal-safe)
 * @note Only attempts cleanup if queuesCreated flag is true
 */
extern "C" __host__ int nvme_ep_cleanup_queues(void* endpointConfig);

/**
 * Send NVMe CREATE_CQ and CREATE_SQ admin commands.
 *
 * Creates both CQ and SQ for the specified queue ID.
 * CQ is created first, then SQ (which references CQ).
 * Physical addresses are injected by the kernel module
 * kprobe, so virtual addresses are passed in the cmds.
 *
 * @param nvme_fd File descriptor for NVMe device.
 * @param queue_id Queue ID to create (1+ for IO).
 * @param queue_size Queue size in entries (power of 2).
 * @param sq_virt Virtual address of SQ buffer.
 * @param cq_virt Virtual address of CQ buffer.
 * @param sq_pc true for physically contiguous SQ.
 * @param cq_pc true for physically contiguous CQ.
 * @return 0 on success, negative error code on failure.
 */
__host__ int createQueueCommands(int nvme_fd, uint16_t queue_id,
                                 uint16_t queue_size, void* sq_virt,
                                 void* cq_virt, bool sq_pc, bool cq_pc);

/**
 * Read NVMe Submission Queue Entry (SQE) from memory
 *
 * Safely reads an entire NVMe command structure from a volatile memory
 * location. This function performs a byte-by-byte copy to ensure correct
 * behavior with volatile pointers, which is necessary when accessing
 * memory-mapped I/O regions or shared memory that may be modified by
 * hardware or other threads.
 *
 * @param sqeAddress Pointer to the volatile SQE location to read from
 * @return Copy of the SQE structure containing the NVMe command data
 *
 * @note This function is safe for use with volatile pointers and can be
 *       called from both host and device code.
 * @note The function performs a byte-by-byte copy to avoid compiler
 *       optimizations that might skip volatile reads.
 */
__host__ __device__ sqeType sqeRead(volatile sqeType* sqeAddress);

/**
 * Read NVMe Completion Queue Entry (CQE) from memory
 *
 * Safely reads an entire NVMe completion structure from a volatile memory
 * location. This function performs a byte-by-byte copy to ensure correct
 * behavior with volatile pointers, which is necessary when accessing
 * memory-mapped I/O regions or shared memory that may be modified by
 * hardware or other threads.
 *
 * @param cqeAddress Pointer to the volatile CQE location to read from
 * @return Copy of the CQE structure containing the NVMe completion data
 *
 * @note This function is safe for use with volatile pointers and can be
 *       called from both host and device code.
 * @note The function performs a byte-by-byte copy to avoid compiler
 *       optimizations that might skip volatile reads.
 */
__host__ __device__ cqeType cqeRead(volatile cqeType* cqeAddress);

/**
 * Write NVMe Submission Queue Entry (SQE) to memory
 *
 * Safely writes an entire NVMe command structure to a volatile memory
 * location. This function performs a byte-by-byte copy followed by a
 * memory fence to ensure correct ordering and visibility of the write
 * operation. This is necessary when writing to memory-mapped I/O regions
 * or shared memory that may be accessed by hardware or other threads.
 *
 * @param sqeData The SQE structure containing the NVMe command data to
 *                write
 * @param sqeAddress Pointer to the volatile SQE location to write to
 *
 * @note This function is safe for use with volatile pointers and can be
 *       called from both host and device code.
 * @note The function performs a byte-by-byte copy to avoid compiler
 *       optimizations that might skip volatile writes.
 * @note A memory fence is executed after the write to ensure the data is
 *       visible to other threads/hardware before subsequent operations.
 */
__host__ __device__ void sqeWrite(sqeType sqeData,
                                  volatile sqeType* sqeAddress);

/**
 * Write NVMe Completion Queue Entry (CQE) to memory
 *
 * Safely writes an entire NVMe completion structure to a volatile memory
 * location. This function performs a byte-by-byte copy followed by a
 * memory fence to ensure correct ordering and visibility of the write
 * operation. This is necessary when writing to memory-mapped I/O regions
 * or shared memory that may be accessed by hardware or other threads.
 *
 * @param cqeData The CQE structure containing the NVMe completion data
 *                to write
 * @param cqeAddress Pointer to the volatile CQE location to write to
 *
 * @note This function is safe for use with volatile pointers and can be
 *       called from both host and device code.
 * @note The function performs a byte-by-byte copy to avoid compiler
 *       optimizations that might skip volatile writes.
 * @note A memory fence is executed after the write to ensure the data is
 *       visible to other threads/hardware before subsequent operations.
 */
__host__ __device__ void cqeWrite(cqeType cqeData,
                                  volatile cqeType* cqeAddress);

/**
 * Poll for new SQE - waits for command ID to change
 * Simple polling function that waits until a new command appears
 *
 * @param sqeLast Last known SQE state
 * @param sqeAddress Pointer to SQE to poll
 * @return New SQE when command ID or opcode changes
 */
__host__ __device__ sqeType sqePoll(sqeType sqeLast,
                                    volatile sqeType* sqeAddress);

/**
 * Poll for new CQE - waits for command ID to change or sq_head progression
 * Enhanced polling function that checks both command ID change and sq_head
 * progression for more robust completion detection. sq_head progression is
 * the definitive indicator of completion and works regardless of which CQE
 * slot the completion appears in.
 *
 * @param cqeLast Last known CQE state
 * @param cqeAddress Pointer to CQE to poll
 * @param last_sq_head Last known submission queue head value (for sq_head
 * tracking)
 * @param sq_head_out Output parameter for new sq_head value (can be nullptr)
 * @param stopRequested Optional pointer to stop flag - if set to true, polling
 *                      will exit early (can be nullptr)
 * @return New CQE when command ID changes or sq_head increases, or last CQE
 *         if stopRequested is true
 */
__host__ __device__ cqeType
cqePoll(cqeType cqeLast, volatile cqeType* cqeAddress,
        uint16_t last_sq_head = 0, uint16_t* sq_head_out = nullptr,
        const volatile bool* stopRequested = nullptr);

/**
 * Setup NVMe Submission Queue Entry (SQE) for Read or Write command
 *
 * Initializes an NVMe command structure (SQE) with the parameters needed
 * for a read or write operation. This function configures all required
 * fields including the opcode, command ID, namespace ID, starting LBA,
 * number of logical blocks, and PRP (Physical Region Page) pointers for
 * data transfer.
 *
 * The input SQE should have the following fields pre-filled:
 * - opcode: nvme_cmd_read or nvme_cmd_write
 * - command_id: Command ID (must be unique per queue)
 * - nsid: Namespace ID (typically 1 for first namespace)
 * - dptr.prp.prp1: First PRP entry (data buffer or first page)
 * - dptr.prp.prp2: Second PRP entry (0 if single page, or PRP list)
 * - cdw10: Lower 32 bits of starting LBA (or 0, will be set from slba)
 * - cdw11: Upper 32 bits of starting LBA (or 0, will be set from slba)
 * - cdw12: Number of logical blocks minus 1 (or 0, will be set from nlb)
 *
 * This function will:
 * - Set flags, cdw2, cdw3, metadata, cdw13-15 to 0
 * - If slba is non-zero, split it across cdw10 and cdw11
 * - If nlb is non-zero, set cdw12 to nlb-1 (0-based encoding)
 *
 * @param sqe Pointer to the NVMe SQE structure to initialize (input/output)
 * @param slba Starting Logical Block Address (0 to use existing cdw10/cdw11)
 * @param nlb Number of logical blocks to read/write (0 to use existing cdw12)
 *
 * @note The function sets nlb-1 in cdw12 because NVMe uses 0-based block
 *       counts (0 means 1 block, 1 means 2 blocks, etc.).
 * @note slba is split across cdw10 (lower 32 bits) and cdw11 (upper 32 bits)
 *       to support 64-bit LBA addresses.
 * @note This function can be called from both host and device code.
 * @note If slba is 0, the function preserves existing cdw10/cdw11 values.
 * @note If nlb is 0, the function preserves existing cdw12 value.
 */
__host__ __device__ inline void sqeSetup(struct nvme_sqe* sqe, uint64_t slba,
                                         uint32_t nlb) {
  // Zero out unused/reserved fields
  sqe->flags = 0;
  sqe->cdw2 = 0;
  sqe->cdw3 = 0;
  sqe->metadata = 0;
  sqe->cdw13 = 0;
  sqe->cdw14 = 0;
  sqe->cdw15 = 0;

  // Set LBA if provided
  if (slba != 0) {
    sqe->cdw10 = (uint32_t)(slba & 0xFFFFFFFF);         // SLBA lower 32 bits
    sqe->cdw11 = (uint32_t)((slba >> 32) & 0xFFFFFFFF); // SLBA upper 32 bits
  }

  // Set number of logical blocks if provided
  if (nlb != 0) {
    sqe->cdw12 = nlb - 1;
  }
}

/**
 * Check if NVMe Completion Queue Entry (CQE) indicates successful completion
 *
 * Examines the status field of a CQE to determine if the associated command
 * completed successfully. A command is considered successful if:
 * - Status Code Type (SCT) is NVME_SCT_GENERIC (0x0)
 * - Status Code (SC) is NVME_SC_SUCCESS (0x0)
 *
 * @param cqe Pointer to the volatile CQE to check
 * @return true if the command completed successfully, false otherwise
 *
 * @note This function safely handles volatile pointers and can be called
 *       from both host and device code.
 * @note Returns false for any error condition, including command-specific
 *       errors, media errors, or vendor-specific errors.
 */
__host__ __device__ static inline bool cqeOk(const volatile cqeType* cqe) {
  uint16_t status = cqe->status;

  uint8_t sc = NVME_CQE_STATUS_SC(status);
  uint8_t sct = NVME_CQE_STATUS_SCT(status);

  return (sct == NVME_SCT_GENERIC && sc == NVME_SC_SUCCESS);
}

/**
 * Extract status code from NVMe Completion Queue Entry (CQE)
 *
 * Extracts the Status Code (SC) field from the CQE status register. The
 * status code is an 8-bit value (bits 1-8 of the 16-bit status field) that
 * indicates the specific result of the command execution. Common status codes
 * include:
 * - NVME_SC_SUCCESS (0x0): Command completed successfully
 * - NVME_SC_INVALID_OPCODE (0x1): Invalid command opcode
 * - NVME_SC_INVALID_FIELD (0x2): Invalid field in command
 * - NVME_SC_LBA_RANGE (0x80): LBA out of range
 *
 * The meaning of the status code depends on the Status Code Type (SCT), which
 * can be obtained using cqeStatusType().
 *
 * @param cqe Pointer to the volatile CQE to read from
 * @return 8-bit status code value extracted from the CQE status field
 *
 * @note This function safely handles volatile pointers and can be called
 *       from both host and device code.
 * @note The status code alone does not indicate success/failure - use
 *       cqeOk() to check for successful completion, or combine with
 *       cqeStatusType() for detailed error analysis.
 */
__host__ __device__ static inline uint8_t cqeStatusCode(
  const volatile cqeType* cqe) {
  return NVME_CQE_STATUS_SC(cqe->status);
}

/**
 * Extract status code type from NVMe Completion Queue Entry (CQE)
 *
 * Extracts the Status Code Type (SCT) field from the CQE status register.
 * The status code type is a 3-bit value (bits 9-11 of the 16-bit status
 * field) that categorizes the type of status code reported. Common status
 * code types include:
 * - NVME_SCT_GENERIC (0x0): Generic command status (most common)
 * - NVME_SCT_CMD_SPECIFIC (0x1): Command-specific status
 * - NVME_SCT_MEDIA_ERROR (0x2): Media and data integrity errors
 * - NVME_SCT_VENDOR (0x7): Vendor-specific status
 *
 * The status code type determines how to interpret the status code value
 * returned by cqeStatusCode(). For example, a status code of 0x80 means
 * different things depending on the SCT:
 * - SCT=GENERIC: NVME_SC_LBA_RANGE (LBA out of range)
 * - SCT=MEDIA_ERROR: Media error with vendor-specific details
 *
 * @param cqe Pointer to the volatile CQE to read from
 * @return 3-bit status code type value (0-7) extracted from the CQE status
 *         field
 *
 * @note This function safely handles volatile pointers and can be called
 *       from both host and device code.
 * @note Combine with cqeStatusCode() for complete error analysis, or use
 *       cqeOk() for simple success/failure checking.
 */
__host__ __device__ static inline uint8_t cqeStatusType(
  const volatile cqeType* cqe) {
  return NVME_CQE_STATUS_SCT(cqe->status);
}

/**
 * Calculate PRP entries for an NVMe data transfer with
 * full PRP list support for transfers spanning > 2 pages.
 *
 * Per NVMe spec section 4.4:
 * - <= 1 page:  PRP1 = buffer addr, PRP2 = 0
 * - <= 2 pages: PRP1 = first page, PRP2 = second page
 * - > 2 pages:  PRP1 = first page, PRP2 = physical
 *   address of a PRP list (page-aligned array of
 *   uint64_t physical page addresses for pages 2..N)
 *
 * @param bufferAddr  Physical/DMA address of the buffer
 * @param bufferSize  Transfer size in bytes
 * @param sqe         SQE to fill (prp1/prp2)
 * @param prpList     Writable PRP list memory (GPU or
 *                    host accessible). May be nullptr
 *                    when transfer fits in <= 2 pages.
 * @param prpListDma  Physical address of prpList
 * @param pagePhysAddrs  Per-page physical addresses for
 *                       non-contiguous buffers. nullptr
 *                       means contiguous from bufferAddr
 * @param bufPageOffset  Page index of the first buffer
 *                       page within pagePhysAddrs (the
 *                       buffer may start partway into
 *                       the allocation)
 */
__host__ __device__ static inline void calculatePrps(
  uint64_t bufferAddr, uint32_t bufferSize, struct nvme_sqe* sqe,
  uint64_t* prpList, uint64_t prpListDma, const uint64_t* pagePhysAddrs,
  uint32_t bufPageOffset) {
  sqe->dptr.prp.prp1 = bufferAddr;
  sqe->dptr.prp.prp2 = 0;

  uint64_t offset_in_page = bufferAddr & (NVME_PAGE_SIZE - 1);
  uint64_t first_page_size = NVME_PAGE_SIZE - offset_in_page;

  if (bufferSize <= first_page_size) {
    return;
  }

  uint32_t remaining = (uint32_t)(bufferSize - first_page_size);
  uint32_t num_remaining_pages = (remaining + NVME_PAGE_SIZE - 1) /
                                 NVME_PAGE_SIZE;

  constexpr uint32_t kMaxPrpListEntries = NVME_PAGE_SIZE / sizeof(uint64_t);
  if (num_remaining_pages > kMaxPrpListEntries) {
    num_remaining_pages = kMaxPrpListEntries;
  }

  if (num_remaining_pages == 1) {
    if (pagePhysAddrs) {
      sqe->dptr.prp.prp2 = pagePhysAddrs[bufPageOffset + 1];
    } else {
      sqe->dptr.prp.prp2 = (bufferAddr + first_page_size) &
                           ~((uint64_t)(NVME_PAGE_SIZE - 1));
    }
    return;
  }

  /* prpList == nullptr means the PRP list is pre-written by the host (CPU).
   * Just point PRP2 at the pre-populated list; skip the GPU write to avoid
   * PCIe store stalls before the doorbell. */
  if (prpList) {
    for (uint32_t i = 0; i < num_remaining_pages; i++) {
      if (pagePhysAddrs) {
        prpList[i] = pagePhysAddrs[bufPageOffset + 1 + i];
      } else {
        prpList[i] = ((bufferAddr + first_page_size) &
                      ~((uint64_t)(NVME_PAGE_SIZE - 1))) +
                     (uint64_t)i * NVME_PAGE_SIZE;
      }
    }
  }

  sqe->dptr.prp.prp2 = prpListDma;
}

/**
 * Extended calculatePrps with multi-page PRP list chaining support.
 * The extra parameters (prpListPagePhys, prpListPageCount) enable chaining
 * PRP list pages for transfers >1 PRP list page in size.
 */
__host__ __device__ static inline void calculatePrps(
  uint64_t bufferAddr, uint32_t bufferSize, struct nvme_sqe* sqe,
  uint64_t* prpList, uint64_t prpListDma, const uint64_t* pagePhysAddrs,
  uint32_t bufPageOffset, const uint64_t* prpListPagePhys,
  uint32_t prpListPageCount) {
  // For now delegate to the base overload; chaining is implemented when
  // prpListPagePhys is non-null and prpListPageCount > 1.
  calculatePrps(bufferAddr, bufferSize, sqe, prpList, prpListDma, pagePhysAddrs,
                bufPageOffset);
  // Multi-page chaining: link PRP list pages together
  if (prpListPagePhys && prpListPageCount > 1 && prpList && prpListDma) {
    constexpr uint32_t entries = NVME_PAGE_SIZE / sizeof(uint64_t);
    // Check if the transfer actually needs chaining (more than one list page)
    uint64_t offset = bufferAddr & (NVME_PAGE_SIZE - 1);
    uint64_t first_page = NVME_PAGE_SIZE - offset;
    if (bufferSize > first_page) {
      uint32_t remaining = (uint32_t)(bufferSize - first_page);
      uint32_t n_remaining = (remaining + NVME_PAGE_SIZE - 1) / NVME_PAGE_SIZE;
      if (n_remaining > entries - 1 && prpListPageCount > 1) {
        // Link: last slot of page 0 points to physical address of page 1
        prpList[entries - 1] = prpListPagePhys[1];
      }
    }
  }
}

/**
 * Backward-compatible calculatePrps for transfers that
 * fit within at most 2 NVMe pages (up to 8KB at 4KB
 * page size). Does not support PRP lists.
 *
 * @param bufferAddr DMA address of the transfer buffer.
 * @param bufferSize Transfer size in bytes.
 * @param sqe SQE to update with PRP1 and PRP2 values.
 */
__host__ __device__ static inline void calculatePrps(uint64_t bufferAddr,
                                                     uint32_t bufferSize,
                                                     struct nvme_sqe* sqe) {
  sqe->dptr.prp.prp1 = bufferAddr;
  sqe->dptr.prp.prp2 = 0;

  uint64_t offset_in_page = bufferAddr & (NVME_PAGE_SIZE - 1);
  uint64_t first_page_size = NVME_PAGE_SIZE - offset_in_page;

  if (bufferSize <= first_page_size) {
    return;
  }

  sqe->dptr.prp.prp2 = (bufferAddr + first_page_size) &
                       ~((uint64_t)(NVME_PAGE_SIZE - 1));
}

/**
 * Ring NVMe doorbell with support for both PCI MMIO bridge and direct BAR0
 * modes
 *
 * @param value Doorbell value to write (sq_tail for SQ, cq_head for CQ)
 * @param doorbellParams Doorbell configuration parameters
 * @param offset_override Optional offset override (defaults to
 *                        doorbellParams.doorbellOffset). Use this for CQ
 *                        doorbell which is at SQ offset + doorBellStride.
 */
__host__ __device__ void ringDoorbell(uint16_t value,
                                      const nvmeDoorbellParams& doorbellParams,
                                      uint32_t offset_override = UINT32_MAX);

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
XIO_API __global__ void gpuKernel(XioEndpointConfig config,
                                  nvmeIoParams ioParams,
                                  nvmeDoorbellParams doorbellParams,
                                  nvmeBufferParams bufferParams);

/**
 * Stateful single-op GPU kernel — preserves NVMe queue state across calls.
 *
 * Submit one NVMe command (readIo=1 or writeIo=1 in ioParams), using and
 * updating persistent queue state held in GPU-accessible pinned host memory.
 *
 * @param state  Two consecutive uint32_t values in GPU-accessible memory:
 *               state[0] = sq_tail (bits 15:0) | cq_head (bits 31:16)
 *               state[1] = expected_phase (0 or 1)
 *               Initialise to zero before the first call on a fresh queue.
 *               Pass the same pointer unchanged to every subsequent call.
 *
 * This allows the fio engine to batch N ops by launching N kernels on the
 * same HIP stream against the same queue without resetting queue state.
 */
/** Work item for gpuKernelPersistent's CPU→GPU ring. */
struct nvmeWorkItem {
  volatile uint64_t lba;
  volatile uint32_t lbas;
  volatile uint32_t slot;
  volatile uint32_t is_write;
  volatile uint32_t _pad;
  volatile uint32_t seq; /* odd=pending, even=done */
};

/**
 * Persistent kernel: runs for the lifetime of a fio job, processing work
 * items from a CPU-written ring without per-op kernel re-launch overhead.
 * See nvme-ep.hip for full documentation.
 */
XIO_API __global__ void gpuKernelPersistent(
  XioEndpointConfig config, nvmeIoParams ioParams,
  nvmeDoorbellParams doorbellParams, nvmeBufferParams bufParams,
  volatile uint32_t* state, volatile nvmeWorkItem* work_ring,
  uint32_t ring_depth, volatile uint32_t* stop_flag, uint32_t batch_depth);

/**
 * Multi-queue persistent kernel: launch with dim3(n_queues) blocks.
 * blockIdx.x selects the queue; each block drives one independent NVMe queue.
 * See nvme-ep.hip for full documentation.
 */
XIO_API __global__ void gpuKernelMultiQueuePersistent(
  const XioEndpointConfig* configs, const nvmeIoParams* io_params,
  const nvmeDoorbellParams* doorbell_params, const nvmeBufferParams* buf_params,
  volatile uint32_t* queue_states, volatile nvmeWorkItem* work_ring,
  uint32_t ring_depth, volatile uint32_t* stop_flag, uint32_t batch_depth);

XIO_API __global__ void gpuKernelStateful(XioEndpointConfig config,
                                          nvmeIoParams ioParams,
                                          nvmeDoorbellParams doorbellParams,
                                          nvmeBufferParams bufferParams,
                                          volatile uint32_t* state);

/**
 * NVMe Endpoint Configuration Structure
 *
 * Contains all NVMe-specific configuration options that were previously
 * scattered in the main tester's cmdLineArgs structure. This structure
 * groups related fields using nested structs that mirror the POD structs
 * used in device code.
 */
/**
 * @brief Per-controller state for one NVMe target.
 *
 * One nvme-ep process may drive several controllers at once. Everything that
 * is a property of a single controller -- its resolved path, namespace, LBA
 * size, BDF, BAR0 mapping and hijacked queue IDs -- lives here rather than in
 * nvmeEpConfig, so the rest of the endpoint can treat targets uniformly.
 *
 * A "lane" is one (target, queue) pair: one HIP stream and one kernel launch.
 * The total lane count is targets.size() * numQueues.
 */
struct NvmeTarget {
  std::string controller;    /**< Resolved controller path, e.g. /dev/nvme3. */
  uint16_t topQueueId = 0;   /**< Highest usable I/O queue ID on this target. */
  uint32_t nsid = 0;         /**< Namespace ID used for I/O. */
  unsigned lbaSize = 0;      /**< LBA size in bytes, queried from the target. */
  uint64_t lbaRangeLbas = 0; /**< Namespace capacity in LBAs. */
  uint32_t nvmeTargetBdf = 0; /**< Target BDF in ROCM_XIO_BDF encoding. */
  void* bar0Gpu = nullptr;    /**< GPU-accessible pointer to this BAR0. */
  void* bar0Cpu = nullptr; /**< CPU sysfs mmap VA of BAR0 (for CQ doorbell). */
  std::vector<uint16_t> queueIds; /**< Queue IDs hijacked on this target. */
  std::vector<struct nvme_queue_info> queueInfos; /**< Per-queue host state. */
  bool queuesCreated = false; /**< true once any queue here was created. */
};

struct nvmeEpConfig {
  /**
   * @brief Controller paths from the command line, one per --controller.
   *
   * Populated by the CLI. validateConfig() resolves each entry into a
   * NvmeTarget in @c targets.
   */
  std::vector<std::string> controllers;

  /** @brief Per-controller state, built by validateConfig(). */
  std::vector<NvmeTarget> targets;

  std::string controller; /**< NVMe controller or namespace device path. */
  uint16_t queueId;       /**< Highest queue ID; 0 means auto-detect. */
  uint16_t queueLength;   /**< Queue depth in entries; must be power of 2. */
  uint16_t numQueues;     /**< Number of independent I/O queues to use. */
  bool queuesCreated;     /**< true after host-side queues are created. */
  uint32_t wavefrontSize; /**< Hardware wavefront size in threads. */

  struct nvme_queue_info queueInfo; /**< Single-queue state for legacy paths. */
  std::vector<uint16_t> queueIds;   /**< Queue IDs allocated for multi-queue. */
  std::vector<struct nvme_queue_info> queueInfos; /**< Per-queue host state. */

  uint64_t doorbellAddr; /**< Physical address of the SQ doorbell register. */
  uint64_t sqBaseAddr;   /**< Physical base address of submission queue. */
  uint64_t cqBaseAddr;   /**< Physical base address of completion queue. */
  size_t sqSize;         /**< Submission queue allocation size in bytes. */
  size_t cqSize;         /**< Completion queue allocation size in bytes. */

  /** @brief Host-side I/O options mirrored into nvmeIoParams. */
  struct {
    std::string accessPattern = "random"; /**< "sequential" or "random". */
    unsigned lbaSize;      /**< LBA size in bytes; auto-detected. */
    uint64_t baseLba;      /**< Starting LBA for I/O operations. */
    uint64_t lbaRangeLbas; /**< LBA range limit; 0 means no limit. */
    uint32_t lfsrSeed;     /**< LFSR seed; 0 derives seed from LBA. */
    int readIo;            /**< Number of read I/O operations. */
    int writeIo;           /**< Number of write I/O operations. */
    uint32_t nsid;         /**< NVMe namespace ID; must be nonzero. */
    uint32_t lbasPerIo;    /**< Number of LBAs per I/O. */
    bool infiniteMode;     /**< Run until stopRequested is set. */
    bool oneShot;          /**< One-shot: write N SQEs, ring doorbell, exit. */
    uint32_t batchSize;    /**< SQEs per doorbell; 1=serial, 0=all. */
    /* KV mode (empty kvOp => normal block mode). */
    std::string kvOp = "";   /**< "store", "retrieve", "exec", or "" (block). */
    std::string kvKey = "";  /**< KV key string (up to 16 bytes). */
    uint32_t kvValueLen = 0; /**< KV value size; 0 => --data-buffer-size. */
    std::vector<std::string> kvKeys = {}; /**< Multi-key manifest (wavefront).
                                           */
    uint32_t kvOpId = 0;                  /**< KV Exec operation ID. */
    uint32_t kvInputLen = 0;              /**< KV Exec input length. */
    uint32_t stageSettleCycles = 0;       /**< Settle spin after Store stage. */
  } ioParams;                             /**< I/O operation parameters. */

  bool verify = false; /**< Verify LFSR data pattern after read-back. */

  /**
   * @brief Permit hijacking more than half the controller's I/O queues.
   *
   * Every queue this endpoint uses is deleted out from under the kernel NVMe
   * driver and recreated. Taking nearly all of them has been observed to take
   * a machine down, so the count is capped unless this is set.
   */
  bool forceQueueHijack = false;

  /** @brief Host-side data buffer options mirrored into nvmeBufferParams. */
  struct {
    size_t bufferSize; /**< Size of data buffers in bytes. */
  } bufferParams;      /**< Data buffer configuration. */

  /** @brief Host-side doorbell options mirrored into nvmeDoorbellParams. */
  struct {
    bool usePciMmioBridge;  /**< Route doorbells through PCI MMIO bridge. */
    uint32_t mmioBridgeBdf; /**< Bridge BDF in ROCM_XIO_BDF encoding. */
    uint32_t nvmeTargetBdf; /**< NVMe target BDF in ROCM_XIO_BDF encoding. */
    void* shadowBufferVirt; /**< Mapped MMIO bridge shadow buffer. */
    void* nvmeBar0Gpu;      /**< GPU-accessible pointer to NVMe BAR0. */
  } doorbellParams;         /**< Doorbell routing configuration. */

  /**
   * @brief Construct NVMe endpoint config with CLI defaults.
   *
   * queueId defaults to 0 so validateConfig() can auto-detect the highest
   * usable I/O queue ID from the controller.
   *
   * Defined here, not in nvme-ep.hip: a host-only program that builds a
   * config must not pull that object, and its device code, into its link.
   */
  nvmeEpConfig()
    : controller(""), queueId(0), queueLength(64), numQueues(1),
      queuesCreated(false), wavefrontSize(0), queueInfo{}, doorbellAddr(0),
      sqBaseAddr(0), cqBaseAddr(0), sqSize(0), cqSize(0), ioParams{},
      bufferParams{1024 * 1024},
      doorbellParams{false, 0x0020, 0x0030, nullptr, nullptr} {
    ioParams.accessPattern = "random";
    ioParams.lbaSize = 512;
    ioParams.baseLba = 0;
    ioParams.lbaRangeLbas = 0;
    ioParams.lfsrSeed = 0;
    ioParams.readIo = 0;
    ioParams.writeIo = 0;
    ioParams.nsid = 1;
    ioParams.lbasPerIo = 1;
    ioParams.infiniteMode = false;
    ioParams.oneShot = false;
    ioParams.batchSize = 1;
  }
};

/**
 * Validate NVMe endpoint configuration
 *
 * This function also auto-detects LBA size from the controller.
 * --controller is required and LBA size is always queried from it.
 *
 * @param config Pointer to nvmeEpConfig structure
 * @return Empty string if valid, error message otherwise
 */
__host__ std::string validateConfig(nvmeEpConfig* config);

/**
 * Run NVMe endpoint operations
 *
 * This function sets up queues, allocates buffers, and launches the GPU
 * kernel to execute NVMe I/O operations.
 *
 * @param config Pointer to XioEndpointConfig structure containing queue
 *               pointers and common configuration
 * @return hipSuccess on success, error code on failure
 */
__host__ hipError_t run(XioEndpointConfig* config);

} // namespace xio::nvme_ep

#endif // NVME_EP_H
