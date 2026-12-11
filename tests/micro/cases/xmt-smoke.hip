/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * The first things to fail when the environment is wrong: is there a
 * device, does a kernel run, does memory of each kind reach it. Everything
 * else in the micro suite assumes these pass.
 */

#include <vector>

#include "xio-data-pattern.hpp"
#include "xio.h"
#include "xmt-gpu.h"

namespace {

__global__ void iota_kernel(uint32_t* out, uint32_t n) {
  uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n)
    out[i] = i * 3 + 1;
}

/** Fill, or check, one block per thread with xio's data pattern. */
__global__ void pattern_kernel(uint8_t* buf, uint32_t block, uint32_t blocks,
                               uint32_t seed, bool verify, uint32_t* bad) {
  uint32_t t = blockIdx.x * blockDim.x + threadIdx.x;
  if (t >= blocks)
    return;
  xio::DataPatternParams p = {};
  p.buffer = buf + (size_t)t * block;
  p.size = block;
  p.offset = (uint64_t)t * block;
  p.blockSize = block;
  p.seed = seed;
  bool ok = xio::dataPattern(verify, p);
  if (verify)
    bad[t] = ok ? 0 : 1;
}

void add_pattern(xmt::Place place, uint32_t block, uint32_t blocks,
                 bool gpu_writes) {
  std::string name = xmt::fmt("pattern/%s/%s/b%u/x%u",
                              gpu_writes ? "gpu-writes-cpu-checks"
                                         : "cpu-writes-gpu-checks",
                              xmt::place_name(place), block, blocks);
  xmt::add(name, xmt::kGpu, [=](xmt::Ctx& ctx) {
    const uint32_t seed = 0x1234;
    size_t bytes = (size_t)block * blocks;
    xmt::Buf buf = xmt::Buf::make(place, bytes);
    XMT_HIP(ctx, buf.err);
    xmt::Buf bad = xmt::Buf::make(xmt::Place::kDevice, blocks * 4);
    XMT_HIP(ctx, bad.err);
    std::vector<uint8_t> host(bytes);
    auto params = [&](uint32_t t) {
      xio::DataPatternParams p = {};
      p.buffer = host.data() + (size_t)t * block;
      p.size = block;
      p.offset = (uint64_t)t * block;
      p.blockSize = block;
      p.seed = seed;
      return p;
    };
    if (gpu_writes) {
      hipLaunchKernelGGL(pattern_kernel, dim3(1), dim3(blocks), 0, 0,
                         (uint8_t*)buf.gpu, block, blocks, seed, false,
                         (uint32_t*)bad.gpu);
      XMT_SYNC(ctx, &buf, &bad);
      XMT_HIP(ctx, buf.get(host.data(), bytes));
      unsigned wrong = 0;
      for (uint32_t t = 0; t < blocks; t++) {
        auto p = params(t);
        wrong += !xio::dataPattern(true, p);
      }
      XMT_CHECK_EQ(ctx, wrong, 0);
    } else {
      for (uint32_t t = 0; t < blocks; t++) {
        auto p = params(t);
        xio::dataPattern(false, p);
      }
      XMT_HIP(ctx, buf.put(host.data(), bytes));
      hipLaunchKernelGGL(pattern_kernel, dim3(1), dim3(blocks), 0, 0,
                         (uint8_t*)buf.gpu, block, blocks, seed, true,
                         (uint32_t*)bad.gpu);
      XMT_SYNC(ctx, &buf, &bad);
      std::vector<uint32_t> flags(blocks);
      XMT_HIP(ctx, bad.get(flags.data(), blocks * 4));
      unsigned wrong = 0;
      for (uint32_t f : flags)
        wrong += f;
      XMT_CHECK_EQ(ctx, wrong, 0);
      /* The check must be able to fail: corrupt one byte and look again. */
      host[bytes / 2] ^= 0x40;
      XMT_HIP(ctx, buf.put(host.data(), bytes));
      hipLaunchKernelGGL(pattern_kernel, dim3(1), dim3(blocks), 0, 0,
                         (uint8_t*)buf.gpu, block, blocks, seed, true,
                         (uint32_t*)bad.gpu);
      XMT_SYNC(ctx, &buf, &bad);
      XMT_HIP(ctx, bad.get(flags.data(), blocks * 4));
      wrong = 0;
      for (uint32_t f : flags)
        wrong += f;
      XMT_CHECK_EQ(ctx, wrong, 1);
    }
  });
}

} // namespace

XMT_REGISTER(smoke) {
  xmt::register_gpu_probes();

  xmt::add("smoke/device/present", xmt::kNone, [](xmt::Ctx& ctx) {
    int n = 0;
    XMT_HIP(ctx, hipGetDeviceCount(&n));
    XMT_CHECK(ctx, n >= 1);
    hipDeviceProp_t prop = {};
    XMT_HIP(ctx, hipGetDeviceProperties(&prop, 0));
    ctx.note("device 0: %s, %s, %zu MiB", prop.name, prop.gcnArchName,
             prop.totalGlobalMem >> 20);
  });

  xmt::add("smoke/kfd/real-device", xmt::kKfd, [](xmt::Ctx& ctx) {
    XMT_CHECK(ctx, access("/dev/kfd", R_OK | W_OK) == 0);
    XMT_CHECK(ctx, access("/sys/class/kfd/kfd/topology/nodes/1", F_OK) == 0);
  });

  for (uint32_t n : {1u, 31u, 32u, 33u, 64u, 1000u}) {
    xmt::add(xmt::fmt("smoke/launch/iota/n%u", n), xmt::kGpu,
             [=](xmt::Ctx& ctx) {
               xmt::Buf out = xmt::Buf::make(xmt::Place::kDevice, n * 4);
               XMT_HIP(ctx, out.err);
               hipLaunchKernelGGL(iota_kernel, dim3((n + 63) / 64), dim3(64), 0,
                                  0, (uint32_t*)out.gpu, n);
               XMT_SYNC(ctx, &out);
               std::vector<uint32_t> got(n);
               XMT_HIP(ctx, out.get(got.data(), n * 4));
               unsigned wrong = 0;
               for (uint32_t i = 0; i < n; i++)
                 wrong += got[i] != i * 3 + 1;
               XMT_CHECK_EQ(ctx, wrong, 0);
             });
  }

  for (xmt::Place place : xmt::kAllPlaces) {
    for (bool gpu_writes : {true, false}) {
      add_pattern(place, 64, 1, gpu_writes);
      add_pattern(place, 512, 8, gpu_writes);
      add_pattern(place, 4096, 4, gpu_writes);
      add_pattern(place, 4096, 64, gpu_writes);
    }
  }
}

XMT_MAIN()
