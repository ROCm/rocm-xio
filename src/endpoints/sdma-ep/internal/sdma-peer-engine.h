/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

/** @file
 *  @internal
 */
#pragma once

#include <cstdint>
#include <limits>
#include <optional>

#include <hsakmt/hsakmttypes.h>

namespace anvil {

// Select an engine for a matching KFD peer link.
inline std::optional<uint32_t> select_peer_engine(
  const HsaIoLinkProperties& link, uint32_t pcie_engines,
  std::optional<uint32_t> mapped) {
  const uint32_t mask = link.RecSdmaEngIdMask;
  if (mask == 0) {
    if (!mapped && link.IoLinkType == HSA_IOLINKTYPE_PCIEXPRESS &&
        pcie_engines != 0 &&
        !(link.Flags.ui32.Override && link.Flags.ui32.NoPeerToPeerDMA)) {
      return 0;
    }
    return mapped;
  }

  if (mapped && *mapped < std::numeric_limits<uint32_t>::digits &&
      (mask & (1u << *mapped)) != 0) {
    return mapped;
  }
  return static_cast<uint32_t>(__builtin_ctz(mask));
}

} // namespace anvil
