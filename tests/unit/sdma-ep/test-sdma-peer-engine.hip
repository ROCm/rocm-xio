/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

#include "internal/sdma-peer-engine.h"
#include "xio-test-assert.h"

int main() {
  HsaIoLinkProperties link{};
  link.IoLinkType = HSA_IOLINKTYPE_PCIEXPRESS;
  using anvil::select_peer_engine;
  ASSERT_EQ(select_peer_engine(link, 2, std::nullopt), 0u);
  ASSERT_EQ(select_peer_engine(link, 2, 3), 3u);
  ASSERT_TRUE(!select_peer_engine(link, 0, std::nullopt));

  link.Flags.ui32.NoPeerToPeerDMA = 1;
  link.Flags.ui32.Override = 1;
  ASSERT_TRUE(!select_peer_engine(link, 2, std::nullopt));
  link.Flags.ui32.Override = 0;
  ASSERT_EQ(select_peer_engine(link, 2, std::nullopt), 0u);

  link.IoLinkType = HSA_IOLINK_TYPE_XGMI;
  ASSERT_TRUE(!select_peer_engine(link, 2, std::nullopt));
  link.RecSdmaEngIdMask = (1u << 1) | (1u << 31);
  ASSERT_EQ(select_peer_engine(link, 2, std::nullopt), 1u);
  ASSERT_EQ(select_peer_engine(link, 2, 31), 31u);
  ASSERT_EQ(select_peer_engine(link, 2, 32), 1u);
  return 0;
}
