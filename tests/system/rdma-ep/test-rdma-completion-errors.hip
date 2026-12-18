/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * What a GPU kernel does with a completion the NIC reports in error, without
 * a NIC: the completion queue is written by hand, and a kernel waits on it.
 *
 * A completion in error is counted on the QueuePair, with its status, and
 * the wait returns. A QueuePair that has failed is not waited on again. A
 * successful completion counts nothing.
 */

#include <cstdint>
#include <cstdio>
#include <cstring>

#include <hip/hip_runtime.h>

#include <endian.h>

#include "queue-pair.hpp"

using xio::rdma_ep::Provider;
using xio::rdma_ep::QueuePair;

struct Result {
  uint32_t returned;
  uint32_t errors;
  uint32_t status;
};

// Not in the unnamed namespace below: built with -fgpu-rdc, a kernel with
// internal linkage is launched with null arguments on the emulated GPU.
__global__ void wait_kernel(QueuePair* qp, Result* out) {
  if (threadIdx.x != 0)
    return;
  qp->quiet_single();
  out->errors = qp->completion_errors();
  out->status = qp->first_error_status();
  out->returned = 1;
}

namespace {

// Host-mapped memory the kernel reaches: the QueuePair, the result, a
// doorbell word and a completion queue.
struct Arena {
  uint8_t* host{nullptr};
  uint8_t* dev{nullptr};

  static constexpr size_t kQp = 0;
  static constexpr size_t kResult = 4096;
  static constexpr size_t kDoorbell = 4096 + 256;
  static constexpr size_t kCq = 8192;
  static constexpr size_t kSize = 16384;

  bool create() {
    void* mem = nullptr;
    if (hipHostMalloc(&mem, kSize, hipHostMallocMapped) != hipSuccess || !mem)
      return false;
    host = static_cast<uint8_t*>(mem);
    void* gpu = nullptr;
    if (hipHostGetDevicePointer(&gpu, mem, 0) != hipSuccess || !gpu)
      gpu = mem;
    dev = static_cast<uint8_t*>(gpu);
    return true;
  }

  // A zeroed QueuePair, as the backend's placement new leaves one before it
  // fills in the queues.
  QueuePair* reset(Provider provider) {
    memset(host, 0, kSize);
    auto* qp = reinterpret_cast<QueuePair*>(host + kQp);
    qp->provider_ = provider;
    return qp;
  }

  Result run() {
    hipLaunchKernelGGL(wait_kernel, dim3(1), dim3(1), 0, 0,
                       reinterpret_cast<QueuePair*>(dev + kQp),
                       reinterpret_cast<Result*>(dev + kResult));
    if (hipDeviceSynchronize() != hipSuccess)
      printf("  kernel did not finish cleanly: %s\n",
             hipGetErrorString(hipGetLastError()));
    Result r;
    memcpy(&r, host + kResult, sizeof(r));
    memset(host + kResult, 0, sizeof(r));
    return r;
  }
};

int failures = 0;

void expect(const char* what, const Result& r, uint32_t errors,
            uint32_t status) {
  bool ok = r.returned == 1 && r.errors == errors && r.status == status;
  printf("%s: %s (returned=%u errors=%u status=0x%x; expected errors=%u "
         "status=0x%x)\n",
         ok ? "PASS" : "FAIL", what, r.returned, r.errors, r.status, errors,
         status);
  if (!ok)
    failures++;
}

#if defined(GDA_IONIC)
// One work request outstanding on a QueuePair whose completion queue holds
// the entries given.
QueuePair* ionicQp(Arena& a, uint32_t cq_entries) {
  QueuePair* qp = a.reset(Provider::IONIC);
  qp->ionic_cq_buf_ = reinterpret_cast<struct ionic_v1_cqe*>(a.dev + a.kCq);
  qp->cq_mask_ = cq_entries - 1;
  qp->cq_dbreg_ = reinterpret_cast<uint64_t*>(a.dev + a.kDoorbell);
  qp->sq_prod_ = 1;
  qp->sq_msn_ = 0;
  return qp;
}

void ionicCqe(Arena& a, uint32_t index, uint32_t msn, bool error,
              uint32_t status) {
  auto* cqe = reinterpret_cast<struct ionic_v1_cqe*>(a.host + a.kCq) + index;
  cqe->send.msg_msn = htobe32(msn);
  cqe->status_length = htobe32(status);
  // The first lap of the ring has the color bit set.
  cqe->qid_type_flags = htobe32(IONIC_V1_CQE_COLOR |
                                (error ? IONIC_V1_CQE_ERROR : 0));
}

void testIonic(Arena& a) {
  QueuePair* qp = ionicQp(a, 64);
  ionicCqe(a, 0, 1, false, 0);
  expect("ionic: a successful completion", a.run(), 0, 0);

  qp = ionicQp(a, 64);
  ionicCqe(a, 0, 1, true, IONIC_STS_REMOTE_INV_REQ_ERR);
  expect("ionic: a completion in error", a.run(), 1,
         IONIC_STS_REMOTE_INV_REQ_ERR);

  // More work posted to the failed QueuePair gets no completion. The wait
  // must return all the same.
  qp->sq_prod_ = 5;
  expect("ionic: a wait on a failed QueuePair", a.run(), 1,
         IONIC_STS_REMOTE_INV_REQ_ERR);

  // A CCQE queue is one entry that the NIC rewrites.
  qp = ionicQp(a, 1);
  ionicCqe(a, 0, 0, true, IONIC_STS_LOCAL_QP_OPER_ERR);
  expect("ionic: a CCQE completion in error", a.run(), 1,
         IONIC_STS_LOCAL_QP_OPER_ERR);
  expect("ionic: the same CCQE entry again", a.run(), 1,
         IONIC_STS_LOCAL_QP_OPER_ERR);
}
#endif // defined(GDA_IONIC)

#if defined(GDA_BNXT)
constexpr uint32_t kBnxtSqSlots = 16 * GDA_BNXT_WQE_SLOT_COUNT;
constexpr uint32_t kBnxtCqEntries = 64;

struct BnxtCqe {
  struct bnxt_re_req_cqe req;
  struct bnxt_re_bcqe hdr;
};

// One work request outstanding.
QueuePair* bnxtQp(Arena& a) {
  QueuePair* qp = a.reset(Provider::BNXT);
  qp->bnxt_dbr_ = reinterpret_cast<uint64_t*>(a.dev + a.kDoorbell);
  qp->bnxt_cq_.buf = a.dev + a.kCq;
  qp->bnxt_cq_.depth = kBnxtCqEntries;
  qp->bnxt_sq_.depth = kBnxtSqSlots;
  qp->bnxt_sq_.head = 0;
  qp->bnxt_sq_.tail = GDA_BNXT_WQE_SLOT_COUNT;
  return qp;
}

void bnxtCqe(Arena& a, uint32_t index, uint32_t con_indx, uint32_t status) {
  auto* cqe = reinterpret_cast<BnxtCqe*>(a.host + a.kCq) + index;
  cqe->req.con_indx = con_indx;
  // The first lap of the ring has the phase bit set.
  cqe->hdr.flg_st_typ_ph = BNXT_RE_BCQE_PH_MASK |
                           (status << BNXT_RE_BCQE_STATUS_SHIFT);
}

void testBnxt(Arena& a) {
  QueuePair* qp = bnxtQp(a);
  bnxtCqe(a, 0, 1, BNXT_RE_REQ_ST_OK);
  expect("bnxt: a successful completion", a.run(), 0, 0);

  qp = bnxtQp(a);
  bnxtCqe(a, 0, 1, BNXT_RE_REQ_ST_REM_INVAL);
  expect("bnxt: a completion in error", a.run(), 1, BNXT_RE_REQ_ST_REM_INVAL);

  qp->bnxt_sq_.tail = 3 * GDA_BNXT_WQE_SLOT_COUNT;
  expect("bnxt: a wait on a failed QueuePair", a.run(), 1,
         BNXT_RE_REQ_ST_REM_INVAL);
}
#endif // defined(GDA_BNXT)

} // namespace

int main() {
  int gpus = 0;
  if (hipGetDeviceCount(&gpus) != hipSuccess || gpus < 1) {
    printf("SKIP: needs a GPU\n");
    return 77;
  }
  Arena arena;
  if (!arena.create()) {
    printf("SKIP: no host-mapped memory\n");
    return 77;
  }
  printf("arena: host=%p device=%p, QueuePair is %zu bytes\n",
         static_cast<void*>(arena.host), static_cast<void*>(arena.dev),
         sizeof(QueuePair));

#if defined(GDA_IONIC)
  testIonic(arena);
#endif
#if defined(GDA_BNXT)
  testBnxt(arena);
#endif

  if (failures) {
    printf("FAILED: %d check%s\n", failures, failures == 1 ? "" : "s");
    return 1;
  }
  printf("all checks passed\n");
  return 0;
}
