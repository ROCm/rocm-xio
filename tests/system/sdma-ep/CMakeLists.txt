# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

# System tests for the sdma-ep endpoint. They skip (exit code 77) without
# what they need.

# Two GPUs with peer access, and /dev/kfd.
xio_add_test(
  NAME test-sdma-host-channels
  SOURCE test-sdma-host-channels.hip
  LABELS system sdma
  TIMEOUT 60
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/sdma-ep
  GPU
)

# A GPU. Only a build with the OSS7 packets has the fused copy it checks.
if(XIO_SDMA_OSS7)
  xio_add_test(
    NAME test-sdma-oss7-reservation
    SOURCE test-sdma-oss7-reservation.hip
    LABELS system sdma
    TIMEOUT 30
    INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/sdma-ep
    GPU
  )
endif()
