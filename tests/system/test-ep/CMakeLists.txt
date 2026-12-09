# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

# System-level tests for test-ep (``tests/system/test-ep``).  They link
# against the full library; emulate paths exercise the endpoint without a
# HIP GPU at runtime, so omit the ``system`` label (that label is reserved
# for tests that require a ROCm device, such as coherence stress).

xio_add_test(
  NAME test-ep-emulate
  SOURCE test-ep-emulate.hip
  LABELS test-ep
  TIMEOUT 120
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/test-ep
)

# Multi-thread emulation: hits the per-thread SQ/CQ indexing.
xio_add_test(
  NAME test-ep-emulate-multithread
  SOURCE test-ep-emulate-multithread.hip
  LABELS test-ep
  TIMEOUT 120
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/test-ep
)

# Asserts that startTimes / endTimes / XioTimingStats are
# populated by the emulation path (the timing harness self-test).
xio_add_test(
  NAME test-ep-emulate-timing
  SOURCE test-ep-emulate-timing.hip
  LABELS test-ep
  TIMEOUT 120
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/test-ep
)

# Asserts that a fixed CPU response delay is actually honoured.
xio_add_test(
  NAME test-ep-emulate-delay
  SOURCE test-ep-emulate-delay.hip
  LABELS test-ep
  TIMEOUT 120
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/test-ep
)
