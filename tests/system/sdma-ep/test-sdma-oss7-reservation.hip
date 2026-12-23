/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

#include <cstdint>

#include <hip/hip_runtime.h>

#include "sdma_device.hpp"
#include "xio-test-assert.h"

// Nothing here is in an unnamed namespace: built with -fgpu-rdc, a kernel
// with internal linkage is launched with null arguments on the emulated GPU.

// Only the producer runs. Each queue field, including the doorbell, lives
// in ordinary device memory so the host can inspect the published offsets.
struct TestQueue {
  uint32_t ring[12];
  uint64_t read, write, doorbell, reserved, committed;
  uint64_t src, dst, signal;
};

__global__ void enqueue(TestQueue* q, bool signal) {
  xio::sdma_ep::SdmaQueueHandle handle{q->ring,      &q->read,
                                       &q->write,    &q->doorbell,
                                       &q->reserved, &q->committed};
  xio::sdma_ep::putSignal(handle, &q->dst, &q->src, sizeof(q->src),
                          signal ? &q->signal : nullptr);
}

int main() {
  int devices = 0;
  const auto status = hipGetDeviceCount(&devices);
  if (status == hipErrorNoDevice || (status == hipSuccess && devices == 0))
    return 77;
  ASSERT_EQ(status, hipSuccess);

  TestQueue* device = nullptr;
  ASSERT_EQ(hipMalloc(&device, sizeof(TestQueue)), hipSuccess);
  for (bool signal : {false, true}) {
    TestQueue result{};
    ASSERT_EQ(hipMemset(device, 0, sizeof(result)), hipSuccess);
    enqueue<<<1, 1>>>(device, signal);
    ASSERT_EQ(hipGetLastError(), hipSuccess);
    ASSERT_EQ(hipMemcpy(&result, device, sizeof(result), hipMemcpyDeviceToHost),
              hipSuccess);
    const uint64_t bytes = (signal ? 12u : 7u) * sizeof(uint32_t);
    ASSERT_EQ(result.reserved, bytes);
    ASSERT_EQ(result.committed, bytes);
    ASSERT_EQ(result.write, bytes);
    ASSERT_EQ(result.doorbell, bytes);
  }
  ASSERT_EQ(hipFree(device), hipSuccess);
  return 0;
}
