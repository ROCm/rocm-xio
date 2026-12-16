/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Derived from ROCm/rocSHMEM src/gda/ibv_wrapper.cpp, adapted for rocm-xio.
 */

#include "ibv-wrapper.hpp"

#include <cerrno>
#include <cstdio>
#include <cstring>

#include <dlfcn.h>
#include <hsa/hsa.h>
#include <hsa/hsa_ext_amd.h>
#include <sys/utsname.h>
#include <unistd.h>

#include "xio-rdma-check.h"
#include "xio.h"

namespace xio {
namespace rdma_ep {

IBVWrapper ibv;

namespace {

using xio_rdma::dlsym_load_prefixed;
using xio_rdma::dlsym_load_prefixed_optional;

/* True when ptr is host memory, using the same HIP pointer-attribute query
 * the allocation free-path uses to tell host from device memory. A query
 * that fails or is inconclusive returns false, so callers keep their
 * device-memory behavior. */
bool is_host_memory(void* ptr) {
  hipPointerAttribute_t attr = {};
  if (hipPointerGetAttributes(&attr, ptr) != hipSuccess)
    return false;
  return attr.type == hipMemoryTypeHost;
}

int export_dmabuf_fd(const void* ptr, size_t size, int* fd, uint64_t* offset) {
  return static_cast<int>(xio::exportDmabuf(ptr, size, fd, offset));
}

void close_dmabuf_fd(int fd) {
  (void)xio::closeDmabuf(fd);
}

} // anonymous namespace

IBVWrapper::IBVWrapper() {
  hooks_ = {&is_host_memory, &export_dmabuf_fd, &close_dmabuf_fd};

#ifdef RDMA_CORE_LIB_DIR
  ibv_handle_ = dlopen(RDMA_CORE_LIB_DIR "/libibverbs.so", RTLD_NOW);
#endif
  if (!ibv_handle_)
    ibv_handle_ = dlopen("libibverbs.so", RTLD_NOW);
  if (!ibv_handle_)
    ibv_handle_ = dlopen("/usr/lib/x86_64-linux-gnu/libibverbs.so", RTLD_NOW);
  if (!ibv_handle_) {
    fprintf(stderr, "rdma_ep: Could not open "
                    "libibverbs.so. "
                    "RDMA endpoint disabled.\n");
    return;
  }

  if (init_function_table() != 0) {
    fprintf(stderr, "rdma_ep: Could not init IBV function table. "
                    "RDMA endpoint disabled.\n");
    return;
  }

  init_dmabuf_support_flag();
  is_initialized = true;
}

IBVWrapper::~IBVWrapper() {
  is_initialized = false;
  if (ibv_handle_) {
    dlclose(ibv_handle_);
  }
}

void IBVWrapper::init_dmabuf_support_flag() {
  if (!dmabuf_enabled_) {
    dmabuf_verdict_.store(DMABUF_UNSUPPORTED);
    return;
  }

  if (!funcs_.reg_dmabuf_mr) {
    dmabuf_verdict_.store(DMABUF_UNSUPPORTED);
    return;
  }

  struct utsname utsname;
  char kernel_conf_file[128];

  if (uname(&utsname) == -1) {
    /* Cannot predict from config: stay UNDECIDED - the first dma-buf
     * registration decides (resolve_dmabuf_verdict). */
    fprintf(stderr, "rdma_ep: dma-buf: uname failed; will probe at first "
                    "registration\n");
    return;
  }

  snprintf(kernel_conf_file, sizeof(kernel_conf_file), "/boot/config-%s",
           utsname.release);

  if (dmabuf_scan_config(kernel_conf_file) == DMABUF_SUPPORTED) {
    dmabuf_verdict_.store(DMABUF_SUPPORTED);
    fprintf(stderr, "rdma_ep: dma-buf enabled by config fast path (%s)\n",
            kernel_conf_file);
    return;
  }

  /* Config scan inconclusive (file absent, option =n, or symbols renamed/
   * removed - kernels >= 7.1 dropped CONFIG_DMABUF_MOVE_NOTIFY because the
   * feature is always built in): stay UNDECIDED. The first dma-buf
   * registration attempts reg_dmabuf_mr once and latches the verdict from
   * the errno (resolve_dmabuf_verdict). */
  fprintf(stderr,
          "rdma_ep: dma-buf config scan inconclusive (%s); will "
          "probe at first registration\n",
          kernel_conf_file);
}

int IBVWrapper::is_dmabuf_supported() {
  /* UNDECIDED normalizes to "attempt allowed": every caller carries a
   * runtime fallback (or a diagnosable throw), and the attempt is the
   * discovery mechanism. Only a confirmed 0 reads negative; an
   * uninitialized wrapper must never answer "attempt allowed". */
  return dmabuf_accessor_value(dmabuf_verdict_.load(), is_initialized);
}

int IBVWrapper::is_dmabuf_confirmed() {
  /* Only a CONFIRMED SUPPORTED verdict (config fast path or a successful
   * probe) unlocks the dma-buf attempt - bnxt's CQ path uses this so
   * UNDECIDED systems keep today's behavior exactly. */
  return (is_initialized && dmabuf_verdict_.load() == DMABUF_SUPPORTED) ? 1 : 0;
}

/* Latch the dma-buf verdict from one reg_dmabuf_mr outcome (the only
 * writer of verdict transitions outside init). Callers must capture errno
 * immediately after the call and pass it here (errno fidelity: no
 * intervening libc call may clobber it). Logging is gated on the latch
 * outcome: decisive events log once (CAS-gated) and name the device
 * (without the name, mixed-box demotions are undiagnosable in the field);
 * caller-side failures log per occurrence (bounded: registration is a
 * setup-time event). Export-failure branches NEVER call this (an HSA
 * status is not an errno; per-buffer condition, not a capability). */
void IBVWrapper::resolve_dmabuf_verdict(struct ibv_mr* mr, int err,
                                        struct ibv_pd* pd) {
  const char* dev = "?";
  if (pd != nullptr && pd->context != nullptr && pd->context->device != nullptr)
    dev = pd->context->device->name;
  switch (dmabuf_verdict_.decide(mr != nullptr, err)) {
    case DMABUF_OUTCOME_LATCHED_SUPPORTED:
      fprintf(stderr,
              "rdma_ep: dma-buf probe succeeded on %s - enabled "
              "(verdict latched)\n",
              dev);
      break;
    case DMABUF_OUTCOME_LATCHED_UNSUPPORTED:
      fprintf(stderr,
              "rdma_ep: dma-buf probe on %s: kernel/provider says "
              "no (errno %d) - disabled, callers fall back\n",
              dev, err);
      break;
    case DMABUF_OUTCOME_DEMOTED:
      fprintf(stderr,
              "rdma_ep: dma-buf refused on %s (errno %d) - demoting "
              "enabled verdict; callers fall back\n",
              dev, err);
      break;
    default:
      if (mr == nullptr &&
          dmabuf_classify_errno(err) == DMABUF_ERRNO_NOT_DECISIVE)
        fprintf(stderr,
                "rdma_ep: dma-buf registration failed on %s (errno "
                "%d) - not a capability verdict; verdict unchanged\n",
                dev, err);
      break;
  }
}

int IBVWrapper::init_function_table() {
#define LOAD_SYM(field, prefix, name)                                          \
  if (dlsym_load_prefixed(funcs_.field, ibv_handle_, prefix, name) != 0)       \
    return -1;
#define LOAD_SYM_OPT(field, prefix, name)                                      \
  dlsym_load_prefixed_optional(funcs_.field, ibv_handle_, prefix, name);

  LOAD_SYM(get_device_list, "ibv_", "get_device_list");
  LOAD_SYM(free_device_list, "ibv_", "free_device_list");
  LOAD_SYM(open_device, "ibv_", "open_device");
  LOAD_SYM(close_device, "ibv_", "close_device");
  LOAD_SYM(get_device_name, "ibv_", "get_device_name");
  LOAD_SYM(query_device, "ibv_", "query_device");
  LOAD_SYM(query_port, "ibv_", "query_port");
  LOAD_SYM(query_gid, "ibv_", "query_gid");
  LOAD_SYM(query_gid_table, "_ibv_", "query_gid_table");
  LOAD_SYM(alloc_pd, "ibv_", "alloc_pd");
  LOAD_SYM(dealloc_pd, "ibv_", "dealloc_pd");
  LOAD_SYM(reg_mr, "ibv_", "reg_mr");
  LOAD_SYM_OPT(reg_dmabuf_mr, "ibv_", "reg_dmabuf_mr");
  LOAD_SYM(reg_mr_iova2, "ibv_", "reg_mr_iova2");
  LOAD_SYM(dereg_mr, "ibv_", "dereg_mr");
  LOAD_SYM(create_cq, "ibv_", "create_cq");
  LOAD_SYM(destroy_cq, "ibv_", "destroy_cq");
  LOAD_SYM(create_qp, "ibv_", "create_qp");
  LOAD_SYM(modify_qp, "ibv_", "modify_qp");
  LOAD_SYM(destroy_qp, "ibv_", "destroy_qp");

#undef LOAD_SYM
#undef LOAD_SYM_OPT
  return 0;
}

struct ibv_device** IBVWrapper::get_device_list(int* num_devices) {
  return funcs_.get_device_list(num_devices);
}

void IBVWrapper::free_device_list(struct ibv_device** list) {
  funcs_.free_device_list(list);
}

struct ibv_context* IBVWrapper::open_device(struct ibv_device* device) {
  return funcs_.open_device(device);
}

int IBVWrapper::close_device(struct ibv_context* context) {
  return funcs_.close_device(context);
}

const char* IBVWrapper::get_device_name(struct ibv_device* device) {
  return funcs_.get_device_name(device);
}

int IBVWrapper::query_device(struct ibv_context* context,
                             struct ibv_device_attr* device_attr) {
  return funcs_.query_device(context, device_attr);
}

int IBVWrapper::query_port(struct ibv_context* context, uint8_t port_num,
                           struct ibv_port_attr* port_attr) {
  struct verbs_context* vctx = verbs_get_ctx_op(context, query_port);
  if (!vctx) {
    memset(port_attr, 0, sizeof(*port_attr));
    return funcs_.query_port(context, port_num, port_attr);
  }
  return vctx->query_port(context, port_num, port_attr, sizeof(*port_attr));
}

ssize_t IBVWrapper::query_gid_table(struct ibv_context* context,
                                    struct ibv_gid_entry* entries,
                                    size_t max_entries, uint32_t flags) {
  return funcs_.query_gid_table(context, entries, max_entries, flags,
                                sizeof(*entries));
}

int IBVWrapper::query_gid(struct ibv_context* context, uint8_t port_num,
                          int index, union ibv_gid* gid) {
  return funcs_.query_gid(context, port_num, index, gid);
}

struct ibv_pd* IBVWrapper::alloc_pd(struct ibv_context* context) {
  return funcs_.alloc_pd(context);
}

struct ibv_pd* IBVWrapper::alloc_parent_domain(
  struct ibv_context* context, struct ibv_parent_domain_init_attr* attr) {
  return ibv_alloc_parent_domain(context, attr);
}

int IBVWrapper::dealloc_pd(struct ibv_pd* pd) {
  return funcs_.dealloc_pd(pd);
}

struct ibv_mr* IBVWrapper::reg_mr(struct ibv_pd* pd, void* addr, size_t length,
                                  int access) {
  /* dma-buf export is device-memory only: for a host pointer the attempt
   * can only fail (and log) on every registration, so skip it - host
   * buffers go straight to the plain path below, exactly as a failed
   * export would have left them. An inconclusive pointer query keeps the
   * attempt, so device-memory behavior is unchanged. */
  if (is_dmabuf_supported() && !hooks_.is_host_memory(addr)) {
    struct ibv_mr* mr = nullptr;
    uint64_t offset = 0;
    int fd = 0;

    int status = hooks_.export_fd(addr, length, &fd, &offset);
    if (status == 0) {
      mr = funcs_.reg_dmabuf_mr(pd, offset, length, (uint64_t)addr, fd, access);
      int reg_err = (mr == nullptr) ? errno : 0;
      if (mr != nullptr) {
        dmabuf_fd_map_[(uintptr_t)mr] = fd;
      } else {
        /* The exported fd is ours until an MR exists: release it (the same
         * closer dereg_mr uses for these HSA-provenance fds). */
        hooks_.close_fd(fd);
      }
      resolve_dmabuf_verdict(mr, reg_err, pd);
      if (mr != nullptr)
        return mr;
      /* The dma-buf attempt failed - fall through to the plain path
       * WITHIN THE SAME CALL. On UNDECIDED systems where dma-buf fails but
       * plain reg works, this preserves today's verdict-0 behavior instead
       * of failing the registration (QueuePair has no second chance). */
    } else {
      /* Per-buffer, GPU-side condition (e.g. VMM-mapped memory for the HSA
       * export): NEVER a kernel capability verdict - no resolve here (an
       * HSA status is not an errno), verdict unchanged; fall through to
       * the plain path. */
      fprintf(stderr, "rdma_ep: exportDmabuf failed: %d\n", status);
    }
  }

  int is_access_const = __builtin_constant_p(
    ((int)(access)&IBV_ACCESS_OPTIONAL_RANGE) == 0);

  if (is_access_const && (access & IBV_ACCESS_OPTIONAL_RANGE) == 0)
    return funcs_.reg_mr(pd, addr, length, (int)access);
  else
    return funcs_.reg_mr_iova2(pd, addr, length, (uintptr_t)addr, access);
}

struct ibv_mr* IBVWrapper::reg_dmabuf_fd(struct ibv_pd* pd, void* addr,
                                         size_t length, int fd, int access) {
  if (!funcs_.reg_dmabuf_mr)
    return nullptr; /* no resolve: stale-errno trap (symbol missing) */
  struct ibv_mr* mr = funcs_.reg_dmabuf_mr(pd, 0, length, (uint64_t)addr, fd,
                                           access);
  int reg_err = (mr == nullptr) ? errno : 0;
  resolve_dmabuf_verdict(mr, reg_err, pd);
  return mr;
}

struct ibv_mr* IBVWrapper::reg_mr_host(struct ibv_pd* pd, void* addr,
                                       size_t length, int access) {
  int is_access_const = __builtin_constant_p(
    ((int)(access)&IBV_ACCESS_OPTIONAL_RANGE) == 0);
  if (is_access_const && (access & IBV_ACCESS_OPTIONAL_RANGE) == 0)
    return funcs_.reg_mr(pd, addr, length, (int)access);
  else
    return funcs_.reg_mr_iova2(pd, addr, length, (uintptr_t)addr, access);
}

int IBVWrapper::dereg_mr(struct ibv_mr* mr) {
  /* Unconditional fd-map cleanup: with demotion, map entries can outlive
   * a SUPPORTED verdict - the old verdict-gated cleanup would skip fd
   * closure and leak (a latch-then-success interleaving makes this
   * mandatory, not just correct). A map miss is a cheap no-op. */
  auto it = dmabuf_fd_map_.find((uintptr_t)mr);
  if (it != dmabuf_fd_map_.end()) {
    hooks_.close_fd(it->second);
    dmabuf_fd_map_.erase(it);
  }
  return funcs_.dereg_mr(mr);
}

struct ibv_cq* IBVWrapper::create_cq(struct ibv_context* context, int cqe,
                                     void* cq_context,
                                     struct ibv_comp_channel* channel,
                                     int comp_vector) {
  return funcs_.create_cq(context, cqe, cq_context, channel, comp_vector);
}

struct ibv_cq_ex* IBVWrapper::create_cq_ex(
  struct ibv_context* context, struct ibv_cq_init_attr_ex* cq_attr) {
  return ibv_create_cq_ex(context, cq_attr);
}

struct ibv_cq* IBVWrapper::cq_ex_to_cq(struct ibv_cq_ex* cq) {
  return ibv_cq_ex_to_cq(cq);
}

int IBVWrapper::destroy_cq(struct ibv_cq* cq) {
  return funcs_.destroy_cq(cq);
}

struct ibv_qp* IBVWrapper::create_qp_ex(
  struct ibv_context* context, struct ibv_qp_init_attr_ex* qp_init_attr_ex) {
  uint32_t mask = qp_init_attr_ex->comp_mask;

  if (mask == IBV_QP_INIT_ATTR_PD)
    return funcs_.create_qp(qp_init_attr_ex->pd,
                            (struct ibv_qp_init_attr*)qp_init_attr_ex);

  struct verbs_context* vctx = verbs_get_ctx_op(context, create_qp_ex);
  if (!vctx) {
    errno = EOPNOTSUPP;
    return nullptr;
  }
  return vctx->create_qp_ex(context, qp_init_attr_ex);
}

int IBVWrapper::modify_qp(struct ibv_qp* qp, struct ibv_qp_attr* attr,
                          int attr_mask) {
  return funcs_.modify_qp(qp, attr, attr_mask);
}

int IBVWrapper::destroy_qp(struct ibv_qp* qp) {
  return funcs_.destroy_qp(qp);
}

} // namespace rdma_ep
} // namespace xio
