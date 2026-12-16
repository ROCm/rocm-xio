/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

#ifndef XIO_H
#define XIO_H

#include <climits>
#include <cstddef>
#include <cstdint>
#include <iostream>
#include <memory>
#include <string>
#include <vector>

#include <hip/hip_runtime.h>

#include <hsa/hsa.h>
#include <hsa/hsa_ext_amd.h>
#include <linux/ioctl.h>

#include "rocm-xio-uapi.h"
#include "xio-endpoint-includes-gen.h"
#include "xio-endpoint-registry.h"
#include "xio-export.h"

/** @brief Default rocm-xio kernel module character-device path. */
#ifndef ROCM_XIO_DEVICE_PATH
#define ROCM_XIO_DEVICE_PATH "/dev/rocm-xio"
#endif

/**
 * @brief Log HIP failures to stderr (does not return or alter control flow).
 *
 * @internal Legacy diagnostic macro.  Prefer checking hipError_t and
 *           propagating errors per project style (see STYLEGUIDE.md).
 * @see XIO_HIP_TRY for a discardable-result wrapper.
 */
#define HIP_CHECK(expression)                                                  \
  do {                                                                         \
    const hipError_t status = (expression);                                    \
    if (status != hipSuccess) {                                                \
      std::cerr << "HIP error " << status << ": " << hipGetErrorString(status) \
                << " at " << __FILE__ << ":" << __LINE__ << std::endl;         \
    }                                                                          \
  } while (0)

/**
 * @brief Evaluate a HIP call and return its status (for explicit checking).
 */
#define XIO_HIP_TRY(expression)                                                \
  (__extension__({                                                             \
    hipError_t _xio_hip_status = (expression);                                 \
    _xio_hip_status;                                                           \
  }))

/** @brief Place the submission queue in GPU device memory. */
#define XIO_MEM_MODE_SQ_DEVICE 0x1
/** @brief Place the completion queue in GPU device memory. */
#define XIO_MEM_MODE_CQ_DEVICE 0x2
/** @brief Place doorbell state in GPU device memory. */
#define XIO_MEM_MODE_DOORBELL_DEVICE 0x4
/** @brief Place endpoint data buffers in GPU device memory. */
#define XIO_MEM_MODE_DATA_DEVICE 0x8

/** @brief Allocate fine-grained HSA device memory. */
#define XIO_DEVICE_MEM_FINE_GRAINED 0x0
/** @brief Allocate coarse-grained HSA device memory. */
#define XIO_DEVICE_MEM_COARSE_GRAINED 0x1
/** @brief Allocate uncached HIP extended device memory. */
#define XIO_DEVICE_MEM_UNCACHED 0x2
/** @brief Allocate memory through HIP virtual memory APIs. */
#define XIO_DEVICE_MEM_VMEM 0x4
/** @brief Allocate memory through hipMalloc. */
#define XIO_DEVICE_MEM_HIP 0x8

/** @brief Allocate host memory mapped into the GPU address space. */
#define XIO_HOST_MEM_MAPPED 0x0
/** @brief Allocate coherent host memory for PCIe-visible queues. */
#define XIO_HOST_MEM_COHERENT 0x1
/** @brief Allocate pinned host memory. */
#define XIO_HOST_MEM_PINNED 0x2
/** @brief Allocate ordinary pageable host memory. */
#define XIO_HOST_MEM_PLAIN 0x4
/** @brief Use the default host allocation policy. */
#define XIO_HOST_MEM_DEFAULT 0x8

/** @brief PCI MMIO bridge no-op command. */
#define PCI_MMIO_BRIDGE_CMD_NOP 0
/** @brief PCI MMIO bridge write command. */
#define PCI_MMIO_BRIDGE_CMD_WRITE 1
/** @brief PCI MMIO bridge read command. */
#define PCI_MMIO_BRIDGE_CMD_READ 2

/** @brief PCI MMIO bridge command has not completed. */
#define PCI_MMIO_BRIDGE_STATUS_PENDING 0
/** @brief PCI MMIO bridge command completed successfully. */
#define PCI_MMIO_BRIDGE_STATUS_COMPLETE 1
/** @brief PCI MMIO bridge command completed with an error. */
#define PCI_MMIO_BRIDGE_STATUS_ERROR 2

#include "xio-endpoint-core.h"

// Export free functions and types declared below when building
// librocm-xio.so (-fvisibility=hidden); xio-tester and other
// consumers link against these symbols.
#if defined(ROCM_XIO_BUILDING_LIBRARY) && defined(ROCM_XIO_SHARED)
#pragma GCC visibility push(default)
#endif

namespace xio {

/**
 * @brief Enable peer access between two GPU devices.
 * @param deviceId Source GPU device identifier.
 * @param peerDeviceId Peer GPU device identifier.
 *
 * Enables direct memory access from deviceId to peerDeviceId.
 * Safe to call multiple times for the same device pair.
 */
void enablePeerAccess(int deviceId, int peerDeviceId);

/**
 * @brief Print information about all available GPU devices.
 */
void printDeviceInfo();

/**
 * @brief Get the model name string for a GPU device.
 * @param deviceId HIP device identifier.
 * @return Model name string.
 */
std::string getModelName(int deviceId);

/**
 * @brief Print detailed GPU device properties.
 * @param deviceId HIP device identifier.
 */
void printGpuDeviceDetails(int deviceId);

/**
 * @brief Clear and report any pending HIP launch error before a kernel launch.
 *
 * HIP records some launch/setup failures asynchronously in per-thread runtime
 * state. Calling this immediately before a launch prevents stale failures from
 * being attributed to the next kernel. A non-success return is diagnostic only;
 * callers normally continue to launch after this helper returns.
 *
 * @param endpoint Endpoint name used in the diagnostic message.
 * @param kernel Kernel name used in the diagnostic message.
 * @param queue_id Logical queue identifier for the launch.
 * @return The stale HIP status that was cleared, or hipSuccess.
 */
__host__ hipError_t clearHipLaunchError(const char* endpoint,
                                        const char* kernel, uint32_t queue_id);

/**
 * @brief Check and report the HIP status for the most recent kernel launch.
 *
 * Call this immediately after hipLaunchKernelGGL() and before synchronization.
 * The helper reports the endpoint, kernel, logical queue id, launch dimensions,
 * dynamic shared memory, and stream so launch-configuration failures are
 * reported near their source instead of surfacing later at synchronization.
 *
 * @param endpoint Endpoint name used in the diagnostic message.
 * @param kernel Kernel name used in the diagnostic message.
 * @param queue_id Logical queue identifier for the launch.
 * @param blocks Number of blocks requested by the launch.
 * @param threads Number of threads per block requested by the launch.
 * @param shmem_bytes Dynamic shared memory bytes requested by the launch.
 * @param stream HIP stream used for the launch, or nullptr for default stream.
 * @return hipSuccess when the launch was accepted, otherwise the HIP error.
 */
__host__ hipError_t checkHipLaunchError(const char* endpoint,
                                        const char* kernel, uint32_t queue_id,
                                        unsigned blocks, unsigned threads,
                                        size_t shmem_bytes, hipStream_t stream);

/**
 * @brief Synchronize after a kernel launch and log failures.
 *
 * @param endpoint Endpoint name used in the diagnostic message.
 * @param kernel Kernel name used in the diagnostic message.
 * @param queue_id Logical queue identifier for the launched kernel.
 * @param stream HIP stream to synchronize, or nullptr for default stream.
 * @return hipSuccess when synchronization succeeds, otherwise the HIP error.
 */
__host__ hipError_t syncHipKernel(const char* endpoint, const char* kernel,
                                  uint32_t queue_id, hipStream_t stream);

/**
 * @brief Print timing statistics from duration data.
 * @param durations Vector of durations in nanoseconds.
 * @param totalIterations Total iteration count (0 to omit).
 * @param numThreads Thread count (0 to omit).
 * @param readIterations Read count (0 to omit).
 * @param writeIterations Write count (0 to omit).
 * @param verifiedReadsCount Verified reads (0 to omit).
 * @param verifyPass Verified iterations passed (0 to omit).
 * @param verifyFail Verified iterations failed (0 to omit).
 */
void printStatistics(const std::vector<double>& durations,
                     unsigned totalIterations = 0, unsigned numThreads = 0,
                     unsigned readIterations = 0, unsigned writeIterations = 0,
                     unsigned verifiedReadsCount = 0, unsigned verifyPass = 0,
                     unsigned verifyFail = 0);

/**
 * @brief Print a histogram and statistics from durations.
 * @param durations Vector of durations in nanoseconds.
 * @param nIterations Number of iterations for binning.
 * @param numThreads Thread count (0 to omit).
 * @param readIterations Read count (0 to omit).
 * @param writeIterations Write count (0 to omit).
 * @param verifiedReadsCount Verified reads (0 to omit).
 * @param verifyPass Verified iterations passed (0 to omit).
 * @param verifyFail Verified iterations failed (0 to omit).
 */
void printHistogram(const std::vector<double>& durations, unsigned nIterations,
                    unsigned numThreads = 0, unsigned readIterations = 0,
                    unsigned writeIterations = 0,
                    unsigned verifiedReadsCount = 0, unsigned verifyPass = 0,
                    unsigned verifyFail = 0);

/**
 * @brief Allocate queue memory (device or host).
 * @param size Size of queue in bytes.
 * @param isDeviceMemory true for hipMalloc, false for
 *                       hipHostMalloc.
 * @param queueName Name for error messages.
 * @param ptr Output pointer to allocated memory.
 * @return hipSuccess on success.
 */
hipError_t allocateQueue(size_t size, bool isDeviceMemory,
                         const char* queueName, void** ptr);

/**
 * @brief Free queue memory.
 * @param ptr Pointer to free.
 * @param isDeviceMemory true if allocated with hipMalloc.
 * @param queueName Name for error messages.
 */
void freeQueue(void* ptr, bool isDeviceMemory, const char* queueName);

/**
 * @brief Reallocate host queue with coherent memory.
 *
 * Critical for gfx900 (MI250) where GPU writes must be
 * immediately visible to PCIe devices.
 *
 * @param ptr Pointer to current allocation (updated on
 *            success).
 * @param size Size of queue in bytes.
 * @param queueName Name for error messages.
 * @return true if reallocated to coherent memory.
 */
bool reallocateQueue(void** ptr, size_t size, const char* queueName);

/**
 * @brief Get GPU-accessible pointer for a queue.
 * @param host_ptr Host-accessible pointer.
 * @param is_device true if device memory.
 * @param queue_name Name for logging.
 * @return GPU-accessible pointer, or NULL on failure.
 */
void* getGpuPointer(void* host_ptr, bool is_device, const char* queue_name);

/**
 * @brief Allocate a data buffer (device or host).
 * @param size Buffer size in bytes.
 * @param memoryMode Memory mode flags.
 * @param ptr Output pointer.
 * @return hipSuccess on success.
 */
hipError_t allocateDataBuffer(size_t size, unsigned memoryMode, void** ptr);

/**
 * @brief Free a data buffer.
 * @param ptr Pointer to free.
 * @param memoryMode Memory mode used at allocation time.
 */
void freeDataBuffer(void* ptr, unsigned memoryMode);

/**
 * @brief Allocate GPU device memory.
 *
 * Selects a backend based on flags:
 *  - FINE_GRAINED / COARSE_GRAINED: HSA region alloc.
 *  - HIP: hipMalloc (DMA-BUF exportable).
 *  - UNCACHED: hipExtMallocWithFlags (uncached).
 *  - VMEM: HIP VMM (reserve + map + access).
 *
 * @param size Size in bytes.
 * @param ptr Output pointer.
 * @param label Label for logging.
 * @param flags XIO_DEVICE_MEM_* flags (default:
 *              fine-grained).
 * @param gpuId GPU device ID (only used for VMEM path,
 *              default: 0).
 * @return HSA status code.
 */
hsa_status_t allocDeviceMemory(size_t size, void** ptr, const char* label,
                               unsigned flags = XIO_DEVICE_MEM_FINE_GRAINED,
                               int gpuId = 0);

/**
 * @brief Free device memory allocated by
 *        allocDeviceMemory().
 * @param ptr Pointer to free.
 * @param flags Flags used at allocation time.
 */
void freeDeviceMemory(void* ptr, unsigned flags);

/**
 * @brief Allocate a mirrored host+device memory pair.
 *
 * Allocates host memory with XIO_HOST_MEM_PLAIN and device
 * memory with XIO_DEVICE_MEM_HIP. The caller can construct
 * objects into *host_ptr, then call hipMemcpy to sync to
 * *device_ptr.
 *
 * @param size Size in bytes.
 * @param host_ptr Output host pointer.
 * @param device_ptr Output device pointer.
 * @param label Label for logging.
 * @return hipSuccess on success.
 */
hipError_t allocDeviceMemoryPair(size_t size, void** host_ptr,
                                 void** device_ptr, const char* label);

/**
 * @brief Free a mirrored host+device pair.
 * @param host_ptr Host pointer (freed with freeHostMemory).
 * @param device_ptr Device pointer (freed with
 *                   freeDeviceMemory).
 */
void freeDeviceMemoryPair(void* host_ptr, void* device_ptr);

/**
 * @brief Allocate host memory with consistent semantics.
 * @param size Size in bytes.
 * @param ptr Output pointer.
 * @param label Label for logging.
 * @param flags XIO_HOST_MEM_* flags (default: mapped).
 * @return hipSuccess on success.
 */
hipError_t allocHostMemory(size_t size, void** ptr, const char* label,
                           unsigned flags = XIO_HOST_MEM_MAPPED);

/**
 * @brief Free host memory allocated by
 *        allocHostMemory().
 * @param ptr Pointer to free.
 * @param flags Flags used at allocation time.
 */
void freeHostMemory(void* ptr, unsigned flags);

/**
 * @brief Export memory as DMA-BUF.
 *
 * Uses hsa_amd_portable_export_dmabuf (v1) when flags
 * are zero, and hsa_amd_portable_export_dmabuf_v2 when
 * explicit flags are requested (ROCm 7.1+).
 *
 * @param ptr Pointer to export.
 * @param size Size in bytes.
 * @param fd_out Output dmabuf file descriptor.
 * @param offset_out Output offset within dmabuf.
 * @param flags hsa_amd_dma_buf_mapping_type_t flags
 *              (default: NONE).
 * @return HSA status code.
 */
__host__ hsa_status_t exportDmabuf(const void* ptr, size_t size, int* fd_out,
                                   uint64_t* offset_out, uint64_t flags = 0);

/**
 * @brief Close a dmabuf file descriptor.
 *
 * Calls hsa_amd_portable_close_dmabuf (ROCm 7.1+).
 *
 * @param fd dmabuf file descriptor to close.
 * @return HSA status code.
 */
__host__ hsa_status_t closeDmabuf(int fd);

/**
 * @brief Extract endpoint name from CLI arguments.
 * @param argc Argument count.
 * @param argv Argument values.
 * @return Endpoint name, or empty string if not found.
 */
__host__ std::string extractEndpointName(int argc, char** argv);

/**
 * @brief Resolved NVMe controller and namespace paths.
 */
struct NvmeDevicePath {
  std::string namespacePath;  /**< Namespace path used for I/O, if any. */
  std::string controllerPath; /**< Controller path for admin commands. */
  std::string controllerName; /**< Sysfs controller name, e.g. nvme0. */
};

/**
 * @brief Resolve an NVMe controller or namespace path.
 *
 * Accepts controller nodes such as /dev/nvme0 and namespace paths such as
 * /dev/disk/by-id/... links. Namespace inputs preserve the original namespace
 * path while deriving the controller path required by NVMe admin ioctls.
 *
 * @param device_path Controller or namespace device path.
 * @param nsid Namespace ID to use when deriving a namespace from a controller.
 * @param resolved Output resolved path information.
 * @return 0 on success, negative error code on failure.
 */
__host__ int resolveNvmeDevicePath(const char* device_path, uint32_t nsid,
                                   NvmeDevicePath* resolved);

/**
 * @brief Detect PCI MMIO bridge BDF by scanning PCI sysfs.
 *
 * Looks for Vendor ID 0x1b36 and Device ID 0x0015. Errors
 * out if zero or more than one bridge is found.
 *
 * @param bdf_out Output BDF in ROCM_XIO_BDF encoding (uint32_t).
 * @return 0 on success, negative error code on failure.
 */
__host__ int detectPciMmioBridgeBdf(uint32_t* bdf_out);

/**
 * @brief Detect PCI BDF from a device file path.
 * @param device_path Device path (e.g., "/dev/nvme0").
 * @param bdf_out Output BDF in ROCM_XIO_BDF encoding (uint32_t).
 * @return 0 on success, negative error code on failure.
 */
__host__ int detectBdfFromDevice(const char* device_path, uint32_t* bdf_out);

/**
 * @brief Detect if an NVMe controller is emulated.
 *
 * Checks Vendor ID against QEMU's 0x1b36.
 *
 * @param device_path Device path (e.g., "/dev/nvme0").
 * @param is_emulated_out Output: true if emulated.
 * @return 0 on success, negative error code on failure.
 */
__host__ int detectEmulatedNvme(const char* device_path, bool* is_emulated_out);

/**
 * @brief Check if the rocm-xio kernel module is loaded.
 * @return true if module is loaded.
 */
__host__ bool checkKernelModuleLoaded();

/**
 * @brief Load the rocm-xio kernel module via modprobe.
 * @return 0 on success, negative error code on failure.
 */
__host__ int loadKernelModule();

/**
 * @brief Ensure the rocm-xio device node exists.
 * @return 0 on success, negative error code on failure.
 * @note Requires root to create the node.
 */
__host__ int ensureDeviceNode();

/**
 * @brief Open a device with retry and exponential backoff.
 *
 * Retries only on EAGAIN/EWOULDBLOCK errors.
 *
 * @param device_path Path to device file.
 * @param flags Open flags (e.g., O_RDWR).
 * @param device_name Human-readable name (can be NULL).
 * @param max_retries Maximum retry attempts (default: 5).
 * @param initial_delay_ms Initial retry delay in ms
 *                         (default: 100).
 * @return File descriptor on success, -1 on failure.
 */
__host__ int openDeviceWithRetry(const char* device_path, int flags,
                                 const char* device_name, int max_retries,
                                 int initial_delay_ms);

/**
 * @brief Export VRAM as DMA-BUF and register with the
 *        kernel module.
 *
 * @param vram_ptr Pointer to VRAM buffer.
 * @param size Buffer size in bytes.
 * @param nvme_bdf NVMe controller BDF (ROCM_XIO_BDF encoding).
 * @param kernel_module_device Kernel module device path.
 * @param phys_addr_out Output physical/DMA address.
 * @param is_emulated true for emulated NVMe.
 * @return 0 on success, negative error code on failure.
 *
 * @note Requires ROCm 5.3+ with dmabuf support, kernel
 *       CONFIG_DMABUF_MOVE_NOTIFY and CONFIG_PCI_P2PDMA.
 */
__host__ int exportRegVramBuf(void* vram_ptr, size_t size, uint32_t nvme_bdf,
                              const char* kernel_module_device,
                              uint64_t* phys_addr_out, bool is_emulated);

/**
 * @brief Buffer allocation result structure.
 */
struct xioBufferInfo {
  void* hostPtr;           /**< CPU-accessible allocation pointer. */
  void* gpuPtr;            /**< GPU-accessible pointer to the buffer. */
  uint64_t dmaAddr;        /**< DMA address for device-backed buffers. */
  bool isDeviceMemory;     /**< true when allocated in GPU memory. */
  uint64_t* pagePhysAddrs; /**< Host-buffer physical address per page. */
  uint32_t numPages;       /**< Number of entries in pagePhysAddrs. */
};

/**
 * @brief Allocate a GPU-accessible buffer for DMA.
 *
 * Allocates device or host memory based on memoryMode
 * bit 3 and sets it up for GPU access and DMA operations.
 *
 * @param size Buffer size in bytes.
 * @param memoryMode Memory mode flags (bit 3 = device).
 * @param targetBdf Target BDF (ROCM_XIO_BDF encoding) for
 *                  DMA-BUF registration.
 * @param devicePath Path for emulation detection.
 * @param bufferInfo Output buffer information.
 * @return hipSuccess on success, error code on failure.
 */
__host__ hipError_t allocateGpuAccessibleBuffer(
  size_t size, unsigned memoryMode, uint32_t targetBdf, const char* devicePath,
  struct xioBufferInfo* bufferInfo);

/**
 * @brief Free a GPU-accessible buffer.
 * @param bufferInfo Buffer info from
 *                   allocateGpuAccessibleBuffer.
 */
__host__ void freeGpuAccessibleBuffer(struct xioBufferInfo* bufferInfo);

/**
 * @brief Validate that a pointer is GPU-accessible.
 * @param ptr Pointer to validate (nullptr returns true).
 * @param name Descriptive name for error messages.
 * @param disableOnFailure true to print error, false for
 *                         warning.
 * @return true if GPU-accessible (or nullptr).
 */
__host__ bool validateGpuPointer(void* ptr, const char* name,
                                 bool disableOnFailure);

/**
 * @brief Get physical address via /proc/self/pagemap.
 *
 * @param virt_addr Virtual address to translate.
 * @return Physical address on success, 0 on failure.
 *
 * @note Requires CAP_SYS_ADMIN or root. May not work with
 *       IOMMU. For VRAM, use the overloaded version.
 */
__host__ uint64_t getPhysAddr(void* virt_addr);

/**
 * @brief Get physical address for a buffer.
 *
 * For device memory: exports as DMA-BUF and registers with
 * the kernel module.
 * For host memory: uses /proc/self/pagemap.
 *
 * @param buffer_ptr Buffer virtual address.
 * @param size Buffer size in bytes.
 * @param is_device true for device memory (VRAM).
 * @param nvme_bdf NVMe controller BDF (ROCM_XIO_BDF encoding).
 * @param kernel_module_device Kernel module device path.
 * @param is_emulated true if NVMe is emulated.
 * @param buffer_name Name for logging.
 * @return Physical address on success, 0 on failure.
 */
__host__ uint64_t getPhysAddr(void* buffer_ptr, size_t size, bool is_device,
                              uint32_t nvme_bdf,
                              const char* kernel_module_device,
                              bool is_emulated, const char* buffer_name);

/**
 * @brief Get physical addresses for each page of a buffer.
 *
 * Uses /proc/self/pagemap to resolve physical addresses.
 * Only works for host memory; device memory uses DMA-BUF.
 *
 * @param virt_addr Page-aligned virtual address.
 * @param size Size of the buffer in bytes.
 * @param phys_out Output array for physical addresses.
 * @param max_pages Maximum entries in phys_out.
 * @return Number of pages on success, negative on failure.
 */
__host__ int getPagePhysAddrs(void* virt_addr, size_t size, uint64_t* phys_out,
                              size_t max_pages);

/**
 * @brief Register a queue address with the kernel module.
 *
 * Registers virtual and physical addresses for kprobe
 * injection into NVMe CREATE_SQ/CREATE_CQ commands.
 *
 * @param kmod_fd File descriptor for kernel module device.
 * @param virt_addr Virtual address of the queue.
 * @param phys_addr Physical address of the queue.
 * @param size Size of the queue in bytes.
 * @param queue_type 0 for SQ, 1 for CQ.
 * @param nvme_bdf NVMe controller BDF (ROCM_XIO_BDF encoding).
 * @param prp2 PRP2 address for multi-page queues.
 * @param queue_name Name for logging.
 * @return 0 on success, negative error code on failure.
 */
int kmodRegQueue(int kmod_fd, void* virt_addr, uint64_t phys_addr, size_t size,
                 uint8_t queue_type, uint32_t nvme_bdf, uint64_t prp2,
                 const char* queue_name);

/**
 * @brief Isolate one NVMe I/O queue from the in-kernel block layer.
 *
 * Calls @c ROCM_XIO_QUIESCE_NS on the kernel module. When @p qid
 * is non-zero only the matching @c blk_mq_hw_ctx is stopped via
 * @c blk_mq_stop_hw_queue() and the namespace's other hardware
 * queues keep dispatching I/O. When @p qid is zero the entire
 * namespace @c request_queue is quiesced via
 * @c blk_mq_quiesce_queue(), pausing host I/O on every hardware
 * queue backing the namespace until the matching unquiesce call.
 *
 * Older kernel modules without QUIESCE_NS support return
 * @c -ENOTTY. Callers should treat that as a soft warning and
 * continue, since older deployments simply lose the extra
 * defence-in-depth rather than become broken.
 *
 * @param kmod_fd Open file descriptor for /dev/rocm-xio.
 * @param ns_path Block-device path for the namespace
 *        (for example "/dev/nvme2n1").
 * @param qid NVMe I/O queue ID to isolate; pass 0 to quiesce the
 *        whole namespace request_queue instead.
 * @return 0 on success, negative errno on failure.
 */
__host__ int xioQuiesceNvmeNamespace(int kmod_fd, const char* ns_path,
                                     uint32_t qid);

/**
 * @brief Restart a previously isolated NVMe I/O queue.
 *
 * Pairs with @ref xioQuiesceNvmeNamespace. The same @p qid that
 * was passed to the quiesce call must be passed here so the
 * kernel module restarts the matching hctx (or unquiesces the
 * whole namespace when @p qid is zero). The rocm-xio character
 * device also auto-restarts any hctx this fd left stopped when
 * it is closed, so it is safe (but not encouraged) to skip the
 * explicit unquiesce on the abort path.
 *
 * @param kmod_fd Open file descriptor for /dev/rocm-xio.
 * @param ns_path Block-device path for the namespace.
 * @param qid NVMe I/O queue ID that was previously quiesced, or
 *        0 for a whole-namespace unquiesce.
 * @return 0 on success, negative errno on failure.
 */
__host__ int xioUnquiesceNvmeNamespace(int kmod_fd, const char* ns_path,
                                       uint32_t qid);

/**
 * @brief Queue setup structure for unified initialization.
 */
struct xioQueueSetup {
  void* virt;             /**< CPU-accessible queue base. */
  void* gpu;              /**< GPU-accessible queue base. */
  uint64_t phys;          /**< Physical or DMA address for queue base. */
  bool uses_coherent;     /**< Queue was reallocated as coherent host mem. */
  void* prp_list;         /**< CPU pointer to queue PRP list, if needed. */
  uint64_t prp_list_phys; /**< Physical address of prp_list. */
  uint64_t prp2;          /**< NVMe PRP2 value for multi-page queues. */
  bool uses_contig;       /**< Queue was allocated by kernel contig path. */
  uint32_t contig_id;     /**< mmap offset identifying contig allocation. */
};

/**
 * @brief Set up a queue for GPU and PCIe access.
 *
 * Performs allocation, coherent reallocation, HIP
 * registration, GPU pointer acquisition, and physical
 * address resolution.
 *
 * @param size Queue size in bytes.
 * @param is_device true for device memory.
 * @param nvme_bdf NVMe controller BDF (ROCM_XIO_BDF encoding).
 * @param kernel_module_device Kernel module device path.
 * @param is_emulated true if NVMe is emulated.
 * @param queue_name Name for logging.
 * @param setup Output structure with pointers/handles.
 * @return 0 on success, negative error code on failure.
 */
__host__ int setupQueueForGpu(size_t size, bool is_device, uint32_t nvme_bdf,
                              const char* kernel_module_device,
                              bool is_emulated, const char* queue_name,
                              struct xioQueueSetup* setup);

/**
 * @brief Build a PRP list for a multi-page queue (PC=0).
 *
 * For queues spanning >1 host memory page, resolves
 * per-page physical addresses and builds a PRP list
 * buffer. Sets setup->prp2, setup->prp_list, and
 * setup->prp_list_phys. No-op for single-page queues.
 *
 * @param setup Queue setup (must have virt allocated).
 * @param queue_size Queue size in bytes.
 * @param is_device true for device memory.
 * @param queue_name Name for logging.
 * @return 0 on success, negative error code on failure.
 */
__host__ int buildQueuePrpList(struct xioQueueSetup* setup, size_t queue_size,
                               bool is_device, const char* queue_name);

/**
 * @brief Allocate contiguous DMA memory via kernel module.
 *
 * Uses dma_alloc_coherent in the kernel module to obtain
 * physically contiguous memory for CQR=1 controllers.
 * Maps the result into userspace and registers with HIP
 * for GPU access (same pattern as mapPciBar).
 *
 * @param size Queue size in bytes.
 * @param nvme_bdf NVMe controller BDF (ROCM_XIO_BDF encoding).
 * @param queue_name Name for logging.
 * @param setup Output structure with pointers/handles.
 * @param kernel_module_device Kernel module device path
 *        (defaults to ROCM_XIO_DEVICE_PATH).
 * @return 0 on success, negative error code on failure.
 */
__host__ int setupContigQueueForGpu(
  size_t size, uint32_t nvme_bdf, const char* queue_name,
  struct xioQueueSetup* setup,
  const char* kernel_module_device = ROCM_XIO_DEVICE_PATH);

/**
 * @brief Free contiguous DMA queue memory.
 *
 * Unregisters from HIP, unmaps from userspace, and
 * releases the kernel module allocation.
 *
 * @param setup Queue setup from setupContigQueueForGpu.
 * @param size Queue size in bytes.
 * @param queue_name Name for logging.
 */
__host__ void freeContigQueue(struct xioQueueSetup* setup, size_t size,
                              const char* queue_name);

/**
 * @brief Register memory with HIP for GPU access.
 * @param host_ptr Host-accessible pointer.
 * @param size Size in bytes.
 * @param name Name for logging.
 * @param gpu_ptr_out Output GPU-accessible pointer.
 * @return 0 on success, negative error code on failure.
 */
__host__ int registerMemoryForGpu(void* host_ptr, size_t size, const char* name,
                                  void** gpu_ptr_out);

/**
 * @brief Write a queue entry to device-visible memory
 *        using wide (8-byte) stores.
 *
 * Copies @p Size bytes from a locally-built queue entry
 * at @p src to the destination slot at @p dst.
 *
 * On the GPU the stores are plain, not volatile.  A
 * volatile store is a system-coherent store followed by
 * a wait for it, so a 64-byte entry cost eight stalls,
 * about 1.9 us on an MI355X against 53 ns for the copy.
 * A plain store is not visible outside the GPU by
 * itself: what makes it visible to a peer device or to
 * the host is a system-scope fence after it, which
 * writes the cache back.  So every enqueue must be
 * followed, before the peer is told to look, by one of
 *   - XioComDoorbell() or ringDoorbell(), which fence
 *     before their store;
 *   - an `__ATOMIC_RELEASE` or `__ATOMIC_SEQ_CST`
 *     `__hip_atomic_store` at system scope, which does
 *     the same;
 *   - `__threadfence_system()`, or @p Fence = true.
 * One fence covers every entry written before it.
 *
 * Use this for all SQE, WQE, and command writes to
 * submission queues, send queues, or command rings
 * regardless of endpoint type.
 *
 * @tparam Size   Number of bytes to copy.  Must be a
 *                compile-time constant, a multiple of 8,
 *                and in the range (0, 256].
 * @tparam Fence  When @c true, a `__threadfence_system()`
 *                is emitted after the last store to
 *                guarantee system-wide visibility before
 *                a subsequent doorbell write.  Defaults
 *                to @c false so that callers batching
 *                multiple entries can defer the fence.
 *
 * @param[in]  src  Pointer to the locally-built entry.
 *                  Must be at least 8-byte aligned.
 * @param[out] dst  Volatile pointer to the destination
 *                  queue slot.  Must be at least 8-byte
 *                  aligned.
 *
 * @note Both @p src and @p dst must be 8-byte aligned.
 *       All queue slot allocators in rocm-xio satisfy
 *       this (NVMe SQE slots are 64 B, RDMA WQE slots
 *       are >= 16 B, PCI MMIO bridge slots are at a
 *       16 B-aligned base).
 * @note On host builds the fence is a no-op and the
 *       stores are volatile 8-byte stores, in order,
 *       which is what MMIO needs.
 * @note A consumer with no doorbell, such as a peer
 *       that polls the slot, sees nothing until a fence:
 *       use @p Fence = true there.
 *
 * @par Example
 * @code
 * nvme_sqe sqeLocal = {};
 * // ... fill sqeLocal ...
 * xio::XioComEnqueue<sizeof(nvme_sqe)>(
 *     &sqeLocal, &sqeAddr[sq_tail]);
 * // fence deferred to ringDoorbell
 * @endcode
 *
 * @see XioComDequeue  For the corresponding read path.
 * @see ringDoorbell   Typically called after one or more
 *                     XioComEnqueue calls.
 */
template <uint32_t Size, bool Fence = false>
__host__ __device__ static inline void XioComEnqueue(const void* src,
                                                     volatile void* dst) {
  static_assert(Size % sizeof(uint64_t) == 0, "Size must be a multiple of 8");
  static_assert(Size > 0 && Size <= 256, "Size out of expected range");
  const uint64_t* s = reinterpret_cast<const uint64_t*>(src);
  constexpr uint32_t N = Size / sizeof(uint64_t);
#ifdef __HIP_DEVICE_COMPILE__
  uint64_t* d = const_cast<uint64_t*>(
    reinterpret_cast<volatile uint64_t*>(dst));
#pragma unroll
  for (uint32_t i = 0; i < N; i++) {
    d[i] = s[i];
  }
  if constexpr (Fence)
    __threadfence_system();
#else
  volatile uint64_t* d = reinterpret_cast<volatile uint64_t*>(dst);
  for (uint32_t i = 0; i < N; i++) {
    d[i] = s[i];
  }
#endif
}

/**
 * @brief Read a queue entry from device-visible memory
 *        using wide (8-byte) loads.
 *
 * Copies @p Size bytes from a volatile source queue
 * slot at @p src into a local struct at @p dst using
 * `uint64_t`-width loads.  The compiler fully unrolls
 * the copy into exactly `Size / 8` load instructions.
 *
 * Use this for all CQE and completion-queue reads
 * regardless of endpoint type.
 *
 * @tparam Size  Number of bytes to copy.  Must be a
 *               compile-time constant, a multiple of 8,
 *               and in the range (0, 256].
 *
 * @param[in]  src  Volatile pointer to the source queue
 *                  slot.  Must be at least 8-byte
 *                  aligned.
 * @param[out] dst  Pointer to the local destination
 *                  struct.  Must be at least 8-byte
 *                  aligned.
 *
 * @note The caller is responsible for any ordering
 *       required after the read (e.g. checking a phase
 *       bit before consuming the entry).
 *
 * @par Example
 * @code
 * nvme_cqe cqeLocal;
 * xio::XioComDequeue<sizeof(nvme_cqe)>(
 *     &cqeAddr[cq_head], &cqeLocal);
 * if (NVME_CQE_STATUS_PHASE(cqeLocal.status)
 *     == expected_phase) { ... }
 * @endcode
 *
 * @see XioComEnqueue  For the corresponding write path.
 */
template <uint32_t Size>
__host__ __device__ static inline void XioComDequeue(volatile const void* src,
                                                     void* dst) {
  static_assert(Size % sizeof(uint64_t) == 0, "Size must be a multiple of 8");
  static_assert(Size > 0 && Size <= 256, "Size out of expected range");
  uint64_t* d = reinterpret_cast<uint64_t*>(dst);
  constexpr uint32_t N = Size / sizeof(uint64_t);
#ifdef __HIP_DEVICE_COMPILE__
  /* System-scope atomic loads bypass GPU caches so the GPU kernel sees
   * device-DMA writes (e.g. NVMe CQEs, RDMA completions written by QEMU/ERNIC
   * to guest RAM) without needing a separate cache invalidation instruction. */
  const uint64_t* s = reinterpret_cast<const uint64_t*>(
    reinterpret_cast<uintptr_t>(src));
#pragma unroll
  for (uint32_t i = 0; i < N; i++) {
    d[i] = __hip_atomic_load(&s[i], __ATOMIC_ACQUIRE,
                             __HIP_MEMORY_SCOPE_SYSTEM);
  }
#else
  volatile const uint64_t* s = reinterpret_cast<volatile const uint64_t*>(src);
#pragma unroll
  for (uint32_t i = 0; i < N; i++) {
    d[i] = s[i];
  }
#endif
}

/**
 * @brief Write a doorbell register using an atomic store
 *        with system-scope release ordering.
 *
 * Drains all prior memory operations with a single
 * `__threadfence_system()`, then performs a
 * `__hip_atomic_store` with `__ATOMIC_RELEASE` and
 * `__HIP_MEMORY_SCOPE_SYSTEM`.  The atomic store
 * implicitly provides post-store ordering, eliminating
 * the need for a second fence after the write.
 *
 * Supports 32-bit (NVMe, ERNIC) and 64-bit (BNXT, MLX5,
 * IONIC) doorbell widths via the @p T template parameter.
 *
 * On host builds, falls back to a plain volatile store
 * (sufficient for MMIO ordering on x86).
 *
 * @tparam T  Doorbell value type (`uint32_t` or
 *            `uint64_t`).
 *
 * @param[out] addr   Pointer to the doorbell register.
 *                    Must be naturally aligned for @p T.
 * @param[in]  value  Value to write (e.g. queue tail,
 *                    encoded DB header).
 *
 * @see ringDoorbell       Uses this for NVMe doorbells.
 * @see XioComEnqueue      Typically called before this to
 *                         write SQE/WQE data.
 */
template <typename T>
__host__ __device__ static inline void XioComDoorbell(T* addr, T value) {
#ifdef __HIP_DEVICE_COMPILE__
  __threadfence_system();
  __hip_atomic_store(addr, value, __ATOMIC_RELEASE, __HIP_MEMORY_SCOPE_SYSTEM);
#else
  *reinterpret_cast<volatile T*>(addr) = value;
#endif
}

/**
 * @brief Load a value from host-shared memory using system-scope atomics.
 *
 * On device code uses __hip_atomic_load with SYSTEM scope to bypass GPU
 * caches so the GPU kernel sees writes made by the host (DMA, CPU stores).
 * Required when GPU kernel reads memory written by QEMU DMA or the host CPU.
 *
 * @tparam T  Value type.
 * @param addr  Pointer to the memory location to read.
 * @return  The value at *addr, coherent with system memory.
 */
template <typename T>
__host__ __device__ static inline T XioComLoad(const volatile T* addr) {
#ifdef __HIP_DEVICE_COMPILE__
  return __hip_atomic_load(const_cast<const T*>(addr), __ATOMIC_ACQUIRE,
                           __HIP_MEMORY_SCOPE_SYSTEM);
#else
  return *addr;
#endif
}

/**
 * @brief Ring a doorbell register via direct MMIO write.
 *
 * Uses XioComDoorbell for a single pre-fence + atomic
 * store.  When XIO_DOORBELL_FENCE_AGGRESSIVE is defined at
 * compile time, delegates to ringDoorbellFenced() for
 * extra ISA-level cache invalidations.
 *
 * @param doorbell_addr GPU-accessible doorbell pointer.
 * @param value Value to write (typically queue tail).
 */
__host__ __device__ static inline void ringDoorbell(
  volatile uint32_t* doorbell_addr, uint32_t value);

/**
 * @brief Ring a doorbell with aggressive ISA-level fencing.
 *
 * On RDNA GPUs emits explicit wait/drain plus cache-bypass
 * store and cache invalidation to force MMIO ordering; on
 * CDNA falls back to the __threadfence_system() path used by
 * ringDoorbell(). Use when debugging doorbell ordering on
 * consumer RDNA hardware.
 *
 * @param doorbell_addr GPU-accessible doorbell pointer.
 * @param value Value to write (typically queue tail).
 */
__host__ __device__ static inline void ringDoorbellFenced(
  volatile uint32_t* doorbell_addr, uint32_t value) {
#ifdef __HIP_DEVICE_COMPILE__
#if __gfx1200__ || __gfx1201__
  /* The waits below do not write the cache back; entries enqueued with
   * plain stores need that before the device is told to read them. */
  __threadfence_system();
  asm volatile("s_wait_kmcnt 0x0 \n"
               "s_wait_loadcnt 0x0 \n"
               "s_wait_storecnt 0x0 \n"
               "global_store_b32 %0, %1, off scope:SCOPE_SYS \n"
               "s_wait_kmcnt 0x0 \n"
               "s_wait_loadcnt 0x0 \n"
               "s_wait_storecnt 0x0 \n" ::"v"(doorbell_addr),
               "v"(value)
               : "memory");
  __threadfence_system();
#elif __gfx1010__ || __gfx1030__ || __gfx1031__ || __gfx1032__ ||              \
  __gfx1100__ || __gfx1101__ || __gfx1102__
  __threadfence_system();
  asm volatile("s_waitcnt lgkmcnt(0) vmcnt(0) \n"
               "s_waitcnt_vscnt null, 0x0 \n"
               "global_store_dword %0, %1, off glc slc dlc \n"
               "s_waitcnt lgkmcnt(0) vmcnt(0) \n"
               "s_waitcnt_vscnt null, 0x0 \n"
               "buffer_gl1_inv \n"
               "buffer_gl0_inv \n" ::"v"(doorbell_addr),
               "v"(value)
               : "memory");
  __threadfence_system();
#else
  __threadfence_system();
  *doorbell_addr = value;
  __threadfence_system();
#endif
#else
  *doorbell_addr = value;
#endif
}

__host__ __device__ static inline void ringDoorbell(
  volatile uint32_t* doorbell_addr, uint32_t value) {
#ifdef XIO_DOORBELL_FENCE_AGGRESSIVE
  ringDoorbellFenced(doorbell_addr, value);
#else
  XioComDoorbell(const_cast<uint32_t*>(doorbell_addr), value);
#endif
}

/**
 * @brief Ring a doorbell at a base+offset address.
 * @param base_addr Base address (e.g., BAR0).
 * @param offset Byte offset to the doorbell register.
 * @param value Value to write.
 */
__host__ __device__ static inline void ringDoorbell(void* base_addr,
                                                    uint32_t offset,
                                                    uint32_t value) {
  if (base_addr != nullptr) {
    volatile uint32_t* doorbell_reg = reinterpret_cast<volatile uint32_t*>(
      static_cast<volatile char*>(base_addr) + offset);
    ringDoorbell(doorbell_reg, value);
  }
}

/**
 * @brief Ring a doorbell at base+offset with aggressive
 *        ISA-level fencing.
 * @param base_addr Base address (e.g., BAR0).
 * @param offset Byte offset to the doorbell register.
 * @param value Value to write.
 */
__host__ __device__ static inline void ringDoorbellFenced(void* base_addr,
                                                          uint32_t offset,
                                                          uint32_t value) {
  if (base_addr != nullptr) {
    volatile uint32_t* doorbell_reg = reinterpret_cast<volatile uint32_t*>(
      static_cast<volatile char*>(base_addr) + offset);
    ringDoorbellFenced(doorbell_reg, value);
  }
}

/**
 * @brief PCI MMIO Bridge ring metadata
 *        (matches QEMU device).
 */
struct pci_mmio_bridge_ring_meta {
  uint32_t producer_idx; /**< Next command slot produced by the GPU. */
  uint32_t consumer_idx; /**< Next command slot consumed by the bridge. */
  uint32_t queue_depth;  /**< Number of command entries in the ring. */
  uint32_t reserved;     /**< Reserved for ABI alignment; must be zero. */
} __attribute__((packed));

/**
 * @brief PCI MMIO Bridge command structure
 *        (matches QEMU device).
 */
struct pci_mmio_bridge_command {
  uint16_t target_bdf; /**< Target bus:device:function (no domain; QEMU
                          protocol). */
  uint8_t target_bar;  /**< Target BAR number. */
  uint8_t reserved1;   /**< Reserved padding; must be zero. */
  uint32_t offset;     /**< Byte offset within the target BAR. */
  uint64_t value;      /**< Write value or read result. */
  uint8_t command;     /**< PCI_MMIO_BRIDGE_CMD_* command code. */
  uint8_t size;        /**< Transfer size in bytes: 1, 2, 4, or 8. */
  uint8_t status;      /**< PCI_MMIO_BRIDGE_STATUS_* completion code. */
  uint8_t reserved2;   /**< Reserved padding; must be zero. */
  uint32_t sequence;   /**< Monotonic command sequence number. */
} __attribute__((packed));

/**
 * @brief Map PCI MMIO bridge shadow buffer via kmod.
 * @param bridge_bdf Bridge BDF in ROCM_XIO_BDF encoding.
 * @param virt_addr Output mapped virtual address.
 * @return 0 on success, negative error code on failure.
 */
__host__ int mapMmioBridgeShadowBuffer(uint32_t bridge_bdf, void** virt_addr);
/** @brief Allocate shadow ring from heap for rocjitsu (flat GPU aperture). */
__host__ int allocMmioBridgeShadowBufferRocjitsu(uint32_t bridge_bdf,
                                                 size_t size, void** virt_addr);
/** @brief Write the override GPA to the bridge's config register. */
__host__ int writeBridgeOverrideGpa(uint32_t bridge_bdf, uint64_t gpa);

/**
 * @brief Register shadow buffer for GPU access.
 * @param shadow_virt Host virtual address of shadow buffer.
 * @param shadow_size Shadow buffer size in bytes.
 * @param gpu_ptr_out Output GPU-accessible pointer.
 * @return 0 on success, negative error code on failure.
 */
__host__ int registerMmioBridgeShadowBufferForGpu(void* shadow_virt,
                                                  size_t shadow_size,
                                                  void** gpu_ptr_out);

/** @brief Start the in-kernel NVMe doorbell relay (bypasses QEMU bridge). */
__host__ int startKmodNvmeRelay(uint64_t ring_gpa, uint32_t nvme_bdf);
/** @brief Stop the in-kernel NVMe doorbell relay. */
__host__ void stopKmodNvmeRelay(void);

/**
 * @brief Map a PCI BAR for GPU access.
 * @param pci_bdf PCI device BDF in ROCM_XIO_BDF encoding.
 * @param bar BAR number (0-5).
 * @param bar_cpu Output CPU-accessible BAR pointer.
 * @param bar_gpu Output GPU-accessible BAR pointer.
 * @param bar_size Size to map (defaults to 8192 if 0).
 * @return 0 on success, negative error code on failure.
 */
__host__ int mapPciBar(uint32_t pci_bdf, uint8_t bar, void** bar_cpu,
                       void** bar_gpu, size_t bar_size);

/**
 * @brief Read the CQR bit from the NVMe CAP register.
 *
 * CQR (Contiguous Queues Required) indicates whether the
 * controller requires physically contiguous I/O queues.
 * Reads via sysfs BAR0 resource mmap.
 *
 * @param pci_bdf NVMe controller BDF (ROCM_XIO_BDF encoding).
 * @param cqr_out Output: true if contiguous required.
 * @return 0 on success, negative error code on failure.
 */
__host__ int readNvmeCapCqr(uint32_t pci_bdf, bool* cqr_out);

/**
 * @brief Generate and submit a PCI MMIO bridge command.
 *
 * Handles ring buffer management, command structure
 * population, and memory ordering.
 *
 * @note The QEMU PCI MMIO bridge command protocol carries only a
 *       16-bit bus:device:function field (no domain).  Callers with
 *       a full 32-bit ROCM_XIO_BDF value should pass the lower 16 bits
 *       (bits 15:0) which encode bus, device, and function.  Domain 0
 *       is the only domain supported by this bridge.
 *
 * @param shadowBufferVirt Shadow buffer pointer.
 * @param targetBdf Target device bus:device:function (lower 16 bits of
 *                  ROCM_XIO_BDF, i.e. domain must be 0).
 * @param targetBar Target BAR number.
 * @param offset Offset within BAR.
 * @param value Value to write (or read result).
 * @param command Command type (PCI_MMIO_BRIDGE_CMD_*).
 * @param size Transfer size in bytes (1, 2, 4, or 8).
 */
__host__ __device__ void genPciMmioBridgeCmd(void* shadowBufferVirt,
                                             uint16_t targetBdf,
                                             uint8_t targetBar, uint32_t offset,
                                             uint64_t value, uint8_t command,
                                             uint8_t size);

} // namespace xio

#if defined(ROCM_XIO_BUILDING_LIBRARY) && defined(ROCM_XIO_SHARED)
#pragma GCC visibility pop
#endif

#endif // XIO_H
