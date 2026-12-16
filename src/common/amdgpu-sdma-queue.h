/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

/** @file
 *  @internal
 */
#pragma once

#include <cstdint>
#include <istream>
#include <stdexcept>
#include <string>

#include <hsakmt/hsakmt.h>

namespace anvil {

inline HSA_QUEUE_TYPE select_sdma_queue_type(std::istream& policy,
                                             uint32_t node_id,
                                             uint32_t engine_id) {
  // amdgpu.sched_policy=2 selects KFD_SCHED_POLICY_NO_HWS.
  unsigned int sched_policy;
  if (!(policy >> sched_policy) || sched_policy != 2) {
    return HSA_QUEUE_SDMA_BY_ENG_ID;
  }

  // KFD's direct scheduler allocates an SDMA MQD for an ordinary SDMA
  // queue. The scheduler chooses a slot from the local PCIe engine pool.
  HsaNodeProperties props{};
  const auto status = hsaKmtGetNodeProperties(node_id, &props);
  if (status != HSAKMT_STATUS_SUCCESS) {
    throw std::runtime_error("Cannot query local SDMA engines (HSAKMT status " +
                             std::to_string(status) + ")");
  }
  if (engine_id >= props.NumSdmaEngines) {
    throw std::runtime_error(
      "Direct KFD scheduling requires a local PCIe SDMA engine");
  }
  return HSA_QUEUE_SDMA;
}

} // namespace anvil
