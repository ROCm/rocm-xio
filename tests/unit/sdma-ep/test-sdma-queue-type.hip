/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

#include <sstream>

#include "amdgpu-sdma-queue.h"
#include "xio-test-assert.h"

namespace {
constexpr uint32_t local_node = 3;
uint32_t local_engines = 2;
unsigned int queries = 0;
HSAKMT_STATUS query_status = HSAKMT_STATUS_SUCCESS;

HSA_QUEUE_TYPE select(const char* policy, uint32_t engine) {
  std::istringstream input(policy);
  return anvil::select_sdma_queue_type(input, local_node, engine);
}

bool rejects(uint32_t engine) {
  try {
    select("2", engine);
  } catch (const std::runtime_error&) {
    return true;
  }
  return false;
}
} // namespace

extern "C" HSAKMT_STATUS HSAKMTAPI
hsaKmtGetNodeProperties(HSAuint32 node, HsaNodeProperties* props) {
  ASSERT_EQ(node, local_node);
  ++queries;
  props->NumSdmaEngines = local_engines;
  return query_status;
}

int main() {
  for (const char* policy : {"0", "1", "", "unknown"}) {
    ASSERT_EQ(select(policy, 4), HSA_QUEUE_SDMA_BY_ENG_ID);
  }
  ASSERT_EQ(queries, 0u);

  ASSERT_EQ(select("2\n", 1), HSA_QUEUE_SDMA);
  ASSERT_TRUE(rejects(2));
  local_engines = 0;
  ASSERT_TRUE(rejects(0));
  local_engines = 2;
  query_status = HSAKMT_STATUS_ERROR;
  ASSERT_TRUE(rejects(0));
  ASSERT_EQ(queries, 4u);
  return 0;
}
