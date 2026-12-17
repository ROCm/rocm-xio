# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

# Unit and hardware tests for the rdma-ep endpoint
# (GDA-based).

# CPU-only unit tests (no GPU or NIC required)
xio_add_test(
  NAME test-rdma-config
  SOURCE test-rdma-config.hip
  LABELS unit rdma
  TIMEOUT 30
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/rdma-ep
)

xio_add_test(
  NAME test-rdma-vendors
  SOURCE test-rdma-vendors.hip
  LABELS unit rdma
  TIMEOUT 30
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/rdma-ep
)

xio_add_test(
  NAME test-rdma-endian
  SOURCE test-rdma-endian.hip
  LABELS unit rdma
  TIMEOUT 30
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/rdma-ep
)

xio_add_test(
  NAME test-rdma-common
  SOURCE test-rdma-common.hip
  LABELS unit rdma
  TIMEOUT 30
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/rdma-ep
)

xio_add_test(
  NAME test-rdma-backend-config
  SOURCE test-rdma-backend-config.hip
  LABELS unit rdma
  TIMEOUT 30
  INCLUDE_DIRS
    ${CMAKE_SOURCE_DIR}/src/endpoints/rdma-ep
    ${CMAKE_SOURCE_DIR}/src/common
)

# BNXT queue sizing math (CPU-only, no GPU or NIC)
xio_add_test(
  NAME test-bnxt-sizing
  SOURCE test-bnxt-sizing.hip
  LABELS unit rdma
  TIMEOUT 30
  INCLUDE_DIRS
    ${CMAKE_SOURCE_DIR}/src/endpoints/rdma-ep
    ${CMAKE_SOURCE_DIR}/src/endpoints/rdma-ep/bnxt
)

# The initial PSN of a QP: ROCXIO_LOCAL_PSN is sent from and advertised, the
# peer's is expected, with modify_qp replaced by a fake (CPU-only)
xio_add_test(
  NAME test-rdma-psn
  SOURCE test-rdma-psn.hip
  LABELS unit rdma
  TIMEOUT 30
  INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/endpoints/rdma-ep
)

# DMA-BUF verdict helpers (CPU-only; src/common and tests/unit/common are
# on the include path automatically via xio_add_test)
xio_add_test(
  NAME test-dmabuf-verdict
  SOURCE test-dmabuf-verdict.hip
  LABELS unit rdma
  TIMEOUT 30
)

# How IBVWrapper::reg_mr() uses dma-buf, with the verbs functions and the GPU
# runtime replaced by fakes (CPU-only)
xio_add_test(
  NAME test-ibv-wrapper-dmabuf
  SOURCE test-ibv-wrapper-dmabuf.hip
  LABELS unit rdma
  TIMEOUT 30
)

# Hardware setup fixture (runs once before all
# hardware tests via FIXTURES_REQUIRED)
if(GDA_BNXT OR GDA_IONIC OR GDA_ERNIC)
  add_test(NAME rdma-hw-setup
    COMMAND sudo
      ${CMAKE_SOURCE_DIR}/scripts/test/setup-rdma-loopback.sh)
  set_tests_properties(rdma-hw-setup PROPERTIES
    FIXTURES_SETUP RDMA_HW
    LABELS "hardware;fixture"
    TIMEOUT 60
    SKIP_RETURN_CODE 77)
endif()

# Hardware integration tests (require NIC + GPU). These tests launch GPU
# kernels that call device functions from librocm-xio directly (cross-TU
# device calls). With shared libraries the device code is resolved inside the
# .so and cross-DSO device linking is not supported by HIP, so these targets are
# static-only.
if(NOT BUILD_SHARED_LIBS)
if(GDA_BNXT OR GDA_MLX5 OR GDA_IONIC)
  xio_add_test(
    NAME test-rdma-loopback
    SOURCE test-rdma-loopback.hip
    LABELS hardware rdma
    GPU
    INCLUDE_DIRS
      ${CMAKE_SOURCE_DIR}/src/endpoints/rdma-ep
      ${CMAKE_CURRENT_SOURCE_DIR}
  )
  set_tests_properties(test-rdma-loopback PROPERTIES
    FIXTURES_REQUIRED RDMA_HW)

  # Seed-parameterized sweep tests
  foreach(seed RANGE 1 5)
    add_test(
      NAME test-rdma-loopback-seed${seed}
      COMMAND test-rdma-loopback
        --seed ${seed} --size 256)
    set_tests_properties(
      test-rdma-loopback-seed${seed}
      PROPERTIES
        LABELS "hardware;rdma;sweep"
        TIMEOUT 300
        RESOURCE_GROUPS "gpus:1"
        SKIP_RETURN_CODE 77
        FIXTURES_REQUIRED RDMA_HW)
  endforeach()
endif()

if(GDA_BNXT OR GDA_MLX5 OR GDA_IONIC OR GDA_ERNIC)
  xio_add_test(
    NAME test-rdma-2node
    SOURCE test-rdma-2node.hip
    LABELS hardware rdma
    GPU
    INCLUDE_DIRS
      ${CMAKE_SOURCE_DIR}/src/endpoints/rdma-ep
      ${CMAKE_SOURCE_DIR}/src/common
      ${CMAKE_CURRENT_SOURCE_DIR}
  )
  set_tests_properties(test-rdma-2node PROPERTIES
    FIXTURES_REQUIRED RDMA_HW
    SKIP_RETURN_CODE 77)
endif()
endif() # NOT BUILD_SHARED_LIBS

if(GDA_ERNIC)
  xio_add_test(
    NAME test-rdma-ernic-loopback
    SOURCE test-rdma-ernic-loopback.hip
    LABELS hardware rdma
    GPU
    INCLUDE_DIRS
      ${CMAKE_SOURCE_DIR}/src/endpoints/rdma-ep
  )
  set_tests_properties(test-rdma-ernic-loopback
    PROPERTIES FIXTURES_REQUIRED RDMA_HW)
endif()
