/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Derived from ROCm/rocSHMEM src/gda/backend_gda.cpp, adapted for rocm-xio.
 * Simplified from full-mesh PE topology to single-endpoint model.
 * This file handles IB device setup, QP/CQ creation, and QP state transitions
 * for a single connection (1 QP, 1 CQ pair).
 */

#include "gda-backend.hpp"

#include <cassert>
#include <climits>
#include <cstdio>
#include <cstring>

#include <hip/hip_runtime.h>

#include <dlfcn.h>
#include <unistd.h>

#include "ibv-wrapper.hpp"
#include "queue-pair.hpp"
#include "rdma-common.h"
#include "rdma-topology.hpp"
#include "xio-env.h"
#include "xio-rdma-check.h"
#include "xio.h"

#if defined(GDA_BNXT)
#include "bnxt/bnxt-provider.hpp"
#endif

#if defined(GDA_ERNIC)
#include "rocm-ernic/ernic-provider.hpp"
#endif

namespace xio {
namespace rdma_ep {

#define XIO_CHECK_ZERO(expr, msg)                                              \
  _XIO_CHECK_ZERO("rdma_ep", (expr), (msg), abort())
#define XIO_CHECK_NNULL(expr, msg)                                             \
  _XIO_CHECK_NNULL("rdma_ep", (expr), (msg), abort())

Backend::Backend(const BackendConfig& config) : config_(config) {
  // Configurable local initial send PSN (default 0), masked to 24 bits.
  local_psn_ = static_cast<uint32_t>(xio::getEnvInt("ROCXIO_LOCAL_PSN", 0)) &
               0xFFFFFFu;
}

Backend::~Backend() {
  shutdown();
}

int Backend::init() {
  if (!ibv.is_initialized) {
    fprintf(stderr,
            "rdma_ep: IBV wrapper not initialized. Cannot init backend.\n");
    return -1;
  }

  open_dv_libs();
  open_ib_device();
#if defined(GDA_MLX5)
  devx_queues_ = provider_ == Provider::MLX5 &&
                 config_.queue_mem == QueueMemMode::DEVICE_VRAM;
  if (devx_queues_ && port_attr_.link_layer == IBV_LINK_LAYER_ETHERNET) {
    // The DevX path has no RoCE addressing; keep the host-memory queues
    fprintf(stderr, "rdma_ep: mlx5 queues in GPU memory need an InfiniBand "
                    "port; using host-memory queues.\n");
    devx_queues_ = false;
  }
#endif
  create_queues();

  bool have_qp = qp_ != nullptr;
#if defined(GDA_MLX5)
  have_qp = have_qp || devx_ != nullptr;
#endif
  if (!have_qp) {
    fprintf(stderr, "rdma_ep: QP creation failed.\n");
    return -1;
  }

  if (config_.loopback) {
#if defined(GDA_MLX5)
    if (devx_) {
      DestInfo self = get_local_dest_info();
      if (mlx5_devx_connect(self) != 0)
        return -1;
      setup_gpu_qp();
      return 0;
    }
#endif
    setup_qp_loopback();

#if defined(GDA_MLX5)
    if (provider_ == Provider::MLX5) {
      int smoke = mlx5_cpu_loopback_smoke_test();
      if (smoke != 0) {
        fprintf(stderr, "rdma_ep: MLX5 CPU loopback "
                        "smoke test failed. QP or NIC "
                        "may not be functional.\n");
        return -1;
      }
    }
#endif
  }

  // On rocjitsu emulated GPU, hipMalloc (called by setup_gpu_qp) triggers
  // amdgpu_vm_make_compute WARN_ON which corrupts the process heap.
  // Detect emulated GPU via sysfs (emu_mode=1) without calling any HIP
  // functions that could trigger the compute VM path.
  // Skip GPU QP setup; the loopback path handles null gpu_qp gracefully.
  {
    int emu_mode = 0;
    FILE* f = fopen("/sys/module/amdgpu/parameters/emu_mode", "r");
    if (f) {
      (void)fscanf(f, "%d", &emu_mode);
      fclose(f);
    }
    if (emu_mode != 0) {
      fprintf(stderr,
              "rdma_ep: rocjitsu emulated GPU detected"
              " (emu_mode=%d) — skipping GPU QP setup\n",
              emu_mode);
      return 0;
    }
  }
  setup_gpu_qp();
  return 0;
}

void Backend::shutdown() {
  cleanup_gpu_qp();

#if defined(GDA_BNXT)
  if (provider_ == Provider::BNXT)
    bnxt_cleanup();
#endif

#if defined(GDA_MLX5)
  if (provider_ == Provider::MLX5) {
    mlx5_devx_cleanup();
    mlx5_cleanup();
  }
#endif

  if (qp_) {
    ibv.destroy_qp(qp_);
    qp_ = nullptr;
  }
  if (cq_) {
    ibv.destroy_cq(cq_);
    cq_ = nullptr;
  }
  if (heap_mr_) {
    ibv.dereg_mr(heap_mr_);
    heap_mr_ = nullptr;
  }
  if (pd_parent_) {
    ibv.dealloc_pd(pd_parent_);
    pd_parent_ = nullptr;
  }
  if (pd_) {
    ibv.dealloc_pd(pd_);
    pd_ = nullptr;
  }
  if (context_) {
    ibv.close_device(context_);
    context_ = nullptr;
  }

  close_dv_libs();
}

void Backend::open_dv_libs() {
  Provider requested = config_.provider;
  provider_ = Provider::UNKNOWN;

#if defined(GDA_BNXT)
  if (provider_ == Provider::UNKNOWN &&
      (requested == Provider::UNKNOWN || requested == Provider::BNXT)) {
    if (bnxt_dv_dl_init() == 0) {
      provider_ = Provider::BNXT;
      fprintf(stderr, "rdma_ep: BNXT DV library loaded.\n");
    } else {
      fprintf(stderr, "rdma_ep: BNXT DV library not available.\n");
    }
  }
#endif

#if defined(GDA_MLX5)
  if (provider_ == Provider::UNKNOWN &&
      (requested == Provider::UNKNOWN || requested == Provider::MLX5)) {
    if (mlx5_dv_dl_init() == 0) {
      provider_ = Provider::MLX5;
      fprintf(stderr, "rdma_ep: MLX5 DV library "
                      "loaded.\n");
    } else {
      fprintf(stderr, "rdma_ep: MLX5 DV library "
                      "not available.\n");
    }
  }
#endif

#if defined(GDA_IONIC)
  if (provider_ == Provider::UNKNOWN &&
      (requested == Provider::UNKNOWN || requested == Provider::IONIC)) {
    if (ionic_dv_dl_init() == 0) {
      provider_ = Provider::IONIC;
      fprintf(stderr, "rdma_ep: IONIC DV library "
                      "loaded.\n");
    } else {
      fprintf(stderr, "rdma_ep: IONIC DV library "
                      "not available.\n");
    }
  }
#endif

#if defined(GDA_ERNIC)
  if (provider_ == Provider::UNKNOWN &&
      (requested == Provider::UNKNOWN || requested == Provider::ROCM_ERNIC)) {
    if (ernic_dv_dl_init() == 0) {
      provider_ = Provider::ROCM_ERNIC;
      fprintf(stderr, "rdma_ep: ERNIC DV library "
                      "loaded.\n");
    } else {
      fprintf(stderr, "rdma_ep: ERNIC DV library "
                      "not available.\n");
    }
  }
#endif

  if (provider_ == Provider::UNKNOWN) {
    fprintf(stderr, "rdma_ep: No DV library available."
                    " Using standard ibverbs path"
                    " (GPU kernel will not run).\n");
  }
}

void Backend::close_dv_libs() {
  if (dv_handle_) {
    dlclose(dv_handle_);
    dv_handle_ = nullptr;
  }
}

void Backend::open_ib_device() {
  int num_devices = 0;
  struct ibv_device** device_list = ibv.get_device_list(&num_devices);
  XIO_CHECK_NNULL(device_list, "ibv_get_device_list");

  if (num_devices == 0) {
    fprintf(stderr, "rdma_ep: No IB devices found.\n");
    ibv.free_device_list(device_list);
    abort();
  }

  // Use topology to find closest NIC to GPU
  const char* dev_name = nullptr;
  int nic_idx = GetClosestNicToGpu(config_.gpu_device_id, config_.hca_list,
                                   &dev_name);

  if (nic_idx >= 0 && dev_name) {
    for (int i = 0; i < num_devices; i++) {
      const char* name = ibv.get_device_name(device_list[i]);
      if (name && strcmp(name, dev_name) == 0) {
        device_ = device_list[i];
        break;
      }
    }
    free(const_cast<char*>(dev_name));
  }

  if (!device_ && config_.hca_list) {
    for (int i = 0; i < num_devices; i++) {
      const char* name = ibv.get_device_name(device_list[i]);
      if (name && strcmp(name, config_.hca_list) == 0) {
        device_ = device_list[i];
        fprintf(stderr,
                "rdma_ep: Matched device by name:"
                " %s\n",
                name);
        break;
      }
    }
  }

  if (!device_) {
    fprintf(stderr, "rdma_ep: Using first available"
                    " IB device.\n");
    device_ = device_list[0];
  }

  context_ = ibv.open_device(device_);
  XIO_CHECK_NNULL(context_, "ibv_open_device");

  int err = ibv.query_device(context_, &device_attr_);
  XIO_CHECK_ZERO(err, "ibv_query_device");

  fprintf(stderr,
          "rdma_ep: Opened device: %s (vendor=0x%x, part=0x%x, fw=%s)\n",
          ibv.get_device_name(device_), device_attr_.vendor_id,
          device_attr_.vendor_part_id, device_attr_.fw_ver);

  pd_ = ibv.alloc_pd(context_);
  XIO_CHECK_NNULL(pd_, "ibv_alloc_pd");

  err = ibv.query_port(context_, port_, &port_attr_);
  XIO_CHECK_ZERO(err, "ibv_query_port");

  gid_index_ = SelectBestGid(context_, port_);
  if (gid_index_ < 0) {
    fprintf(stderr,
            "rdma_ep: Warning: could not auto-select GID index, using 0.\n");
    gid_index_ = 0;
  }

  err = ibv.query_gid(context_, port_, gid_index_, &local_gid_);
  XIO_CHECK_ZERO(err, "ibv_query_gid");

  ibv.free_device_list(device_list);
}

void Backend::create_queues() {
  int ncqes = config_.cq_depth;
  if (provider_ == Provider::IONIC && ncqes < 8192)
    ncqes = 8192;

#if defined(GDA_MLX5)
  if (provider_ == Provider::MLX5 && devx_queues_) {
    if (mlx5_devx_create_queues() != 0)
      mlx5_devx_cleanup(); // leaves devx_ null: init() reports the failure
    return;
  }
#endif

#if defined(GDA_BNXT)
  if (provider_ == Provider::BNXT) {
    bnxt_create_cqs(ncqes);
    bnxt_create_qps(config_.sq_depth);
    fprintf(stderr, "rdma_ep: Created QP num=%u via BNXT DV, SQ depth=%d\n",
            qp_ ? qp_->qp_num : 0, config_.sq_depth);
    return;
  }
#endif

#if defined(GDA_ERNIC)
  if (provider_ == Provider::ROCM_ERNIC) {
    ernic_create_cqs(ncqes);
    ernic_create_qps(config_.sq_depth);
    fprintf(stderr,
            "rdma_ep: Created QP num=%u "
            "via ERNIC DV, SQ depth=%d\n",
            qp_ ? qp_->qp_num : 0, config_.sq_depth);
    return;
  }
#endif

#if defined(GDA_IONIC)
  if (provider_ == Provider::IONIC) {
    ionic_create_cqs(ncqes);
    if (!cq_) {
      fprintf(stderr, "rdma_ep: ionic CQ creation failed"
                      " -- is this an ionic device?\n");
      return;
    }

    struct ibv_qp_init_attr_ex qp_init;
    fill_rc_qp_init_attr(&qp_init, pd_parent_ ? pd_parent_ : pd_, cq_,
                         config_.sq_depth, 1, 1, config_.inline_threshold);

    errno = 0;
    qp_ = ibv.create_qp_ex(context_, &qp_init);
    if (!qp_) {
      fprintf(stderr,
              "rdma_ep: ibv_create_qp_ex failed"
              " (errno=%d: %s)\n",
              errno, strerror(errno));
      return;
    }

    fprintf(stderr,
            "rdma_ep: Created QP num=%u "
            "via IONIC, SQ depth=%d\n",
            qp_->qp_num, config_.sq_depth);
    return;
  }
#endif

  // Standard ibverbs path for non-DV providers
  cq_ = ibv.create_cq(context_, ncqes, nullptr, nullptr, 0);
  XIO_CHECK_NNULL(cq_, "ibv_create_cq");

  struct ibv_qp_init_attr_ex qp_init;
  fill_rc_qp_init_attr(&qp_init, pd_, cq_, config_.sq_depth, 0, 0,
                       config_.inline_threshold);

  errno = 0;
  qp_ = ibv.create_qp_ex(context_, &qp_init);
  if (!qp_) {
    fprintf(stderr,
            "rdma_ep: ibv_create_qp_ex failed"
            " (errno=%d: %s)."
            " DV library required.\n",
            errno, strerror(errno));
    return;
  }

  fprintf(stderr,
          "rdma_ep: Created QP num=%u,"
          " SQ depth=%d, CQ depth=%d\n",
          qp_->qp_num, config_.sq_depth, ncqes);
}

void Backend::setup_qp_loopback() {
  DestInfo loopback;
  loopback.lid = port_attr_.lid;
  loopback.qpn = qp_->qp_num;
  loopback.psn = local_psn_;
  loopback.gid = local_gid_;

  modify_qp_reset_to_init();
  modify_qp_init_to_rtr(loopback);
  modify_qp_rtr_to_rts();

  fprintf(stderr, "rdma_ep: QP connected in loopback mode (QPN=%u)\n",
          qp_->qp_num);
}

void Backend::modify_qp_reset_to_init() {
  struct ibv_qp_attr attr;
  memset(&attr, 0, sizeof(attr));

  attr.qp_state = IBV_QPS_INIT;
  attr.pkey_index = 0;
  attr.port_num = port_;
  attr.qp_access_flags = IBV_ACCESS_REMOTE_WRITE | IBV_ACCESS_LOCAL_WRITE |
                         IBV_ACCESS_REMOTE_READ | IBV_ACCESS_REMOTE_ATOMIC;

  int attr_mask = IBV_QP_STATE | IBV_QP_PKEY_INDEX | IBV_QP_PORT |
                  IBV_QP_ACCESS_FLAGS;

  int err = modify_qp_dispatch(provider_, qp_, &attr, attr_mask);
  XIO_CHECK_ZERO(err, "modify_qp (RESET->INIT)");
}

void Backend::modify_qp_init_to_rtr(const DestInfo& remote) {
  struct ibv_qp_attr attr;
  memset(&attr, 0, sizeof(attr));

  attr.qp_state = IBV_QPS_RTR;
  attr.path_mtu = port_attr_.active_mtu;
  attr.min_rnr_timer = 12;
  attr.ah_attr.port_num = port_;
  attr.rq_psn = remote.psn;
  attr.dest_qp_num = remote.qpn;

  attr.max_dest_rd_atomic = rd_atomic_cap(provider_, device_attr_);

  if (port_attr_.link_layer == IBV_LINK_LAYER_ETHERNET) {
    attr.ah_attr.grh.sgid_index = gid_index_;
    attr.ah_attr.is_global = 1;
    attr.ah_attr.grh.hop_limit = 1;
    attr.ah_attr.sl = 1;
    attr.ah_attr.grh.traffic_class = config_.traffic_class;
    memcpy(&attr.ah_attr.grh.dgid, &remote.gid, 16);
  } else {
    attr.ah_attr.dlid = remote.lid;
    attr.ah_attr.sl = 0;
    attr.ah_attr.is_global = 1;
    attr.ah_attr.grh.sgid_index = gid_index_;
    attr.ah_attr.grh.hop_limit = 1;
    attr.ah_attr.grh.traffic_class = config_.traffic_class;
    memcpy(&attr.ah_attr.grh.dgid, &remote.gid, 16);
  }

  int attr_mask = IBV_QP_STATE | IBV_QP_PATH_MTU | IBV_QP_RQ_PSN |
                  IBV_QP_DEST_QPN | IBV_QP_AV | IBV_QP_MAX_DEST_RD_ATOMIC |
                  IBV_QP_MIN_RNR_TIMER;

  int err = modify_qp_dispatch(provider_, qp_, &attr, attr_mask);
  XIO_CHECK_ZERO(err, "modify_qp (INIT->RTR)");
}

void Backend::modify_qp_rtr_to_rts() {
  struct ibv_qp_attr attr;
  memset(&attr, 0, sizeof(attr));

  attr.qp_state = IBV_QPS_RTS;
  attr.sq_psn = local_psn_;
  attr.timeout = 14;
  attr.retry_cnt = 7;
  attr.rnr_retry = 7;

  attr.max_rd_atomic = rd_atomic_cap(provider_, device_attr_);

  int attr_mask = IBV_QP_STATE | IBV_QP_SQ_PSN | IBV_QP_MAX_QP_RD_ATOMIC |
                  IBV_QP_TIMEOUT | IBV_QP_RETRY_CNT | IBV_QP_RNR_RETRY;

  int err = modify_qp_dispatch(provider_, qp_, &attr, attr_mask);
  XIO_CHECK_ZERO(err, "modify_qp (RTR->RTS)");
}

int Backend::ibv_mtu_to_int(enum ibv_mtu mtu) {
  switch (mtu) {
    case IBV_MTU_256:
      return 256;
    case IBV_MTU_512:
      return 512;
    case IBV_MTU_1024:
      return 1024;
    case IBV_MTU_2048:
      return 2048;
    case IBV_MTU_4096:
      return 4096;
    default:
      return -1;
  }
}

// ibv_alloc_parent_domain callbacks -- signature fixed by libibverbs ABI.
// Equivalent to allocDeviceMemory(XIO_DEVICE_MEM_UNCACHED).
void* Backend::pd_alloc_device_uncached(struct ibv_pd* pd, void* pd_context,
                                        size_t size, size_t alignment,
                                        uint64_t resource_type) {
  (void)pd;
  (void)pd_context;
  (void)alignment;
  (void)resource_type;
  void* dev_ptr = nullptr;
  hipError_t err = hipExtMallocWithFlags(&dev_ptr, size,
                                         hipDeviceMallocUncached);
  if (err != hipSuccess) {
    fprintf(stderr,
            "rdma_ep: hipExtMallocWithFlags"
            " failed: %s\n",
            hipGetErrorString(err));
    return nullptr;
  }
  memset(dev_ptr, 0, size);
  return dev_ptr;
}

void* Backend::pd_alloc_host_pinned(struct ibv_pd* pd, void* pd_context,
                                    size_t size, size_t alignment,
                                    uint64_t resource_type) {
  (void)pd;
  (void)pd_context;
  (void)resource_type;
  // hipHostMalloc (any flags) triggers amdgpu_vm_make_compute on the rocjitsu
  // emulated GPU which fires a kernel WARN_ON and corrupts the process heap.
  // Use posix_memalign instead: the memory is guest memfd-backed and accessible
  // to the ionic vfio-user RDMA device via QEMU's DMA path.
  void* host_ptr = nullptr;
  size_t align = (alignment > 0) ? alignment : 64;
  if (posix_memalign(&host_ptr, align, size) != 0 || !host_ptr)
    return nullptr;
  memset(host_ptr, 0, size);
  return host_ptr;
}

// Equivalent to freeDeviceMemory(XIO_DEVICE_MEM_HIP).
void Backend::pd_release(struct ibv_pd* pd, void* pd_context, void* ptr,
                         uint64_t resource_type) {
  (void)pd;
  (void)pd_context;
  (void)resource_type;
  (void)hipFree(ptr);
}

void Backend::pd_release_host(struct ibv_pd* pd, void* pd_context, void* ptr,
                              uint64_t resource_type) {
  (void)pd;
  (void)pd_context;
  (void)resource_type;
  free(ptr);
}

void Backend::create_parent_domain() {
  struct ibv_parent_domain_init_attr pattr;
  memset(&pattr, 0, sizeof(pattr));
  pattr.pd = pd_;
  pattr.td = nullptr;
  pattr.comp_mask = IBV_PARENT_DOMAIN_INIT_ATTR_ALLOCATORS;
  pattr.free = Backend::pd_release;
  pattr.pd_context = nullptr;

  if (provider_ == Provider::IONIC) {
    pattr.alloc = Backend::pd_alloc_device_uncached;
  } else {
    // MLX5 uses host allocation (equivalent to XIO_HOST_MEM_DEFAULT)
    pattr.alloc = [](ibv_pd*, void*, size_t size, size_t, uint64_t) -> void* {
      void* ptr = nullptr;
      hipError_t err = hipHostMalloc(&ptr, size, hipHostMallocDefault);
      if (err != hipSuccess)
        return nullptr;
      memset(ptr, 0, size);
      return ptr;
    };
  }

  pd_parent_ = ibv.alloc_parent_domain(context_, &pattr);
  XIO_CHECK_NNULL(pd_parent_, "ibv_alloc_parent_domain");
}

void Backend::setup_gpu_qp() {
  if (provider_ == Provider::UNKNOWN) {
    fprintf(stderr, "rdma_ep: Skipping GPU QP setup"
                    " (no DV library loaded).\n");
    return;
  }

  size_t qp_size = sizeof(QueuePair);

  hipError_t err = xio::allocDeviceMemoryPair(qp_size, (void**)&host_qp_,
                                              (void**)&gpu_qp_,
                                              "GPU QueuePair");
  if (err != hipSuccess) {
    fprintf(stderr, "rdma_ep: allocDeviceMemoryPair failed: %s\n",
            hipGetErrorString(err));
    host_qp_ = nullptr;
    gpu_qp_ = nullptr;
    return;
  }

  new (host_qp_) QueuePair(pd_, provider_);

  initialize_gpu_qp();

  err = hipMemcpy(gpu_qp_, host_qp_, qp_size, hipMemcpyDefault);
  if (err != hipSuccess) {
    fprintf(stderr, "rdma_ep: hipMemcpy failed for GPU QueuePair: %s\n",
            hipGetErrorString(err));
    xio::freeDeviceMemory(gpu_qp_, XIO_DEVICE_MEM_HIP);
    gpu_qp_ = nullptr;
  }

  fprintf(stderr, "rdma_ep: GPU QueuePair initialized (provider=%s)\n",
          provider_name(provider_));
}

int Backend::completion_errors(uint32_t* first_status) {
  if (first_status)
    *first_status = 0;
  if (!host_qp_ || !gpu_qp_)
    return 0;

  // The GPU's copy of the QueuePair holds the counts. Its fields are at the
  // offsets they have in the host's copy.
  const size_t errors_at = static_cast<size_t>(
    reinterpret_cast<const char*>(&host_qp_->cqe_errors_) -
    reinterpret_cast<const char*>(host_qp_));
  const size_t status_at = static_cast<size_t>(
    reinterpret_cast<const char*>(&host_qp_->cqe_first_status_) -
    reinterpret_cast<const char*>(host_qp_));
  const char* gpu = reinterpret_cast<const char*>(gpu_qp_);
  uint32_t errors = 0;
  uint32_t status = 0;
  if (hipMemcpy(&errors, gpu + errors_at, sizeof(errors),
                hipMemcpyDeviceToHost) != hipSuccess ||
      hipMemcpy(&status, gpu + status_at, sizeof(status),
                hipMemcpyDeviceToHost) != hipSuccess) {
    fprintf(stderr, "rdma_ep: could not read the completion error count of "
                    "the GPU QueuePair\n");
    return -1;
  }
  if (first_status)
    *first_status = status;
  return errors > static_cast<uint32_t>(INT_MAX) ? INT_MAX
                                                 : static_cast<int>(errors);
}

int Backend::connect_to_peer(const DestInfo& remote) {
#if defined(GDA_MLX5)
  if (devx_) {
    if (mlx5_devx_connect(remote) != 0)
      return -1;
    fprintf(stderr,
            "rdma_ep: Connected to peer (QPN=%u) with queues in GPU memory\n",
            remote.qpn);
    return 0;
  }
#endif
  if (!qp_) {
    fprintf(stderr, "rdma_ep: connect_to_peer: no QP\n");
    return -1;
  }

  modify_qp_reset_to_init();
  modify_qp_init_to_rtr(remote);
  modify_qp_rtr_to_rts();

  fprintf(stderr,
          "rdma_ep: Connected to peer (QPN=%u, GID=%02x%02x:...:%02x%02x)\n",
          remote.qpn, remote.gid.raw[0], remote.gid.raw[1], remote.gid.raw[14],
          remote.gid.raw[15]);
  return 0;
}

DestInfo Backend::get_local_dest_info() const {
  DestInfo info{};
  info.lid = port_attr_.lid;
  info.qpn = qp_ ? qp_->qp_num : 0;
#if defined(GDA_MLX5)
  if (devx_)
    info.qpn = mlx5_devx_qpn();
#endif
  info.psn = local_psn_;
  info.gid = local_gid_;
  return info;
}

int Backend::set_remote_rkey(uint32_t remote_rkey) {
  if (!host_qp_ || !gpu_qp_)
    return -1;
  host_qp_->rkey_ = normalize_qp_key(provider_, remote_rkey);
  hipError_t err = hipMemcpy(gpu_qp_, host_qp_, sizeof(QueuePair),
                             hipMemcpyDefault);
  if (err != hipSuccess) {
    fprintf(stderr, "rdma_ep: set_remote_rkey hipMemcpy failed\n");
    return -1;
  }
  fprintf(stderr, "rdma_ep: Remote rkey set to 0x%x\n", remote_rkey);
  return 0;
}

int Backend::register_data_buffer(void* buf, size_t size, bool device) {
  if (!buf || size == 0 || !host_qp_ || !gpu_qp_) {
    fprintf(stderr, "rdma_ep: register_data_buffer: invalid args\n");
    return -1;
  }

  int access = IBV_ACCESS_LOCAL_WRITE | IBV_ACCESS_REMOTE_WRITE |
               IBV_ACCESS_REMOTE_READ | IBV_ACCESS_REMOTE_ATOMIC;
  if (config_.pcie_relaxed_ordering)
    access |= IBV_ACCESS_RELAXED_ORDERING;

  if (heap_mr_) {
    ibv.dereg_mr(heap_mr_);
    heap_mr_ = nullptr;
  }

  struct ibv_pd* mr_pd = pd_parent_ ? pd_parent_ : pd_;
  if (device) {
    // HIP's export handles VMM-mapped memory, which HSA's export used by
    // ibv.reg_mr() rejects; keep that as the fallback.
    int fd = -1;
    if (ibv.is_dmabuf_supported() &&
        hipMemGetHandleForAddressRange(&fd,
                                       reinterpret_cast<hipDeviceptr_t>(buf),
                                       size, hipMemRangeHandleTypeDmaBufFd,
                                       0) == hipSuccess &&
        fd >= 0) {
      heap_mr_ = ibv.reg_dmabuf_fd(mr_pd, buf, size, fd, access);
      close(fd); // the MR keeps its own reference
    }
    if (!heap_mr_)
      heap_mr_ = ibv.reg_mr(mr_pd, buf, size, access);
  } else {
    heap_mr_ = ibv.reg_mr_host(mr_pd, buf, size, access);
  }
  if (!heap_mr_) {
    fprintf(stderr, "rdma_ep: ibv_reg_mr failed "
                    "for data buffer\n");
    return -1;
  }

  normalize_mr_keys(provider_, heap_mr_->lkey, heap_mr_->rkey, &host_qp_->lkey_,
                    &host_qp_->rkey_);
  rkey_ = heap_mr_->rkey;
  lkey_ = heap_mr_->lkey;

  hipError_t err = hipMemcpy(gpu_qp_, host_qp_, sizeof(QueuePair),
                             hipMemcpyDefault);
  if (err != hipSuccess) {
    fprintf(stderr, "rdma_ep: hipMemcpy failed to re-sync GPU QP: %s\n",
            hipGetErrorString(err));
    return -1;
  }

  fprintf(stderr,
          "rdma_ep: Registered data buffer: addr=%p, size=%zu, "
          "lkey=0x%x, rkey=0x%x\n",
          buf, size, heap_mr_->lkey, heap_mr_->rkey);
  return 0;
}

void Backend::cleanup_gpu_qp() {
  xio::freeDeviceMemoryPair(host_qp_, gpu_qp_);
  host_qp_ = nullptr;
  gpu_qp_ = nullptr;
}

void Backend::initialize_gpu_qp() {
  if (!host_qp_)
    return;

#if defined(GDA_BNXT)
  if (provider_ == Provider::BNXT) {
    bnxt_initialize_gpu_qp();
    return;
  }
#endif

#if defined(GDA_MLX5)
  if (provider_ == Provider::MLX5) {
    if (devx_) {
      mlx5_devx_initialize_gpu_qp();
      return;
    }
    mlx5_initialize_gpu_qp();
    return;
  }
#endif

#if defined(GDA_ERNIC)
  if (provider_ == Provider::ROCM_ERNIC) {
    ernic_initialize_gpu_qp();
    return;
  }
#endif

#if defined(GDA_IONIC)
  if (provider_ == Provider::IONIC) {
    ionic_initialize_gpu_qp();
    return;
  }
#endif
}

#undef XIO_CHECK_ZERO
#undef XIO_CHECK_NNULL

#if !defined(GDA_IONIC)
// Stub for non-ionic builds: cpu-loopback.hip is not compiled without
// GDA_IONIC so provide a no-op definition to satisfy the linker.
int Backend::cpu_loopback_smoke_test(int /*iterations*/,
                                     int /*transfer_size*/) {
  fprintf(stderr, "rdma_ep: cpu_loopback_smoke_test: "
                  "not available (GDA_IONIC not enabled)\n");
  return -1;
}
#endif

} // namespace rdma_ep
} // namespace xio
