/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Unit tests for the dma-buf verdict helpers (src/common/dmabuf-verdict.hpp).
 * CPU-only: no GPU, NIC, or libibverbs required.
 *
 * Fail-before/pass-after (STYLEGUIDE: bugfixes MUST include a test that
 * fails before the fix and passes after): the legacy gate hard-disabled
 * dma-buf (verdict 0) whenever the config scan could not confirm BOTH
 * options. Kernels >= 7.1 removed CONFIG_DMABUF_MOVE_NOTIFY entirely (the
 * feature is always built in - linux commit 609fc8766d68), so under the
 * legacy gate those kernels could never enable dma-buf. The frozen
 * legacy_scan_verdict() below (base SHA 3869a9f) encodes the before/after
 * delta on the same fixtures.
 */

#include <cassert>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <system_error>
#include <thread>
#include <vector>

#include "dmabuf-verdict.hpp"
#include "xio-test-assert.h"

using namespace xio::rdma_ep;

namespace {

const std::string& tmp_dir() {
  static const std::string s = std::filesystem::temp_directory_path().string();
  return s;
}

std::string fixture_path(const char* name) {
  return (std::filesystem::path(tmp_dir()) / name).string();
}

void write_fixture(const char* name, const std::string& body) {
  std::ofstream out(fixture_path(name), std::ios::binary | std::ios::trunc);
  out << body;
}

void remove_fixture(const char* name) {
  std::remove(fixture_path(name).c_str());
}

/* Frozen legacy behavior (base 3869a9f): 1 iff BOTH options are found =y
 * in a readable config file, else 0 (hard disable). Verbatim outcome
 * mapping of the pre-fix scan - the fail-before reference. */
int legacy_scan_verdict(const char* path) {
  const char kernel_opt1[] = "CONFIG_DMABUF_MOVE_NOTIFY=y";
  const char kernel_opt2[] = "CONFIG_PCI_P2PDMA=y";
  int found_opt1 = 0;
  int found_opt2 = 0;
  char buf[256];
  FILE* fp = fopen(path, "r");
  if (!fp)
    return 0;
  while (fgets(buf, sizeof(buf), fp)) {
    if (strstr(buf, kernel_opt1))
      found_opt1 = 1;
    if (strstr(buf, kernel_opt2))
      found_opt2 = 1;
    if (found_opt1 && found_opt2) {
      fclose(fp);
      return 1;
    }
  }
  fclose(fp);
  return 0;
}

/* One scan fixture: optionally write the file, assert the new helper AND
 * the legacy verdict on the same content (the encoded before/after delta). */
void check_scan(const char* name, const std::string* body, int expected_new,
                int expected_legacy) {
  std::string path = fixture_path(name);
  if (body != nullptr)
    write_fixture(name, *body);
  ASSERT_EQ(dmabuf_scan_config(path.c_str()), expected_new);
  if (body != nullptr)
    ASSERT_EQ(legacy_scan_verdict(path.c_str()), expected_legacy);
  else
    ASSERT_EQ(legacy_scan_verdict("/nonexistent-dmabuf-test-file"), 0);
  remove_fixture(name);
}

int test_scan_fixtures() {
  const std::string both =
    "# kernel config\nCONFIG_PCI_P2PDMA=y\nCONFIG_DMABUF_MOVE_NOTIFY=y\n";
  const std::string reversed =
    "CONFIG_DMABUF_MOVE_NOTIFY=y\nCONFIG_PCI_P2PDMA=y\n";
  /* Real kconfig shape for a disabled option: "# ... is not set", never "=n".
   */
  const std::string not_set_shape =
    "CONFIG_PCI_P2PDMA=y\n# CONFIG_DMABUF_MOVE_NOTIFY is not set\n";
  /* >=7.1-style: P2PDMA present, MOVE_NOTIFY gone from the Kconfig entirely. */
  const std::string ge71_style =
    "CONFIG_64BIT=y\nCONFIG_ZONE_DEVICE=y\nCONFIG_PCI_P2PDMA=y\n";
  /* Commented option: pins the pre-existing strstr substring semantics
   * (deliberately preserved - the scan is kept verbatim per the hard rule). */
  const std::string commented =
    "# CONFIG_DMABUF_MOVE_NOTIFY=y\nCONFIG_PCI_P2PDMA=y\n";
  /* Symbol wholly inside the first 255-byte fgets chunk. */
  const std::string long_within =
    "CONFIG_PCI_P2PDMA=y\nCONFIG_CMDLINE=\"quiet " + std::string(200, 'x') +
    " CONFIG_DMABUF_MOVE_NOTIFY=y\"\n";
  /* Symbol straddling the chunk boundary: starts at byte 250 of the line,
   * ends at 276 - the pre-existing chunk-loss limit of the verbatim scan,
   * DOCUMENTED, not fixed. */
  const std::string long_straddle = "CONFIG_PCI_P2PDMA=y\nCONFIG_CMDLINE=\"" +
                                    std::string(233, 'x') +
                                    "CONFIG_DMABUF_MOVE_NOTIFY=y\"\n";
  const std::string garbage = "random garbage bytes\n\x01\x02\nnot a config\n";

  check_scan("dmabuf-t-both.cfg", &both, DMABUF_SUPPORTED, 1);
  check_scan("dmabuf-t-reversed.cfg", &reversed, DMABUF_SUPPORTED, 1);
  check_scan("dmabuf-t-notset.cfg", &not_set_shape, DMABUF_UNDECIDED, 0);
  check_scan("dmabuf-t-ge71.cfg", &ge71_style, DMABUF_UNDECIDED, 0);
  check_scan("dmabuf-t-commented.cfg", &commented, DMABUF_SUPPORTED, 1);
  check_scan("dmabuf-t-longwithin.cfg", &long_within, DMABUF_SUPPORTED, 1);
  check_scan("dmabuf-t-longstraddle.cfg", &long_straddle, DMABUF_UNDECIDED, 0);
  const std::string empty_cfg = "";
  check_scan("dmabuf-t-empty.cfg", &empty_cfg, DMABUF_UNDECIDED, 0);
  check_scan("dmabuf-t-garbage.cfg", &garbage, DMABUF_UNDECIDED, 0);
  check_scan("dmabuf-t-absent-does-not-exist.cfg", nullptr, DMABUF_UNDECIDED,
             0);

  /* NULL path: no crash. */
  ASSERT_EQ(dmabuf_scan_config(nullptr), DMABUF_UNDECIDED);

  /* Directory as path (glibc: fopen succeeds, fgets fails): UNDECIDED, no
   * crash, no fd leak - 100 iterations; the helper closes fp on every path. */
  for (int i = 0; i < 100; ++i)
    ASSERT_EQ(dmabuf_scan_config(tmp_dir().c_str()), DMABUF_UNDECIDED);

  /* Symlink to a good file: followed transparently. */
  std::error_code ec;
  std::filesystem::remove(fixture_path("dmabuf-t-good.cfg"), ec);
  write_fixture("dmabuf-t-good.cfg", both);
  std::filesystem::remove(fixture_path("dmabuf-t-link.cfg"), ec);
  std::filesystem::create_symlink(fixture_path("dmabuf-t-good.cfg"),
                                  fixture_path("dmabuf-t-link.cfg"), ec);
  ASSERT_EQ(dmabuf_scan_config(fixture_path("dmabuf-t-link.cfg").c_str()),
            DMABUF_SUPPORTED);

  /* Self-referencing symlink (ELOOP): the portable "open fails" fixture -
   * chmod-000 is vacuous because CI runs as root (plan Sec 11 PV4). */
  std::filesystem::remove(fixture_path("dmabuf-t-loop.cfg"), ec);
  std::filesystem::create_symlink(fixture_path("dmabuf-t-loop.cfg"),
                                  fixture_path("dmabuf-t-loop.cfg"), ec);
  ASSERT_EQ(dmabuf_scan_config(fixture_path("dmabuf-t-loop.cfg").c_str()),
            DMABUF_UNDECIDED);

  remove_fixture("dmabuf-t-good.cfg");
  remove_fixture("dmabuf-t-link.cfg");
  remove_fixture("dmabuf-t-loop.cfg");
  return 0;
}

int test_classify_errno() {
  /* NO family: the reachable "kernel/provider says no" capability answers. */
  ASSERT_EQ(dmabuf_classify_errno(EOPNOTSUPP), DMABUF_ERRNO_NO_FAMILY);
  ASSERT_EQ(dmabuf_classify_errno(ENOSYS), DMABUF_ERRNO_NO_FAMILY);
  ASSERT_EQ(dmabuf_classify_errno(EPROTONOSUPPORT), DMABUF_ERRNO_NO_FAMILY);
  /* ENOTSUP is the same value as EOPNOTSUPP on Linux (documented alias -
   * the classifier deliberately does not list both: duplicate case value). */
  ASSERT_EQ(ENOTSUP, EOPNOTSUPP);
  ASSERT_EQ(dmabuf_classify_errno(ENOTSUP), DMABUF_ERRNO_NO_FAMILY);
  /* NOT_DECISIVE: caller-side or transient - must NEVER latch a verdict.
   * err==0 is included: a missed errno capture must not latch UNSUPPORTED. */
  const int not_decisive[] = {EINVAL, EFAULT, EBADF,     ENOMEM, ETIMEDOUT,
                              EBADFD, EAGAIN, EINTR,     EPERM,  EACCES,
                              ENODEV, ENXIO,  EOVERFLOW, ENFILE, EMFILE,
                              0,      12345};
  for (size_t i = 0; i < sizeof(not_decisive) / sizeof(not_decisive[0]); ++i)
    ASSERT_EQ(dmabuf_classify_errno(not_decisive[i]),
              DMABUF_ERRNO_NOT_DECISIVE);
  return 0;
}

int test_latch_transitions() {
  DmabufVerdictLatch latch;
  /* Fresh: success latches SUPPORTED once; later successes are silent
   * (CAS-gated logging - plan Sec 14 A40). */
  ASSERT_EQ(latch.decide(true, 0), DMABUF_OUTCOME_LATCHED_SUPPORTED);
  ASSERT_EQ(latch.load(), DMABUF_SUPPORTED);
  ASSERT_EQ(latch.decide(true, 0), DMABUF_OUTCOME_UNCHANGED);
  /* A caller-side errno never rewrites a decided verdict. */
  ASSERT_EQ(latch.decide(false, EINVAL), DMABUF_OUTCOME_UNCHANGED);
  ASSERT_EQ(latch.load(), DMABUF_SUPPORTED);

  DmabufVerdictLatch l2;
  /* Fresh: NO-family failure latches UNSUPPORTED; TERMINAL - a later
   * success does NOT re-promote (C21). */
  ASSERT_EQ(l2.decide(false, EOPNOTSUPP), DMABUF_OUTCOME_LATCHED_UNSUPPORTED);
  ASSERT_EQ(l2.load(), DMABUF_UNSUPPORTED);
  ASSERT_EQ(l2.decide(true, 0), DMABUF_OUTCOME_UNCHANGED);
  ASSERT_EQ(l2.decide(false, EOPNOTSUPP), DMABUF_OUTCOME_UNCHANGED);

  DmabufVerdictLatch l3;
  /* Fresh: caller-side errno does NOT latch; a later decisive attempt can
   * still decide (R5/C16). */
  ASSERT_EQ(l3.decide(false, EINVAL), DMABUF_OUTCOME_UNCHANGED);
  ASSERT_EQ(l3.load(), DMABUF_UNDECIDED);
  ASSERT_EQ(l3.decide(false, EPROTONOSUPPORT),
            DMABUF_OUTCOME_LATCHED_UNSUPPORTED);
  ASSERT_EQ(l3.load(), DMABUF_UNSUPPORTED);
  return 0;
}

int test_latch_demotion_d6() {
  /* Config-fast-path-like SUPPORTED meeting a measured refusal: demote
   * (D6), then terminal. */
  DmabufVerdictLatch latch;
  latch.store(DMABUF_SUPPORTED); /* stands in for the config fast path */
  ASSERT_EQ(latch.decide(false, EOPNOTSUPP), DMABUF_OUTCOME_DEMOTED);
  ASSERT_EQ(latch.load(), DMABUF_UNSUPPORTED);
  ASSERT_EQ(latch.decide(false, EOPNOTSUPP), DMABUF_OUTCOME_UNCHANGED);
  ASSERT_EQ(latch.decide(true, 0), DMABUF_OUTCOME_UNCHANGED);
  /* A non-decisive errno never demotes (N6/A24). */
  DmabufVerdictLatch l2;
  l2.store(DMABUF_SUPPORTED);
  ASSERT_EQ(l2.decide(false, EINVAL), DMABUF_OUTCOME_UNCHANGED);
  ASSERT_EQ(l2.load(), DMABUF_SUPPORTED);
  return 0;
}

int test_latch_race() {
  /* 8 threads hammering a shared latch: the final verdict must be one of
   * the two latched states and stable (single-latch CAS). Threads-in-unit-
   * tests precedent: test-ep-launch-cpu-threads.hip. */
  DmabufVerdictLatch latch;
  std::vector<std::thread> threads;
  for (int t = 0; t < 8; ++t) {
    threads.emplace_back([&latch, t] {
      for (int i = 0; i < 2000; ++i) {
        if ((i + t) % 3 == 0)
          latch.decide(true, 0);
        else if ((i + t) % 3 == 1)
          latch.decide(false, EOPNOTSUPP);
        else
          latch.decide(false, EINVAL); /* non-decisive: never latches */
      }
    });
  }
  for (size_t i = 0; i < threads.size(); ++i)
    threads[i].join();
  int final_v = latch.load();
  int ok = (final_v == DMABUF_SUPPORTED || final_v == DMABUF_UNSUPPORTED) ? 1
                                                                          : 0;
  ASSERT_EQ(ok, 1);
  ASSERT_EQ(latch.load(), final_v); /* stable */
  return 0;
}

int test_accessor_truth_table() {
  /* R1 guard + normalization (A2): 6 rows. */
  ASSERT_EQ(dmabuf_accessor_value(DMABUF_UNDECIDED, false), DMABUF_UNSUPPORTED);
  ASSERT_EQ(dmabuf_accessor_value(DMABUF_UNSUPPORTED, false),
            DMABUF_UNSUPPORTED);
  ASSERT_EQ(dmabuf_accessor_value(DMABUF_SUPPORTED, false), DMABUF_UNSUPPORTED);
  ASSERT_EQ(dmabuf_accessor_value(DMABUF_UNSUPPORTED, true),
            DMABUF_UNSUPPORTED);
  ASSERT_EQ(dmabuf_accessor_value(DMABUF_UNDECIDED, true), DMABUF_SUPPORTED);
  ASSERT_EQ(dmabuf_accessor_value(DMABUF_SUPPORTED, true), DMABUF_SUPPORTED);
  return 0;
}

} // namespace

int main() {
  test_scan_fixtures();
  test_classify_errno();
  test_latch_transitions();
  test_latch_demotion_d6();
  test_latch_race();
  test_accessor_truth_table();
  return 0;
}