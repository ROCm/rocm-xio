/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * GPU helpers for the micro tests: the environment probes, and buffers by
 * placement, so a case can run the same check over every kind of memory a
 * rocm-xio queue or data buffer can live in.
 */
#pragma once

#include <cstdlib>
#include <cstring>
#include <initializer_list>
#include <string>

#include <hip/hip_runtime.h>

#include <unistd.h>

#include "xmt.h"

namespace xmt {

/** Where a buffer lives. */
enum class Place {
  kRegistered, /**< posix_memalign, then hipHostRegister. */
  kPinned,     /**< hipHostMalloc. */
  kDevice,     /**< hipMalloc; the CPU reaches it with hipMemcpy only. */
};

inline const char* place_name(Place p) {
  switch (p) {
    case Place::kRegistered:
      return "registered";
    case Place::kPinned:
      return "pinned";
    default:
      return "device";
  }
}

constexpr Place kAllPlaces[] = {Place::kRegistered, Place::kPinned,
                                Place::kDevice};
/** The placements a CPU thread can read and write while a kernel runs. */
constexpr Place kSharedPlaces[] = {Place::kRegistered, Place::kPinned};

/**
 * A buffer the GPU can reach, and the CPU too unless it is kDevice.
 *
 * It owns its memory and gives it back when it goes out of scope, so a
 * case that returns early leaves nothing behind for the cases after it.
 * The one time that is wrong is when a kernel may still be running: see
 * leak().
 */
struct Buf {
  void* cpu = nullptr;
  void* gpu = nullptr;
  size_t size = 0;
  Place place = Place::kRegistered;
  hipError_t err = hipSuccess;
  /** hipHostRegister succeeded, whether or not a GPU pointer followed. */
  bool registered = false;

  Buf() = default;
  Buf(const Buf&) = delete;
  Buf& operator=(const Buf&) = delete;
  Buf(Buf&& o) noexcept {
    take(o);
  }
  Buf& operator=(Buf&& o) noexcept {
    if (this != &o) {
      release();
      take(o);
    }
    return *this;
  }
  ~Buf() {
    release();
  }

  bool ok() const {
    return gpu != nullptr;
  }

  /**
   * @param place     Where the buffer lives.
   * @param size      Bytes.
   * @param portable  kRegistered and kPinned: every device may reach it,
   *                  not just the one current here. For a buffer a kernel
   *                  of either GPU is given, which the device pointer
   *                  of one device is not in general.
   */
  static Buf make(Place place, size_t size, bool portable = false) {
    Buf b;
    b.place = place;
    b.size = size;
    switch (place) {
      case Place::kRegistered: {
        if (posix_memalign(&b.cpu, 4096, size) != 0) {
          b.cpu = nullptr;
          b.err = hipErrorOutOfMemory;
          return b;
        }
        memset(b.cpu, 0, size);
        b.err = hipHostRegister(b.cpu, size,
                                portable ? hipHostRegisterPortable |
                                             hipHostRegisterMapped
                                         : hipHostRegisterDefault);
        b.registered = b.err == hipSuccess;
        if (b.registered)
          b.err = hipHostGetDevicePointer(&b.gpu, b.cpu, 0);
        if (b.err != hipSuccess)
          b.gpu = nullptr;
        break;
      }
      case Place::kPinned:
        b.err = hipHostMalloc(&b.cpu, size,
                              portable ? hipHostMallocPortable
                                       : hipHostMallocDefault);
        if (b.err == hipSuccess) {
          memset(b.cpu, 0, size);
          b.gpu = b.cpu;
        } else {
          b.cpu = nullptr;
        }
        break;
      case Place::kDevice:
        b.err = hipMalloc(&b.gpu, size);
        if (b.err != hipSuccess) {
          b.gpu = nullptr;
          break;
        }
        b.err = hipMemset(b.gpu, 0, size);
        if (b.err != hipSuccess)
          b.release();
        break;
    }
    return b;
  }

  /** Copy from host memory into the buffer. */
  hipError_t put(const void* src, size_t n, size_t off = 0) {
    if (place == Place::kDevice)
      return hipMemcpy((char*)gpu + off, src, n, hipMemcpyHostToDevice);
    memcpy((char*)cpu + off, src, n);
    return hipSuccess;
  }

  /** Copy from the buffer into host memory. */
  hipError_t get(void* dst, size_t n, size_t off = 0) const {
    if (place == Place::kDevice)
      return hipMemcpy(dst, (const char*)gpu + off, n, hipMemcpyDeviceToHost);
    memcpy(dst, (const char*)cpu + off, n);
    return hipSuccess;
  }

  /** Give the memory back now; err keeps what make() reported. */
  void release() {
    switch (place) {
      case Place::kRegistered:
        if (registered)
          (void)hipHostUnregister(cpu);
        free(cpu);
        break;
      case Place::kPinned:
        if (cpu)
          (void)hipHostFree(cpu);
        break;
      case Place::kDevice:
        if (gpu)
          (void)hipFree(gpu);
        break;
    }
    forget();
  }

  /**
   * Keep the memory for the life of the process. For a buffer a kernel
   * may still be using: one that did not come through the gate, or one
   * hipDeviceSynchronize could not wait for. Freeing it would let the
   * kernel store into memory that has a new owner.
   */
  void leak() {
    forget();
  }

private:
  void forget() {
    cpu = gpu = nullptr;
    registered = false;
  }
  void take(Buf& o) {
    cpu = o.cpu;
    gpu = o.gpu;
    size = o.size;
    place = o.place;
    err = o.err;
    registered = o.registered;
    o.forget();
  }
};

namespace detail {

/** When the last wait for the GPU returned; xmt::Gate keeps clear of it. */
inline double& last_wait_ms() {
  static double t = 0;
  return t;
}

} // namespace detail

/**
 * Wait for every kernel launched so far.
 *
 * When the wait fails a kernel may still be running, so the buffers it
 * was given are leaked rather than freed under it, and the failure says
 * so.
 * @return false when the wait failed; the case should return.
 */
inline bool synced(Ctx& ctx, const char* file, int line,
                   std::initializer_list<Buf*> live) {
  hipError_t e = hipDeviceSynchronize();
  detail::last_wait_ms() = detail::now_ms();
  if (e == hipSuccess)
    return true;
  for (Buf* b : live)
    b->leak();
  ctx.fail(file, line,
           "hipDeviceSynchronize: %s; leaked %zu buffers a kernel may still "
           "be using",
           hipGetErrorString(e), live.size());
  return false;
}

/** Register the probes for kGpu, kGpu2, kKfd and kKmod. */
inline void register_gpu_probes() {
  probe(kGpu, [] {
    int n = 0;
    hipError_t e = hipGetDeviceCount(&n);
    if (e != hipSuccess)
      return std::string("hipGetDeviceCount: ") + hipGetErrorString(e);
    return n > 0 ? std::string() : std::string("no HIP device");
  });
  probe(kGpu2, [] {
    int n = 0;
    hipError_t e = hipGetDeviceCount(&n);
    if (e != hipSuccess)
      return std::string("hipGetDeviceCount: ") + hipGetErrorString(e);
    return n >= 2 ? std::string()
                  : "fewer than two HIP devices: " + std::to_string(n);
  });
  probe(kKfd, [] {
    const char* tier = getenv("XMT_TIER");
    if (tier && strcmp(tier, "vm") == 0 && access("/dev/kfd", F_OK) == 0)
      return std::string();
    return std::string("not a VM with a KFD device");
  });
  probe(kKmod, [] {
    return access("/dev/rocm-xio", R_OK | W_OK) == 0
             ? std::string()
             : std::string("/dev/rocm-xio is not there");
  });
}

/**
 * Check a HIP call inside a case; returns from the case on failure. Not
 * for hipDeviceSynchronize: use XMT_SYNC, which knows what a failed wait
 * means for the buffers.
 */
#define XMT_HIP(ctx, call)                                                     \
  do {                                                                         \
    hipError_t xmt_e = (call);                                                 \
    if (xmt_e != hipSuccess) {                                                 \
      (ctx).fail(__FILE__, __LINE__, "%s: %s", #call,                          \
                 hipGetErrorString(xmt_e));                                    \
      return;                                                                  \
    }                                                                          \
  } while (0)

/**
 * hipDeviceSynchronize inside a case, naming the buffers (Buf*) the
 * kernels were given; returns from the case on failure, with those leaked.
 */
#define XMT_SYNC(ctx, ...)                                                     \
  do {                                                                         \
    if (!xmt::synced((ctx), __FILE__, __LINE__, {__VA_ARGS__}))                \
      return;                                                                  \
  } while (0)

} // namespace xmt
