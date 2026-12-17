/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Unit tests for the OSS7 COPY_LINEAR_WAIT_SIGNAL packet: the builder
 * (CreateCopyWaitSignalPacketMI4), its stream form (header, optional 7-DWORD
 * wait, 6-DWORD copy, optional 5-DWORD signal), and the host ring walker that
 * dump() uses to decode it. Built with XIO_SDMA_OSS7 whatever the build's
 * target, since it only checks layout.
 */

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "sdma_device.hpp"
#include "xio-test-assert.h"

using xio::sdma_ep::CompactCopyWaitSignalMI4;
using xio::sdma_ep::CopyWaitSignalMI4Dwords;
using xio::sdma_ep::CreateCopyWaitSignalPacketMI4;
using xio::sdma_ep::ExpandCopyWaitSignalMI4;
using xio::sdma_ep::ForEachSdmaRingPacket;
using xio::sdma_ep::IsFusedCopyWaitSignalMI4;
using xio::sdma_ep::SdmaRingPacket;
using xio::sdma_ep::SdmaRingPacketKind;

namespace {

constexpr uint64_t kSrc = 0x7f0000001000ull;
constexpr uint64_t kDst = 0x7f0000002000ull;
constexpr uint64_t kSignal = 0x7f0000003000ull;
constexpr uint64_t kWait = 0x7f0000005000ull;

void* ptr(uint64_t addr) {
  return reinterpret_cast<void*>(addr);
}

uint64_t* ptr64(uint64_t addr) {
  return reinterpret_cast<uint64_t*>(addr);
}

// A 4096-byte copy built by the real builder, with the wait and signal
// sections requested as given.
SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4 build(bool wait, bool signal,
                                           uint64_t signalData = 1) {
  return CreateCopyWaitSignalPacketMI4(ptr(kSrc), ptr(kDst), 4096,
                                       signal ? ptr64(kSignal) : nullptr,
                                       signalData, wait,
                                       wait ? ptr64(kWait) : nullptr, 7, ~0ull);
}

bool samePacket(const SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4& a,
                const SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4& b) {
  return std::memcmp(&a, &b, sizeof(a)) == 0;
}

} // namespace

// The builder sets the header bits for the sections it fills, only those are
// emitted, and the stream reads back to the same packet.
int test_builder_round_trip_lengths() {
  const struct {
    bool wait;
    bool signal;
    uint32_t dwords;
  } cases[] = {{false, false, 7},
               {false, true, 12},
               {true, false, 14},
               {true, true, 19}};
  for (const auto& c : cases) {
    const auto pkt = build(c.wait, c.signal);
    ASSERT_EQ(pkt.HEADER_UNION.wait, c.wait ? 1u : 0u);
    ASSERT_EQ(pkt.HEADER_UNION.signal, c.signal ? 1u : 0u);
    uint32_t stream[19];
    ASSERT_EQ(CompactCopyWaitSignalMI4(pkt, stream), c.dwords);
    ASSERT_EQ(CopyWaitSignalMI4Dwords(c.wait, c.signal), c.dwords);
    SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4 back;
    ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 19, back), c.dwords);
    ASSERT_TRUE(samePacket(pkt, back));
  }
  return 0;
}

// A copy with a signal and no wait, as put_signal_counter_impl builds it: the
// header, then the copy at DW1, then the signal. These are the DWORDs ABCE's
// gfx1250 builder emits for the same copy, scopes included.
int test_builder_copy_signal_stream() {
  uint32_t stream[19];
  ASSERT_EQ(CompactCopyWaitSignalMI4(build(false, true), stream), 12u);
  const uint32_t expected[12] = {0x80000001, 0x00000fff, 0x0c0c0000,
                                 0x00001000, 0x00007f00, 0x00002000,
                                 0x00007f00, 0x000c006f, 0x00003000,
                                 0x00007f00, 0x00000001, 0x00000000};
  for (int i = 0; i < 12; ++i)
    ASSERT_EQ(stream[i], expected[i]);
  return 0;
}

// Every field the builder fills, for a copy with both a wait and a signal:
// system scope on the wait, the copy's source and destination, and the signal.
int test_builder_fields() {
  const uint64_t data = 0x100000002ull;
  const auto pkt = build(true, true, data);
  ASSERT_EQ(pkt.HEADER_UNION.op, SDMA_OP_COPY);
  ASSERT_EQ(pkt.HEADER_UNION.subop, SDMA_SUBOP_COPY_LINEAR_WAIT_SIGNAL_MI4);

  ASSERT_EQ(pkt.WAIT_CTRL_UNION.wait_function, SDMA_WAIT_FUNC_GEQ_MI4);
  ASSERT_EQ(pkt.WAIT_CTRL_UNION.wait_scope, SDMA_MEMORY_SCOPE_SYS_MI4);
  ASSERT_EQ(pkt.WAIT_ADDR_LO_UNION.wait_addr_31_3, (uint32_t)(kWait >> 3));
  ASSERT_EQ(pkt.WAIT_ADDR_HI_UNION.wait_addr_63_32, (uint32_t)(kWait >> 32));
  ASSERT_EQ(pkt.WAIT_REF_LO_UNION.wait_reference_31_0, 7u);
  ASSERT_EQ(pkt.WAIT_REF_HI_UNION.wait_reference_63_32, 0u);
  ASSERT_EQ(pkt.WAIT_MASK_LO_UNION.wait_mask_31_0, 0xffffffffu);
  ASSERT_EQ(pkt.WAIT_MASK_HI_UNION.wait_mask_63_32, 0xffffffffu);

  ASSERT_EQ(pkt.COPY_COUNT_UNION.copy_count, 4096u - 1);
  ASSERT_EQ(pkt.COPY_PARAM_UNION.src_scope, SDMA_MEMORY_SCOPE_SYS_MI4);
  ASSERT_EQ(pkt.COPY_PARAM_UNION.dst_scope, SDMA_MEMORY_SCOPE_SYS_MI4);
  ASSERT_EQ(pkt.SRC_ADDR_LO_UNION.src_addr_31_0, (uint32_t)kSrc);
  ASSERT_EQ(pkt.SRC_ADDR_HI_UNION.src_addr_63_32, (uint32_t)(kSrc >> 32));
  ASSERT_EQ(pkt.DST_ADDR_LO_UNION.dst_addr_31_0, (uint32_t)kDst);
  ASSERT_EQ(pkt.DST_ADDR_HI_UNION.dst_addr_63_32, (uint32_t)(kDst >> 32));

  ASSERT_EQ(pkt.SIGNAL_CTRL_UNION.signal_operation, SDMA_SIGNAL_OP_ADD64_MI4);
  ASSERT_EQ(pkt.SIGNAL_CTRL_UNION.signal_scope, SDMA_MEMORY_SCOPE_SYS_MI4);
  ASSERT_EQ(pkt.SIGNAL_ADDR_LO_UNION.signal_addr_31_3,
            (uint32_t)(kSignal >> 3));
  ASSERT_EQ(pkt.SIGNAL_ADDR_HI_UNION.signal_addr_63_32,
            (uint32_t)(kSignal >> 32));
  ASSERT_EQ(pkt.SIGNAL_DATA_LO_UNION.signal_data_31_0, 2u);
  ASSERT_EQ(pkt.SIGNAL_DATA_HI_UNION.signal_data_63_32, 1u);
  return 0;
}

// The wait section needs both enableWait and an address; with either missing
// the builder leaves it out, so the packet is not misread as carrying it.
int test_builder_wait_needs_address() {
  uint32_t stream[19];
  const auto noAddr = CreateCopyWaitSignalPacketMI4(ptr(kSrc), ptr(kDst), 64,
                                                    nullptr, 0, true, nullptr,
                                                    7, ~0ull);
  ASSERT_EQ(noAddr.HEADER_UNION.wait, 0u);
  ASSERT_EQ(CompactCopyWaitSignalMI4(noAddr, stream), 7u);

  const auto notEnabled = CreateCopyWaitSignalPacketMI4(ptr(kSrc), ptr(kDst),
                                                        64, nullptr, 0, false,
                                                        ptr64(kWait), 7, ~0ull);
  ASSERT_EQ(notEnabled.HEADER_UNION.wait, 0u);
  ASSERT_EQ(notEnabled.WAIT_ADDR_LO_UNION.wait_addr_31_3, 0u);
  ASSERT_EQ(CompactCopyWaitSignalMI4(notEnabled, stream), 7u);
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
  uint32_t dw[7];
  std::memcpy(dw, &legacy, sizeof(dw));
  SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4 back;
  ASSERT_EQ(ExpandCopyWaitSignalMI4(dw, 7, back), 7u);
  ASSERT_EQ(back.COPY_COUNT_UNION.copy_count, 63u);
  ASSERT_EQ(back.SRC_ADDR_LO_UNION.src_addr_31_0, (uint32_t)kSrc);
  ASSERT_EQ(back.DST_ADDR_LO_UNION.dst_addr_31_0, (uint32_t)kDst);
  return 0;
}

// put_signal_counter_impl reserves the DWORDs the compaction returns for the
// packet it builds: a copy with a signal and no wait, or, when the signal
// address is null, a copy alone.
int test_fused_put_size() {
  const auto pkt = CreateCopyWaitSignalPacketMI4(ptr(kSrc), ptr(kDst), 4096,
                                                 ptr64(kSignal), 1, false,
                                                 nullptr, 0, 0);
  uint32_t stream[19];
  ASSERT_EQ(CompactCopyWaitSignalMI4(pkt, stream),
            CopyWaitSignalMI4Dwords(false, true));
  const auto no_signal = CreateCopyWaitSignalPacketMI4(ptr(kSrc), ptr(kDst),
                                                       4096, nullptr, 1, false,
                                                       nullptr, 0, 0);
  ASSERT_EQ(CompactCopyWaitSignalMI4(no_signal, stream),
            CopyWaitSignalMI4Dwords(false, false));
  return 0;
}

// A packet whose header announces more DWORDs than remain is not read past the
// end, and a header with neither bit is not taken for a fused packet.
int test_expand_is_bounded() {
  uint32_t stream[19];
  CompactCopyWaitSignalMI4(build(true, true), stream);
  SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4 back;
  ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 18, back), 0u);
  ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 0, back), 0u);
  ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 19, back), 19u);

  CompactCopyWaitSignalMI4(build(false, true), stream);
  ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 11, back), 0u);
  ASSERT_EQ(ExpandCopyWaitSignalMI4(stream, 12, back), 12u);

  ASSERT_TRUE(IsFusedCopyWaitSignalMI4(stream[0]));
  CompactCopyWaitSignalMI4(build(false, false), stream);
  ASSERT_TRUE(!IsFusedCopyWaitSignalMI4(stream[0]));
  SDMA_PKT_COPY_LINEAR legacy = {};
  legacy.HEADER_UNION.op = SDMA_OP_COPY;
  legacy.HEADER_UNION.sub_op = SDMA_SUBOP_COPY_LINEAR;
  ASSERT_TRUE(!IsFusedCopyWaitSignalMI4(legacy.HEADER_UNION.DW_0_DATA));
  return 0;
}

namespace {

struct Visit {
  uint64_t at;
  SdmaRingPacket pkt;
  std::vector<uint32_t> dwords;
};

// Write |n| DWORDs at absolute DWORD index |at| of |ring|, wrapping.
void writeRing(std::vector<uint32_t>& ring, uint64_t at, const uint32_t* dw,
               uint32_t n) {
  for (uint32_t i = 0; i < n; ++i)
    ring[(at + i) % ring.size()] = dw[i];
}

std::vector<Visit> walk(const std::vector<uint32_t>& ring, uint64_t begin,
                        uint64_t end) {
  std::vector<Visit> visits;
  ForEachSdmaRingPacket(
    ring.data(), ring.size(), begin, end,
    [&](uint64_t at, const uint32_t* dw, const SdmaRingPacket& pkt) {
      visits.push_back({at, pkt, std::vector<uint32_t>(dw, dw + pkt.dwords)});
    });
  return visits;
}

} // namespace

// The walker reads the ring modulo its size: a fused packet straddling the end
// comes back whole, and the packets after it, past the wrap, are found at the
// right positions.
int test_ring_walk_wraps() {
  std::vector<uint32_t> ring(32, 0xdeadbeef);

  const auto fusedPkt = build(false, true);
  uint32_t fused[19];
  const uint32_t nFused = CompactCopyWaitSignalMI4(fusedPkt, fused);
  ASSERT_EQ(nFused, 12u);

  SDMA_PKT_COPY_LINEAR legacy = {};
  legacy.HEADER_UNION.op = SDMA_OP_COPY;
  legacy.HEADER_UNION.sub_op = SDMA_SUBOP_COPY_LINEAR;
  legacy.COUNT_UNION.count = 63;
  uint32_t copy[7];
  std::memcpy(copy, &legacy, sizeof(copy));

  SDMA_PKT_ATOMIC atomic = {};
  atomic.HEADER_UNION.op = SDMA_OP_ATOMIC;
  uint32_t atom[8];
  std::memcpy(atom, &atomic, sizeof(atom));

  // Absolute DWORD 58 is ring index 26: the fused packet spans 26..31 and
  // 0..5, then the copy at 6 and the atomic at 13.
  const uint64_t begin = 58;
  writeRing(ring, begin, fused, nFused);
  writeRing(ring, begin + 12, copy, 7);
  writeRing(ring, begin + 19, atom, 8);

  const auto visits = walk(ring, begin, begin + 27);
  ASSERT_EQ(visits.size(), 3u);

  ASSERT_EQ(visits[0].at, begin);
  ASSERT_TRUE(visits[0].pkt.kind == SdmaRingPacketKind::CopyWaitSignalMI4);
  ASSERT_EQ(visits[0].pkt.dwords, 12u);
  for (uint32_t i = 0; i < nFused; ++i)
    ASSERT_EQ(visits[0].dwords[i], fused[i]);
  SDMA_PKT_COPY_LINEAR_WAIT_SIGNAL_MI4 back;
  ASSERT_EQ(ExpandCopyWaitSignalMI4(visits[0].dwords.data(), 12, back), 12u);
  ASSERT_TRUE(samePacket(fusedPkt, back));

  ASSERT_EQ(visits[1].at, begin + 12);
  ASSERT_TRUE(visits[1].pkt.kind == SdmaRingPacketKind::CopyLinear);
  ASSERT_EQ(visits[1].pkt.dwords, 7u);
  ASSERT_EQ(visits[1].dwords[1], 63u);

  ASSERT_EQ(visits[2].at, begin + 19);
  ASSERT_TRUE(visits[2].pkt.kind == SdmaRingPacketKind::Atomic);
  ASSERT_EQ(visits[2].pkt.dwords, 8u);
  return 0;
}

// A packet cut off by the end of the walk is reported once, with no DWORDs,
// and nothing past the end is read; DWORDs it does not decode count as one.
int test_ring_walk_cut_off_and_unknown() {
  std::vector<uint32_t> ring(32, 0);
  uint32_t fused[19];
  CompactCopyWaitSignalMI4(build(true, true), fused);
  writeRing(ring, 20, fused, 19);

  const auto cut = walk(ring, 20, 38);
  ASSERT_EQ(cut.size(), 1u);
  ASSERT_EQ(cut[0].at, 20u);
  ASSERT_EQ(cut[0].pkt.dwords, 0u);

  // NOP padding (opcode 0) and other undecoded headers advance one DWORD.
  const auto nops = walk(ring, 7, 10);
  ASSERT_EQ(nops.size(), 3u);
  for (const auto& v : nops) {
    ASSERT_TRUE(v.pkt.kind == SdmaRingPacketKind::Unknown);
    ASSERT_EQ(v.pkt.dwords, 1u);
  }

  ASSERT_EQ(walk(ring, 5, 5).size(), 0u);
  return 0;
}

int main() {
  int failures = 0;
  failures += test_builder_round_trip_lengths();
  failures += test_builder_copy_signal_stream();
  failures += test_builder_fields();
  failures += test_builder_wait_needs_address();
  failures += test_plain_copy_is_seven_dwords();
  failures += test_fused_put_size();
  failures += test_expand_is_bounded();
  failures += test_ring_walk_wraps();
  failures += test_ring_walk_cut_off_and_unknown();
  if (failures == 0)
    std::printf("test-sdma-oss7-fused-copy: all tests passed\n");
  return failures == 0 ? 0 : 1;
}
