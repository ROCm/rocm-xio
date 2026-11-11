# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

# System test aggregator -- tests here require a
# HIP-capable GPU and are labelled "system".

add_subdirectory(test-ep)
add_subdirectory(coherence)
add_subdirectory(nvme-ep)
add_subdirectory(sdma-ep)

if(GDA_BNXT OR GDA_MLX5 OR GDA_IONIC)
  add_subdirectory(rdma-ep)
endif()

if(XIO_SDMA_OSS7)
  xio_add_test(
    NAME test-sdma-oss7-reservation
    SOURCE sdma-ep/test-sdma-oss7-reservation.hip
    LABELS system sdma
    TIMEOUT 30
    INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/sdma-ep
    GPU
  )
endif()
