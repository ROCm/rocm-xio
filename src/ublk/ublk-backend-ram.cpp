/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * RAM-disk backend for xio-ublk. It needs no GPU or NVMe hardware, so
 * it exercises the ublk frontend on any host that has ublk_drv.
 */

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <deque>
#include <utility>
#include <vector>

#include <sys/mman.h>

#include "ublk-backend.h"

namespace xio::ublk {

namespace {

constexpr uint32_t kRamLbaSize = 512;

struct RamStore {
  uint8_t* data = nullptr;
  uint64_t bytes = 0;

  ~RamStore() {
    if (data)
      munmap(data, bytes);
  }
};

class RamQueueBackend final : public QueueBackend {
public:
  explicit RamQueueBackend(std::shared_ptr<RamStore> store)
    : store_(std::move(store)) {
  }

  int setup(unsigned, unsigned depth, size_t maxIoBytes) override {
    maxIo_ = maxIoBytes;
    buffers_.assign(static_cast<size_t>(depth) * maxIoBytes, 0);
    return 0;
  }

  Geometry geometry() const override {
    return {store_->bytes, kRamLbaSize};
  }

  void* buffer(unsigned tag) override {
    return buffers_.data() + static_cast<size_t>(tag) * maxIo_;
  }

  int submit(unsigned tag, bool isWrite, uint64_t offset,
             uint32_t length) override {
    int result = static_cast<int>(length);
    if (length > maxIo_ || offset > store_->bytes ||
        length > store_->bytes - offset)
      result = -EIO;
    else if (isWrite)
      memcpy(store_->data + offset, buffer(tag), length);
    else
      memcpy(buffer(tag), store_->data + offset, length);
    done_.emplace_back(tag, result);
    return 0;
  }

  int reap(unsigned* tag, int* result) override {
    if (done_.empty())
      return 0;
    *tag = done_.front().first;
    *result = done_.front().second;
    done_.pop_front();
    return 1;
  }

  void teardown() override {
  }

private:
  std::shared_ptr<RamStore> store_;
  std::vector<uint8_t> buffers_;
  std::deque<std::pair<unsigned, int>> done_;
  size_t maxIo_ = 0;
};

class RamBackendFactory final : public BackendFactory {
public:
  explicit RamBackendFactory(std::shared_ptr<RamStore> store)
    : store_(std::move(store)) {
  }

  std::unique_ptr<QueueBackend> create() override {
    return std::make_unique<RamQueueBackend>(store_);
  }

private:
  std::shared_ptr<RamStore> store_;
};

} // anonymous namespace

std::unique_ptr<BackendFactory> makeRamBackendFactory(const BackendOptions& o) {
  uint64_t bytes = o.ramBytes & ~static_cast<uint64_t>(kRamLbaSize - 1);
  if (!bytes) {
    fprintf(stderr, "xio-ublk: ram backend needs a non-zero size\n");
    return nullptr;
  }
  void* p = mmap(nullptr, bytes, PROT_READ | PROT_WRITE,
                 MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (p == MAP_FAILED) {
    fprintf(stderr, "xio-ublk: ram backend mmap(%llu): %s\n",
            static_cast<unsigned long long>(bytes), strerror(errno));
    return nullptr;
  }
  auto store = std::make_shared<RamStore>();
  store->data = static_cast<uint8_t*>(p);
  store->bytes = bytes;
  return std::make_unique<RamBackendFactory>(std::move(store));
}

} // namespace xio::ublk
