/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * The SDMA endpoint: a queue made through KFD, packets put on its ring, and
 * an SDMA engine of the emulated GPU running them.
 *
 *   queue            the queue is made and has a handle
 *   host             the CPU puts the packets and rings the doorbell: the
 *                    host handle of sdma-ep, and several host queues
 *                    (channels) for one pair
 *   dev              a GPU kernel puts the packets with the helpers of
 *                    sdma_device.hpp (ReserveQueueSpace, placePacket,
 *                    submitPacket) and the host rings the doorbell
 *   kernel-doorbell  a GPU kernel rings the doorbell itself, which is how
 *                    sdma-ep is used; see below
 *   reserve          a GPU kernel puts packets on a ring with no engine
 *                    behind it, and the host reads back what was reserved,
 *                    committed and placed
 *
 * A kernel's store to the doorbell of its own GPU never retires on the
 * emulated GPU: the kernel hangs in that store, after the packets are on the
 * ring and the write pointer is updated, and the emulator logs nothing. So a
 * kernel that submits as sdma-ep is used hangs, and known-issues.txt lists
 * that case. The dev cases run the same device code on a copy of the queue
 * handle whose doorbell is a word of host memory, and ring the real doorbell
 * from the host once the kernel is done: all of a submission but that store.
 *
 * A queue is made through KFD, so these cases need a VM (kKfd) and the local
 * tier skips them, all but the reserve cases, whose ring is plain device
 * memory. The sources of sdma-ep are compiled into this binary; see
 * BUILD_SCRIPT in xio-micro.
 */

#include <vector>

#include <hip/hip_ext.h>
#include <hip/hip_runtime.h>

#include "sdma-ep.h"
#include "sdma-host-queue.h"
#include "sdma_device.hpp"
#include "xio.h"
#include "xmt-gpu.h"

namespace {

using xio::sdma_ep::SdmaQueueHandle;

const unsigned kNeeds = xmt::kGpu | xmt::kKfd;

/** Lanes in a wave of the GPU. */
uint32_t wave_size() {
  static int n = 0;
  if (!n) {
    if (hipDeviceGetAttribute(&n, hipDeviceAttributeWarpSize, 0) != hipSuccess)
      n = 32;
  }
  return (uint32_t)n;
}

/** The byte i of the pattern a case copies. */
inline uint8_t pattern_byte(size_t i, uint32_t seed) {
  return (uint8_t)(((i * 31u + 7u) ^ (i >> 8) ^ seed) & 0xffu);
}

std::vector<uint8_t> pattern(size_t size, uint32_t seed) {
  std::vector<uint8_t> v(size);
  for (size_t i = 0; i < size; i++)
    v[i] = pattern_byte(i, seed);
  return v;
}

/** Memory for a scope, from the allocators sdma-ep itself uses. */
struct DevAlloc {
  void* ptr = nullptr;
  unsigned flags = 0;
  hsa_status_t status = HSA_STATUS_ERROR;

  DevAlloc(size_t bytes, unsigned f) : flags(f) {
    status = xio::allocDeviceMemory(bytes, &ptr, "xmt-sdma", f);
  }
  DevAlloc(const DevAlloc&) = delete;
  DevAlloc& operator=(const DevAlloc&) = delete;
  ~DevAlloc() {
    if (ptr)
      xio::freeDeviceMemory(ptr, flags);
  }
  bool ok() const {
    return status == HSA_STATUS_SUCCESS && ptr;
  }
};

struct HostAlloc {
  void* ptr = nullptr;
  hipError_t err = hipErrorUnknown;

  explicit HostAlloc(size_t bytes) {
    err = xio::allocHostMemory(bytes, &ptr, "xmt-sdma host",
                               XIO_HOST_MEM_DEFAULT);
    if (ptr)
      memset(ptr, 0, bytes);
  }
  HostAlloc(const HostAlloc&) = delete;
  HostAlloc& operator=(const HostAlloc&) = delete;
  ~HostAlloc() {
    if (ptr)
      xio::freeHostMemory(ptr, XIO_HOST_MEM_DEFAULT);
  }
  bool ok() const {
    return err == hipSuccess && ptr;
  }
};

/** Where a buffer lives. */
enum Where { kDevice, kHost };

const char* where_name(Where w) {
  return w == kDevice ? "dev" : "host";
}

/** A buffer in either place, read and written from the host. */
struct Buf {
  size_t size;
  DevAlloc* dev = nullptr;
  HostAlloc* host = nullptr;

  /** A signal word the engine writes is uncached device memory. */
  Buf(Where w, size_t bytes, bool uncached = false) : size(bytes) {
    if (w == kDevice)
      dev = new DevAlloc(bytes, uncached ? XIO_DEVICE_MEM_UNCACHED
                                         : XIO_DEVICE_MEM_HIP);
    else
      host = new HostAlloc(bytes);
  }
  Buf(const Buf&) = delete;
  Buf& operator=(const Buf&) = delete;
  ~Buf() {
    delete dev;
    delete host;
  }
  bool ok() const {
    return dev ? dev->ok() : host->ok();
  }
  void* ptr() const {
    return dev ? dev->ptr : host->ptr;
  }
  hipError_t put(const void* data, size_t n) {
    if (dev)
      return hipMemcpy(dev->ptr, data, n, hipMemcpyHostToDevice);
    memcpy(host->ptr, data, n);
    return hipSuccess;
  }
  hipError_t get(void* data, size_t n) const {
    if (dev)
      return hipMemcpy(data, dev->ptr, n, hipMemcpyDeviceToHost);
    memcpy(data, host->ptr, n);
    return hipSuccess;
  }
  hipError_t clear() {
    std::vector<uint8_t> zeros(size, 0);
    return put(zeros.data(), size);
  }
};

/** The queue of GPU 0 to itself, made once: an endpoint keeps its queues for
 *  the life of the process. */
struct Queue {
  bool ready = false;
  std::string why;
  xio::sdma_ep::SdmaQueueInfo info = {};

  static Queue& get() {
    static Queue q;
    if (!q.ready && q.why.empty()) {
      if (xio::sdma_ep::initEndpoint() != 0) {
        q.why = "sdma_ep::initEndpoint failed";
      } else if (xio::sdma_ep::createQueue(0, 0, &q.info) != 0) {
        q.why = "sdma_ep::createQueue(0, 0) failed";
      } else if (!q.info.deviceHandle) {
        q.why = "createQueue made no device handle";
      } else {
        q.ready = true;
      }
    }
    return q;
  }
};

/** A copy of the queue's device handle whose doorbell is a word of host
 *  memory. A kernel that submits through it does all that a submission does
 *  but the store to the real doorbell; ring() makes that store, from the
 *  host, with the value the kernel stored last. */
struct ShadowHandle {
  HostAlloc shadow;
  DevAlloc copy;
  uint64_t* real_doorbell = nullptr;
  uint64_t rung = 0;
  bool ok = false;

  explicit ShadowHandle(Queue& q)
    : shadow(sizeof(uint64_t)),
      copy(sizeof(SdmaQueueHandle), XIO_DEVICE_MEM_HIP) {
    if (!shadow.ok() || !copy.ok())
      return;
    SdmaQueueHandle h = {};
    if (hipMemcpy(&h, q.info.deviceHandle, sizeof(h), hipMemcpyDeviceToHost) !=
        hipSuccess)
      return;
    real_doorbell = h.doorbell;
    h.doorbell = (uint64_t*)shadow.ptr;
    ok = hipMemcpy(copy.ptr, &h, sizeof(h), hipMemcpyHostToDevice) ==
         hipSuccess;
  }

  SdmaQueueHandle* handle() const {
    return (SdmaQueueHandle*)copy.ptr;
  }

  /** The doorbell value the kernel stored last. */
  uint64_t stored() const {
    return *(volatile uint64_t*)shadow.ptr;
  }

  /** Ring the real doorbell with it, when there is one to ring. */
  bool ring() {
    uint64_t v = stored();
    if (v == rung)
      return false;
    *(volatile uint64_t*)real_doorbell = v;
    rung = v;
    return true;
  }
};

/** Poll host-visible memory until it reads at least `want`, or time is up. */
bool wait_for(volatile uint64_t* p, uint64_t want, unsigned ms = 8000) {
  double deadline = xmt::detail::now_ms() + ms;
  while (*p < want && xmt::detail::now_ms() < deadline)
    usleep(500);
  return *p >= want;
}

/** The same for a word in a Buf, wherever it is. */
bool wait_word(const Buf& b, uint64_t want, uint64_t* got, unsigned ms = 8000) {
  double deadline = xmt::detail::now_ms() + ms;
  *got = 0;
  for (;;) {
    if (b.get(got, sizeof(*got)) != hipSuccess)
      return false;
    if (*got >= want || xmt::detail::now_ms() > deadline)
      return *got >= want;
    usleep(500);
  }
}

enum Op : int {
  kPutSignal,     /**< a copy and the signal word +1 */
  kPutCounter,    /**< a copy and the counter word +1 */
  kPutSigCounter, /**< a copy, the signal and the counter */
  kSignalOnly,    /**< the signal word +1 */
  kSigCounterOnly /**< the signal and the counter */
};

const char* op_name(int op) {
  switch (op) {
    case kPutSignal:
      return "put-signal";
    case kPutCounter:
      return "put-counter";
    case kPutSigCounter:
      return "put-signal-counter";
    case kSignalOnly:
      return "signal";
    default:
      return "signal-counter";
  }
}

/** What an op does to the signal and the counter, and whether it copies. */
bool signals(int op) {
  return op == kPutSignal || op == kPutSigCounter || op == kSignalOnly ||
         op == kSigCounterOnly;
}
bool counts(int op) {
  return op == kPutCounter || op == kPutSigCounter || op == kSigCounterOnly;
}
bool copies(int op) {
  return op != kSignalOnly && op != kSigCounterOnly;
}

/** The first lane of each wave submits `count` ops, each to its own slice of
 *  dst, and leaves. It never waits for the engine, so it finishes whether or
 *  not anything rings the doorbell. One lane of a wave: lanes of one wave
 *  could not take turns on the ring's commit word. op is an Op, or -1 for a
 *  plain put. */
__global__ void submit_kernel(SdmaQueueHandle* handle, int op, uint8_t* dst,
                              uint8_t* src, size_t size, uint64_t* signal,
                              uint64_t* counter, uint32_t count) {
  if (threadIdx.x % warpSize != 0)
    return;
  uint32_t producer = (blockIdx.x * blockDim.x + threadIdx.x) / warpSize;
  for (uint32_t j = 0; j < count; j++) {
    uint8_t* d = dst + ((size_t)producer * count + j) * size;
    switch (op) {
      case -1:
        xio::sdma_ep::put(*handle, d, src, size);
        break;
      case kPutSignal:
        xio::sdma_ep::putSignal(*handle, d, src, size, signal);
        break;
      case kPutCounter:
        xio::sdma_ep::putCounter(*handle, d, src, size, counter);
        break;
      case kPutSigCounter:
        xio::sdma_ep::putSignalCounter(*handle, d, src, size, signal, counter);
        break;
      case kSignalOnly:
        xio::sdma_ep::signal(*handle, signal);
        break;
      default:
        xio::sdma_ep::signalCounter(*handle, signal, counter);
        break;
    }
  }
}

/** One signal after everything else a lone producer put on the ring, so that
 *  its arrival says the copies before it are done. */
__global__ void signal_kernel(SdmaQueueHandle* handle, uint64_t* signal) {
  if (threadIdx.x == 0 && blockIdx.x == 0)
    xio::sdma_ep::signal(*handle, signal);
}

/** `waves` producers each put `count` ops of `size` bytes from src; check the
 *  copies, the signal and the counter. */
void add_dev(int op, Where src_at, Where dst_at, size_t size, uint32_t waves,
             uint32_t count, Where sig_at = kDevice) {
  xmt::add(xmt::fmt("sdma/dev/%s/%s-to-%s/s%zu/w%u/x%u%s", op_name(op),
                    where_name(src_at), where_name(dst_at), size, waves, count,
                    sig_at == kHost ? "/sig-host" : ""),
           kNeeds, [=](xmt::Ctx& ctx) {
             Queue& q = Queue::get();
             XMT_REQUIRE(ctx, q.ready);
             ShadowHandle sh(q);
             XMT_REQUIRE(ctx, sh.ok);
             const uint64_t n = (uint64_t)waves * count;
             const size_t total = n * size;
             Buf src(src_at, size);
             Buf dst(dst_at, copies(op) ? total : 1);
             Buf signal(sig_at, sizeof(uint64_t), true);
             Buf counter(sig_at, sizeof(uint64_t), true);
             XMT_REQUIRE(ctx,
                         src.ok() && dst.ok() && signal.ok() && counter.ok());
             std::vector<uint8_t> want = pattern(size, 0x40 + (uint32_t)op);
             XMT_HIP(ctx, src.put(want.data(), size));
             XMT_HIP(ctx, dst.clear());
             XMT_HIP(ctx, signal.clear());
             XMT_HIP(ctx, counter.clear());

             hipLaunchKernelGGL(submit_kernel, dim3(1),
                                dim3(waves * wave_size()), 0, 0, sh.handle(),
                                op, (uint8_t*)dst.ptr(), (uint8_t*)src.ptr(),
                                size, (uint64_t*)signal.ptr(),
                                (uint64_t*)counter.ptr(), (uint32_t)count);
             XMT_HIP(ctx, hipDeviceSynchronize());
             /* All of the submission is done but the doorbell. */
             XMT_CHECK(ctx, sh.stored() != 0);
             XMT_CHECK(ctx, sh.ring());

             uint64_t sig = 0, cnt = 0;
             if (signals(op))
               wait_word(signal, n, &sig);
             else
               (void)signal.get(&sig, 8);
             if (counts(op))
               wait_word(counter, n, &cnt);
             else
               (void)counter.get(&cnt, 8);
             XMT_CHECK_EQ(ctx, sig, signals(op) ? n : 0ull);
             XMT_CHECK_EQ(ctx, cnt, counts(op) ? n : 0ull);
             if (copies(op)) {
               std::vector<uint8_t> got(total);
               XMT_HIP(ctx, dst.get(got.data(), total));
               unsigned wrong = 0;
               for (uint64_t i = 0; i < n; i++)
                 wrong += memcmp(got.data() + i * size, want.data(), size) != 0;
               XMT_CHECK_EQ(ctx, wrong, 0);
             }
           });
}

/** A lone producer puts `puts` plain copies, then one signal, and the signal
 *  is what the host waits for: the engine runs a ring in order. */
void add_dev_put(Where src_at, Where dst_at, size_t size, uint32_t puts) {
  xmt::add(xmt::fmt("sdma/dev/put-then-signal/%s-to-%s/s%zu/x%u",
                    where_name(src_at), where_name(dst_at), size, puts),
           kNeeds, [=](xmt::Ctx& ctx) {
             Queue& q = Queue::get();
             XMT_REQUIRE(ctx, q.ready);
             ShadowHandle sh(q);
             XMT_REQUIRE(ctx, sh.ok);
             Buf src(src_at, size);
             Buf dst(dst_at, size * puts);
             Buf signal(kDevice, sizeof(uint64_t), true);
             Buf counter(kDevice, sizeof(uint64_t), true);
             XMT_REQUIRE(ctx,
                         src.ok() && dst.ok() && signal.ok() && counter.ok());
             std::vector<uint8_t> want = pattern(size, 0x77);
             XMT_HIP(ctx, src.put(want.data(), size));
             XMT_HIP(ctx, dst.clear());
             XMT_HIP(ctx, signal.clear());
             hipLaunchKernelGGL(submit_kernel, dim3(1), dim3(wave_size()), 0, 0,
                                sh.handle(), -1, (uint8_t*)dst.ptr(),
                                (uint8_t*)src.ptr(), size,
                                (uint64_t*)signal.ptr(),
                                (uint64_t*)counter.ptr(), (uint32_t)puts);
             hipLaunchKernelGGL(signal_kernel, dim3(1), dim3(1), 0, 0,
                                sh.handle(), (uint64_t*)signal.ptr());
             XMT_HIP(ctx, hipDeviceSynchronize());
             XMT_CHECK(ctx, sh.ring());
             uint64_t sig = 0;
             XMT_CHECK(ctx, wait_word(signal, 1, &sig));
             XMT_CHECK_EQ(ctx, sig, 1ull);
             std::vector<uint8_t> got(size * puts);
             XMT_HIP(ctx, dst.get(got.data(), got.size()));
             unsigned wrong = 0;
             for (uint32_t i = 0; i < puts; i++)
               wrong += memcmp(got.data() + (size_t)i * size, want.data(),
                               size) != 0;
             XMT_CHECK_EQ(ctx, wrong, 0);
           });
}

/** Skip ahead on the ring with NOP packets of 64 KiB until `gap_left` bytes
 *  are left before the ring's end: a NOP is a header with the number of
 *  dwords that follow it. The 8 MiB ring is too big to wrap with copies. */
__global__ void advance_kernel(SdmaQueueHandle* handle, uint64_t gap_left) {
  if (threadIdx.x != 0 || blockIdx.x != 0)
    return;
  const SdmaQueueHandle h = *handle;
  for (;;) {
    uint64_t cur = __hip_atomic_load(h.cachedWptr, __ATOMIC_RELAXED,
                                     __HIP_MEMORY_SCOPE_AGENT);
    uint64_t gap = xio::sdma_ep::SDMA_QUEUE_SIZE - h.WrapIntoRing(cur);
    if (gap <= gap_left)
      break;
    uint64_t chunk = gap - gap_left;
    if (chunk > 65536)
      chunk = 65536;
    uint64_t offset = 0;
    uint64_t base = h.ReserveQueueSpace(chunk, offset);
    uint32_t dwords = (uint32_t)(chunk / 4);
    __hip_atomic_store(h.queueBuf + h.WrapIntoRing(base) / 4,
                       ((dwords - 1) & 0xFFFFu) << 16, __ATOMIC_RELAXED,
                       __HIP_MEMORY_SCOPE_AGENT);
    h.submitPacket(base, base + chunk);
  }
}

/** The next byte of the ring a producer would reserve. */
uint64_t reserved(Queue& q) {
  SdmaQueueHandle h = {};
  uint64_t v = 0;
  if (hipMemcpy(&h, q.info.deviceHandle, sizeof(h), hipMemcpyDeviceToHost) ==
      hipSuccess)
    (void)hipMemcpy(&v, h.cachedWptr, sizeof(v), hipMemcpyDeviceToHost);
  return v;
}

/** Put `puts` copies on the ring across its end: skip to `gap_left` bytes
 *  before the end, then put, so that the packets that do not fit are
 *  padded with NOPs and the ring goes round. */
void add_dev_wrap(uint64_t gap_left, size_t size, uint32_t puts) {
  xmt::add(xmt::fmt("sdma/dev/wrap/gap%llu/s%zu/x%u",
                    (unsigned long long)gap_left, size, puts),
           kNeeds, [=](xmt::Ctx& ctx) {
             Queue& q = Queue::get();
             XMT_REQUIRE(ctx, q.ready);
             ShadowHandle sh(q);
             XMT_REQUIRE(ctx, sh.ok);
             Buf src(kDevice, size);
             Buf dst(kHost, size * puts);
             Buf signal(kDevice, sizeof(uint64_t), true);
             Buf counter(kDevice, sizeof(uint64_t), true);
             XMT_REQUIRE(ctx,
                         src.ok() && dst.ok() && signal.ok() && counter.ok());
             std::vector<uint8_t> want = pattern(size, 0x99);
             XMT_HIP(ctx, src.put(want.data(), size));
             XMT_HIP(ctx, dst.clear());
             XMT_HIP(ctx, signal.clear());
             const uint64_t before = reserved(q);

             /* The NOPs to a little before the end, and one signal after them
              * to say they have run. The engine has to have run them before
              * more is put on the ring, or the ring would be full: the
              * doorbell is rung here, not only at the end. */
             hipLaunchKernelGGL(advance_kernel, dim3(1), dim3(1), 0, 0,
                                sh.handle(), gap_left + 64);
             hipLaunchKernelGGL(signal_kernel, dim3(1), dim3(1), 0, 0,
                                sh.handle(), (uint64_t*)signal.ptr());
             XMT_HIP(ctx, hipDeviceSynchronize());
             XMT_CHECK(ctx, sh.ring());
             uint64_t sig = 0;
             XMT_CHECK(ctx, wait_word(signal, 1, &sig));
             const uint64_t gap = xio::sdma_ep::SDMA_QUEUE_SIZE -
                                  (reserved(q) % xio::sdma_ep::SDMA_QUEUE_SIZE);
             XMT_CHECK(ctx, gap <= gap_left + 64);

             /* The last bytes, then the copies across the end, and a signal
              * after them. */
             hipLaunchKernelGGL(advance_kernel, dim3(1), dim3(1), 0, 0,
                                sh.handle(), gap_left);
             hipLaunchKernelGGL(submit_kernel, dim3(1), dim3(wave_size()), 0, 0,
                                sh.handle(), -1, (uint8_t*)dst.ptr(),
                                (uint8_t*)src.ptr(), size,
                                (uint64_t*)signal.ptr(),
                                (uint64_t*)counter.ptr(), puts);
             hipLaunchKernelGGL(signal_kernel, dim3(1), dim3(1), 0, 0,
                                sh.handle(), (uint64_t*)signal.ptr());
             XMT_HIP(ctx, hipDeviceSynchronize());
             XMT_CHECK(ctx, sh.ring());
             XMT_CHECK(ctx, wait_word(signal, 2, &sig));
             XMT_CHECK_EQ(ctx, sig, 2ull);

             const uint64_t after = reserved(q);
             XMT_CHECK(ctx, after / xio::sdma_ep::SDMA_QUEUE_SIZE >
                              before / xio::sdma_ep::SDMA_QUEUE_SIZE);
             std::vector<uint8_t> got(size * puts);
             XMT_HIP(ctx, dst.get(got.data(), got.size()));
             unsigned wrong = 0;
             for (uint32_t i = 0; i < puts; i++)
               wrong += memcmp(got.data() + (size_t)i * size, want.data(),
                               size) != 0;
             XMT_CHECK_EQ(ctx, wrong, 0);
           });
}

/** What sdma-ep does: the kernel rings the doorbell itself. marks says how
 *  far it got. */
__global__ void kernel_doorbell_kernel(SdmaQueueHandle* handle, uint8_t* dst,
                                       uint8_t* src, size_t size,
                                       uint64_t* signal,
                                       volatile uint32_t* marks) {
  if (blockIdx.x != 0 || threadIdx.x != 0)
    return;
  marks[0] = 1;
  xio::sdma_ep::putSignal(*handle, dst, src, size, signal);
  marks[1] = 1;
  xio::sdma_ep::waitSignal(signal, 1);
  marks[2] = 1;
}

/** A ring and the words of a queue in device memory, with no engine behind
 *  them: what a producer left there can be read back. */
struct FakeQueue {
  uint32_t ring[128];
  uint64_t rptr, wptr, doorbell, reserved, committed;
};

/** DWORDs of a plain copy and of an atomic, and of the copy with a signal
 *  fused into it where the build has that packet. */
constexpr uint32_t kCopyDw = sizeof(SDMA_PKT_COPY_LINEAR) / sizeof(uint32_t);
constexpr uint32_t kAtomicDw = sizeof(SDMA_PKT_ATOMIC) / sizeof(uint32_t);
#if XIO_SDMA_OSS7
constexpr uint32_t kFusedDw = kCopyDw + 5;
#endif

/** The DWORDs one op puts on the ring. A fused copy whose signal address is
 *  null has no signal section. */
uint32_t op_dwords(int op, bool null_signal) {
#if XIO_SDMA_OSS7
  const uint32_t copy_and_one = null_signal ? kCopyDw : kFusedDw;
#else
  (void)null_signal;
  const uint32_t copy_and_one = kCopyDw + kAtomicDw;
#endif
  switch (op) {
    case -1:
      return kCopyDw;
    case kPutSignal:
    case kPutCounter:
      return copy_and_one;
    case kPutSigCounter:
      return copy_and_one + kAtomicDw;
    case kSignalOnly:
      return kAtomicDw;
    default:
      return 2 * kAtomicDw;
  }
}

/** A lone producer puts `count` ops on a ring nothing reads. The space it
 *  reserved, what it committed, the write pointer and the doorbell value must
 *  all be the bytes it placed: a producer that reserves more than it places
 *  leaves the next one waiting for the commit word for ever. */
void add_reserve(int op, uint32_t count, bool null_signal = false) {
  xmt::add(xmt::fmt("sdma/reserve/%s%s/x%u", op == -1 ? "put" : op_name(op),
                    null_signal ? "-null" : "", count),
           xmt::kGpu, [=](xmt::Ctx& ctx) {
             const size_t size = 4096;
             DevAlloc fq(sizeof(FakeQueue), XIO_DEVICE_MEM_HIP);
             DevAlloc handle(sizeof(SdmaQueueHandle), XIO_DEVICE_MEM_HIP);
             DevAlloc bufs((1 + count) * size + 2 * sizeof(uint64_t),
                           XIO_DEVICE_MEM_HIP);
             XMT_REQUIRE(ctx, fq.ok() && handle.ok() && bufs.ok());
             XMT_HIP(ctx, hipMemset(fq.ptr, 0, sizeof(FakeQueue)));
             FakeQueue* q = (FakeQueue*)fq.ptr;
             SdmaQueueHandle h = {};
             h.queueBuf = q->ring;
             h.rptr = &q->rptr;
             h.wptr = &q->wptr;
             h.doorbell = &q->doorbell;
             h.cachedWptr = &q->reserved;
             h.committedWptr = &q->committed;
             XMT_HIP(ctx, hipMemcpy(handle.ptr, &h, sizeof(h),
                                    hipMemcpyHostToDevice));
             uint8_t* src = (uint8_t*)bufs.ptr;
             uint8_t* dst = src + size;
             uint64_t* signal = (uint64_t*)(dst + count * size);
             uint64_t* counter = signal + 1;
             if (null_signal)
               signal = counter = nullptr;

             hipLaunchKernelGGL(submit_kernel, dim3(1), dim3(wave_size()), 0, 0,
                                (SdmaQueueHandle*)handle.ptr, op, dst, src,
                                size, signal, counter, count);
             XMT_HIP(ctx, hipDeviceSynchronize());

             FakeQueue got = {};
             XMT_HIP(ctx, hipMemcpy(&got, fq.ptr, sizeof(got),
                                    hipMemcpyDeviceToHost));
             const uint32_t dwords = op_dwords(op, null_signal);
             const uint64_t bytes = (uint64_t)count * dwords * sizeof(uint32_t);
             XMT_REQUIRE(ctx, bytes <= sizeof(got.ring));
             XMT_CHECK_EQ(ctx, got.reserved, bytes);
             XMT_CHECK_EQ(ctx, got.committed, bytes);
             XMT_CHECK_EQ(ctx, got.wptr, bytes);
             XMT_CHECK_EQ(ctx, got.doorbell, bytes);
             /* Each op starts where the one before it ended. */
             for (uint32_t i = 0; i < count; i++) {
               const uint32_t* pkt = got.ring + i * dwords;
               const uint32_t opcode = pkt[0] & 0xff;
               if (!copies(op) && op != -1) {
                 XMT_CHECK_EQ(ctx, opcode, (uint32_t)SDMA_OP_ATOMIC);
                 continue;
               }
               XMT_CHECK_EQ(ctx, opcode, (uint32_t)SDMA_OP_COPY);
#if XIO_SDMA_OSS7
               /* The fused copy says in its header that a signal follows. */
               const bool fused = op != -1 && !null_signal;
               XMT_CHECK_EQ(ctx, pkt[0] >> 30, fused ? 2u : 0u);
#endif
             }
           });
}

} // namespace

XMT_REGISTER(sdma) {
  xmt::register_gpu_probes();

  xmt::add("sdma/queue/create", kNeeds, [](xmt::Ctx& ctx) {
    Queue& q = Queue::get();
    if (!q.ready)
      ctx.fail(__FILE__, __LINE__, "%s", q.why.c_str());
    XMT_REQUIRE(ctx, q.ready);
    ctx.note("engine %u, channel %d", q.info.engineId, q.info.channelIdx);
  });

  /* The host puts the packets and rings the doorbell. */
  for (size_t size : {1ul, 64ul, 4096ul, 1048576ul}) {
    xmt::add(xmt::fmt("sdma/host/put-signal/s%zu", size), kNeeds,
             [=](xmt::Ctx& ctx) {
               XMT_REQUIRE(ctx, xio::sdma_ep::initEndpoint() == 0);
               xio::sdma_ep::SdmaQueueInfo info = {};
               XMT_REQUIRE(ctx,
                           xio::sdma_ep::createHostQueue(0, 0, &info) == 0);
               Buf src(kDevice, size);
               HostAlloc dst(size);
               HostAlloc flag(sizeof(uint64_t));
               XMT_REQUIRE(ctx, src.ok() && dst.ok() && flag.ok());
               std::vector<uint8_t> want = pattern(size, 0x33);
               XMT_HIP(ctx, src.put(want.data(), size));
               auto h = xio::sdma_ep::getHostHandle(0, 0, 0);
               h.put_signal(dst.ptr, src.ptr(), size, (uint64_t*)flag.ptr,
                            (uint64_t)1);
               XMT_CHECK(ctx, wait_for((volatile uint64_t*)flag.ptr, 1));
               XMT_CHECK_EQ(ctx, memcmp(dst.ptr, want.data(), size), 0);
             });
  }

  /* Several host queues, channels, for one pair. initHostQueue grows the pair
   * to a count and never removes any. The cases above each made a channel,
   * so count from what there is. */
  xmt::add("sdma/host/channels/count", kNeeds, [](xmt::Ctx& ctx) {
    XMT_REQUIRE(ctx, xio::sdma_ep::initEndpoint() == 0);
    const int before = xio::sdma_ep::getHostChannelCount(0, 0);
    XMT_REQUIRE(ctx, xio::sdma_ep::initHostQueue(0, 0, before + 1) == 0);
    XMT_CHECK_EQ(ctx, xio::sdma_ep::getHostChannelCount(0, 0), before + 1);
    XMT_CHECK(ctx, xio::sdma_ep::initHostQueue(0, 0, before + 1) == 0);
    XMT_CHECK_EQ(ctx, xio::sdma_ep::getHostChannelCount(0, 0), before + 1);
    XMT_CHECK(ctx, xio::sdma_ep::initHostQueue(0, 0, 1) == 0);
    XMT_CHECK_EQ(ctx, xio::sdma_ep::getHostChannelCount(0, 0), before + 1);
    XMT_CHECK(ctx, xio::sdma_ep::initHostQueue(0, 0, 0) != 0);
    XMT_CHECK_EQ(ctx, xio::sdma_ep::getHostChannelCount(0, 1), 0);
  });

  /* Each channel is an ordered queue of its own: a copy that waits on a flag
   * holds back what is behind it on its channel and nothing on another. The
   * last two channels, so that a channel left waiting is not one a case
   * above uses. */
  xmt::add("sdma/host/channels/independent", kNeeds, [](xmt::Ctx& ctx) {
    XMT_REQUIRE(ctx, xio::sdma_ep::initEndpoint() == 0);
    XMT_REQUIRE(ctx, xio::sdma_ep::initHostQueue(0, 0, 2) == 0);
    const int n = xio::sdma_ep::getHostChannelCount(0, 0);
    XMT_REQUIRE(ctx, n >= 2);
    const size_t size = 4096;
    Buf src_a(kDevice, size), src_b(kDevice, size);
    HostAlloc dst_a(size), dst_b(size);
    HostAlloc gate(sizeof(uint64_t));
    HostAlloc done_a(sizeof(uint64_t)), done_b(sizeof(uint64_t));
    XMT_REQUIRE(ctx, src_a.ok() && src_b.ok() && dst_a.ok() && dst_b.ok() &&
                       gate.ok() && done_a.ok() && done_b.ok());
    std::vector<uint8_t> want_a = pattern(size, 0xa1);
    std::vector<uint8_t> want_b = pattern(size, 0xb2);
    std::vector<uint8_t> zeros(size, 0);
    XMT_HIP(ctx, src_a.put(want_a.data(), size));
    XMT_HIP(ctx, src_b.put(want_b.data(), size));
    volatile uint64_t* a = (volatile uint64_t*)done_a.ptr;
    volatile uint64_t* b = (volatile uint64_t*)done_b.ptr;

    auto waiting = xio::sdma_ep::getHostHandle(0, 0, n - 2);
    auto free_one = xio::sdma_ep::getHostHandle(0, 0, n - 1);
    waiting.wait_flag_then_put((uint32_t*)gate.ptr, (uint32_t)1, dst_a.ptr,
                               src_a.ptr(), size);
    waiting.signal((uint64_t*)done_a.ptr, (uint64_t)1);
    free_one.put_signal(dst_b.ptr, src_b.ptr(), size, (uint64_t*)done_b.ptr,
                        (uint64_t)1);

    XMT_CHECK(ctx, wait_for(b, 1));
    XMT_CHECK_EQ(ctx, memcmp(dst_b.ptr, want_b.data(), size), 0);
    XMT_CHECK_EQ(ctx, *a, 0ull);
    XMT_CHECK_EQ(ctx, memcmp(dst_a.ptr, zeros.data(), size), 0);

    /* Set the flag whatever happened above, so that the channel drains. */
    *(volatile uint32_t*)gate.ptr = 1;
    XMT_CHECK(ctx, wait_for(a, 1));
    XMT_CHECK_EQ(ctx, memcmp(dst_a.ptr, want_a.data(), size), 0);
  });

  /* A kernel builds the packets; the host rings the doorbell. */
  for (size_t size : {1ul, 4ul, 64ul, 4096ul, 65536ul, 1048576ul}) {
    add_dev_put(kDevice, kHost, size, 1);
    add_dev(kPutSignal, kDevice, kHost, size, 1, 1);
    add_dev(kPutCounter, kDevice, kHost, size, 1, 1);
    add_dev(kPutSigCounter, kDevice, kHost, size, 1, 1);
  }
  add_dev(kSignalOnly, kDevice, kHost, 4096, 1, 1);
  add_dev(kSignalOnly, kDevice, kHost, 4096, 1, 4);
  add_dev(kSigCounterOnly, kDevice, kHost, 4096, 1, 3);

  /* The signal and the counter in host memory. */
  add_dev(kSignalOnly, kDevice, kHost, 4096, 1, 1, kHost);
  add_dev(kPutSignal, kDevice, kHost, 4096, 1, 1, kHost);
  add_dev(kPutCounter, kDevice, kHost, 4096, 1, 1, kHost);

  /* Where the buffers are. */
  for (Where s : {kDevice, kHost}) {
    for (Where d : {kDevice, kHost}) {
      if (s == kDevice && d == kHost)
        continue; /* the sizes above */
      add_dev(kPutSignal, s, d, 4096, 1, 1);
      add_dev(kPutSignal, s, d, 1048576, 1, 1);
    }
  }

  /* Several packets on the ring, from one producer and from several waves,
   * which take turns on the commit word. */
  add_dev_put(kDevice, kHost, 4096, 16);
  add_dev_put(kDevice, kHost, 64, 256);
  add_dev(kPutSignal, kDevice, kHost, 4096, 1, 16);
  for (uint32_t waves : {2u, 4u, 8u, 16u})
    add_dev(kPutSignal, kDevice, kHost, 4096, waves, 4);

  /* The ring goes round: the packets that do not fit before its end are
   * padded with NOPs, and the producer goes on from the start. */
  for (uint64_t gap : {4ull, 28ull, 100ull, 200ull})
    add_dev_wrap(gap, 64, 8);
  add_dev_wrap(100, 4096, 4);

  /* What a producer reserves is what it places, for each op and for a run
   * of them. */
  for (int op : {-1, (int)kPutSignal, (int)kPutCounter, (int)kPutSigCounter,
                 (int)kSignalOnly, (int)kSigCounterOnly}) {
    add_reserve(op, 1);
    add_reserve(op, 3);
  }
#if XIO_SDMA_OSS7
  add_reserve(kPutSignal, 1, true);
  add_reserve(kPutSignal, 3, true);
  add_reserve(kPutCounter, 3, true);
#endif

  /* The kernel rings the doorbell itself: it hangs. */
  xmt::add("sdma/kernel-doorbell/put-signal/s4096", kNeeds, [](xmt::Ctx& ctx) {
    Queue& q = Queue::get();
    XMT_REQUIRE(ctx, q.ready);
    const size_t size = 4096;
    Buf src(kDevice, size);
    HostAlloc dst(size);
    DevAlloc signal(sizeof(uint64_t), XIO_DEVICE_MEM_UNCACHED);
    HostAlloc marks(4 * sizeof(uint32_t));
    XMT_REQUIRE(ctx, src.ok() && dst.ok() && signal.ok() && marks.ok());
    std::vector<uint8_t> want = pattern(size, 0x55);
    XMT_HIP(ctx, src.put(want.data(), size));
    XMT_HIP(ctx, hipMemset(signal.ptr, 0, 8));
    volatile uint32_t* m = (volatile uint32_t*)marks.ptr;
    hipLaunchKernelGGL(kernel_doorbell_kernel, dim3(1), dim3(1), 0, 0,
                       (SdmaQueueHandle*)q.info.deviceHandle, (uint8_t*)dst.ptr,
                       (uint8_t*)src.ptr(), size, (uint64_t*)signal.ptr, m);
    double deadline = xmt::detail::now_ms() + 5000;
    while (m[2] == 0 && xmt::detail::now_ms() < deadline)
      usleep(1000);
    if (m[2] == 0) {
      ctx.fail(__FILE__, __LINE__,
               "the kernel did not finish: entered %u, putSignal returned %u",
               m[0], m[1]);
      ctx.abandon();
      return;
    }
    XMT_HIP(ctx, hipDeviceSynchronize());
    XMT_CHECK_EQ(ctx, memcmp(dst.ptr, want.data(), size), 0);
  });
}

XMT_MAIN()
