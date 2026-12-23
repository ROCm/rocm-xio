/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Unit tests for xio::printStatistics() and xio::printHistogram(), the
 * report a full-timing run ends with. They write to std::cout, which is
 * captured here: the figures and their unit, the lines an endpoint asks for
 * and the bins of the histogram.
 */

#include <climits>
#include <cstdio>
#include <cstdlib>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#include <hip/hip_runtime.h>

#include "xio-test-assert.h"
#include "xio.h"

namespace {

// What fn writes to std::cout.
template <typename Fn>
std::string captured(Fn fn) {
  std::ostringstream text;
  std::streambuf* old = std::cout.rdbuf(text.rdbuf());
  fn();
  std::cout.rdbuf(old);
  return text.str();
}

bool has(const std::string& text, const char* part) {
  return text.find(part) != std::string::npos;
}

size_t count(const std::string& text, char c) {
  size_t n = 0;
  for (char x : text)
    n += x == c;
  return n;
}

} // namespace

int test_statistics_units() {
  // Nanoseconds: 100, 200, 300 has average 200 and deviation 81.65.
  std::string ns = captured([] {
    xio::printStatistics({100.0, 200.0, 300.0}, 3, 0, 0, 0, UINT_MAX, 0, 0);
  });
  ASSERT_TRUE(has(ns, "Iterations:                3"));
  ASSERT_TRUE(has(ns, "Minimum:              100.00 ns"));
  ASSERT_TRUE(has(ns, "Maximum:              300.00 ns"));
  ASSERT_TRUE(has(ns, "Average:              200.00 ns"));
  ASSERT_TRUE(has(ns, "Standard Dev:          81.65 ns"));
  ASSERT_TRUE(!has(ns, "Threads:"));
  ASSERT_TRUE(!has(ns, "Verify"));

  std::string us = captured([] {
    xio::printStatistics({1000.0, 3000.0}, 2, 4, 0, 0, UINT_MAX, 0, 0);
  });
  ASSERT_TRUE(has(us, "Threads:                   4"));
  ASSERT_TRUE(has(us, "Minimum:                1.00 us"));
  ASSERT_TRUE(has(us, "Average:                2.00 us"));

  std::string ms = captured([] {
    xio::printStatistics({2000000.0, 4000000.0}, 2, 0, 0, 0, UINT_MAX, 0, 0);
  });
  ASSERT_TRUE(has(ms, "Maximum:                4.00 ms"));
  return 0;
}

int test_statistics_reads_writes_and_verify() {
  // An endpoint with reads and writes shows them in place of Iterations,
  // and the verified reads only when a verification was asked for.
  std::string text = captured([] {
    xio::printStatistics({10.0, 20.0}, 12, 0, 8, 4, 8, 7, 1);
  });
  ASSERT_TRUE(has(text, "Reads:                     8"));
  ASSERT_TRUE(has(text, "Verified Reads:            8"));
  ASSERT_TRUE(has(text, "Writes:                    4"));
  ASSERT_TRUE(has(text, "Verify Passed:             7"));
  ASSERT_TRUE(has(text, "Verify Failed:             1"));
  ASSERT_TRUE(!has(text, "Iterations:"));

  std::string unverified = captured([] {
    xio::printStatistics({10.0, 20.0}, 12, 0, 8, 4, UINT_MAX, 0, 0);
  });
  ASSERT_TRUE(!has(unverified, "Verified Reads:"));

  // Nothing to report on.
  ASSERT_TRUE(captured([] {
                xio::printStatistics({}, 0, 0, 0, 0, UINT_MAX, 0, 0);
              }).empty());
  return 0;
}

int test_histogram() {
  // Sixteen durations, 0 to 1500 ns: eight bins of two each, and the
  // statistics after them.
  std::vector<double> d;
  for (int i = 0; i < 16; i++)
    d.push_back(100.0 * i);
  std::string text = captured([&] {
    xio::printHistogram(d, 16, 0, 0, 0, UINT_MAX, 0, 0);
  });
  ASSERT_TRUE(has(text, "Histogram (Runtime in ns):"));
  ASSERT_EQ(count(text, '['), static_cast<size_t>(8));
  ASSERT_TRUE(has(text, "[     0.0 -    187.5): "));
  ASSERT_TRUE(has(text, "[  1312.5 -   1500.0): "));
  ASSERT_TRUE(has(text, "Statistics:"));
  ASSERT_TRUE(has(text, "Iterations:               16"));

  // Microseconds, by the middle of the range.
  std::string us = captured([] {
    xio::printHistogram({1000.0, 2000.0, 3000.0, 4000.0}, 4, 0, 0, 0, UINT_MAX,
                        0, 0);
  });
  ASSERT_TRUE(has(us, "Histogram (Runtime in us):"));

  // One value has no range to bin.
  std::string same = captured([] {
    xio::printHistogram({5.0, 5.0, 5.0}, 3, 0, 0, 0, UINT_MAX, 0, 0);
  });
  ASSERT_TRUE(has(same, "All values are identical."));
  ASSERT_TRUE(!has(same, "["));

  ASSERT_TRUE(captured([] {
                xio::printHistogram({}, 4, 0, 0, 0, UINT_MAX, 0, 0);
              }).empty());
  ASSERT_TRUE(captured([] {
                xio::printHistogram({1.0}, 0, 0, 0, 0, UINT_MAX, 0, 0);
              }).empty());
  return 0;
}

int main() {
  int failures = 0;
  failures += test_statistics_units();
  failures += test_statistics_reads_writes_and_verify();
  failures += test_histogram();
  if (failures == 0)
    printf("PASS\n");
  return failures;
}
