/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Unit tests for the stream form of the OSS7 COPY_LINEAR_WAIT_SIGNAL packet:
 * header, optional 7-DWORD wait, 6-DWORD copy, optional 5-DWORD signal. Built
 * with XIO_SDMA_OSS7 whatever the build's target, since it only checks layout.
 */

#include <cstdint>
#include <cstdio>

#include "sdma_device.hpp"
#include "xio-test-assert.h"

using xio::sdma_ep::CompactCopyWaitSignalMI4;
using xio::sdma_ep::CopyWaitSignalMI4Dwords;
using xio::sdma_ep::ExpandCopyWaitSignalMI4;
using xio::sdma_ep::IsFusedCopyWaitSignalMI4;

namespace {

constexpr uint64_t kSrc = 0x7f0000001000ull;
constexpr uint64_t kDst = 0x7f0000002000ull;
constexpr uint64_t kSignal = 0x7f0000003000ull;
constexpr uint64_t kWait = 0x7f0000005000ull;

// What CreateCopyWaitSignalPacketMI4 fills in for a 4096-byte copy.
SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4 makePacket(bool wait, bool signal) {
  SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4 pkt = {};
  pkt.HEADER_UNION.op = SDMA_OP_COPY;
  pkt.HEADER_UNION.subop = SDMA_SUBOP_COPY_LINEAR_WAIT_SIGNAL_MI4;
  pkt.HEADER_UNION.wait = wait ? 1 : 0;
  pkt.HEADER_UNION.signal = signal ? 1 : 0;
  if (wait) {
    pkt.WAIT_CTRL_UNION.wait_function = SDMA_WAIT_FUNC_GEQ_MI4;
    pkt.WAIT_CTRL_UNION.wait_scope = SDMA_MEMORY_SCOPE_SYS_MI4;
    pkt.WAIT_ADDR_LO_UNION.wait_addr_31_3 = (uint32_t)(kWait >> 3);
    pkt.WAIT_ADDR_HI_UNION.wait_addr_63_32 = (uint32_t)(kWait >> 32);
    pkt.WAIT_REF_LO_UNION.wait_reference_31_0 = 7;
    pkt.WAIT_MASK_LO_UNION.wait_mask_31_0 = 0xffffffffu;
    pkt.WAIT_MASK_HI_UNION.wait_mask_63_32 = 0xffffffffu;
  }
  pkt.COPY_COUNT_UNION.copy_count = 4096 - 1;
  pkt.COPY_PARAM_UNION.dst_scope = SDMA_MEMORY_SCOPE_SYS_MI4;
  pkt.COPY_PARAM_UNION.src_scope = SDMA_MEMORY_SCOPE_SYS_MI4;
  pkt.SRC_ADDR_LO_UNION.src_addr_31_0 = (uint32_t)kSrc;
  pkt.SRC_ADDR_HI_UNION.src_addr_63_32 = (uint32_t)(kSrc >> 32);
  pkt.DST_ADDR_LO_UNION.dst_addr_31_0 = (uint32_t)kDst;
  pkt.DST_ADDR_HI_UNION.dst_addr_63_32 = (uint32_t)(kDst >> 32);
  if (signal) {
    pkt.SIGNAL_CTRL_UNION.signal_operation = SDMA_SIGNAL_OP_ADD64_MI4;
    pkt.SIGNAL_CTRL_UNION.signal_scope = SDMA_MEMORY_SCOPE_SYS_MI4;
    pkt.SIGNAL_ADDR_LO_UNION.signal_addr_31_3 = (uint32_t)(kSignal >> 3);
    pkt.SIGNAL_ADDR_HI_UNION.signal_addr_63_32 = (uint32_t)(kSignal >> 32);
    pkt.SIGNAL_DATA_LO_UNION.signal_data_31_0 = 1;
  }
  return pkt;
}

bool samePacket(const SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4& a,
                const SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4& b) {
  const uint32_t* x = reinterpret_cast<const uint32_t*>(&a);
  const uint32_t* y = reinterpret_cast<const uint32_t*>(&b);
  for (int i = 0; i < 19; ++i)
    if (x[i] != y[i])
      return false;
  return true;
}

} // namespace

// Only the announced sections are emitted, and the stream reads back to the
// same packet.
int test_round_trip_lengths() {
  const struct {
    bool wait;
    bool signal;
    uint32_t dwords;
  } cases[] = {{false, false, 7},
               {false, true, 12},
               {true, false, 14},
               {true, true, 19}};
  for (const auto& c : cases) {
    const auto pkt = makePacket(c.wait, c.signal);
    uint32_t stream[19];
    ASSERT_EQ(CompactCopyWaitSignalMI4(pkt, stream), c.dwords);
    SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4 back;
    ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 19, back), c.dwords);
    ASSERT_EQ(CopyWaitSignalMI4Dwords(c.wait, c.signal), c.dwords);
    ASSERT_TRUE(samePacket(pkt, back));
  }
  return 0;
}

// A copy with a signal and no wait: the header, then the copy at DW1, then
// the signal. These are the DWORDs ABCE's gfx1250 builder emits for the same
// copy.
int test_copy_signal_stream() {
  uint32_t stream[19];
  ASSERT_EQ(CompactCopyWaitSignalMI4(makePacket(false, true), stream), 12u);
  const uint32_t expected[12] = {0x80000001, 0x00000fff, 0x0c0c0000,
                                 0x00001000, 0x00007f00, 0x00002000,
                                 0x00007f00, 0x000c006f, 0x00003000,
                                 0x00007f00, 0x00000001, 0x00000000};
  for (int i = 0; i < 12; ++i)
    ASSERT_EQ(stream[i], expected[i]);
  return 0;
}

// A plain legacy COPY_LINEAR is opcode 1, sub-op 0 with neither bit set, so it
// reads as the 7-DWORD form with its count and addresses in place.
int test_plain_copy_is_seven_dwords() {
  SDMA_PKT_COPY_LINEAR legacy = {};
  legacy.HEADER_UNION.op = SDMA_OP_COPY;
  legacy.HEADER_UNION.sub_op = SDMA_SUBOP_COPY_LINEAR;
  legacy.COUNT_UNION.count = 63;
  legacy.SRC_ADDR_LO_UNION.src_addr_31_0 = (uint32_t)kSrc;
  legacy.DST_ADDR_LO_UNION.dst_addr_31_0 = (uint32_t)kDst;
  SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4 back;
  ASSERT_EQ(ExpandCopyWaitSignalMI4(reinterpret_cast<const uint32_t*>(&legacy),
                                    7, back),
            7u);
  ASSERT_EQ(back.COPY_COUNT_UNION.copy_count, 63u);
  ASSERT_EQ(back.SRC_ADDR_LO_UNION.src_addr_31_0, (uint32_t)kSrc);
  ASSERT_EQ(back.DST_ADDR_LO_UNION.dst_addr_31_0, (uint32_t)kDst);
  return 0;
}

// put_signal_counter_impl reserves ring space with CopyWaitSignalMI4Dwords for
// a copy with a signal and no wait; the packet it builds must be that long.
int test_fused_put_size() {
  constexpr uint32_t reserved = CopyWaitSignalMI4Dwords(false, true);
  uint32_t stream[19];
  ASSERT_EQ(CompactCopyWaitSignalMI4(makePacket(false, true), stream),
            reserved);
  return 0;
}

// A packet whose header announces more DWORDs than remain is not read past the
// end, and a header with neither bit is not taken for a fused packet.
int test_expand_is_bounded() {
  uint32_t stream[19];
  CompactCopyWaitSignalMI4(makePacket(true, true), stream);
  SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4 back;
  ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 18, back), 0u);
  ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 0, back), 0u);
  ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 19, back), 19u);

  CompactCopyWaitSignalMI4(makePacket(false, true), stream);
  ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 11, back), 0u);
  ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 12, back), 12u);

  ASSERT_TRUE(IsFusedCopyWaitSignalMI4(stream[0]));
  CompactCopyWaitSignalMI4(makePacket(false, false), stream);
  ASSERT_TRUE(!IsFusedCopyWaitSignalMI4(stream[0]));
  SDMA_PKT_COPY_LINEAR legacy = {};
  legacy.HEADER_UNION.op = SDMA_OP_COPY;
  legacy.HEADER_UNION.sub_op = SDMA_SUBOP_COPY_LINEAR;
  ASSERT_TRUE(!IsFusedCopyWaitSignalMI4(legacy.HEADER_UNION.DW_0_DATA));
  return 0;
}

int main() {
  int failures = 0;
  failures += test_round_trip_lengths();
  failures += test_copy_signal_stream();
  failures += test_plain_copy_is_seven_dwords();
  failures += test_fused_put_size();
  failures += test_expand_is_bounded();
  if (failures == 0)
    std::printf("test-sdma-oss7-fused-copy: all tests passed\n");
  return failures == 0 ? 0 : 1;
}
