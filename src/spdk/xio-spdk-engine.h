/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

#ifndef XIO_SPDK_ENGINE_H
#define XIO_SPDK_ENGINE_H

#include <cstddef>
#include <cstdint>
#include <memory>

#include "xio-spdk-client.h"

namespace xio::spdk {

constexpr size_t kNvmePage = 4096;

/**
 * Where everything lives inside the registered memory. Slot @c s owns
 * one PRP list page at prpOffset + s * kNvmePage, already filled with
 * the addresses of the second and later pages of its data buffer, and
 * slotBytes of data at dataOffset + s * slotBytes.
 */
struct Layout {
  const Memory* mem = nullptr;
  const Queue* queue = nullptr;
  size_t sqOffset = 0;
  size_t cqOffset = 0;
  size_t prpOffset = 0;
  size_t dataOffset = 0;
  uint32_t depth = 0;     /* number of slots; a power of two */
  uint32_t slotBytes = 0; /* multiple of kNvmePage */
};

/**
 * Drives one NVMe queue pair: builds SQEs, rings the doorbells and
 * detects completions. All calls come from a single thread.
 */
class Engine {
public:
  virtual ~Engine() = default;

  /** @return 0 or a negative errno. */
  virtual int start(const Layout& layout) = 0;

  /**
   * Issue a read or write of @p blocks LBAs using the slot's buffer.
   * @return 0, or -EAGAIN when the engine cannot take more work yet.
   */
  virtual int submit(uint32_t slot, uint64_t lba, uint32_t blocks,
                     bool isWrite) = 0;

  /**
   * Collect one completion.
   * @param status NVMe status field without the phase bit; 0 is success.
   * @return 1 when a completion was returned, 0 when none is ready.
   */
  virtual int reap(uint32_t* slot, uint16_t* status) = 0;

  virtual void stop() = 0;
};

/** The calling thread drives the queue from the CPU. */
std::unique_ptr<Engine> makeCpuEngine();

/** A persistent GPU kernel drives the queue. */
std::unique_ptr<Engine> makeGpuEngine(int gpuId);

} // namespace xio::spdk

#endif // XIO_SPDK_ENGINE_H
