# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

# CPU-only unit tests for the sdma-ep endpoint. Device-side packet builders
# remain in tests/system since they require a HIP-capable GPU.

xio_add_test(
  NAME test-sdma-peer-engine
  SOURCE test-sdma-peer-engine.hip
  LABELS unit sdma
  TIMEOUT 30
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/sdma-ep
)

xio_add_test(
  NAME test-sdma-config
  SOURCE test-sdma-config.hip
  LABELS unit sdma
  TIMEOUT 30
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/sdma-ep
)

xio_add_test(
  NAME test-sdma-packet-layout
  SOURCE test-sdma-packet-layout.hip
  LABELS unit sdma
  TIMEOUT 30
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/sdma-ep
)

# Checks the OSS7 fused-copy packet, its stream layout and the ring walker,
# so it is built with the OSS7 packets whatever the build's target.
# xio_add_test already defines XIO_SDMA_OSS7 when the option is on.
xio_add_test(
  NAME test-sdma-oss7-fused-copy
  SOURCE test-sdma-oss7-fused-copy.hip
  LABELS unit sdma
  TIMEOUT 30
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/sdma-ep
)
if(NOT XIO_SDMA_OSS7)
  target_compile_definitions(test-sdma-oss7-fused-copy PRIVATE XIO_SDMA_OSS7=1)
endif()

xio_add_test(
  NAME test-sdma-queue-type
  SOURCE test-sdma-queue-type.hip
  LABELS unit sdma
  TIMEOUT 30
)
