/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Client side of the xio-spdk-tgt management API. It has no SPDK or HIP
 * dependency: it speaks JSON-RPC to the target's Unix socket.
 */

#ifndef XIO_SPDK_CLIENT_H
#define XIO_SPDK_CLIENT_H

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace xio::spdk {

/** Hugepage-backed memory shared with the target and mapped for DMA. */
struct Memory {
  int fd = -1;
  uint8_t* addr = nullptr;
  size_t size = 0;
  uint32_t memId = 0;
  uint64_t chunkSize = 0;
  std::vector<uint64_t> iovas; /* one per chunkSize bytes */

  /** Address the NVMe controller must use for the byte at @p offset. */
  uint64_t iova(size_t offset) const {
    return iovas[offset / chunkSize] + offset % chunkSize;
  }
};

/** An NVMe I/O queue pair owned by this process. */
struct Queue {
  uint32_t queueId = 0;    /* handle for freeQueue() */
  uint16_t qid = 0;        /* NVMe queue ID */
  uint32_t qsize = 0;      /* entries in the SQ and in the CQ */
  std::string traddr;      /* PCI address of the controller */
  uint32_t sqDoorbell = 0; /* BAR0 offset of the SQ tail doorbell */
  uint32_t cqDoorbell = 0; /* BAR0 offset of the CQ head doorbell */
  uint32_t nsid = 0;
  uint32_t lbaSize = 0;
  uint64_t numLbas = 0;
  uint32_t maxXferSize = 0;
};

class Client {
public:
  explicit Client(std::string socketPath) : socketPath_(std::move(socketPath)) {
  }

  /** Text of the most recent failure, for error messages. */
  const std::string& lastError() const {
    return lastError_;
  }

  /**
   * Allocate @p size bytes (rounded up to 2 MiB hugepages), zero them
   * and register them with the target.
   * @return 0 or a negative errno.
   */
  int registerMemory(size_t size, Memory* mem);
  void unregisterMemory(Memory* mem);

  /**
   * Have the target create an NVMe queue pair whose rings live at the
   * given offsets inside @p mem. Each ring must be 4 KiB aligned and lie
   * within one 2 MiB chunk.
   */
  int allocQueue(const std::string& bdev, const Memory& mem, size_t sqOffset,
                 size_t cqOffset, uint32_t qsize, Queue* queue);
  void freeQueue(Queue* queue);

private:
  int call(const std::string& method, const std::string& params,
           std::string* response);

  std::string socketPath_;
  std::string lastError_;
};

/**
 * Map the first @p length bytes of the controller's BAR0, which holds
 * the doorbell registers.
 * @return The mapping, or nullptr with errno set.
 */
void* mapBar0(const std::string& traddr, size_t length);

} // namespace xio::spdk

#endif // XIO_SPDK_CLIENT_H
