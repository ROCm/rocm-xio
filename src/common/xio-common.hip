/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

#include <errno.h>

#include <algorithm>
#include <climits>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iomanip>
#include <iostream>
#include <limits>
#include <map>
#include <mutex>
#include <string>
#include <vector>

#include <hip/hip_runtime.h>

#include <dirent.h>
#include <fcntl.h>
#include <linux/ioctl.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "xio-env.h"
#include "xio.h"

#ifndef __HIP_DEVICE_COMPILE__
#include <cstdint>

#include <hsa/hsa.h>
#include <hsa/hsa_ext_amd.h>
#endif // __HIP_DEVICE_COMPILE__

namespace xio {

struct VmemAlloc {
  hipMemGenericAllocationHandle_t handle;
  size_t size;
};

static std::mutex vmemMutex;
static std::map<void*, VmemAlloc> vmemAllocations;

void printDeviceInfo() {
  int deviceCount;
  HIP_CHECK(hipGetDeviceCount(&deviceCount));
  std::cout << "Number of devices: " << deviceCount << std::endl;

  for (int deviceId = 0; deviceId < deviceCount; ++deviceId) {
    hipDeviceProp_t deviceProp;
    HIP_CHECK(hipGetDeviceProperties(&deviceProp, deviceId));
    std::cout << "Device " << deviceId + 1 << ":" << std::endl
              << " Properties:" << std::endl;
    std::cout << "  Name: " << deviceProp.name << std::endl;
    std::cout << "  Total Global Memory: "
              << deviceProp.totalGlobalMem / (1024 * 1024) << " MiB"
              << std::endl;
    std::cout << "  Shared Memory per Block: "
              << deviceProp.sharedMemPerBlock / 1024 << " KiB" << std::endl;
    std::cout << "  Registers per Block: " << deviceProp.regsPerBlock
              << std::endl;
    std::cout << "  Warp Size: " << deviceProp.warpSize << std::endl;
    std::cout << "  Max Threads per Block: " << deviceProp.maxThreadsPerBlock
              << std::endl;
    std::cout << "  Max Threads per Multiprocessor: "
              << deviceProp.maxThreadsPerMultiProcessor << std::endl;
    std::cout << "  Number of Multiprocessors: "
              << deviceProp.multiProcessorCount << std::endl;
    std::cout << "  Max Threads Dimensions: [" << deviceProp.maxThreadsDim[0]
              << ", " << deviceProp.maxThreadsDim[1] << ", "
              << deviceProp.maxThreadsDim[2] << "]" << std::endl;
    std::cout << "  Max Grid Size: [" << deviceProp.maxGridSize[0] << ", "
              << deviceProp.maxGridSize[1] << ", " << deviceProp.maxGridSize[2]
              << "]" << std::endl;
    std::cout << "  Max Clock Frequency (Multiprocessor): "
              << deviceProp.clockRate << " KHz" << std::endl;
    int wallClkRate;
    HIP_CHECK(hipDeviceGetAttribute(&wallClkRate,
                                    hipDeviceAttributeWallClockRate, deviceId));
    std::cout << "  Wall Clock Frequency (Constant): " << wallClkRate << " KHz"
              << std::endl;
  }
}

// Print GPU arch, UUID, and PCIe bus address.
void printGpuDeviceDetails(int deviceId) {
  hipDeviceProp_t prop;
  hipError_t err = hipGetDeviceProperties(&prop, deviceId);
  if (err != hipSuccess) {
    std::cout << "  GPU " << deviceId << ": failed to get properties ("
              << hipGetErrorString(err) << ")" << std::endl;
    return;
  }
  std::cout << "  Device ID: " << deviceId << std::endl;
  const char* modelName = prop.name;
  if (modelName != nullptr) {
    std::cout << "  Model: " << modelName << std::endl;
  } else {
    // No known model from GCN arch; show driver name
    char nameBuf[256];
    err = hipDeviceGetName(nameBuf, sizeof(nameBuf),
                           static_cast<hipDevice_t>(deviceId));
    if (err == hipSuccess && nameBuf[0] != '\0') {
      std::cout << "  Model: " << nameBuf << std::endl;
    } else {
      std::cout << "  Model: " << prop.name << std::endl;
    }
  }
  if (prop.gcnArchName[0] != '\0') {
    std::cout << "  GCN Arch: " << prop.gcnArchName << std::endl;
  }
  // UUID as hex string (hipUUID.bytes is 16 bytes)
  std::cout << "  UUID: ";
  for (int i = 0; i < 16; i++) {
    std::cout << std::hex << std::setfill('0') << std::setw(2)
              << (static_cast<unsigned>(prop.uuid.bytes[i]) & 0xFF);
  }
  std::cout << std::dec << std::endl;
  char pciBusId[32];
  err = hipDeviceGetPCIBusId(pciBusId, sizeof(pciBusId), deviceId);
  if (err == hipSuccess) {
    std::cout << "  PCIe Bus: " << pciBusId << std::endl;
  } else {
    std::cout << "  PCIe Bus: (unavailable)" << std::endl;
  }
}

__host__ hipError_t clearHipLaunchError(const char* endpoint,
                                        const char* kernel, uint32_t queue_id) {
  hipError_t err = hipGetLastError();
  if (err != hipSuccess) {
    ROCXIO_LOG_WARN("%s: cleared stale HIP error before %s "
                    "launch for queue %u: %s (code: %d)\n",
                    endpoint ? endpoint : "xio", kernel ? kernel : "kernel",
                    queue_id, hipGetErrorString(err), err);
  }
  return err;
}

__host__ hipError_t checkHipLaunchError(const char* endpoint,
                                        const char* kernel, uint32_t queue_id,
                                        unsigned blocks, unsigned threads,
                                        size_t shmem_bytes,
                                        hipStream_t stream) {
  hipError_t err = hipGetLastError();
  if (err != hipSuccess) {
    ROCXIO_LOG_ERROR("%s: %s launch failed for queue %u "
                     "(blocks=%u, threads=%u, shmem=%zu, stream=%p): "
                     "%s (code: %d)\n",
                     endpoint ? endpoint : "xio", kernel ? kernel : "kernel",
                     queue_id, blocks, threads, shmem_bytes, (void*)stream,
                     hipGetErrorString(err), err);
  }
  return err;
}

__host__ hipError_t syncHipKernel(const char* endpoint, const char* kernel,
                                  uint32_t queue_id, hipStream_t stream) {
  hipError_t err = stream ? hipStreamSynchronize(stream)
                          : hipDeviceSynchronize();
  if (err != hipSuccess) {
    ROCXIO_LOG_ERROR("%s: %s sync failed for queue %u "
                     "(stream=%p): %s (code: %d)\n",
                     endpoint ? endpoint : "xio", kernel ? kernel : "kernel",
                     queue_id, (void*)stream, hipGetErrorString(err), err);
  }
  return err;
}

void printStatistics(const std::vector<double>& durations,
                     unsigned totalIterations, unsigned numThreads,
                     unsigned readIterations, unsigned writeIterations,
                     unsigned verifiedReadsCount, unsigned verifyPass,
                     unsigned verifyFail) {
  if (durations.empty()) {
    return;
  }

  // Calculate statistics
  double minVal = *std::min_element(durations.begin(), durations.end());
  double maxVal = *std::max_element(durations.begin(), durations.end());
  double sum = 0.0;
  for (double d : durations)
    sum += d;
  double avg = sum / durations.size();

  double variance = 0.0;
  for (double d : durations) {
    variance += (d - avg) * (d - avg);
  }
  variance /= durations.size();
  double stddev = std::sqrt(variance);

  // Print statistics - choose appropriate unit based on average
  // Use ms if >= 1 ms, us if >= 1 us, otherwise ns
  double min_display, max_display, avg_display, stddev_display;
  const char* time_unit;

  if (avg >= 1000000.0) {
    // Use milliseconds
    min_display = minVal / 1000000.0;
    max_display = maxVal / 1000000.0;
    avg_display = avg / 1000000.0;
    stddev_display = stddev / 1000000.0;
    time_unit = " ms";
  } else if (avg >= 1000.0) {
    // Use microseconds
    min_display = minVal / 1000.0;
    max_display = maxVal / 1000.0;
    avg_display = avg / 1000.0;
    stddev_display = stddev / 1000.0;
    time_unit = " us";
  } else {
    // Use nanoseconds
    min_display = minVal;
    max_display = maxVal;
    avg_display = avg;
    stddev_display = stddev;
    time_unit = " ns";
  }

  std::cout << "\nStatistics:" << std::endl;

  // Print iterations - endpoint-specific (at the top)
  if (readIterations > 0 || writeIterations > 0) {
    // NVMe endpoint: show Reads and Writes on separate lines
    std::cout << "  Reads:            " << std::setw(10) << readIterations
              << std::endl;
    if (verifiedReadsCount != UINT_MAX && readIterations > 0) {
      // Show verified reads count if verification was attempted
      std::cout << "  Verified Reads:   " << std::setw(10) << verifiedReadsCount
                << std::endl;
    }
    std::cout << "  Writes:           " << std::setw(10) << writeIterations
              << std::endl;
  } else if (totalIterations > 0) {
    // Other endpoints: show total iterations
    std::cout << "  Iterations:       " << std::setw(10) << totalIterations
              << std::endl;
  }

  // Print threads if provided
  if (numThreads > 0) {
    std::cout << "  Threads:          " << std::setw(10) << numThreads
              << std::endl;
  }

  std::cout << "  Minimum:          " << std::setw(10) << std::fixed
            << std::setprecision(2) << min_display << time_unit << std::endl;
  std::cout << "  Maximum:          " << std::setw(10) << std::fixed
            << std::setprecision(2) << max_display << time_unit << std::endl;
  std::cout << "  Average:          " << std::setw(10) << std::fixed
            << std::setprecision(2) << avg_display << time_unit << std::endl;
  std::cout << "  Standard Dev:     " << std::setw(10) << std::fixed
            << std::setprecision(2) << stddev_display << time_unit << std::endl;

  if (verifyPass > 0 || verifyFail > 0) {
    std::cout << "  Verify Passed:    " << std::setw(10) << verifyPass
              << std::endl;
    std::cout << "  Verify Failed:    " << std::setw(10) << verifyFail
              << std::endl;
  }
}

void printHistogram(const std::vector<double>& durations, unsigned nIterations,
                    unsigned numThreads, unsigned readIterations,
                    unsigned writeIterations, unsigned verifiedReadsCount,
                    unsigned verifyPass, unsigned verifyFail) {
  if (durations.empty() || nIterations == 0) {
    return;
  }

  // Get min/max for histogram binning
  double minVal = *std::min_element(durations.begin(), durations.end());
  double maxVal = *std::max_element(durations.begin(), durations.end());

  if (maxVal == minVal) {
    // All values are the same
    std::cout << "\nHistogram: All values are identical." << std::endl;
  } else {
    size_t n = durations.size();

    // Determine number of bins (8 to 64, but not more than data points)
    int desiredBins = std::min(64, std::max(8, (int)nIterations / 2));
    int numBins = std::min(desiredBins, (int)n);

    // Safety check: ensure we have at least one bin
    if (numBins <= 0) {
      numBins = 1;
    }

    // Create evenly-spaced bin boundaries based on range
    // This ensures consistent binning regardless of data distribution
    double range = maxVal - minVal;
    double binWidth = (range > 0.0 && numBins > 0) ? range / numBins : 1.0;

    // Create bin edges for display
    std::vector<double> binEdges;
    for (int i = 0; i <= numBins; i++) {
      binEdges.push_back(minVal + i * binWidth);
    }
    // Ensure the last edge includes the maximum value exactly
    binEdges[numBins] = maxVal;

    std::vector<int> bins(numBins, 0);
    // Fill histogram bins using direct calculation
    for (double d : durations) {
      // Calculate bin index directly
      int binIdx;
      if (d <= minVal) {
        binIdx = 0;
      } else if (d >= maxVal) {
        binIdx = numBins - 1;
      } else {
        // Calculate which bin this value falls into
        binIdx = (int)((d - minVal) / binWidth);
        // Clamp to valid range (shouldn't be necessary, but be safe)
        if (binIdx < 0) {
          binIdx = 0;
        } else if (binIdx >= numBins) {
          binIdx = numBins - 1;
        }
      }
      bins[binIdx]++;
    }

    // Find max count for scaling
    int maxCount = *std::max_element(bins.begin(), bins.end());

    // Choose appropriate unit based on average: ms if >= 1 ms, us if >= 1 us,
    // otherwise ns
    double avg = (minVal + maxVal) / 2.0;
    double edge1, edge2;
    const char* time_unit;

    if (avg >= 1000000.0) {
      // Use milliseconds
      time_unit = " ms";
    } else if (avg >= 1000.0) {
      // Use microseconds
      time_unit = " us";
    } else {
      // Use nanoseconds
      time_unit = " ns";
    }

    // Print histogram
    std::cout << "\nHistogram (Runtime in" << time_unit << "):" << std::endl;
    const int barWidth = 60;
    for (int i = 0; i < numBins; i++) {
      if (avg >= 1000000.0) {
        edge1 = binEdges[i] / 1000000.0;
        edge2 = binEdges[i + 1] / 1000000.0;
      } else if (avg >= 1000.0) {
        edge1 = binEdges[i] / 1000.0;
        edge2 = binEdges[i + 1] / 1000.0;
      } else {
        edge1 = binEdges[i];
        edge2 = binEdges[i + 1];
      }
      std::cout << "  [" << std::setw(8) << std::fixed << std::setprecision(1)
                << edge1 << " - " << std::setw(8) << std::fixed
                << std::setprecision(1) << edge2 << "): ";

      int barLen = (maxCount > 0) ? (bins[i] * barWidth / maxCount) : 0;
      std::cout << std::string(barLen, '#');
      if (bins[i] > 0) {
        std::cout << " " << bins[i];
      }
      std::cout << std::endl;
    }
  }

  // Print statistics after histogram
  printStatistics(durations, nIterations, numThreads, readIterations,
                  writeIterations, verifiedReadsCount, verifyPass, verifyFail);
}

static hsa_status_t allocDeviceMemoryHsa(size_t size, void** ptr,
                                         const char* label, unsigned flags) {
  hsa_status_t status;

  status = hsa_init();
  if (status != HSA_STATUS_SUCCESS) {
    if (status != 0x1001) {
      std::cerr << "Error: hsa_init failed: " << status << std::endl;
      return status;
    }
  }

  struct RegionSelectCtx {
    hsa_region_t region;
    bool want_coarse;
  };

  bool want_coarse = (flags & XIO_DEVICE_MEM_COARSE_GRAINED) != 0;
  RegionSelectCtx ctx = {{0}, want_coarse};

  hsa_iterate_agents(
    [](hsa_agent_t agent, void* data) -> hsa_status_t {
      hsa_device_type_t device_type;
      hsa_status_t s = hsa_agent_get_info(agent, HSA_AGENT_INFO_DEVICE,
                                          &device_type);
      if (s != HSA_STATUS_SUCCESS)
        return s;
      if (device_type != HSA_DEVICE_TYPE_GPU)
        return HSA_STATUS_SUCCESS;

      struct RegionData {
        hsa_region_t fine;
        hsa_region_t coarse;
      };
      RegionData regions = {{0}, {0}};

      hsa_agent_iterate_regions(
        agent,
        [](hsa_region_t region, void* data) -> hsa_status_t {
          hsa_region_segment_t segment;
          hsa_status_t s = hsa_region_get_info(region, HSA_REGION_INFO_SEGMENT,
                                               &segment);
          if (s != HSA_STATUS_SUCCESS)
            return s;
          if (segment != HSA_REGION_SEGMENT_GLOBAL)
            return HSA_STATUS_SUCCESS;

          uint32_t alloc_allowed;
          s = hsa_region_get_info(region, HSA_REGION_INFO_RUNTIME_ALLOC_ALLOWED,
                                  &alloc_allowed);
          if (s != HSA_STATUS_SUCCESS || !alloc_allowed)
            return HSA_STATUS_SUCCESS;

          uint32_t gf;
          s = hsa_region_get_info(region, HSA_REGION_INFO_GLOBAL_FLAGS, &gf);
          if (s != HSA_STATUS_SUCCESS)
            return HSA_STATUS_SUCCESS;

          auto* r = (RegionData*)data;
          if (gf & HSA_REGION_GLOBAL_FLAG_FINE_GRAINED)
            r->fine = region;
          else if (gf & HSA_REGION_GLOBAL_FLAG_COARSE_GRAINED)
            r->coarse = region;

          return HSA_STATUS_SUCCESS;
        },
        &regions);

      auto* c = (RegionSelectCtx*)data;
      if (c->want_coarse) {
        if (regions.coarse.handle != 0)
          c->region = regions.coarse;
        else if (regions.fine.handle != 0)
          c->region = regions.fine;
      } else {
        if (regions.fine.handle != 0)
          c->region = regions.fine;
        else if (regions.coarse.handle != 0)
          c->region = regions.coarse;
      }

      return HSA_STATUS_INFO_BREAK;
    },
    &ctx);

  hsa_region_t device_region = ctx.region;

  if (device_region.handle == 0) {
    std::cerr << "Error: Could not find allocatable "
                 "device memory region"
              << std::endl;
    return HSA_STATUS_ERROR_INVALID_REGION;
  }

  uint32_t global_flags = 0;
  hsa_region_get_info(device_region, HSA_REGION_INFO_GLOBAL_FLAGS,
                      &global_flags);

  if (want_coarse && (global_flags & HSA_REGION_GLOBAL_FLAG_FINE_GRAINED)) {
    std::cout << "  Info: (" << label
              << "): Coarse requested but only "
                 "fine-grained available"
              << std::endl;
  }

  if (global_flags & HSA_REGION_GLOBAL_FLAG_FINE_GRAINED) {
    std::cout << "  Info: (" << label
              << "): Using HSA fine-grained "
                 "global memory region"
              << std::endl;
  } else if (global_flags & HSA_REGION_GLOBAL_FLAG_COARSE_GRAINED) {
    std::cout << "  Info: (" << label
              << "): Using HSA coarse-grained "
                 "global memory region"
              << std::endl;
  }

  status = hsa_memory_allocate(device_region, size, ptr);
  return status;
}

hsa_status_t allocDeviceMemory(size_t size, void** ptr, const char* label,
                               unsigned flags, int gpuId) {
  if (!ptr || size == 0)
    return HSA_STATUS_ERROR_INVALID_ARGUMENT;

  if (flags & XIO_DEVICE_MEM_VMEM) {
    hipMemGenericAllocationHandle_t handle;
    hipMemAllocationProp prop = {};
    prop.type = hipMemAllocationTypePinned;
    prop.location.type = hipMemLocationTypeDevice;
    prop.location.id = gpuId;
    prop.requestedHandleTypes = hipMemHandleTypePosixFileDescriptor;

    size_t granularity = 0;
    hipError_t err = hipMemGetAllocationGranularity(
      &granularity, &prop, hipMemAllocationGranularityMinimum);
    if (err != hipSuccess) {
      std::cerr << "Error: (" << label
                << "): hipMemGetAllocationGranularity "
                   "failed: "
                << hipGetErrorString(err) << std::endl;
      return HSA_STATUS_ERROR;
    }

    size_t allocSize = ((size + granularity - 1) / granularity) * granularity;

    err = hipMemCreate(&handle, allocSize, &prop, 0);
    if (err != hipSuccess) {
      std::cerr << "Error: (" << label
                << "): hipMemCreate failed: " << hipGetErrorString(err)
                << std::endl;
      return HSA_STATUS_ERROR_OUT_OF_RESOURCES;
    }

    err = hipMemAddressReserve(ptr, allocSize, 0, 0, 0);
    if (err != hipSuccess) {
      std::cerr << "Error: (" << label
                << "): hipMemAddressReserve failed: " << hipGetErrorString(err)
                << std::endl;
      (void)hipMemRelease(handle);
      return HSA_STATUS_ERROR_OUT_OF_RESOURCES;
    }

    err = hipMemMap(*ptr, allocSize, 0, handle, 0);
    if (err != hipSuccess) {
      std::cerr << "Error: (" << label
                << "): hipMemMap failed: " << hipGetErrorString(err)
                << std::endl;
      (void)hipMemAddressFree(*ptr, allocSize);
      (void)hipMemRelease(handle);
      *ptr = nullptr;
      return HSA_STATUS_ERROR;
    }

    hipMemAccessDesc access = {};
    access.location.type = hipMemLocationTypeDevice;
    access.location.id = gpuId;
    access.flags = hipMemAccessFlagsProtReadWrite;
    err = hipMemSetAccess(*ptr, allocSize, &access, 1);
    if (err != hipSuccess) {
      std::cerr << "Error: (" << label
                << "): hipMemSetAccess failed: " << hipGetErrorString(err)
                << std::endl;
      (void)hipMemUnmap(*ptr, allocSize);
      (void)hipMemAddressFree(*ptr, allocSize);
      (void)hipMemRelease(handle);
      *ptr = nullptr;
      return HSA_STATUS_ERROR;
    }

    {
      std::lock_guard<std::mutex> lock(vmemMutex);
      vmemAllocations[*ptr] = {handle, allocSize};
    }

    std::cout << "  Info: (" << label << "): Allocated " << allocSize
              << " bytes via vmem on GPU " << gpuId << std::endl;
    return HSA_STATUS_SUCCESS;
  }

  if (flags & XIO_DEVICE_MEM_HIP) {
    hipError_t err = hipMalloc(ptr, size);
    if (err != hipSuccess) {
      std::cerr << "Error: (" << label
                << "): hipMalloc failed: " << hipGetErrorString(err)
                << std::endl;
      return HSA_STATUS_ERROR_OUT_OF_RESOURCES;
    }
    return HSA_STATUS_SUCCESS;
  }

  // Note: XIO_DEVICE_MEM_FINE_GRAINED is 0x0, can't check by &)
  if (flags == XIO_DEVICE_MEM_FINE_GRAINED) {
    hipError_t err = hipExtMallocWithFlags(ptr, size,
                                           hipDeviceMallocFinegrained);
    if (err != hipSuccess) {
      std::cerr << "Error: (" << label
                << "): hipExtMallocWithFlags "
                   "(finegrained) failed: "
                << hipGetErrorString(err) << std::endl;
      return HSA_STATUS_ERROR_OUT_OF_RESOURCES;
    }
    return HSA_STATUS_SUCCESS;
  }

  if (flags & XIO_DEVICE_MEM_UNCACHED) {
    hipError_t err = hipExtMallocWithFlags(ptr, size, hipDeviceMallocUncached);
    if (err != hipSuccess) {
      std::cerr << "Error: (" << label
                << "): hipExtMallocWithFlags "
                   "(uncached) failed: "
                << hipGetErrorString(err) << std::endl;
      return HSA_STATUS_ERROR_OUT_OF_RESOURCES;
    }
    return HSA_STATUS_SUCCESS;
  }

  return allocDeviceMemoryHsa(size, ptr, label, flags);
}

void freeDeviceMemory(void* ptr, unsigned flags) {
  if (!ptr)
    return;

  if (flags & XIO_DEVICE_MEM_VMEM) {
    std::lock_guard<std::mutex> lock(vmemMutex);
    auto it = vmemAllocations.find(ptr);
    if (it != vmemAllocations.end()) {
      (void)hipMemUnmap(ptr, it->second.size);
      (void)hipMemAddressFree(ptr, it->second.size);
      (void)hipMemRelease(it->second.handle);
      vmemAllocations.erase(it);
    } else {
      std::cerr << "Warning: VMEM free called for " << "untracked pointer "
                << ptr << std::endl;
      (void)hipMemUnmap(ptr, 0);
      (void)hipMemAddressFree(ptr, 0);
    }
    return;
  }

  if (flags & XIO_DEVICE_MEM_HIP) {
    (void)hipFree(ptr);
    return;
  }

  if (flags == XIO_DEVICE_MEM_FINE_GRAINED) {
    (void)hipFree(ptr);
    return;
  }

  if (flags & XIO_DEVICE_MEM_UNCACHED) {
    (void)hipFree(ptr);
    return;
  }

  hsa_memory_free(ptr);
}

hipError_t allocDeviceMemoryPair(size_t size, void** host_ptr,
                                 void** device_ptr, const char* label) {
  if (!host_ptr || !device_ptr || size == 0)
    return hipErrorInvalidValue;

  *host_ptr = nullptr;
  *device_ptr = nullptr;

  hipError_t err = allocHostMemory(size, host_ptr, label, XIO_HOST_MEM_PLAIN);
  if (err != hipSuccess)
    return err;

  hsa_status_t s = allocDeviceMemory(size, device_ptr, label,
                                     XIO_DEVICE_MEM_HIP);
  if (s != HSA_STATUS_SUCCESS) {
    freeHostMemory(*host_ptr, XIO_HOST_MEM_PLAIN);
    *host_ptr = nullptr;
    return hipErrorMemoryAllocation;
  }

  return hipSuccess;
}

void freeDeviceMemoryPair(void* host_ptr, void* device_ptr) {
  freeHostMemory(host_ptr, XIO_HOST_MEM_PLAIN);
  freeDeviceMemory(device_ptr, XIO_DEVICE_MEM_HIP);
}

// Returns true when running inside a rocjitsu emulated GPU guest.
// Checks the amdgpu emu_mode sysfs parameter AND the ROCXIO_ROCJITSU env var.
// Set ROCXIO_ROCJITSU=1 in the guest environment as a reliable fallback when
// sysfs is unreadable (e.g. different kernel or permission issues).
static bool is_rocjitsu() {
  if (getenv("ROCXIO_ROCJITSU") != nullptr)
    return true;
  int emu_mode = 0;
  FILE* f = fopen("/sys/module/amdgpu/parameters/emu_mode", "r");
  if (f) {
    (void)fscanf(f, "%d", &emu_mode);
    fclose(f);
  }
  return emu_mode != 0;
}

// ---------------------------------------------------------------------------
// Physically contiguous host memory for the queues of an emulated controller
// ---------------------------------------------------------------------------
// QEMU's and SPDK's NVMe controllers require contiguous queues (CAP.CQR=1) and
// take a queue as one run of guest-physical memory starting at PRP1. Ordinary
// host memory is not that: the 16 pages of a 64 KiB hipHostMalloc() buffer are
// 16 unrelated pages, so the controller reads every SQE after the first page
// from memory that is not the queue. The kernel module's coherent allocation is
// contiguous, but the emulated GPU cannot reach it.
//
// A transparent huge page is contiguous, and registering it with HIP lets the
// GPU write to it. Queues longer than a page are carved from such pages. The
// pages are released with the process, as other host queue memory is.

namespace {

constexpr size_t kContigArenaSize = 2UL << 20;

struct ContigArena {
  char* base;  // Start of the huge page.
  char* gpu;   // Device pointer for base.
  size_t used; // Bytes handed out.
};

std::vector<ContigArena> gContigArenas;
std::mutex gContigArenaLock;

// True when the pages of [virt, virt + size) are consecutive in physical
// memory. Needs the page frame numbers of /proc/self/pagemap, which only root
// is shown.
bool isPhysContiguous(const void* virt, size_t size) {
  const size_t page = 4096;
  const size_t pages = (size + page - 1) / page;
  std::vector<uint64_t> entries(pages);
  int fd = open("/proc/self/pagemap", O_RDONLY);
  if (fd < 0)
    return false;
  const off_t offset = static_cast<off_t>(
    (reinterpret_cast<uintptr_t>(virt) / page) * sizeof(uint64_t));
  const ssize_t want = static_cast<ssize_t>(pages * sizeof(uint64_t));
  const ssize_t got = pread(fd, entries.data(), static_cast<size_t>(want),
                            offset);
  close(fd);
  if (got != want)
    return false;
  uint64_t prev = 0;
  for (size_t i = 0; i < pages; i++) {
    if (!(entries[i] & (1ULL << 63)))
      return false; // Not present.
    const uint64_t pfn = entries[i] & 0x7FFFFFFFFFFFFFULL;
    if (pfn == 0 || (i > 0 && pfn != prev + 1))
      return false;
    prev = pfn;
  }
  return true;
}

// Map one huge page, register it with HIP and check that it is contiguous.
bool newContigArena(ContigArena* arena, const char* label) {
  // Twice the size, so that an aligned huge page lies somewhere inside.
  const size_t span = 2 * kContigArenaSize;
  void* raw = mmap(nullptr, span, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (raw == MAP_FAILED)
    return false;
  char* start = static_cast<char*>(raw);
  char* base = reinterpret_cast<char*>(
    (reinterpret_cast<uintptr_t>(start) + kContigArenaSize - 1) &
    ~static_cast<uintptr_t>(kContigArenaSize - 1));
  // Unmap what lies outside the huge page. hipHostRegister() may remap the
  // range it is given, and a mapping of our own has no allocator header
  // beside it to be damaged.
  if (base > start)
    (void)munmap(start, static_cast<size_t>(base - start));
  char* end = base + kContigArenaSize;
  if (start + span > end)
    (void)munmap(end, static_cast<size_t>(start + span - end));

  (void)madvise(base, kContigArenaSize, MADV_HUGEPAGE);
  memset(base, 0, kContigArenaSize); // Fault it in as one page.
  (void)mlock(base, kContigArenaSize);

  if (!isPhysContiguous(base, kContigArenaSize)) {
    ROCXIO_LOG_ERROR("%s: the kernel gave no transparent huge page, so there "
                     "is no physically contiguous host memory for the queue. "
                     "Check /sys/kernel/mm/transparent_hugepage/enabled "
                     "(madvise or always) and that 2 MiB of memory is free "
                     "in one piece.\n",
                     label);
    (void)munmap(base, kContigArenaSize);
    return false;
  }

  hipError_t err = hipHostRegister(base, kContigArenaSize,
                                   hipHostRegisterMapped);
  if (err != hipSuccess) {
    ROCXIO_LOG_ERROR("%s: hipHostRegister failed for the queue's huge page: "
                     "%s\n",
                     label, hipGetErrorString(err));
    (void)munmap(base, kContigArenaSize);
    return false;
  }
  void* gpu = nullptr;
  if (hipHostGetDevicePointer(&gpu, base, 0) != hipSuccess || !gpu)
    gpu = base;

  arena->base = base;
  arena->gpu = static_cast<char*>(gpu);
  arena->used = 0;
  return true;
}

// A zeroed, page-aligned, physically contiguous queue of size bytes, or
// nullptr. *gpu is the pointer a GPU kernel uses for it.
void* allocContigHostQueue(size_t size, void** gpu, const char* label) {
  const size_t page = 4096;
  size = (size + page - 1) & ~(page - 1);
  if (size > kContigArenaSize) {
    ROCXIO_LOG_ERROR("%s: a %zu-byte queue is larger than a huge page (%zu "
                     "bytes) and cannot be made physically contiguous.\n",
                     label, size, kContigArenaSize);
    return nullptr;
  }

  std::lock_guard<std::mutex> lock(gContigArenaLock);
  ContigArena* arena = nullptr;
  for (auto& candidate : gContigArenas) {
    if (kContigArenaSize - candidate.used >= size) {
      arena = &candidate;
      break;
    }
  }
  if (!arena) {
    ContigArena fresh{};
    if (!newContigArena(&fresh, label))
      return nullptr;
    gContigArenas.push_back(fresh);
    arena = &gContigArenas.back();
  }
  void* virt = arena->base + arena->used;
  *gpu = arena->gpu + arena->used;
  arena->used += size;
  return virt;
}

// Queue memory from allocContigHostQueue() is not freed piece by piece.
bool isContigHostQueue(const void* ptr) {
  std::lock_guard<std::mutex> lock(gContigArenaLock);
  const char* p = static_cast<const char*>(ptr);
  for (const auto& arena : gContigArenas) {
    if (p >= arena.base && p < arena.base + kContigArenaSize)
      return true;
  }
  return false;
}

} // namespace

hipError_t allocHostMemory(size_t size, void** ptr, const char* label,
                           unsigned flags) {
  if (!ptr || size == 0) {
    std::cerr << "Error: (" << label << "): invalid args to allocHostMemory"
              << std::endl;
    return hipErrorInvalidValue;
  }

  // Under the rocjitsu emulated GPU every host allocation takes the PLAIN
  // path below, whatever the caller asked for.
  const bool emulated = is_rocjitsu();
  if (!(flags & XIO_HOST_MEM_PLAIN) && emulated) {
    flags = (flags & ~(XIO_HOST_MEM_MAPPED | XIO_HOST_MEM_COHERENT |
                       XIO_HOST_MEM_DEFAULT | XIO_HOST_MEM_PINNED)) |
            XIO_HOST_MEM_PLAIN;
  }

  if (flags & XIO_HOST_MEM_PLAIN) {
    // Plain page-aligned heap memory. Under rocjitsu it is HIP-mapped
    // memory instead, because the emulated GPU reaches only what HIP has
    // mapped, and locked so that getPhysAddr() resolves it.
    *ptr = nullptr;
    if (emulated) {
      hipError_t herr = hipHostMalloc(ptr, size, hipHostMallocMapped);
      if (herr != hipSuccess || !*ptr) {
        ROCXIO_LOG_WARN("%s: hipHostMalloc failed (%s); using plain memory, "
                        "which the emulated GPU cannot reach\n",
                        label, hipGetErrorString(herr));
        *ptr = nullptr;
      }
    }
    if (!*ptr && (posix_memalign(ptr, 4096, size) != 0 || !*ptr)) {
      std::cerr << "Error: (" << label << "): allocation failed" << std::endl;
      return hipErrorMemoryAllocation;
    }
    if (emulated)
      (void)mlock(*ptr, size);
    memset(*ptr, 0, size);
    return hipSuccess;
  }

  if (flags & XIO_HOST_MEM_DEFAULT) {
    hipError_t err = hipHostMalloc(ptr, size, hipHostMallocDefault);
    if (err != hipSuccess) {
      std::cerr << "Error: (" << label
                << "): hipHostMalloc failed: " << hipGetErrorString(err)
                << std::endl;
      return err;
    }
    memset(*ptr, 0, size);
    return hipSuccess;
  }

  if (flags & XIO_HOST_MEM_PINNED) {
    long pgsz_long = sysconf(_SC_PAGESIZE);
    if (pgsz_long <= 0)
      pgsz_long = 4096;
    size_t pgsz = static_cast<size_t>(pgsz_long);
    int rc = posix_memalign(ptr, pgsz, size);
    if (rc != 0 || !*ptr) {
      std::cerr << "Error: (" << label << "): posix_memalign failed"
                << std::endl;
      return hipErrorMemoryAllocation;
    }
    memset(*ptr, 0, size);

    hipError_t err = hipHostRegister(*ptr, size, hipHostRegisterDefault);
    if (err != hipSuccess) {
      std::cerr << "Error: (" << label
                << "): hipHostRegister failed: " << hipGetErrorString(err)
                << std::endl;
      free(*ptr);
      *ptr = nullptr;
      return err;
    }
    return hipSuccess;
  }

  unsigned hipFlags = hipHostMallocMapped;
  if (flags & XIO_HOST_MEM_COHERENT)
    hipFlags |= hipHostMallocCoherent;

  hipError_t err = hipHostMalloc(ptr, size, hipFlags);
  if (err != hipSuccess) {
    std::cerr << "Error: (" << label
              << "): hipHostMalloc failed: " << hipGetErrorString(err)
              << std::endl;
    return err;
  }
  memset(*ptr, 0, size);
  return hipSuccess;
}

void freeHostMemory(void* ptr, unsigned flags) {
  if (!ptr)
    return;

  if (isContigHostQueue(ptr))
    return;

  // Mirror the alloc-side redirect: under rocjitsu every host allocation
  // took the PLAIN path.
  if (!(flags & XIO_HOST_MEM_PLAIN)) {
    if (is_rocjitsu())
      flags = (flags & ~(XIO_HOST_MEM_MAPPED | XIO_HOST_MEM_COHERENT |
                         XIO_HOST_MEM_DEFAULT | XIO_HOST_MEM_PINNED)) |
              XIO_HOST_MEM_PLAIN;
  }

  if (flags & XIO_HOST_MEM_PLAIN) {
    /* hipHostFree crashes jemalloc when called on a posix_memalign pointer
     * because jemalloc is used internally by the ROCm runtime and doesn't
     * own that pointer.  Use hipPointerGetAttributes to distinguish HIP-owned
     * allocations from plain heap ones before deciding which free to call. */
    hipPointerAttribute_t attr = {};
    hipError_t attr_err = hipPointerGetAttributes(&attr, ptr);
    if (attr_err == hipSuccess && attr.type == hipMemoryTypeHost &&
        attr.hostPointer == ptr) {
      (void)hipHostFree(ptr);
    } else {
      free(ptr);
    }
    return;
  }

  if (flags & XIO_HOST_MEM_PINNED) {
    (void)hipHostUnregister(ptr);
    free(ptr);
    return;
  }

  // XIO_HOST_MEM_DEFAULT | XIO_HOST_MEM_MAPPED | XIO_HOST_MEM_COHERENT
  (void)hipHostFree(ptr);
}

__host__ hsa_status_t exportDmabuf(const void* ptr, size_t size, int* fd_out,
                                   uint64_t* offset_out, uint64_t flags) {
  if (!ptr || !fd_out || !offset_out || size == 0)
    return HSA_STATUS_ERROR_INVALID_ARGUMENT;

  *fd_out = -1;
  *offset_out = 0;

  if (flags != 0) {
    return hsa_amd_portable_export_dmabuf_v2(ptr, size, fd_out, offset_out,
                                             flags);
  }

  return hsa_amd_portable_export_dmabuf(ptr, size, fd_out, offset_out);
}

__host__ hsa_status_t closeDmabuf(int fd) {
  if (fd < 0)
    return HSA_STATUS_ERROR_INVALID_ARGUMENT;

  return hsa_amd_portable_close_dmabuf(fd);
}

hipError_t allocateQueue(size_t size, bool isDeviceMemory,
                         const char* queueName, void** ptr) {
  if (isDeviceMemory) {
    hsa_status_t s = allocDeviceMemory(size, ptr, queueName,
                                       XIO_DEVICE_MEM_FINE_GRAINED);
    if (s != HSA_STATUS_SUCCESS)
      return hipErrorMemoryAllocation;
    hipError_t memsetErr = hipMemset(*ptr, 0, size);
    if (memsetErr != hipSuccess) {
      memset(*ptr, 0, size);
    }
  } else {
    hipError_t err = allocHostMemory(size, ptr, queueName, XIO_HOST_MEM_MAPPED);
    if (err != hipSuccess)
      return err;
  }

  return hipSuccess;
}

void freeQueue(void* ptr, bool isDeviceMemory, const char* queueName) {
  if (isDeviceMemory) {
    freeDeviceMemory(ptr, XIO_DEVICE_MEM_FINE_GRAINED);
  } else {
    freeHostMemory(ptr, XIO_HOST_MEM_MAPPED);
  }
}

__host__ bool reallocateQueue(void** ptr, size_t size, const char* queueName) {
  if (!ptr || !*ptr) {
    return false;
  }

  void* coherent_ptr = nullptr;
  hipError_t err = allocHostMemory(size, &coherent_ptr, queueName,
                                   XIO_HOST_MEM_COHERENT);
  if (err != hipSuccess || !coherent_ptr) {
    ROCXIO_LOG_WARN("coherent alloc failed for "
                    "%s. Falling back to regular allocation "
                    "(may not work on gfx900)\n",
                    queueName);
    return false;
  }

  memcpy(coherent_ptr, *ptr, size);
  freeHostMemory(*ptr, XIO_HOST_MEM_MAPPED);

  *ptr = coherent_ptr;
  return true;
}

__host__ void* getGpuPointer(void* host_ptr, bool is_device,
                             const char* queue_name) {
  if (!host_ptr || !queue_name) {
    return NULL;
  }

  if (is_device) {
    // Device memory - GPU pointer is same as host pointer
    return host_ptr;
  } else {
    // Host memory - get GPU pointer via hipHostGetDevicePointer
    void* gpu_ptr = nullptr;
    hipError_t err = hipHostGetDevicePointer(&gpu_ptr, host_ptr, 0);
    if (err != hipSuccess) {
      ROCXIO_LOG_WARN("hipHostGetDevicePointer failed for %s: %s\n", queue_name,
                      hipGetErrorString(err));
      return NULL;
    }
    return gpu_ptr;
  }
}

hipError_t allocateDataBuffer(size_t size, unsigned memoryMode, void** ptr) {
  bool dataBufferOnDevice = (memoryMode & XIO_MEM_MODE_DATA_DEVICE) != 0;

  if (dataBufferOnDevice) {
    const size_t host_page_size = sysconf(_SC_PAGESIZE);
    size_t alignedSize = ((size + host_page_size - 1) / host_page_size) *
                         host_page_size;

    hsa_status_t s = allocDeviceMemory(alignedSize, ptr, "Data Buffer",
                                       XIO_DEVICE_MEM_HIP);
    if (s != HSA_STATUS_SUCCESS) {
      std::cerr << "Error: allocDeviceMemory failed "
                   "for data buffer: "
                << s << std::endl;
      return hipErrorMemoryAllocation;
    }
    hipError_t memErr = hipMemset(*ptr, 0, size);
    if (memErr != hipSuccess) {
      freeDeviceMemory(*ptr, XIO_DEVICE_MEM_HIP);
      *ptr = nullptr;
      return memErr;
    }
  } else {
    hipError_t err = allocHostMemory(size, ptr, "Data Buffer",
                                     XIO_HOST_MEM_MAPPED);
    if (err != hipSuccess)
      return err;
  }

  return hipSuccess;
}

void freeDataBuffer(void* ptr, unsigned memoryMode) {
  bool dataBufferOnDevice = (memoryMode & XIO_MEM_MODE_DATA_DEVICE) != 0;

  if (dataBufferOnDevice) {
    freeDeviceMemory(ptr, XIO_DEVICE_MEM_HIP);
  } else {
    freeHostMemory(ptr, XIO_HOST_MEM_MAPPED);
  }
}

std::string extractEndpointName(int argc, char** argv) {
  for (int i = 1; i < argc; ++i) {
    std::string arg = argv[i];
    if (arg == "-e" || arg == "--endpoint") {
      if (i + 1 < argc) {
        return std::string(argv[i + 1]);
      }
      break;
    } else if (arg.find("--endpoint=") == 0) {
      return arg.substr(11);
    } else if (arg.find("-e=") == 0) {
      return arg.substr(3);
    }
  }
  return std::string();
}

int detectPciMmioBridgeBdf(uint32_t* bdf_out) {
  if (!bdf_out) {
    return -1;
  }

  std::cout << "Detecting PCI MMIO bridge BDF" << std::endl;

  const uint16_t PCI_MMIO_BRIDGE_VENDOR_ID = 0x1b36;
  const uint16_t PCI_MMIO_BRIDGE_DEVICE_ID = 0x0015;
  const char* PCI_SYSFS_PATH = "/sys/bus/pci/devices";

  DIR* dir = opendir(PCI_SYSFS_PATH);
  if (!dir) {
    std::cerr << "Error: Failed to open " << PCI_SYSFS_PATH << ": "
              << strerror(errno) << std::endl;
    return -1;
  }

  std::vector<uint32_t> found_bdfs;
  struct dirent* entry;
  int devices_checked = 0;
  int devices_skipped = 0;

  while ((entry = readdir(dir)) != nullptr) {
    // Skip . and ..
    if (entry->d_name[0] == '.') {
      continue;
    }

    // PCI device entries are in format "DDDD:BB:DD.F"
    std::string dev_name = entry->d_name;
    if (dev_name.length() < 12) {
      devices_skipped++;
      std::cout << "Skipping entry (format check): " << dev_name
                << " (length=" << dev_name.length() << ")" << std::endl;
      continue;
    }

    // Parse BDF from device name (format: DDDD:BB:DD.F)
    unsigned int domain, bus, device, function;
    int parsed = sscanf(dev_name.c_str(), "%04x:%02x:%02x.%x", &domain, &bus,
                        &device, &function);
    if (parsed != 4) {
      devices_skipped++;
      std::cout << "Skipping entry (parse failed): " << dev_name << " (parsed "
                << parsed << " values)" << std::endl;
      continue;
    }

    devices_checked++;

    // Construct config file path
    std::string config_path = std::string(PCI_SYSFS_PATH) + "/" + dev_name +
                              "/config";
    int fd = open(config_path.c_str(), O_RDONLY);
    if (fd < 0) {
      std::cerr << "Warning: Failed to open config file " << config_path << ": "
                << strerror(errno) << std::endl;
      continue; // Skip if can't open config
    }

    // Read Vendor ID (offset 0x00) and Device ID (offset 0x02)
    uint16_t vendor_id = 0, device_id = 0;
    bool read_vendor_ok = false;
    bool read_device_ok = false;

    if (lseek(fd, 0x00, SEEK_SET) >= 0) {
      ssize_t bytes_read = read(fd, &vendor_id, sizeof(vendor_id));
      if (bytes_read == sizeof(vendor_id)) {
        read_vendor_ok = true;
      } else {
        std::cerr << "Warning: Failed to read vendor ID from " << config_path
                  << ": read " << bytes_read << " bytes (expected "
                  << sizeof(vendor_id) << ")" << std::endl;
        vendor_id = 0;
      }
    }
    if (lseek(fd, 0x02, SEEK_SET) >= 0) {
      ssize_t bytes_read = read(fd, &device_id, sizeof(device_id));
      if (bytes_read == sizeof(device_id)) {
        read_device_ok = true;
      } else {
        std::cerr << "Warning: Failed to read device ID from " << config_path
                  << ": read " << bytes_read << " bytes (expected "
                  << sizeof(device_id) << ")" << std::endl;
        device_id = 0;
      }
    }
    close(fd);

    // Debug output for devices with Red Hat vendor ID
    if (read_vendor_ok && vendor_id == PCI_MMIO_BRIDGE_VENDOR_ID) {
      std::cout << "Found Red Hat device " << dev_name << ": vendor=0x"
                << std::hex << vendor_id << ", device=0x" << device_id
                << std::dec;
      if (read_device_ok && device_id == PCI_MMIO_BRIDGE_DEVICE_ID) {
        std::cout << " (MATCH - PCI MMIO bridge)" << std::endl;
      } else if (!read_device_ok) {
        std::cout << " (device ID read failed)" << std::endl;
      } else {
        std::cout << " (expected device=0x" << std::hex
                  << PCI_MMIO_BRIDGE_DEVICE_ID << std::dec << ")" << std::endl;
      }
    }

    // Check if this is the PCI MMIO bridge
    if (vendor_id == PCI_MMIO_BRIDGE_VENDOR_ID &&
        device_id == PCI_MMIO_BRIDGE_DEVICE_ID) {
      // Encode BDF: bits 31:16=domain, 15:8=bus, 7:3=device, 2:0=function
      uint32_t bdf = (static_cast<uint32_t>(domain) << 16) |
                     (static_cast<uint32_t>(bus) << 8) |
                     (static_cast<uint32_t>(device) << 3) |
                     static_cast<uint32_t>(function);
      found_bdfs.push_back(bdf);
    }
  }

  closedir(dir);

  std::cout << "PCI MMIO bridge detection: checked " << devices_checked
            << " devices, skipped " << devices_skipped << " entries"
            << std::endl;

  // Error out if 0 or >1 bridges found
  if (found_bdfs.empty()) {
    std::cerr << "Error: PCI MMIO bridge not found (Vendor 0x" << std::hex
              << PCI_MMIO_BRIDGE_VENDOR_ID << ", Device 0x"
              << PCI_MMIO_BRIDGE_DEVICE_ID << std::dec << ")" << std::endl;
    std::cerr << "Note: PCI MMIO bridge is a QEMU device that only exists "
              << "inside a VM." << std::endl;
    std::cerr << "Please run this command inside the QEMU VM where the bridge "
              << "is present." << std::endl;
    return -1;
  }

  if (found_bdfs.size() > 1) {
    std::cerr << "Error: Multiple PCI MMIO bridges found (" << found_bdfs.size()
              << "):" << std::endl;
    for (size_t i = 0; i < found_bdfs.size(); ++i) {
      uint16_t d = (found_bdfs[i] >> 16) & 0xFFFF;
      uint8_t b = (found_bdfs[i] >> 8) & 0xFF;
      uint8_t dev = (found_bdfs[i] >> 3) & 0x1F;
      uint8_t func = found_bdfs[i] & 0x7;
      std::cerr << "  " << i + 1 << ". " << std::hex << std::setfill('0')
                << std::setw(4) << static_cast<unsigned>(d) << ":"
                << std::setw(2) << static_cast<unsigned>(b) << ":"
                << std::setw(2) << static_cast<unsigned>(dev) << "." << std::dec
                << static_cast<unsigned>(func) << std::endl;
    }
    return -1;
  }

  // Exactly one bridge found - return its BDF
  *bdf_out = found_bdfs[0];
  uint16_t d = (found_bdfs[0] >> 16) & 0xFFFF;
  uint8_t b = (found_bdfs[0] >> 8) & 0xFF;
  uint8_t dev = (found_bdfs[0] >> 3) & 0x1F;
  uint8_t func = found_bdfs[0] & 0x7;
  std::cout << "Detected PCI MMIO bridge at " << std::hex << std::setfill('0')
            << std::setw(4) << static_cast<unsigned>(d) << ":" << std::setw(2)
            << static_cast<unsigned>(b) << ":" << std::setw(2)
            << static_cast<unsigned>(dev) << "." << std::dec
            << static_cast<unsigned>(func) << " (BDF: 0x" << std::hex
            << std::setfill('0') << std::setw(8) << found_bdfs[0] << std::dec
            << ")" << std::endl;

  return 0;
}

static std::string xioBasename(const std::string& path) {
  size_t slash = path.find_last_of('/');
  if (slash == std::string::npos)
    return path;
  return path.substr(slash + 1);
}

static bool isNvmeNamespaceName(const std::string& name) {
  if (name.rfind("nvme", 0) != 0)
    return false;

  size_t pos = 4;
  while (pos < name.size() && name[pos] >= '0' && name[pos] <= '9')
    pos++;

  if (pos == 4 || pos >= name.size() || name[pos] != 'n')
    return false;

  pos++;
  size_t ns_start = pos;
  while (pos < name.size() && name[pos] >= '0' && name[pos] <= '9')
    pos++;

  return pos > ns_start && pos == name.size();
}

static std::string realpathOrOriginal(const char* path) {
  char resolved[PATH_MAX];
  if (realpath(path, resolved) != nullptr)
    return resolved;
  return path ? std::string(path) : std::string();
}

__host__ int resolveNvmeDevicePath(const char* device_path, uint32_t nsid,
                                   NvmeDevicePath* resolved) {
  if (!device_path || !resolved || device_path[0] == '\0')
    return -EINVAL;

  std::string real_path = realpathOrOriginal(device_path);
  std::string node_name = xioBasename(real_path);
  if (node_name.empty())
    return -EINVAL;

  resolved->namespacePath.clear();
  resolved->controllerPath.clear();
  resolved->controllerName.clear();

  if (isNvmeNamespaceName(node_name)) {
    std::string ns_sysfs = "/sys/class/block/" + node_name + "/device";
    char controller_real[PATH_MAX];
    if (realpath(ns_sysfs.c_str(), controller_real) == nullptr) {
      std::cerr << "Error: Failed to resolve " << ns_sysfs << ": "
                << strerror(errno) << std::endl;
      return -errno;
    }

    resolved->namespacePath = device_path;
    resolved->controllerName = xioBasename(controller_real);
    resolved->controllerPath = "/dev/" + resolved->controllerName;
  } else {
    std::string controller_sysfs = "/sys/class/nvme/" + node_name;
    char controller_real[PATH_MAX];
    if (realpath(controller_sysfs.c_str(), controller_real) == nullptr) {
      std::cerr << "Error: Failed to resolve " << controller_sysfs << ": "
                << strerror(errno) << std::endl;
      return -errno;
    }

    resolved->controllerName = xioBasename(controller_real);
    resolved->controllerPath = "/dev/" + resolved->controllerName;
    resolved->namespacePath = resolved->controllerPath + "n" +
                              std::to_string(nsid);
  }

  return 0;
}

__host__ int detectBdfFromDevice(const char* device_path, uint32_t* bdf_out) {
  if (!device_path || !bdf_out) {
    return -EINVAL;
  }

  NvmeDevicePath nvme_path;
  int resolve_ret = resolveNvmeDevicePath(device_path, 1, &nvme_path);
  if (resolve_ret != 0)
    return resolve_ret;

  // Build sysfs device symlink path: /sys/class/nvme/nvme0/device
  std::string sysfs_path = "/sys/class/nvme/" + nvme_path.controllerName +
                           "/device";

  // Read the symlink to get PCI device path
  char link_target[256];
  ssize_t len = readlink(sysfs_path.c_str(), link_target,
                         sizeof(link_target) - 1);
  if (len < 0) {
    std::cerr << "Error: Failed to read symlink " << sysfs_path << ": "
              << strerror(errno) << std::endl;
    std::cerr << "Device " << device_path << " may not exist or not be an "
              << "NVMe device" << std::endl;
    return -ENODEV;
  }
  link_target[len] = '\0';

  // Parse PCI address from symlink target (format: DDDD:BB:DD.F)
  std::string link_str = link_target;
  // Find the last component that looks like a PCI address (DDDD:BB:DD.F)
  size_t pci_start = std::string::npos;
  size_t pos = 0;
  while (pos < link_str.size()) {
    size_t colon1 = link_str.find(':', pos);
    if (colon1 == std::string::npos || colon1 + 3 >= link_str.size())
      break;
    size_t colon2 = link_str.find(':', colon1 + 1);
    if (colon2 == std::string::npos)
      break;
    size_t dot = link_str.find('.', colon2 + 1);
    if (dot != std::string::npos && colon1 >= 4) {
      // Potential PCI address starts 4 chars before first colon (domain part)
      size_t candidate = (colon1 >= 4) ? (colon1 - 4) : 0;
      // Verify it starts after a '/' or at the beginning
      if (candidate == 0 || link_str[candidate - 1] == '/') {
        pci_start = candidate;
      }
    }
    pos = colon1 + 1;
  }

  if (pci_start == std::string::npos) {
    std::cerr << "Error: Could not find PCI address in symlink: " << link_target
              << std::endl;
    return -ENODEV;
  }

  // Extract the PCI address substring
  size_t addr_start = pci_start;
  size_t addr_end = link_str.find('/', addr_start);
  if (addr_end == std::string::npos) {
    addr_end = link_str.length();
  }
  std::string pci_addr = link_str.substr(addr_start, addr_end - addr_start);

  // Parse domain, bus, device, function from PCI address (format: DDDD:BB:DD.F)
  unsigned int domain, bus, device, function;
  if (sscanf(pci_addr.c_str(), "%04x:%02x:%02x.%x", &domain, &bus, &device,
             &function) != 4) {
    std::cerr << "Error: Failed to parse PCI address: " << pci_addr
              << std::endl;
    return -EINVAL;
  }

  // Validate parsed values
  if (domain > 0xFFFF || bus > 0xFF || device > 0x1F || function > 0x7) {
    std::cerr << "Error: Invalid PCI address values: domain=0x" << std::hex
              << domain << ", bus=0x" << bus << ", device=0x" << device
              << ", function=0x" << function << std::dec << std::endl;
    return -EINVAL;
  }

  // Encode BDF: bits 31:16=domain, 15:8=bus, 7:3=device, 2:0=function
  uint32_t bdf = (static_cast<uint32_t>(domain) << 16) |
                 (static_cast<uint32_t>(bus) << 8) |
                 (static_cast<uint32_t>(device) << 3) |
                 static_cast<uint32_t>(function);

  *bdf_out = bdf;

  std::cout << "Detected PCI BDF for " << device_path << " ("
            << nvme_path.controllerPath << "): " << std::hex
            << std::setfill('0') << std::setw(4)
            << static_cast<unsigned>(domain) << ":" << std::setw(2)
            << static_cast<unsigned>(bus) << ":" << std::setw(2)
            << static_cast<unsigned>(device) << "." << std::dec
            << static_cast<unsigned>(function) << " (BDF: 0x" << std::hex
            << std::setfill('0') << std::setw(8) << bdf << std::dec << ")"
            << std::endl;

  return 0;
}

__host__ int detectEmulatedNvme(const char* device_path,
                                bool* is_emulated_out) {
  if (!device_path || !is_emulated_out) {
    return -EINVAL;
  }

  // Cache result to avoid repeated std::string heap allocs that corrupt glibc
  // on some rocjitsu images when called more than once per process.
  static std::string cached_path;
  static bool cached_result = false;
  static int cached_ret = 1; // 1 = not yet cached
  if (cached_ret != 1 && cached_path == device_path) {
    *is_emulated_out = cached_result;
    return cached_ret;
  }

  NvmeDevicePath nvme_path;
  int resolve_ret = resolveNvmeDevicePath(device_path, 1, &nvme_path);
  if (resolve_ret != 0)
    return resolve_ret;

  // Build sysfs device symlink path: /sys/class/nvme/nvme0/device
  std::string sysfs_path = "/sys/class/nvme/" + nvme_path.controllerName +
                           "/device";

  // Read the symlink to get PCI device path
  char link_target[256];
  ssize_t len = readlink(sysfs_path.c_str(), link_target,
                         sizeof(link_target) - 1);
  if (len < 0) {
    std::cerr << "Error: Failed to read symlink " << sysfs_path << ": "
              << strerror(errno) << std::endl;
    std::cerr << "Device " << device_path << " may not exist or not be an "
              << "NVMe device" << std::endl;
    return -ENODEV;
  }
  link_target[len] = '\0';

  // Parse PCI address from symlink target (format: DDDD:BB:DD.F)
  std::string link_str = link_target;

  // Find the last path component that is a PCI address (DDDD:BB:DD.F)
  size_t slash = link_str.rfind('/');
  size_t pci_start = (slash != std::string::npos) ? slash + 1 : 0;
  // Verify it looks like a PCI address (at least "0000:00:00.0" = 12 chars)
  if (link_str.size() - pci_start < 12 ||
      link_str.find(':', pci_start) == std::string::npos) {
    // Fall back to scanning from the beginning for a DDDD: pattern
    pci_start = std::string::npos;
    for (size_t i = 0; i + 5 < link_str.size(); ++i) {
      if (link_str[i + 4] == ':' && (i == 0 || link_str[i - 1] == '/')) {
        pci_start = i;
        break;
      }
    }
  }
  if (pci_start == std::string::npos) {
    std::cerr << "Error: Could not find PCI address in symlink: " << link_target
              << std::endl;
    return -ENODEV;
  }

  // Extract the PCI address substring
  size_t addr_start = pci_start;
  size_t addr_end = link_str.find('/', addr_start);
  if (addr_end == std::string::npos) {
    addr_end = link_str.length();
  }
  std::string pci_addr = link_str.substr(addr_start, addr_end - addr_start);

  // Build paths to vendor and device ID files
  std::string pci_dev_path = "/sys/bus/pci/devices/" + pci_addr;
  std::string vendor_path = pci_dev_path + "/vendor";
  std::string device_path_pci = pci_dev_path + "/device";

  // Read Vendor ID
  int vendor_fd = open(vendor_path.c_str(), O_RDONLY);
  if (vendor_fd < 0) {
    std::cerr << "Error: Failed to open vendor file " << vendor_path << ": "
              << strerror(errno) << std::endl;
    return -errno;
  }

  uint16_t vendor_id = 0;
  char vendor_buf[16];
  ssize_t bytes_read = read(vendor_fd, vendor_buf, sizeof(vendor_buf) - 1);
  close(vendor_fd);

  if (bytes_read > 0) {
    vendor_buf[bytes_read] = '\0';
    // Parse hex value (format: "0x1b36\n" or "1b36\n")
    vendor_id = static_cast<uint16_t>(strtoul(vendor_buf, nullptr, 0));
  } else {
    std::cerr << "Error: Failed to read vendor ID from " << vendor_path
              << std::endl;
    return -EIO;
  }

  // Read Device ID
  int device_fd = open(device_path_pci.c_str(), O_RDONLY);
  if (device_fd < 0) {
    std::cerr << "Error: Failed to open device file " << device_path_pci << ": "
              << strerror(errno) << std::endl;
    return -errno;
  }

  uint16_t device_id = 0;
  char device_buf[16];
  bytes_read = read(device_fd, device_buf, sizeof(device_buf) - 1);
  close(device_fd);

  if (bytes_read > 0) {
    device_buf[bytes_read] = '\0';
    // Parse hex value (format: "0x0010\n" or "0010\n")
    device_id = static_cast<uint16_t>(strtoul(device_buf, nullptr, 0));
  } else {
    std::cerr << "Error: Failed to read device ID from " << device_path_pci
              << std::endl;
    return -EIO;
  }

  // QEMU emulated NVMe controllers use Vendor ID 0x1b36 (Red Hat, Inc.).
  // SPDK vfio-user NVMe controllers use Vendor ID 0x4e58 (Nutanix, Inc.).
  // Both share a key property: dma_alloc_coherent memory is not accessible
  // to the rocjitsu GPU via hipHostGetDevicePointer, so the contig DMA queue
  // allocation path must be bypassed in favour of hipHostMalloc.
  const uint16_t QEMU_VENDOR_ID = 0x1b36;
  const uint16_t SPDK_VFIO_USER_VENDOR_ID = 0x4e58;

  bool is_emulated = (vendor_id == QEMU_VENDOR_ID ||
                      vendor_id == SPDK_VFIO_USER_VENDOR_ID);

  *is_emulated_out = is_emulated;

  std::cout << "NVMe controller " << device_path << " ("
            << nvme_path.controllerPath << ", PCI " << pci_addr << "): VID=0x"
            << std::hex << std::setfill('0') << std::setw(4) << vendor_id
            << ", DID=0x" << std::setw(4) << device_id << std::dec << " -> "
            << (is_emulated ? "EMULATED" : "PASSTHROUGH") << std::endl;

  cached_path = device_path;
  cached_result = is_emulated;
  cached_ret = 0;
  return 0;
}

// Get physical address from virtual address
__host__ uint64_t getPhysAddr(void* virt_addr) {
  int pagemap_fd = open("/proc/self/pagemap", O_RDONLY);
  if (pagemap_fd < 0) {
    return 0;
  }

  uint64_t page = reinterpret_cast<uint64_t>(virt_addr) / sysconf(_SC_PAGESIZE);
  uint64_t offset = page * sizeof(uint64_t);

  if (lseek(pagemap_fd, offset, SEEK_SET) != static_cast<off_t>(offset)) {
    close(pagemap_fd);
    return 0;
  }

  uint64_t pagemap_entry = 0;
  if (read(pagemap_fd, &pagemap_entry, sizeof(pagemap_entry)) !=
      sizeof(pagemap_entry)) {
    close(pagemap_fd);
    return 0;
  }

  close(pagemap_fd);

  // Check if page is present (bit 63)
  if (!(pagemap_entry & (1ULL << 63))) {
    return 0; // Page not present
  }

  // Extract physical page frame number (bits 0-54)
  uint64_t pfn = pagemap_entry & 0x7FFFFFFFFFFFFFULL;
  uint64_t phys_addr = (pfn * sysconf(_SC_PAGESIZE)) +
                       (reinterpret_cast<uint64_t>(virt_addr) %
                        sysconf(_SC_PAGESIZE));

  return phys_addr;
}

__host__ int getPagePhysAddrs(void* virt_addr, size_t size, uint64_t* phys_out,
                              size_t max_pages) {
  long page_sz_long = sysconf(_SC_PAGESIZE);
  if (page_sz_long <= 0) {
    return -EINVAL;
  }
  size_t page_sz = static_cast<size_t>(page_sz_long);
  uintptr_t base = reinterpret_cast<uintptr_t>(virt_addr);
  size_t num_pages = (size + page_sz - 1) / page_sz;

  if (!virt_addr || size == 0 || !phys_out || num_pages > max_pages) {
    return -EINVAL;
  }

  int fd = open("/proc/self/pagemap", O_RDONLY);
  if (fd < 0)
    return -errno;

  for (size_t i = 0; i < num_pages; i++) {
    uintptr_t page_va = base + i * page_sz;
    uint64_t page_num = page_va / page_sz;
    off_t off = page_num * sizeof(uint64_t);

    if (lseek(fd, off, SEEK_SET) != static_cast<off_t>(off)) {
      close(fd);
      return -EIO;
    }

    uint64_t entry = 0;
    if (read(fd, &entry, sizeof(entry)) != sizeof(entry)) {
      close(fd);
      return -EIO;
    }

    if (!(entry & (1ULL << 63))) {
      close(fd);
      return -EFAULT;
    }

    uint64_t pfn = entry & 0x7FFFFFFFFFFFFFULL;
    phys_out[i] = pfn * page_sz;
  }

  close(fd);
  return static_cast<int>(num_pages);
}

__host__ uint64_t getPhysAddr(void* buffer_ptr, size_t size, bool is_device,
                              uint32_t nvme_bdf,
                              const char* kernel_module_device,
                              bool is_emulated, const char* buffer_name) {
  if (!buffer_ptr || size == 0 || !buffer_name) {
    return 0;
  }

  if (is_device) {
    // Device memory (HSA) - export as DMA-BUF and get physical address
    if (!kernel_module_device) {
      ROCXIO_LOG_ERROR("kernel_module_device required for device memory "
                       "buffer %s\n",
                       buffer_name);
      return 0;
    }

    uint64_t phys_addr = 0;
    int ret = exportRegVramBuf(buffer_ptr, size, nvme_bdf, kernel_module_device,
                               &phys_addr, is_emulated);
    if (ret < 0) {
      ROCXIO_LOG_ERROR("Failed to register %s device memory: %s\n", buffer_name,
                       strerror(-ret));
      return 0;
    }
    ROCXIO_LOG_INFO(
      "%s device memory: virt=0x%016llx, phys=0x%016llx (via DMA-BUF)\n",
      buffer_name, (unsigned long long)reinterpret_cast<uint64_t>(buffer_ptr),
      (unsigned long long)phys_addr);
    return phys_addr;
  } else {
    // Host memory - use pagemap to get physical address
    uint64_t phys_addr = getPhysAddr(buffer_ptr);
    if (phys_addr == 0) {
      ROCXIO_LOG_WARN("Failed to get %s physical address, using "
                      "virtual address\n",
                      buffer_name);
      return reinterpret_cast<uint64_t>(buffer_ptr);
    }
    return phys_addr;
  }
}

__host__ int kmodRegQueue(int kmod_fd, void* virt_addr, uint64_t phys_addr,
                          size_t size, uint8_t queue_type, uint32_t nvme_bdf,
                          uint64_t prp2, const char* queue_name) {
  if (kmod_fd < 0 || !virt_addr || size == 0 || !queue_name) {
    return -EINVAL;
  }

  struct rocm_xio_register_queue_addr_req reg_req;
  memset(&reg_req, 0, sizeof(reg_req));
  reg_req.virt_addr = reinterpret_cast<uint64_t>(virt_addr);
  reg_req.phys_addr = phys_addr;
  reg_req.size = size;
  reg_req.queue_type = queue_type;
  reg_req.nvme_bdf = nvme_bdf;
  reg_req.prp2 = prp2;

  int ret = ioctl(kmod_fd, ROCM_XIO_REGISTER_QUEUE_ADDR, &reg_req);
  if (ret < 0) {
    ROCXIO_LOG_INFO("Failed to register %s address: %s\n", queue_name,
                    strerror(errno));
    return -errno;
  }

  return 0;
}

__host__ int xioQuiesceNvmeNamespace(int kmod_fd, const char* ns_path,
                                     uint32_t qid) {
  if (kmod_fd < 0 || !ns_path || !*ns_path) {
    return -EINVAL;
  }

  int bdev_fd = open(ns_path, O_RDONLY | O_CLOEXEC);
  if (bdev_fd < 0) {
    int err = errno;
    ROCXIO_LOG_WARN("xioQuiesceNvmeNamespace: failed to open %s: %s\n", ns_path,
                    strerror(err));
    return -err;
  }

  struct rocm_xio_quiesce_ns_req req;
  memset(&req, 0, sizeof(req));
  req.bdev_fd = bdev_fd;
  req.qid = qid;

  int ret = ioctl(kmod_fd, ROCM_XIO_QUIESCE_NS, &req);
  int saved_errno = errno;
  close(bdev_fd);

  if (ret < 0) {
    if (saved_errno == ENOTTY) {
      ROCXIO_LOG_INFO(
        "xioQuiesceNvmeNamespace: kernel module lacks QUIESCE_NS "
        "(ENOTTY) for %s; continuing without block-layer quiesce\n",
        ns_path);
      return -ENOTTY;
    }
    ROCXIO_LOG_WARN("xioQuiesceNvmeNamespace: ioctl(%s, qid=%u) failed: %s\n",
                    ns_path, qid, strerror(saved_errno));
    return -saved_errno;
  }

  if (qid == 0) {
    ROCXIO_LOG_INFO("xioQuiesceNvmeNamespace: quiesced entire "
                    "request_queue for %s\n",
                    ns_path);
  } else {
    ROCXIO_LOG_INFO("xioQuiesceNvmeNamespace: stopped hctx for qid %u on "
                    "%s; other queues continue to dispatch\n",
                    qid, ns_path);
  }
  return 0;
}

__host__ int xioUnquiesceNvmeNamespace(int kmod_fd, const char* ns_path,
                                       uint32_t qid) {
  if (kmod_fd < 0 || !ns_path || !*ns_path) {
    return -EINVAL;
  }

  int bdev_fd = open(ns_path, O_RDONLY | O_CLOEXEC);
  if (bdev_fd < 0) {
    int err = errno;
    ROCXIO_LOG_WARN("xioUnquiesceNvmeNamespace: failed to open %s: %s\n",
                    ns_path, strerror(err));
    return -err;
  }

  struct rocm_xio_quiesce_ns_req req;
  memset(&req, 0, sizeof(req));
  req.bdev_fd = bdev_fd;
  req.qid = qid;

  int ret = ioctl(kmod_fd, ROCM_XIO_UNQUIESCE_NS, &req);
  int saved_errno = errno;
  close(bdev_fd);

  if (ret < 0) {
    if (saved_errno == ENOTTY) {
      return -ENOTTY;
    }
    if (saved_errno == ENOENT) {
      ROCXIO_LOG_INFO("xioUnquiesceNvmeNamespace: %s qid %u was not "
                      "quiesced by this fd\n",
                      ns_path, qid);
      return -ENOENT;
    }
    ROCXIO_LOG_WARN("xioUnquiesceNvmeNamespace: ioctl(%s, qid=%u) failed: "
                    "%s\n",
                    ns_path, qid, strerror(saved_errno));
    return -saved_errno;
  }

  if (qid == 0) {
    ROCXIO_LOG_INFO("xioUnquiesceNvmeNamespace: resumed entire "
                    "request_queue for %s\n",
                    ns_path);
  } else {
    ROCXIO_LOG_INFO("xioUnquiesceNvmeNamespace: restarted hctx for qid %u "
                    "on %s\n",
                    qid, ns_path);
  }
  return 0;
}

__host__ int registerMemoryForGpu(void* host_ptr, size_t size, const char* name,
                                  void** gpu_ptr_out) {
  if (!host_ptr || size == 0 || !name || !gpu_ptr_out) {
    return -EINVAL;
  }

  // Initialize output
  *gpu_ptr_out = nullptr;

  // Step 1: Register with HIP
  hipError_t hip_err = hipHostRegister(host_ptr, size, hipHostRegisterMapped);
  if (hip_err != hipSuccess) {
    ROCXIO_LOG_WARN("Failed to register %s with HIP: %s\n", name,
                    hipGetErrorString(hip_err));
    return -1;
  }

  // Step 2: Get GPU pointer
  void* gpu_ptr = nullptr;
  hipError_t gpu_ptr_err = hipHostGetDevicePointer(&gpu_ptr, host_ptr, 0);
  if (gpu_ptr_err != hipSuccess) {
    ROCXIO_LOG_WARN("hipHostGetDevicePointer failed for "
                    "%s: %s\n",
                    name, hipGetErrorString(gpu_ptr_err));
    (void)hipHostUnregister(host_ptr);
    return -1;
  }

  *gpu_ptr_out = gpu_ptr;
  ROCXIO_LOG_INFO("%s registered for GPU access: "
                  "host=%p, gpu=%p\n",
                  name, host_ptr, gpu_ptr);

  return 0;
}

__host__ int setupQueueForGpu(size_t size, bool is_device, uint32_t nvme_bdf,
                              const char* kernel_module_device,
                              bool is_emulated, const char* queue_name,
                              struct xioQueueSetup* setup) {
  if (!setup || size == 0 || !queue_name) {
    return -EINVAL;
  }

  // Initialize output structure
  memset(setup, 0, sizeof(*setup));
  setup->virt = nullptr;
  setup->gpu = nullptr;
  setup->phys = 0;
  setup->uses_coherent = false;

  hipError_t alloc_err = hipSuccess;
  bool hip_registered = false;

  // Step 1: Allocate queue memory.
  // For rocjitsu (emulated NVMe, is_emulated=true) use plain malloc rather
  // than hipHostMallocMapped: HMM-backed hipHostMallocMapped memory does not
  // appear in /proc/self/pagemap (page-not-present), so getPhysAddr() falls
  // back to returning the virtual address.  The kprobe then injects a virtual
  // address as PRP1 into SPDK's CREATE_SQ/CQ, which SPDK cannot use as a GPA.
  // Plain malloc memory IS present in pagemap and getPhysAddr() returns the
  // correct GPA.  On rocjitsu the GPU kernel runs as host CPU code, so any
  // CPU-accessible pointer is also GPU-accessible.
  {
    // A queue of more than one page is created as physically contiguous
    // (PC=1), so it has to be: take it from a huge page.
    if (!is_device && is_emulated && size > 4096) {
      void* gpu = nullptr;
      void* contig = allocContigHostQueue(size, &gpu, queue_name);
      if (!contig)
        return -ENOMEM;
      setup->virt = contig;
      setup->gpu = gpu;
      setup->phys = getPhysAddr(contig);
      if (setup->phys == 0) {
        ROCXIO_LOG_ERROR("%s: no physical address for the queue\n", queue_name);
        return -EFAULT;
      }
      ROCXIO_LOG_INFO("%s (contiguous huge page): virt=%p gpu=%p phys=0x%llx "
                      "size=%zu\n",
                      queue_name, contig, gpu, (unsigned long long)setup->phys,
                      size);
      return 0;
    }
    if (!is_device && is_emulated) {
      void* plain = nullptr;
      hipError_t perr = allocHostMemory(size, &plain, queue_name,
                                        XIO_HOST_MEM_PLAIN);
      if (perr == hipSuccess && plain) {
        memset(plain, 0, size);
        setup->virt = plain;
        setup->gpu = plain;
        setup->phys = getPhysAddr(plain);
        if (setup->phys == 0)
          setup->phys = reinterpret_cast<uint64_t>(plain);
        ROCXIO_LOG_INFO("%s (rocjitsu plain): virt=%p phys=0x%llx\n",
                        queue_name, plain, (unsigned long long)setup->phys);
        return 0;
      }
    }
  }
  alloc_err = allocateQueue(size, is_device, queue_name, &setup->virt);
  if (alloc_err != hipSuccess) {
    ROCXIO_LOG_INFO("Failed to allocate %s: %s\n", queue_name,
                    hipGetErrorString(alloc_err));
    return -ENOMEM;
  }

  // Zero-initialize host queues; device memory is already
  // zeroed by hipMemset inside allocateQueue().
  if (!is_device) {
    memset(setup->virt, 0, size);
  }

  // Step 2: Reallocate with coherent memory if host memory.
  // Skip when the GPU is rocjitsu (emulated GPU, clock rate = 0 KHz): on
  // rocjitsu hipHostMallocCoherent uses a physical address domain that differs
  // from what /proc/self/pagemap reports, so the kprobe injects the wrong GPA
  // into SPDK's CREATE_SQ/CQ and SPDK reads zeros from the SQ.  Plain
  // hipHostMallocMapped pagemap-derived GPA IS correct for rocjitsu because
  // the GPU kernel runs as host CPU code and writes to the same physical pages
  // the CPU sees.  On real AMD GPU hardware the clock rate is always > 0, so
  // this path is not taken and coherent reallocation is unchanged.
  if (!is_device && !is_emulated) {
    // Skip coherent reallocation on rocjitsu (is_emulated=true): coherent
    // memory uses a physical address domain that differs from pagemap, causing
    // the kprobe to inject the wrong GPA.  On real hardware (is_emulated=false)
    // use coherent memory for GPU visibility.
    setup->uses_coherent = reallocateQueue(&setup->virt, size, queue_name);
  }

  // Step 3: Register with HIP (skip if coherent or device memory).
  // hipHostMallocMapped (used by allocateQueue) auto-registers the memory for
  // GPU access, so hipHostRegister may return
  // hipErrorHostMemoryAlreadyRegistered when reallocateQueue was skipped. Treat
  // that as success.
  if (!setup->uses_coherent && !is_device) {
    hipError_t hip_err = hipHostRegister(setup->virt, size,
                                         hipHostRegisterMapped);
    if (hip_err == hipErrorHostMemoryAlreadyRegistered)
      hip_err = hipSuccess;
    if (hip_err != hipSuccess) {
      ROCXIO_LOG_WARN("Failed to register %s with HIP: %s\n", queue_name,
                      hipGetErrorString(hip_err));
      // Cleanup
      if (setup->uses_coherent) {
        (void)hipHostFree(setup->virt);
      } else {
        freeQueue(setup->virt, is_device, queue_name);
      }
      setup->virt = nullptr;
      return -EIO;
    }
    hip_registered = true;
  }

  // Step 4: Get GPU pointer
  setup->gpu = getGpuPointer(setup->virt, is_device, queue_name);
  if (!setup->gpu) {
    // Cleanup
    if (hip_registered) {
      (void)hipHostUnregister(setup->virt);
    }
    if (setup->uses_coherent) {
      (void)hipHostFree(setup->virt);
    } else {
      freeQueue(setup->virt, is_device, queue_name);
    }
    setup->virt = nullptr;
    return -EIO;
  }

  // Step 5: Get physical address
  if (!kernel_module_device) {
    ROCXIO_LOG_ERROR("kernel_module_device required for %s\n", queue_name);
    // Cleanup
    if (hip_registered) {
      (void)hipHostUnregister(setup->virt);
    }
    if (setup->uses_coherent) {
      (void)hipHostFree(setup->virt);
    } else {
      freeQueue(setup->virt, is_device, queue_name);
    }
    setup->virt = nullptr;
    setup->gpu = nullptr;
    return -EINVAL;
  }

  setup->phys = getPhysAddr(setup->virt, size, is_device, nvme_bdf,
                            kernel_module_device, is_emulated, queue_name);
  if (setup->phys == 0 && is_device) {
    // Device memory requires physical address
    ROCXIO_LOG_ERROR("Failed to get physical address for %s device "
                     "memory\n",
                     queue_name);
    // Cleanup
    if (hip_registered) {
      (void)hipHostUnregister(setup->virt);
    }
    if (setup->uses_coherent) {
      (void)hipHostFree(setup->virt);
    } else {
      freeQueue(setup->virt, is_device, queue_name);
    }
    setup->virt = nullptr;
    setup->gpu = nullptr;
    return -ENOTSUP;
  }

  ROCXIO_LOG_INFO("%s setup complete: virt=%p, gpu=%p, phys=0x%llx, "
                  "coherent=%d\n",
                  queue_name, setup->virt, setup->gpu,
                  (unsigned long long)setup->phys,
                  setup->uses_coherent ? 1 : 0);

  return 0;
}

__host__ int buildQueuePrpList(struct xioQueueSetup* setup, size_t queue_size,
                               bool is_device, const char* queue_name) {
  if (!setup || !setup->virt || queue_size == 0)
    return -EINVAL;

  long page_sz_long = sysconf(_SC_PAGESIZE);
  if (page_sz_long <= 0) {
    ROCXIO_LOG_ERROR(
      "Failed to get system page size for queue %s; cannot build "
      "PRP list\n",
      queue_name);
    return -EINVAL;
  }
  size_t page_sz = static_cast<size_t>(page_sz_long);
  size_t num_pages = (queue_size + page_sz - 1) / page_sz;

  setup->prp_list = nullptr;
  setup->prp_list_phys = 0;
  setup->prp2 = 0;

  if (num_pages <= 1)
    return 0;

  // Ensure host queue memory is page-aligned before constructing a multi-page
  // PRP list. If setup->virt came from a malloc-based fallback, it may not be
  // aligned to the system page size, which would yield incorrect PRP entries.
  if (!is_device) {
    uintptr_t virt_addr = reinterpret_cast<uintptr_t>(setup->virt);
    if ((virt_addr % page_sz) != 0) {
      ROCXIO_LOG_ERROR("Queue %s virtual address %p is not page-aligned "
                       "(page size: %zu); cannot build PRP list\n",
                       queue_name, setup->virt, page_sz);
      return -EINVAL;
    }
  }

  if (is_device) {
    ROCXIO_LOG_ERROR("PC=0 PRP list not supported "
                     "for device memory %s\n",
                     queue_name);
    return -ENOTSUP;
  }

  const size_t max_pages = 1024;
  uint64_t phys_addrs[max_pages];
  int ret = getPagePhysAddrs(setup->virt, queue_size, phys_addrs, max_pages);
  if (ret < 0) {
    ROCXIO_LOG_ERROR("Failed to get page physical "
                     "addresses for %s: %s\n",
                     queue_name, strerror(-ret));
    return ret;
  }

  ROCXIO_LOG_INFO("%s spans %zu pages, building "
                  "PRP list (PC=0)\n",
                  queue_name, num_pages);
  for (size_t i = 0; i < num_pages; i++) {
    ROCXIO_LOG_INFO("  page[%zu]: phys=0x%016llx\n", i,
                    (unsigned long long)phys_addrs[i]);
  }

  // Queue creation does not use the data-transfer PRP convention. For
  // CREATE_IO_SQ/CREATE_IO_CQ with PC=0 the NVMe base spec says PRP1 is a
  // pointer to a PRP List describing *every* page of the queue, and PRP2 is
  // reserved. Using PRP1=page0/PRP2=page1 makes the controller fetch entries
  // past the first page from whatever the list page happens to contain; the
  // observed symptom was CREATE_SQ succeeding and then a status=0x8003
  // (Invalid Field in Command) CQE with an unrecognised command id as soon as
  // sq_head passed the one-page boundary.
  size_t prp_entries = num_pages;
  size_t prp_list_bytes = prp_entries * sizeof(uint64_t);

  if (prp_list_bytes > page_sz) {
    ROCXIO_LOG_ERROR("PRP list for %s requires "
                     "%zu bytes (max %zu). Reduce queue "
                     "size.\n",
                     queue_name, prp_list_bytes, page_sz);
    return -E2BIG;
  }

  void* prp_list = nullptr;
  int rc = posix_memalign(&prp_list, page_sz, page_sz);
  if (rc != 0 || !prp_list) {
    ROCXIO_LOG_ERROR("Failed to allocate PRP list "
                     "for %s\n",
                     queue_name);
    return -ENOMEM;
  }
  memset(prp_list, 0, page_sz);

  if (mlock(prp_list, page_sz) != 0) {
    int err = errno;
    ROCXIO_LOG_ERROR("mlock failed for PRP "
                     "list %s: %s\n",
                     queue_name, strerror(err));
    free(prp_list);
    return -err;
  }

  uint64_t* entries = reinterpret_cast<uint64_t*>(prp_list);
  for (size_t i = 0; i < num_pages; i++) {
    entries[i] = phys_addrs[i];
  }

  uint64_t prp_list_phys = getPhysAddr(prp_list);
  if (prp_list_phys == 0) {
    ROCXIO_LOG_ERROR("Failed to get PRP list "
                     "physical address for %s\n",
                     queue_name);
    munlock(prp_list, page_sz);
    free(prp_list);
    return -EIO;
  }

  setup->prp_list = prp_list;
  setup->prp_list_phys = prp_list_phys;
  setup->prp2 = 0; // Reserved for queue creation with PC=0.

  ROCXIO_LOG_INFO("%s PRP list at virt=%p "
                  "phys=0x%016llx (%zu entries)\n",
                  queue_name, prp_list, (unsigned long long)prp_list_phys,
                  prp_entries);

  return 0;
}

// Check if rocm-xio kernel module is loaded
// Note: Linux converts hyphens to underscores in module names, so we check
// for "rocm_xio" in /proc/modules
bool checkKernelModuleLoaded() {
  FILE* f = fopen("/proc/modules", "r");
  if (!f) {
    return false;
  }

  char line[256];
  bool found = false;
  while (fgets(line, sizeof(line), f)) {
    if (strstr(line, "rocm_xio") != nullptr) {
      found = true;
      break;
    }
  }
  fclose(f);
  return found;
}

// Attempt to load rocm-xio kernel module
int loadKernelModule() {
  int ret = system("modprobe rocm-xio");
  if (ret != 0) {
    std::cerr << "Warning: Failed to load kernel module 'rocm-xio'. "
              << "Error: " << ret << std::endl;
    std::cerr << "You may need to run with sudo or ensure the module "
              << "is available." << std::endl;
    return -1;
  }
  return 0;
}

// Write a 64-bit guest physical address to the pci-mmio-bridge's override-GPA
// register (config space offset 0x50-0x57).  When non-zero, QEMU polls that
// GPA instead of its default E820-reserved shadow GPA.  Used on rocjitsu so
// the shadow ring lives in normal guest RAM (flat GPU aperture: GPU VA == CPU
// VA).
int writeBridgeOverrideGpa(uint32_t bridge_bdf, uint64_t gpa) {
  unsigned domain = (bridge_bdf >> 16) & 0xFFFF;
  unsigned bus = (bridge_bdf >> 8) & 0xFF;
  unsigned dev = (bridge_bdf >> 3) & 0x1F;
  unsigned fn = bridge_bdf & 0x7;
  char path[256];
  snprintf(path, sizeof(path), "/sys/bus/pci/devices/%04x:%02x:%02x.%x/config",
           domain, bus, dev, fn);

  int fd = open(path, O_RDWR);
  if (fd < 0) {
    ROCXIO_LOG_WARN("Cannot open bridge config %s: %s\n", path,
                    strerror(errno));
    return -errno;
  }
  uint32_t lo = (uint32_t)(gpa & 0xFFFFFFFFu);
  uint32_t hi = (uint32_t)(gpa >> 32);
  uint32_t zero = 0;
  /* LO is the commit register (QEMU only triggers on writes that touch
   * offset 0x50).  To safely transition from the previous GPA to the new
   * one, stage in three steps:
   *   1. Write HI=0 first (no trigger) so config HI is cleared.
   *   2. Write LO=0 (trigger) → QEMU commits override = 0 → polls shadow_gpa
   *      (the E820-reserved ring; no valid commands → no stale-page writes).
   *   3. Write HI=new_hi (no trigger) → stage the real high word.
   *   4. Write LO=new_lo (trigger) → QEMU commits the full GPA.
   * This avoids the intermediate GPA = (old_HI<<32)|0 that hits kernel RAM. */
  if (pwrite(fd, &zero, 4, 0x54) != 4 || pwrite(fd, &zero, 4, 0x50) != 4 ||
      pwrite(fd, &hi, 4, 0x54) != 4 || pwrite(fd, &lo, 4, 0x50) != 4) {
    ROCXIO_LOG_WARN("pwrite to bridge config 0x50 failed: %s\n",
                    strerror(errno));
    close(fd);
    return -EIO;
  }
  close(fd);
  ROCXIO_LOG_INFO("Bridge override GPA written: 0x%llx\n",
                  (unsigned long long)gpa);
  return 0;
}

// On rocjitsu, allocate the shadow ring via hipHostMalloc so that the GPU
// virtual address (from hipHostGetDevicePointer) equals the CPU virtual
// address — i.e. the flat-aperture property holds.  This is essential for
// two reasons:
//
//   1. The GPU kernel (a CPU thread in rocjitsu's process) writes ring
//      commands to the GPU VA.  For those writes to be visible to QEMU's
//      bridge poll loop the GPU VA must map to the same guest physical page
//      (GPA) as the CPU VA that we pass to writeBridgeOverrideGpa.
//
//   2. With mmap()+hipHostRegister, the GPU VA returned by
//      hipHostGetDevicePointer differs from the CPU VA and its pagemap entry
//      is zero (the backing pages are in the GPU's HMM memory range, not in
//      the QEMU guest RAM memfd).  QEMU cannot poll those pages.
//
// hipHostMalloc with hipHostMallocMapped allocates from the GPU-pinned host
// memory pool where GPU VA == CPU VA and pagemap returns a valid guest
// physical address inside the QEMU memfd that QEMU can poll via
// address_space_read.
int allocMmioBridgeShadowBufferRocjitsu(uint32_t bridge_bdf, size_t size,
                                        void** virt_addr) {
  // Teardown any leftover relay from a previous (possibly killed) run.
  stopKmodNvmeRelay();
  void* buf = nullptr;
  // Use posix_memalign for the ring buffer (not hipHostMalloc).
  // hipHostMalloc in rocjitsu allocates from rocjitsu's private anonymous
  // memory — NOT from the mem-vfio-user memfd that backs guest RAM.  CPU
  // writes from xio-tester (guest process) to hipHostMalloc VA go to the
  // guest memfd pages, but genPciMmioBridgeCmd writes to the VA which maps
  // to rocjitsu's private pages.  The kmod relay (reading guest RAM) and QEMU
  // (reading via address_space_read) both read from the guest memfd — they
  // never see hipHostMalloc writes.
  //
  // posix_memalign allocates from the guest heap which is backed by
  // mem-vfio-user memfd pages.  CPU writes from xio-tester guest process
  // go to those memfd pages.  The kmod relay reads from the same pages via
  // memremap(GPA) and sees the writes immediately.
  if (posix_memalign(&buf, 4096, size) != 0 || !buf) {
    ROCXIO_LOG_WARN("posix_memalign for shadow ring failed\n");
    return -ENOMEM;
  }
  memset(buf, 0, size);

  // posix_memalign gives guest RAM (memfd-backed). CPU writes to this ptr
  // go directly to the guest memfd pages → kmod relay sees them immediately.
  // No GPU VA needed — the CPU-only one-shot path writes the ring.
  uint64_t gpa = getPhysAddr(buf);
  if (gpa == 0) {
    ROCXIO_LOG_ERROR("rocjitsu shadow ring: GPA=0 for cpu=%p — "
                     "pagemap returned no entry\n",
                     buf);
    free(buf);
    return -EINVAL;
  }
  ROCXIO_LOG_INFO("rocjitsu shadow buffer: cpu=%p GPA=0x%llx\n", buf,
                  (unsigned long long)gpa);

  // Initialize ring metadata BEFORE starting any relay.
  auto* meta = static_cast<volatile struct pci_mmio_bridge_ring_meta*>(buf);
  uint32_t depth = static_cast<uint32_t>(
    (size - sizeof(struct pci_mmio_bridge_ring_meta)) /
    sizeof(struct pci_mmio_bridge_command));
  meta->producer_idx = 0;
  meta->consumer_idx = 0;
  meta->queue_depth = depth;
  meta->reserved = 0;
  ROCXIO_LOG_INFO("rocjitsu shadow ring initialized: depth=%u\n", depth);

  // Write override GPA to pci-mmio-bridge (backup if kmod relay unavailable).
  int r = writeBridgeOverrideGpa(bridge_bdf, gpa);
  if (r < 0) {
    ROCXIO_LOG_WARN(
      "writeBridgeOverrideGpa failed: %s — kmod relay still active\n",
      strerror(-r));
    // Non-fatal: kmod relay doesn't need the override GPA.
  }

  *virt_addr = buf;
  return 0;
}

/**
 * Start the in-kernel NVMe doorbell relay thread.
 *
 * The relay polls the hipHostMalloc ring buffer (ring_gpa) from guest kernel
 * space and writes NVMe doorbell values directly to the target device BAR0 via
 * ioremap + writel.  This bypasses both QEMU's pci-mmio-bridge poll and the
 * rocjitsu deferred store problem: the guest kernel reads from the same guest
 * RAM pages the GPU writes to, and kernel ioremap writes to NVMe BAR0 are
 * deterministic (~1µs vs 3-30s for QEMU's address_space_read path).
 *
 * @ring_gpa:  GPA of the 4096-byte ring buffer (from
 * allocMmioBridgeShadowBufferRocjitsu).
 * @nvme_bdf:  NVMe PCI device BDF (ROCM_XIO_BDF encoding).
 * @returns 0 on success, negative errno on failure.
 */
__host__ int startKmodNvmeRelay(uint64_t ring_gpa, uint32_t nvme_bdf) {
  int kfd = open(ROCM_XIO_DEVICE_PATH, O_RDWR);
  if (kfd < 0) {
    ROCXIO_LOG_WARN("Cannot open %s for relay setup: %s\n",
                    ROCM_XIO_DEVICE_PATH, strerror(errno));
    return -errno;
  }
  struct rocm_xio_nvme_relay_req req = {};
  req.ring_gpa = ring_gpa;
  req.nvme_bdf = nvme_bdf;
  int ret = ioctl(kfd, ROCM_XIO_SETUP_NVME_RELAY, &req);
  if (ret < 0) {
    ROCXIO_LOG_WARN("ROCM_XIO_SETUP_NVME_RELAY ioctl failed: %s\n",
                    strerror(errno));
    close(kfd);
    return -errno;
  }
  close(kfd);
  ROCXIO_LOG_INFO("kmod NVMe relay started: ring_gpa=0x%llx nvme_bdf=0x%04x\n",
                  (unsigned long long)ring_gpa, nvme_bdf);
  return 0;
}

__host__ void stopKmodNvmeRelay(void) {
  int kfd = open(ROCM_XIO_DEVICE_PATH, O_RDWR);
  if (kfd < 0)
    return;
  ioctl(kfd, ROCM_XIO_TEARDOWN_NVME_RELAY, 0);
  close(kfd);
  ROCXIO_LOG_INFO("kmod NVMe relay stopped\n");
}

int mapMmioBridgeShadowBuffer(uint32_t bridge_bdf, void** virt_addr) {
  int kmod_fd = -1;
  int ret = 0;
  struct rocm_xio_mmio_bridge_shadow_req req;
  void* mapped = MAP_FAILED;

  if (!virt_addr) {
    return -EINVAL;
  }

  // Open kernel module device
  kmod_fd = open(ROCM_XIO_DEVICE_PATH, O_RDWR);
  if (kmod_fd < 0) {
    ROCXIO_LOG_INFO("Failed to open %s: %s\n", ROCM_XIO_DEVICE_PATH,
                    strerror(errno));
    ROCXIO_LOG_INFO("Please ensure the rocm-xio kernel module is loaded\n");
    return -errno;
  }

  // Get shadow buffer info from kernel module
  memset(&req, 0, sizeof(req));
  req.bridge_bdf = bridge_bdf;
  ret = ioctl(kmod_fd, ROCM_XIO_GET_MMIO_BRIDGE_SHADOW_BUFFER, &req);
  if (ret < 0) {
    ROCXIO_LOG_INFO("Failed to get PCI MMIO bridge shadow buffer info: %s\n",
                    strerror(errno));
    close(kmod_fd);
    return -errno;
  }

  if (req.shadow_gpa == 0) {
    ROCXIO_LOG_INFO("PCI MMIO bridge shadow GPA is 0 (not configured)\n");
    close(kmod_fd);
    return -EINVAL;
  }

  // Map shadow buffer via kernel module mmap
  mapped = mmap(nullptr, req.shadow_size, PROT_READ | PROT_WRITE, MAP_SHARED,
                kmod_fd, 0);
  if (mapped == MAP_FAILED) {
    ROCXIO_LOG_INFO("Failed to mmap PCI MMIO bridge shadow buffer: %s\n",
                    strerror(errno));
    close(kmod_fd);
    return -errno;
  }

  // Keep kmod_fd open so the mapping stays valid; the kernel reclaims
  // it at process exit.

  *virt_addr = mapped;
  ROCXIO_LOG_INFO("PCI MMIO bridge shadow buffer mapped: GPA=0x%llx, "
                  "size=%llu, vaddr=%p\n",
                  (unsigned long long)req.shadow_gpa,
                  (unsigned long long)req.shadow_size, mapped);

  // Set queue_depth in the ring metadata so genPciMmioBridgeCmd can compute
  // the slot index (producer_idx % queue_depth). Only write queue_depth when
  // it is zero (fresh after pci_mmio_bridge_reset or VM boot): writing
  // producer_idx=0 between xio-tester runs desynchronises the ring because
  // QEMU keeps its own internal consumer counter and does not reset it between
  // user-space processes. After a reset QEMU's consumer=0 and the zeroed guest
  // RAM already has producer_idx=0, so both sides start at 0 naturally.
  {
    volatile struct pci_mmio_bridge_ring_meta* meta =
      static_cast<volatile struct pci_mmio_bridge_ring_meta*>(mapped);
    uint32_t ring_meta_size = static_cast<uint32_t>(
      sizeof(struct pci_mmio_bridge_ring_meta));
    uint32_t cmd_size = static_cast<uint32_t>(
      sizeof(struct pci_mmio_bridge_command));
    uint32_t depth = (req.shadow_size > ring_meta_size)
                       ? (static_cast<uint32_t>(req.shadow_size) -
                          ring_meta_size) /
                           cmd_size
                       : 0u;
    if (meta->queue_depth == 0) {
      meta->producer_idx = 0;
      meta->consumer_idx = 0;
      meta->queue_depth = depth;
      meta->reserved = 0;
      ROCXIO_LOG_INFO("PCI MMIO bridge ring initialized: depth=%u\n", depth);
    } else {
      ROCXIO_LOG_INFO("PCI MMIO bridge ring already live: "
                      "prod=%u depth=%u (keeping producer_idx)\n",
                      meta->producer_idx, meta->queue_depth);
    }
  }

  return 0;
}

__host__ int registerMmioBridgeShadowBufferForGpu(void* shadow_virt,
                                                  size_t shadow_size,
                                                  void** gpu_ptr_out) {
  if (!shadow_virt || !gpu_ptr_out) {
    return -EINVAL;
  }

  // The shadow buffer is mmap'd from the kmod (which maps QEMU's shadow_mr
  // memfd via remap_pfn_range).  hipHostRegister on pfnmap pages hangs in
  // rocjitsu because pin_user_pages fails for pfnmap memory.
  //
  // Rocjitsu's flat aperture: any CPU VA in a DMA_MAP'd region is also a
  // valid GPU VA — the GPU kernel can write to shadow_virt directly.
  // QEMU received the same memfd via DMA_MAP and reads via shadow_hva; both
  // point to the same physical pages so writes are immediately visible.
  //
  // Skip hipHostRegister entirely and use shadow_virt as the GPU VA.
  void* shadow_gpu_ptr = shadow_virt;

  ROCXIO_LOG_INFO("Shadow buffer GPU pointer obtained: %p "
                  "(host: %p)\n",
                  shadow_gpu_ptr, shadow_virt);

  // On rocjitsu, GPU kernels execute as CPU threads in the HOST QEMU process.
  // hipHostGetDevicePointer maps the guest buffer into the rocjitsu host
  // process and returns the resulting HOST virtual address (shadow_gpu_ptr).
  // The pci-mmio-bridge shadow buffer is backed by a RAM_SHARED memfd that
  // QEMU registers with KVM and sends to rocjitsu via SET_MEM_TABLE.
  // shadow_gpu_ptr is therefore the host VA of that memfd page -- the same
  // page QEMU's polling thread reads.  Writing to shadow_gpu_ptr from the
  // kernel thread lands in the correct place.
  //
  // shadow_virt is a GUEST virtual address, not mapped in the rocjitsu host
  // process.  Using it would cause writes to hit unmapped memory.  Always
  // use shadow_gpu_ptr; keep the registration so GPU PTEs remain valid.
  if (shadow_gpu_ptr != shadow_virt) {
    ROCXIO_LOG_INFO("rocjitsu: GPU ptr (%p) != guest CPU VA (%p): "
                    "using GPU ptr (host VA in rocjitsu process).\n",
                    shadow_gpu_ptr, shadow_virt);
  }
  *gpu_ptr_out = shadow_gpu_ptr;
  return 0;
}

__host__ int mapPciBar(uint32_t pci_bdf, uint8_t bar, void** bar_cpu,
                       void** bar_gpu, size_t bar_size) {
  if (!bar_cpu || !bar_gpu) {
    return -EINVAL;
  }

  if (bar > 5) {
    ROCXIO_LOG_ERROR("Invalid BAR number %u (must be 0-5)\n", bar);
    return -EINVAL;
  }

  int bar_fd = -1;
  void* mapped = MAP_FAILED;
  char resource_path[256];

  if (bar_size == 0) {
    bar_size = 8192;
  }

  uint16_t domain = (pci_bdf >> 16) & 0xFFFF;
  uint8_t bus = (pci_bdf >> 8) & 0xFF;
  uint8_t dev = (pci_bdf >> 3) & 0x1F;
  uint8_t func = pci_bdf & 0x7;

  snprintf(resource_path, sizeof(resource_path),
           "/sys/bus/pci/devices/%04x:%02x:%02x.%x/"
           "resource%u",
           domain, bus, dev, func, bar);

  bar_fd = open(resource_path, O_RDWR);
  if (bar_fd < 0) {
    ROCXIO_LOG_INFO("Failed to open PCI BAR%u resource %s: %s\n", bar,
                    resource_path, strerror(errno));
    return -errno;
  }

  mapped = mmap(nullptr, bar_size, PROT_READ | PROT_WRITE, MAP_SHARED, bar_fd,
                0);
  if (mapped == MAP_FAILED) {
    ROCXIO_LOG_INFO("Failed to mmap PCI BAR%u: %s\n", bar, strerror(errno));
    close(bar_fd);
    return -errno;
  }

  ROCXIO_LOG_INFO("PCI BAR%u mapped at %p (size=%zu)\n", bar, mapped, bar_size);
  close(bar_fd); /* mmap holds the reference; fd no longer needed */

  // Register BAR MMIO with HIP as IoMemory.  On QEMU with vram-dev wiring
  // (local-vram-fix, --nvme-vram-vfio-index) this maps the BAR into the GPU
  // VMID so GPU stores trigger vfu_mmio_write → QEMU address_space_write.
  //
  // NOTE: When this path (path 1) succeeds, --pci-mmio-bridge is redundant
  // and will be rejected.  The bridge exists only for older rocjitsu images
  // without vram-dev support and will be removed once those are retired.
  *bar_cpu = mapped;
  void* gpu_ptr = nullptr;
  hipError_t hip_err = hipHostRegister(mapped, bar_size,
                                       hipHostRegisterIoMemory);
  if (hip_err == hipSuccess) {
    ROCXIO_LOG_INFO("PCI BAR%u registered with HIP "
                    "(IoMemory) for GPU access\n",
                    bar);

    hipError_t gpu_ptr_err = hipHostGetDevicePointer(&gpu_ptr, mapped, 0);
    if (gpu_ptr_err != hipSuccess) {
      ROCXIO_LOG_WARN("hipHostGetDevicePointer failed "
                      "for BAR%u: %s\n",
                      bar, hipGetErrorString(gpu_ptr_err));
      (void)hipHostUnregister(mapped);
      gpu_ptr = nullptr;
    }
  } else {
    ROCXIO_LOG_INFO("hipHostRegister failed for BAR%u "
                    "(%s), trying hsa_amd_memory_lock\n",
                    bar, hipGetErrorString(hip_err));
  }

  // Fallback: use hsa_amd_memory_lock for MMIO pages that
  // hipHostRegisterIoMemory cannot handle (typical on real hardware where the
  // kernel refuses to pin I/O PFNs via get_user_pages — see issue #167).
  //
  // On rocjitsu with local-vram-fix QEMU (vram-dev wiring), path 1 above
  // succeeds.  This fallback is reached only when that path fails, e.g. on
  // older rocjitsu images without vram-dev or on real hardware.  The
  // emu_mode branch reads the raw BAR GPA as a last resort.
  if (!gpu_ptr) {
    int emu_mode = 0;
    FILE* emu_f = fopen("/sys/module/amdgpu/parameters/emu_mode", "r");
    if (emu_f) {
      (void)fscanf(emu_f, "%d", &emu_mode);
      fclose(emu_f);
    }

    if (emu_mode) {
      /* On rocjitsu, GPU stores to the BAR GPA trigger vfu_mmio_write.
       * Read the GPA from the sysfs resource file. */
      uint64_t bar_gpa = 0;
      {
        char res_path[256];
        uint16_t dom = (pci_bdf >> 16) & 0xFFFF;
        uint8_t bus = (pci_bdf >> 8) & 0xFF;
        uint8_t dev = (pci_bdf >> 3) & 0x1F;
        uint8_t fun = pci_bdf & 0x7;
        snprintf(res_path, sizeof(res_path),
                 "/sys/bus/pci/devices/%04x:%02x:%02x.%x/resource", dom, bus,
                 dev, fun);
        FILE* rf = fopen(res_path, "r");
        if (rf) {
          unsigned long s = 0, e = 0, f = 0;
          for (uint8_t i = 0; i <= bar; i++) {
            if (fscanf(rf, "0x%lx 0x%lx 0x%lx\n", &s, &e, &f) != 3) {
              s = 0;
              break;
            }
            if (i == bar) {
              bar_gpa = s;
              break;
            }
          }
          fclose(rf);
        }
      }
      gpu_ptr = bar_gpa ? reinterpret_cast<void*>(bar_gpa) : mapped;
      fprintf(stderr, "mapPciBar emu: BAR%u GPA=0x%lx\n", bar, bar_gpa);
    } else {
      hsa_status_t status = hsa_init();
      if (status != HSA_STATUS_SUCCESS && status != (hsa_status_t)0x1001) {
        ROCXIO_LOG_ERROR("hsa_init failed for BAR%u: %d\n", bar, status);
        munmap(mapped, bar_size);
        return -EIO;
      }

      hsa_agent_t gpu_agent = {0};
      hsa_iterate_agents(
        [](hsa_agent_t agent, void* data) -> hsa_status_t {
          hsa_device_type_t dev_type;
          if (hsa_agent_get_info(agent, HSA_AGENT_INFO_DEVICE, &dev_type) ==
                HSA_STATUS_SUCCESS &&
              dev_type == HSA_DEVICE_TYPE_GPU) {
            *(hsa_agent_t*)data = agent;
            return HSA_STATUS_INFO_BREAK;
          }
          return HSA_STATUS_SUCCESS;
        },
        &gpu_agent);

      if (gpu_agent.handle == 0) {
        ROCXIO_LOG_ERROR("No GPU agent found for BAR%u\n", bar);
        munmap(mapped, bar_size);
        return -ENODEV;
      }

      status = hsa_amd_memory_lock(mapped, bar_size, &gpu_agent, 1, &gpu_ptr);
      if (status != HSA_STATUS_SUCCESS) {
        /*
         * Both hipHostRegister(IoMemory) and hsa_amd_memory_lock failed for
         * this PCI BAR mmap.  PCI BAR pages are non-paged I/O PFNs
         * (VMA_REMAP_FLAGS) that the HIP/HSA stack cannot pin via
         * get_user_pages().  See GitHub issue #167 for details.
         */
        ROCXIO_LOG_ERROR("hsa_amd_memory_lock failed for BAR%u: HSA status "
                         "0x%x.\n"
                         "  PCI BAR sysfs mmaps use non-paged I/O PFNs that "
                         "neither hipHostRegister(IoMemory) nor "
                         "hsa_amd_memory_lock can pin on this GPU.\n"
                         "  See https://github.com/ROCm/rocm-xio/issues/167 "
                         "for workarounds.\n",
                         bar, (unsigned)status);
        munmap(mapped, bar_size);
        return -EIO;
      }

      ROCXIO_LOG_INFO("PCI BAR%u registered via hsa_amd_memory_lock\n", bar);
    }
  }

  ROCXIO_LOG_INFO("PCI BAR%u GPU pointer obtained: %p "
                  "(host: %p)\n",
                  bar, gpu_ptr, mapped);

  *bar_cpu = mapped;
  *bar_gpu = gpu_ptr;

  return 0;
}

__host__ int readNvmeCapCqr(uint32_t pci_bdf, bool* cqr_out) {
  if (!cqr_out)
    return -EINVAL;

  uint16_t domain = (pci_bdf >> 16) & 0xFFFF;
  uint8_t bus = (pci_bdf >> 8) & 0xFF;
  uint8_t dev = (pci_bdf >> 3) & 0x1F;
  uint8_t func = pci_bdf & 0x7;

  char path[256];
  snprintf(path, sizeof(path),
           "/sys/bus/pci/devices/"
           "%04x:%02x:%02x.%x/resource0",
           domain, bus, dev, func);

  int fd = open(path, O_RDONLY);
  if (fd < 0) {
    ROCXIO_LOG_WARN("Cannot open %s to read "
                    "NVMe CAP register: %s\n",
                    path, strerror(errno));
    return -errno;
  }

  long page_size = sysconf(_SC_PAGESIZE);
  if (page_size <= 0) {
    // Fallback to a reasonable default page size if sysconf fails.
    ROCXIO_LOG_WARN("sysconf(_SC_PAGESIZE) failed when reading "
                    "NVMe CAP register from %s: %s. Falling back to 4096.\n",
                    path, strerror(errno));
    page_size = 4096;
  }

  size_t map_size = static_cast<size_t>(page_size);
  void* mapped = mmap(nullptr, map_size, PROT_READ, MAP_SHARED, fd, 0);
  if (mapped == MAP_FAILED) {
    ROCXIO_LOG_WARN("Cannot mmap %s to read "
                    "NVMe CAP register: %s\n",
                    path, strerror(errno));
    close(fd);
    return -errno;
  }

  volatile uint32_t* regs = static_cast<volatile uint32_t*>(mapped);
  uint64_t cap = static_cast<uint64_t>(regs[0]) |
                 (static_cast<uint64_t>(regs[1]) << 32);

  munmap(mapped, map_size);
  close(fd);

  *cqr_out = (cap >> 16) & 1;

  ROCXIO_LOG_INFO("NVMe CAP register: CQR=%d "
                  "(%s queues %s)\n",
                  *cqr_out ? 1 : 0, *cqr_out ? "contiguous" : "non-contiguous",
                  *cqr_out ? "required" : "supported");

  return 0;
}

__host__ int setupContigQueueForGpu(size_t size, uint32_t nvme_bdf,
                                    const char* queue_name,
                                    struct xioQueueSetup* setup,
                                    const char* kernel_module_device) {
  if (!setup || size == 0 || !queue_name)
    return -EINVAL;

  memset(setup, 0, sizeof(*setup));

  const char* device_path = kernel_module_device ? kernel_module_device
                                                 : ROCM_XIO_DEVICE_PATH;

  int kmod_fd = openDeviceWithRetry(device_path, O_RDWR, "rocm-xio (contig)", 5,
                                    100);
  if (kmod_fd < 0) {
    ROCXIO_LOG_ERROR("Cannot open kernel module "
                     "device %s for %s contig alloc\n",
                     device_path, queue_name);
    return -EIO;
  }

  struct rocm_xio_alloc_contig_req req;
  memset(&req, 0, sizeof(req));
  req.size = size;
  req.nvme_bdf = nvme_bdf;

  int ret = ioctl(kmod_fd, ROCM_XIO_ALLOC_CONTIG_QUEUE, &req);
  if (ret < 0) {
    ROCXIO_LOG_ERROR("ALLOC_CONTIG_QUEUE ioctl "
                     "failed for %s (%zu bytes): %s\n",
                     queue_name, size, strerror(errno));
    close(kmod_fd);
    return -errno;
  }

  ROCXIO_LOG_INFO("%s: contig alloc: phys=0x%llx "
                  "mmap_offset=%u size=%zu\n",
                  queue_name, (unsigned long long)req.phys_addr,
                  req.mmap_offset, size);

  static long page_sz = 0;
  if (page_sz <= 0) {
    long tmp = sysconf(_SC_PAGESIZE);
    if (tmp <= 0) {
      ROCXIO_LOG_ERROR(
        "sysconf(_SC_PAGESIZE) failed for %s contig buffer: %s\n", queue_name,
        strerror(errno));

      struct rocm_xio_free_contig_req freq;
      memset(&freq, 0, sizeof(freq));
      freq.mmap_offset = req.mmap_offset;
      ioctl(kmod_fd, ROCM_XIO_FREE_CONTIG_QUEUE, &freq);
      close(kmod_fd);

      return (errno != 0) ? -errno : -1;
    }
    page_sz = tmp;
  }

  off_t mmap_off = (off_t)req.mmap_offset * page_sz;
  void* mapped = mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_SHARED,
                      kmod_fd, mmap_off);

  if (mapped == MAP_FAILED) {
    ROCXIO_LOG_ERROR("mmap failed for %s contig "
                     "buffer: %s\n",
                     queue_name, strerror(errno));

    struct rocm_xio_free_contig_req freq;
    memset(&freq, 0, sizeof(freq));
    freq.mmap_offset = req.mmap_offset;
    ioctl(kmod_fd, ROCM_XIO_FREE_CONTIG_QUEUE, &freq);
    close(kmod_fd);

    return -errno;
  }

  memset(mapped, 0, size);

  ROCXIO_LOG_INFO("%s: contig buffer mapped at %p\n", queue_name, mapped);

  void* gpu_ptr = nullptr;
  hipError_t hip_err = hipHostRegister(mapped, size, hipHostRegisterMapped);
  if (hip_err == hipSuccess) {
    hipError_t gp_err = hipHostGetDevicePointer(&gpu_ptr, mapped, 0);
    if (gp_err != hipSuccess) {
      ROCXIO_LOG_WARN("hipHostGetDevicePointer "
                      "failed for %s: %s\n",
                      queue_name, hipGetErrorString(gp_err));
      (void)hipHostUnregister(mapped);
      gpu_ptr = nullptr;
    }
  } else {
    ROCXIO_LOG_INFO("hipHostRegister failed for "
                    "%s (%s), trying "
                    "hsa_amd_memory_lock\n",
                    queue_name, hipGetErrorString(hip_err));
  }

  if (!gpu_ptr) {
    struct rocm_xio_free_contig_req free_req = {};
    free_req.mmap_offset = req.mmap_offset;

    hsa_status_t status = hsa_init();
    if (status != HSA_STATUS_SUCCESS && status != (hsa_status_t)0x1001) {
      ROCXIO_LOG_ERROR("hsa_init failed for %s: "
                       "%d\n",
                       queue_name, status);
      munmap(mapped, size);
      ioctl(kmod_fd, ROCM_XIO_FREE_CONTIG_QUEUE, &free_req);
      close(kmod_fd);
      return -EIO;
    }

    hsa_agent_t gpu_agent = {0};
    hsa_iterate_agents(
      [](hsa_agent_t agent, void* data) -> hsa_status_t {
        hsa_device_type_t dev_type;
        if (hsa_agent_get_info(agent, HSA_AGENT_INFO_DEVICE, &dev_type) ==
              HSA_STATUS_SUCCESS &&
            dev_type == HSA_DEVICE_TYPE_GPU) {
          *(hsa_agent_t*)data = agent;
          return HSA_STATUS_INFO_BREAK;
        }
        return HSA_STATUS_SUCCESS;
      },
      &gpu_agent);

    if (gpu_agent.handle == 0) {
      ROCXIO_LOG_ERROR("No GPU agent found for "
                       "%s\n",
                       queue_name);
      munmap(mapped, size);
      ioctl(kmod_fd, ROCM_XIO_FREE_CONTIG_QUEUE, &free_req);
      close(kmod_fd);
      return -ENODEV;
    }

    status = hsa_amd_memory_lock(mapped, size, &gpu_agent, 1, &gpu_ptr);
    if (status != HSA_STATUS_SUCCESS) {
      ROCXIO_LOG_ERROR("hsa_amd_memory_lock "
                       "failed for %s: %d\n",
                       queue_name, status);
      munmap(mapped, size);
      ioctl(kmod_fd, ROCM_XIO_FREE_CONTIG_QUEUE, &free_req);
      close(kmod_fd);
      return -EIO;
    }

    ROCXIO_LOG_INFO("%s: registered via "
                    "hsa_amd_memory_lock\n",
                    queue_name);
  }

  ROCXIO_LOG_INFO("%s: contig GPU ptr: %p (host: %p)\n", queue_name, gpu_ptr,
                  mapped);

  setup->virt = mapped;
  setup->gpu = gpu_ptr;
  setup->phys = req.phys_addr;
  setup->uses_coherent = false;
  setup->prp_list = nullptr;
  setup->prp_list_phys = 0;
  setup->prp2 = 0;
  setup->uses_contig = true;
  setup->contig_id = req.mmap_offset;

  if (kmod_fd >= 0) {
    close(kmod_fd);
  }

  return 0;
}

__host__ void freeContigQueue(struct xioQueueSetup* setup, size_t size,
                              const char* queue_name) {
  if (!setup || !setup->uses_contig)
    return;

  (void)queue_name;

  if (setup->gpu && setup->virt) {
    hipError_t err = hipHostUnregister(setup->virt);
    if (err != hipSuccess) {
      hsa_amd_memory_unlock(setup->virt);
    }
  }

  if (setup->virt) {
    munmap(setup->virt, size);
    setup->virt = nullptr;
  }

  setup->gpu = nullptr;
  setup->phys = 0;
  setup->uses_contig = false;
  setup->contig_id = 0;
}

int ensureDeviceNode() {
  // Check if device exists
  if (access(ROCM_XIO_DEVICE_PATH, F_OK) == 0) {
    return 0; // Device exists
  }

  // Try to get major number
  FILE* f = fopen("/proc/devices", "r");
  if (!f) {
    std::cerr << "Failed to open /proc/devices" << std::endl;
    return -1;
  }

  char line[256];
  unsigned int major = 0;
  bool found = false;
  while (fgets(line, sizeof(line), f)) {
    if (strstr(line, "rocm-xio") != nullptr) {
      if (sscanf(line, "%u", &major) == 1) {
        found = true;
        break;
      }
    }
  }
  fclose(f);

  if (!found || major == 0) {
    std::cerr << "Failed to find rocm-xio major number in /proc/devices"
              << std::endl;
    return -1;
  }

  // Create device node
  char cmd[256];
  snprintf(cmd, sizeof(cmd), "mknod %s c %u 0", ROCM_XIO_DEVICE_PATH, major);
  int ret = system(cmd);
  if (ret != 0) {
    std::cerr << "Failed to create device node " << ROCM_XIO_DEVICE_PATH
              << ". You may need to run with sudo." << std::endl;
    return -1;
  }

  // Set permissions
  snprintf(cmd, sizeof(cmd), "chmod 666 %s", ROCM_XIO_DEVICE_PATH);
  ret = system(cmd);
  if (ret != 0) {
    std::cerr << "Warning: Failed to set permissions on "
              << ROCM_XIO_DEVICE_PATH << std::endl;
  }

  return 0;
}

__host__ int openDeviceWithRetry(const char* device_path, int flags,
                                 const char* device_name, int max_retries,
                                 int initial_delay_ms) {
  if (!device_path) {
    errno = EINVAL;
    return -1;
  }

  // Default values if not specified
  if (max_retries <= 0) {
    max_retries = 5;
  }
  if (initial_delay_ms <= 0) {
    initial_delay_ms = 100;
  }

  // Use device_path as name if device_name is not provided
  const char* display_name = device_name ? device_name : device_path;

  int fd = -1;
  for (int retry = 0; retry < max_retries; retry++) {
    fd = open(device_path, flags);
    if (fd >= 0) {
      return fd; // Success
    }

    // Only retry on temporary errors
    if (errno != EAGAIN && errno != EWOULDBLOCK) {
      // Not a temporary error, fail immediately
      break;
    }

    // Wait before retrying (exponential backoff)
    if (retry < max_retries - 1) {
      int delay = initial_delay_ms * (1 << retry);
      ROCXIO_LOG_INFO("%s busy, retrying in %d ms (attempt %d/%d)...\n",
                      display_name, delay, retry + 1, max_retries);
      usleep(delay * 1000);
    }
  }

  // All retries exhausted or non-retryable error
  ROCXIO_LOG_INFO("Failed to open %s after %d retries: %s\n", display_name,
                  max_retries, strerror(errno));
  return -1;
}

__host__ int exportRegVramBuf(void* vram_ptr, size_t size, uint32_t nvme_bdf,
                              const char* kernel_module_device,
                              uint64_t* phys_addr_out, bool is_emulated) {
  hsa_status_t status;
  hipDeviceptr_t aligned_ptr;
  const size_t host_page_size = sysconf(_SC_PAGESIZE);
  uint64_t dmabuf_offset = 0;
  size_t aligned_size;
  int dmabuf_fd = -1;
  int kmod_fd = -1;
  int ret = 0;

  if (!vram_ptr || !phys_addr_out || size == 0) {
    return -EINVAL;
  }

  // Round down to host page size for dmabuf alignment
  aligned_ptr = (hipDeviceptr_t)((uintptr_t)vram_ptr & ~(host_page_size - 1));
  dmabuf_offset = (uintptr_t)vram_ptr - (uintptr_t)aligned_ptr;
  aligned_size = (size + dmabuf_offset + host_page_size - 1) &
                 ~(host_page_size - 1);

  ROCXIO_LOG_INFO("  Aligning VRAM buffer: ptr=%p -> aligned=%p, "
                  "size=%zu -> %zu, offset=%llu\n",
                  vram_ptr, (void*)aligned_ptr, size, aligned_size,
                  (unsigned long long)dmabuf_offset);

  status = exportDmabuf((void*)aligned_ptr, aligned_size, &dmabuf_fd,
                        &dmabuf_offset);
  if (status != HSA_STATUS_SUCCESS) {
    ROCXIO_LOG_ERROR("exportDmabuf failed (status=%d)\n", status);
    ROCXIO_LOG_ERROR("  This requires:\n");
    ROCXIO_LOG_ERROR("  - ROCm 5.3+ with dmabuf support\n");
    ROCXIO_LOG_ERROR("  - Kernel CONFIG_DMABUF_MOVE_NOTIFY=y\n");
    ROCXIO_LOG_ERROR("  - Kernel CONFIG_PCI_P2PDMA=y\n");
    return -ENOTSUP;
  }

  ROCXIO_LOG_INFO("  ✅ Exported dmabuf: fd=%d, offset=0x%llx\n", dmabuf_fd,
                  (unsigned long long)dmabuf_offset);

  // Open kernel module device
  kmod_fd = open(kernel_module_device, O_RDWR);
  if (kmod_fd < 0) {
    ROCXIO_LOG_ERROR("Failed to open %s: %s\n", kernel_module_device,
                     strerror(errno));
    closeDmabuf(dmabuf_fd);
    return -errno;
  }

  // Register buffer with kernel module to get physical address
  struct rocm_xio_register_buffer_req req = {};
  req.dmabuf_fd = dmabuf_fd;
  req.virt_addr = reinterpret_cast<uint64_t>(vram_ptr);
  req.size = size;
  req.nvme_bdf = nvme_bdf;
  req.flags = is_emulated ? ROCM_XIO_FLAG_EMULATED : ROCM_XIO_FLAG_PASSTHROUGH;

  ret = ioctl(kmod_fd, ROCM_XIO_REGISTER_BUFFER, &req);
  if (ret < 0) {
    ROCXIO_LOG_ERROR("ROCM_XIO_REGISTER_BUFFER ioctl failed: %s\n",
                     strerror(errno));
    closeDmabuf(dmabuf_fd);
    close(kmod_fd);
    return -errno;
  }

  // Physical address includes the offset within the dmabuf
  *phys_addr_out = req.phys_addr + dmabuf_offset;

  ROCXIO_LOG_INFO("  ✅ Registered buffer: virt=0x%016llx, phys=0x%016llx, "
                  "size=%zu\n",
                  (unsigned long long)req.virt_addr,
                  (unsigned long long)*phys_addr_out, size);

  closeDmabuf(dmabuf_fd);
  close(kmod_fd);

  return 0;
}

__host__ __device__ void genPciMmioBridgeCmd(void* shadowBufferVirt,
                                             uint16_t targetBdf,
                                             uint8_t targetBar, uint32_t offset,
                                             uint64_t value, uint8_t command,
                                             uint8_t size) {
  volatile struct pci_mmio_bridge_ring_meta* meta =
    static_cast<volatile struct pci_mmio_bridge_ring_meta*>(shadowBufferVirt);
  uint32_t slot = meta->producer_idx % meta->queue_depth;
  volatile uint64_t* dst = reinterpret_cast<volatile uint64_t*>(
    static_cast<volatile uint8_t*>(shadowBufferVirt) +
    sizeof(struct pci_mmio_bridge_ring_meta) +
    (slot * sizeof(struct pci_mmio_bridge_command)));
  // Write the 24-byte pci_mmio_bridge_command as three 64-bit words.
  // On rocjitsu (GPU kernel as CPU thread) byte stores go through the WC
  // buffer and never flush to the memfd that QEMU polls.  64-bit aligned
  // stores (flat_store_b64) go through rocjitsu's GPU L1 cache but are
  // flushed to the memfd by s_wait_storecnt together with the producer_idx
  // store.  QEMU then sees valid data when it observes producer_idx.
  //
  // Word 0: target_bdf[15:0] | target_bar[23:16] | reserved[31:24] |
  // offset[63:32]
  uint64_t w0 = ((uint64_t)(uint16_t)targetBdf) | ((uint64_t)targetBar << 16u) |
                ((uint64_t)0u << 24u) | ((uint64_t)offset << 32u);
  // Word 1: value[63:0]
  uint64_t w1 = value;
  // Word 2: command[7:0] | size[15:8] | status[23:16] | reserved[31:24] |
  // slot[63:32]
  uint64_t w2 = ((uint64_t)command) | ((uint64_t)size << 8u) |
                ((uint64_t)PCI_MMIO_BRIDGE_STATUS_PENDING << 16u) |
                ((uint64_t)0u << 24u) | ((uint64_t)slot << 32u);
  dst[0] = w0;
  dst[1] = w1;
  dst[2] = w2;
#ifdef __HIP_DEVICE_COMPILE__
  __threadfence_system();
#else
  // On rocjitsu the kernel runs as a CPU thread. hipHostMalloc may back the
  // ring with write-combining (WC) pages; MFENCE does not drain WC buffers.
  // SFENCE drains the WC write buffer, then CLFLUSH pushes each dirty cache
  // line to the guest RAM memfd page that QEMU polls via address_space_read.
  __builtin_ia32_sfence();
  __builtin_ia32_clflush((const void*)(dst + 0));
  __builtin_ia32_clflush((const void*)(dst + 1));
  __builtin_ia32_clflush((const void*)(dst + 2));
  __builtin_ia32_sfence();
#endif
  meta->producer_idx = meta->producer_idx + 1;
}

// Allocate GPU-accessible buffer for DMA operations
__host__ hipError_t allocateGpuAccessibleBuffer(
  size_t size, unsigned memoryMode, uint32_t targetBdf, const char* devicePath,
  struct xioBufferInfo* bufferInfo) {
  if (!bufferInfo || size == 0) {
    return hipErrorInvalidValue;
  }

  // Initialize output structure
  bufferInfo->hostPtr = nullptr;
  bufferInfo->gpuPtr = nullptr;
  bufferInfo->dmaAddr = 0;
  bufferInfo->isDeviceMemory = false;
  bufferInfo->pagePhysAddrs = nullptr;
  bufferInfo->numPages = 0;

  bool dataBufferOnDevice = (memoryMode & XIO_MEM_MODE_DATA_DEVICE) != 0;

  // Detect emulated NVMe (rocjitsu/SPDK vfio-user) for the host buffer path.
  // Calling detectEmulatedNvme a second time (after the caller already called
  // it in createQueue) corrupts glibc's heap on some rocjitsu images -- the
  // std::string destructors in detectEmulatedNvme trip a free() on a block
  // that was overwritten between the two calls.  Read the VID directly from
  // sysfs instead to avoid the std::string allocations entirely.
  bool is_emulated_top = false;
  if (devicePath != nullptr && targetBdf != 0) {
    // Fast path: read vendor ID from sysfs without std::string heap allocs.
    // targetBdf encodes domain:bus:dev.fn the same way rocm-xio uses it.
    uint16_t domain = (targetBdf >> 16) & 0xFFFF;
    uint8_t bus = (targetBdf >> 8) & 0xFF;
    uint8_t dev = (targetBdf >> 3) & 0x1F;
    uint8_t fn = targetBdf & 0x7;
    char vendor_path[128];
    snprintf(vendor_path, sizeof(vendor_path),
             "/sys/bus/pci/devices/%04x:%02x:%02x.%x/vendor", domain, bus, dev,
             fn);
    int vfd = open(vendor_path, O_RDONLY);
    if (vfd >= 0) {
      char buf[16] = {};
      if (read(vfd, buf, sizeof(buf) - 1) > 0) {
        unsigned long vid = strtoul(buf, nullptr, 16);
        // SPDK vfio-user VID = 0x4e58; QEMU emulated NVMe VID = 0x1b36.
        is_emulated_top = (vid == 0x4e58u || vid == 0x1b36u);
      }
      close(vfd);
    }
  }

  if (dataBufferOnDevice) {
    // spdk-5co: UNCACHED VRAM. Plain hipMalloc (XIO_DEVICE_MEM_HIP) is coarse-
    // grained device memory: GPU stores may only become system-visible at
    // KERNEL COMPLETION. The GPU-initiated path rings the doorbell from WITHIN
    // the still- running kernel, so the NVMe P2PDMA reader sees only a partial
    // prefix of bulk writes (device-side analog of the host non-coherent bug).
    // Fine-grained HSA memory (XIO_DEVICE_MEM_FINE_GRAINED) fixes visibility
    // but is NOT dma-buf/P2P exportable here (hsa_amd_portable_export_dmabuf ->
    // status 4100). UNCACHED device memory (hipExtMallocWithFlags
    // hipDeviceMallocUncached) bypasses the GPU cache so writes are immediately
    // P2P-visible AND stays dma-buf-exportable. Verified: fixes bulk Store to
    // >=4 MiB. (A separate ~4 MiB P2P-mapping cap remains for >4 MiB transfers
    // -- distinct bug, clean power-of-2 boundary.)
    hsa_status_t s = allocDeviceMemory(size, &bufferInfo->hostPtr,
                                       "GPU accessible buffer",
                                       XIO_DEVICE_MEM_UNCACHED);
    if (s != HSA_STATUS_SUCCESS) {
      ROCXIO_LOG_ERROR("allocDeviceMemory failed\n");
      return hipErrorMemoryAllocation;
    }

    ROCXIO_LOG_INFO("  VRAM buffer virtual: %p\n", bufferInfo->hostPtr);
    ROCXIO_LOG_INFO("  Exporting as DMA-BUF...\n");

    // Export VRAM as dmabuf and register with kernel module
    // Use is_emulated_top (sysfs fast path) — calling detectEmulatedNvme here
    // again corrupts the heap on some rocjitsu images (double std::string
    // free).
    int ret = exportRegVramBuf(bufferInfo->hostPtr, size, targetBdf,
                               ROCM_XIO_DEVICE_PATH, &bufferInfo->dmaAddr,
                               is_emulated_top);
    if (ret < 0) {
      ROCXIO_LOG_ERROR("DMA-BUF export failed for device memory: %s\n",
                       strerror(-ret));
      ROCXIO_LOG_ERROR("  Device memory was requested but "
                       "dmabuf export is not available\n");
      freeDeviceMemory(bufferInfo->hostPtr, XIO_DEVICE_MEM_UNCACHED);
      bufferInfo->hostPtr = nullptr;
      return hipErrorInvalidValue;
    }

    ROCXIO_LOG_INFO("  Data buffer physical: 0x%016llx (VRAM)\n",
                    (unsigned long long)bufferInfo->dmaAddr);
    ROCXIO_LOG_INFO("  GPU writes directly to VRAM\n");
    ROCXIO_LOG_INFO("  NVMe DMAs from VRAM (P2P)\n");

    // Resolve the VRAM buffer's *per-page* P2PDMA addresses from its kept-alive
    // mapping. A large VRAM allocation may be physically non-contiguous;
    // without per-page addrs the PRP path assumes one contiguous run from
    // dmaAddr and mis-addresses every page past the first segment (NVMe then
    // DMAs to the wrong pages -> GPU faults). With per-page addrs the GPU emits
    // a chained PRP describing the true layout, which SPDK coalesces back into
    // runs. Falls back to contiguous addressing if the ioctl is unavailable.
    {
      constexpr size_t nvme_page = 4096;
      uint32_t nvme_np = (uint32_t)((size + nvme_page - 1) / nvme_page);
      uint64_t* pa = nullptr;
      hipError_t pa_err = hipHostMalloc((void**)&pa,
                                        (size_t)nvme_np * sizeof(uint64_t),
                                        hipHostMallocMapped);
      if (pa_err == hipSuccess && pa) {
        memset(pa, 0, (size_t)nvme_np * sizeof(uint64_t));
        int kfd = open(ROCM_XIO_DEVICE_PATH, O_RDWR);
        bool ok = false;
        if (kfd >= 0) {
          struct rocm_xio_get_buffer_pages_req preq = {};
          preq.virt_addr = (uint64_t)(uintptr_t)bufferInfo->hostPtr;
          preq.page_addrs = (uint64_t)(uintptr_t)pa;
          preq.page_size = (uint32_t)nvme_page;
          preq.max_pages = nvme_np;
          if (ioctl(kfd, ROCM_XIO_GET_BUFFER_PAGES, &preq) == 0 &&
              preq.num_pages == nvme_np) {
            ok = true;
            ROCXIO_LOG_INFO("  Resolved %u per-page VRAM P2PDMA addrs\n",
                            nvme_np);
          }
          close(kfd);
        }
        if (ok) {
          bufferInfo->pagePhysAddrs = pa;
          bufferInfo->numPages = nvme_np;
        } else {
          ROCXIO_LOG_WARN("  per-page VRAM resolve unavailable; falling back "
                          "to contiguous addressing from base\n");
          (void)hipHostFree(pa);
        }
      }
    }

    // Device memory - GPU pointer is same as host pointer
    bufferInfo->gpuPtr = bufferInfo->hostPtr;
    bufferInfo->isDeviceMemory = true;
  } else {
    // spdk-5co: COHERENT (fine-grained) host memory. Plain XIO_HOST_MEM_MAPPED
    // (hipHostMallocMapped, no Coherent flag) is non-coherent/coarse-grained,
    // so GPU writes are not reliably visible to the host controller's DMA ->
    // bulk Store content lands as a partial prefix. Fine-grained coherence
    // makes GPU writes globally visible.
    //
    // Exception for rocjitsu (wall clock = 0 KHz): both hipHostMallocMapped
    // and hipHostMallocCoherent use HMM-backed memory whose pages do not
    // appear in /proc/self/pagemap, so getPhysAddr() cannot return the correct
    // GPA.  On rocjitsu the GPU kernel runs as host CPU code, so plain malloc
    // IS accessible and its pagemap GPA IS where the CPU writes land.
    bool rocjitsu_plain = is_emulated_top;

    if (rocjitsu_plain) {
      hipError_t perr = allocHostMemory(size, &bufferInfo->hostPtr,
                                        "GPU accessible buffer (rocjitsu)",
                                        XIO_HOST_MEM_PLAIN);
      if (perr != hipSuccess || !bufferInfo->hostPtr)
        return perr ? perr : hipErrorMemoryAllocation;
      // Touch all pages to fault them in before pagemap lookup.
      memset(bufferInfo->hostPtr, 0, size);
      /* Ensure the buffer is GPU-accessible via hipHostGetDevicePointer.
       * hipHostMalloc(hipHostMallocMapped) is already HIP-registered; if
       * hipHostRegister returns hipErrorAlreadyMapped, that is expected and
       * harmless — hipHostGetDevicePointer still works. */
      hipError_t reg_err = hipHostRegister(bufferInfo->hostPtr, size,
                                           hipHostRegisterMapped);
      if (reg_err != hipSuccess && reg_err != hipErrorAlreadyMapped) {
        ROCXIO_LOG_WARN("hipHostRegister for GPU buffer failed: %s\n",
                        hipGetErrorString(reg_err));
      }
      /* Clear the stale hipErrorAlreadyMapped so it doesn't pollute the HIP
       * error state before kernel launch. */
      (void)hipGetLastError();
      void* gpu_va = nullptr;
      if (hipHostGetDevicePointer(&gpu_va, bufferInfo->hostPtr, 0) ==
            hipSuccess &&
          gpu_va)
        bufferInfo->gpuPtr = gpu_va;
      else
        bufferInfo->gpuPtr = bufferInfo->hostPtr;
      bufferInfo->dmaAddr = getPhysAddr(bufferInfo->hostPtr);
      if (!bufferInfo->dmaAddr)
        bufferInfo->dmaAddr = reinterpret_cast<uint64_t>(bufferInfo->hostPtr);
      ROCXIO_LOG_INFO(
        "  Data buffer (rocjitsu plain): virt=%p gpu=%p phys=0x%016llx\n",
        bufferInfo->hostPtr, bufferInfo->gpuPtr,
        (unsigned long long)bufferInfo->dmaAddr);
    } else {
      hipError_t buf_err = allocHostMemory(size, &bufferInfo->hostPtr,
                                           "GPU accessible buffer host",
                                           XIO_HOST_MEM_MAPPED |
                                             XIO_HOST_MEM_COHERENT);
      if (buf_err != hipSuccess)
        return buf_err;

      bufferInfo->dmaAddr = getPhysAddr(bufferInfo->hostPtr);
      if (!bufferInfo->dmaAddr) {
        ROCXIO_LOG_ERROR("Failed to get buffer physical address\n");
        (void)hipHostFree(bufferInfo->hostPtr);
        bufferInfo->hostPtr = nullptr;
        return hipErrorInvalidValue;
      }
    }

    // Per-page physical address resolution (works for both plain malloc and
    // hipHostMallocCoherent when pages appear in pagemap).
    {
      constexpr size_t nvme_page = 4096;
      long ps = sysconf(_SC_PAGESIZE);
      size_t sys_page = (ps > 0) ? (size_t)ps : 4096;
      uint32_t sys_np = (uint32_t)((size + sys_page - 1) / sys_page);
      uint32_t nvme_np = (uint32_t)((size + nvme_page - 1) / nvme_page);
      size_t pa_bytes = nvme_np * sizeof(uint64_t);
      // The GPU kernel reads this array, so it has to be memory the GPU can
      // reach. It is never a DMA target: its own physical address is unused.
      uint64_t* pa = nullptr;
      if (hipHostMalloc(reinterpret_cast<void**>(&pa), pa_bytes,
                        hipHostMallocMapped) != hipSuccess)
        pa = nullptr;
      if (pa) {
        memset(pa, 0, pa_bytes);
        uint64_t* sys_addrs = (uint64_t*)malloc((size_t)sys_np *
                                                sizeof(uint64_t));
        int ret = sys_addrs ? getPagePhysAddrs(bufferInfo->hostPtr, size,
                                               sys_addrs, sys_np)
                            : -ENOMEM;
        if (ret < 0) {
          ROCXIO_LOG_WARN("Failed to resolve per-page phys addrs: %s\n",
                          strerror(-ret));
          (void)hipHostFree(pa);
        } else {
          uint32_t ratio = (uint32_t)(sys_page / nvme_page);
          for (uint32_t s = 0; s < sys_np; s++) {
            for (uint32_t sub = 0; sub < ratio; sub++) {
              uint32_t idx = s * ratio + sub;
              if (idx >= nvme_np)
                break;
              pa[idx] = sys_addrs[s] + sub * nvme_page;
            }
          }
          bufferInfo->pagePhysAddrs = pa;
          bufferInfo->numPages = nvme_np;
          ROCXIO_LOG_INFO("  Resolved %u NVMe-page phys addrs for "
                          "host buffer\n",
                          nvme_np);
        }
        free(sys_addrs);
      }
    }

    ROCXIO_LOG_INFO("  Data buffer virtual:  %p\n", bufferInfo->hostPtr);
    ROCXIO_LOG_INFO("  Data buffer physical: 0x%016llx\n",
                    (unsigned long long)bufferInfo->dmaAddr);
    ROCXIO_LOG_INFO("  GPU can write directly to this buffer\n");
    ROCXIO_LOG_INFO("  NVMe can DMA from this buffer\n");

    // GPU pointer: already set for rocjitsu plain path.
    if (!rocjitsu_plain) {
      hipPointerAttribute_t attr;
      hipError_t attr_err = hipPointerGetAttributes(&attr, bufferInfo->hostPtr);
      if (attr_err != hipSuccess) {
        ROCXIO_LOG_WARN("Buffer may not be GPU-accessible: %s\n",
                        hipGetErrorString(attr_err));
        bufferInfo->gpuPtr = bufferInfo->hostPtr;
      } else {
        void* gpu_ptr = nullptr;
        hipError_t gpu_ptr_err = hipHostGetDevicePointer(&gpu_ptr,
                                                         bufferInfo->hostPtr,
                                                         0);
        if (gpu_ptr_err == hipSuccess && gpu_ptr != nullptr) {
          bufferInfo->gpuPtr = gpu_ptr;
          ROCXIO_LOG_INFO("Buffer GPU pointer: %p (host: %p)\n",
                          bufferInfo->gpuPtr, bufferInfo->hostPtr);
        } else {
          bufferInfo->gpuPtr = bufferInfo->hostPtr;
        }
      }
    }
    bufferInfo->isDeviceMemory = false;
  }

  ROCXIO_LOG_INFO("Buffer allocated: virt=%p, gpu=%p, phys=0x%llx, size=%zu\n",
                  bufferInfo->hostPtr, bufferInfo->gpuPtr,
                  (unsigned long long)bufferInfo->dmaAddr, size);

  return hipSuccess;
}

// Free GPU-accessible buffer allocated with allocateGpuAccessibleBuffer
__host__ void freeGpuAccessibleBuffer(struct xioBufferInfo* bufferInfo) {
  if (!bufferInfo || !bufferInfo->hostPtr) {
    return;
  }

  if (bufferInfo->isDeviceMemory) {
    freeDeviceMemory(bufferInfo->hostPtr, XIO_DEVICE_MEM_UNCACHED);
  } else {
    /* Use hipPointerGetAttributes to determine the correct free function.
     * Calling free() on a hipHostMalloc pointer crashes jemalloc, and
     * calling hipHostFree() on a posix_memalign pointer crashes jemalloc
     * too.  Check ownership first. */
    hipPointerAttribute_t attr = {};
    hipError_t attr_err = hipPointerGetAttributes(&attr, bufferInfo->hostPtr);
    if (attr_err == hipSuccess && attr.type == hipMemoryTypeHost &&
        attr.hostPointer == bufferInfo->hostPtr) {
      (void)hipHostFree(bufferInfo->hostPtr);
    } else {
      free(bufferInfo->hostPtr);
    }
  }

  if (bufferInfo->pagePhysAddrs) {
    hipPointerAttribute_t pa_attr = {};
    hipError_t pa_err = hipPointerGetAttributes(&pa_attr,
                                                bufferInfo->pagePhysAddrs);
    if (pa_err == hipSuccess && pa_attr.type == hipMemoryTypeHost &&
        pa_attr.hostPointer == bufferInfo->pagePhysAddrs) {
      (void)hipHostFree(bufferInfo->pagePhysAddrs);
    } else {
      free(bufferInfo->pagePhysAddrs);
    }
  }

  bufferInfo->hostPtr = nullptr;
  bufferInfo->gpuPtr = nullptr;
  bufferInfo->dmaAddr = 0;
  bufferInfo->isDeviceMemory = false;
  bufferInfo->pagePhysAddrs = nullptr;
  bufferInfo->numPages = 0;
}

__host__ bool validateGpuPointer(void* ptr, const char* name,
                                 bool disableOnFailure) {
  if (ptr == nullptr) {
    return true; // nullptr is considered valid (optional pointer)
  }

  hipPointerAttribute_t attr;
  hipError_t attr_err = hipPointerGetAttributes(&attr, ptr);
  if (attr_err != hipSuccess) {
    if (disableOnFailure) {
      ROCXIO_LOG_ERROR("Failed to get %s pointer attributes: %s (code: %d)\n",
                       name, hipGetErrorString(attr_err), attr_err);
      ROCXIO_LOG_ERROR("%s may not be GPU-accessible\n", name);
      return false;
    } else {
      // On rocjitsu the shadow buffer is deliberately unregistered after
      // hipHostGetDevicePointer returns a GPU VA != CPU VA.  The kernel runs
      // as CPU code and can access any valid CPU VA directly without needing
      // a HIP registration entry.  Treat an unregistered pointer as valid
      // when disableOnFailure=false (non-critical validation path).
      ROCXIO_LOG_WARN("Failed to get %s pointer attributes: %s (code: %d) "
                      "— treating as CPU-accessible (rocjitsu path)\n",
                      name, hipGetErrorString(attr_err), attr_err);
      return true;
    }
  }

  ROCXIO_LOG_INFO("%s GPU accessibility verified: type=%d, device=%d\n", name,
                  attr.type, attr.device);
  return true;
}

void enablePeerAccess(int deviceId, int peerDeviceId) {
  int canAccess;
  HIP_CHECK(hipDeviceCanAccessPeer(&canAccess, deviceId, peerDeviceId));
  if (!canAccess) {
    std::cerr << "Unable to enable peer access from GPU devices " << deviceId
              << " to " << peerDeviceId << std::endl;
    return;
  }

  HIP_CHECK(hipSetDevice(deviceId));
  hipError_t error = hipDeviceEnablePeerAccess(peerDeviceId, 0);
  if (error != hipSuccess && error != hipErrorPeerAccessAlreadyEnabled) {
    std::cerr << "Unable to enable peer to peer access from " << deviceId
              << " to " << peerDeviceId << " (" << hipGetErrorString(error)
              << ")" << std::endl;
  }
}

} // namespace xio
