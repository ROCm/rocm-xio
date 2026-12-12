/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Pure, hardware-free helpers for dma-buf MR capability discovery, used by
 * IBVWrapper (ibv-wrapper.cpp) and unit-testable without GPU/NIC/libibverbs.
 *
 * The kernel-config scan below is the LEGACY first-signal gate (operator
 * hard rule: preserved, never deleted). Kernels >= 7.1 removed
 * CONFIG_DMABUF_MOVE_NOTIFY because move-notify support became always-built
 * (linux commit 609fc8766d68), so an inconclusive scan is NOT evidence of
 * missing support - the verdict stays UNDECIDED and the first real
 * reg_dmabuf_mr call decides (IBVWrapper::resolve_dmabuf_verdict).
 */

#ifndef ROCM_XIO_DMABUF_VERDICT_HPP
#define ROCM_XIO_DMABUF_VERDICT_HPP

#include <atomic>
#include <cerrno>
#include <cstdio>
#include <cstring>

namespace xio {
namespace rdma_ep {

/* Tri-state dma-buf capability verdict. UNDECIDED means "not yet
 * disproven": callers may attempt dma-buf registration; the first decisive
 * reg_dmabuf_mr outcome latches the verdict (DmabufVerdictLatch::decide). */
enum DmabufVerdict {
  DMABUF_UNDECIDED = -1,
  DMABUF_UNSUPPORTED = 0,
  DMABUF_SUPPORTED = 1,
};

/* Outcome of one decide() call - drives the wrapper's logging (decisive
 * events log once, CAS-gated; caller-side failures log per occurrence). */
enum DmabufOutcome {
  DMABUF_OUTCOME_UNCHANGED = 0,
  DMABUF_OUTCOME_LATCHED_SUPPORTED = 1,
  DMABUF_OUTCOME_LATCHED_UNSUPPORTED = 2,
  DMABUF_OUTCOME_DEMOTED = 3,
};

/* Classification of an errno observed after a failed reg_dmabuf_mr.
 * NO family = the "kernel/provider says no" capability signals; everything
 * else is caller-side or transient and must NOT latch a verdict. */
enum DmabufErrnoClass {
  DMABUF_ERRNO_NOT_DECISIVE = 0,
  DMABUF_ERRNO_NO_FAMILY = 1,
};

inline int dmabuf_classify_errno(int err) {
  switch (err) {
    case EOPNOTSUPP:
      /* ENOTSUP is the same value as EOPNOTSUPP on Linux - deliberately
       * NOT listed separately (duplicate case value). */
    case ENOSYS:
    case EPROTONOSUPPORT:
      return DMABUF_ERRNO_NO_FAMILY;
    default:
      return DMABUF_ERRNO_NOT_DECISIVE;
  }
}

/* Scan a kernel config file for the legacy dma-buf build options. Returns
 * DMABUF_SUPPORTED only when BOTH options are found =y; DMABUF_UNDECIDED
 * when the file cannot be opened or either option is absent/=n. The scan
 * is preserved verbatim from the original gate (hard rule: never deleted,
 * still the first signal); fclose on every path (no fd leak). */
inline int dmabuf_scan_config(const char* path) {
  if (!path)
    return DMABUF_UNDECIDED;
  const char kernel_opt1[] = "CONFIG_DMABUF_MOVE_NOTIFY=y";
  const char kernel_opt2[] = "CONFIG_PCI_P2PDMA=y";
  int found_opt1 = 0;
  int found_opt2 = 0;
  char buf[256];

  FILE* fp = fopen(path, "r");
  if (!fp)
    return DMABUF_UNDECIDED;

  while (fgets(buf, sizeof(buf), fp)) {
    if (strstr(buf, kernel_opt1))
      found_opt1 = 1;
    if (strstr(buf, kernel_opt2))
      found_opt2 = 1;
    if (found_opt1 && found_opt2) {
      fclose(fp);
      return DMABUF_SUPPORTED;
    }
  }
  fclose(fp);
  return DMABUF_UNDECIDED;
}

/* Normalized public accessor value: 1 = dma-buf may be ATTEMPTED (verdict
 * SUPPORTED or still UNDECIDED - callers carry fallback); 0 = unavailable
 * (UNSUPPORTED, or the wrapper never initialized - R1 guard: an
 * uninitialized wrapper must never answer "attempt allowed"). */
inline int dmabuf_accessor_value(int verdict, bool is_initialized) {
  if (!is_initialized)
    return DMABUF_UNSUPPORTED;
  return verdict == DMABUF_UNSUPPORTED ? DMABUF_UNSUPPORTED : DMABUF_SUPPORTED;
}

/* Single-latch verdict state machine. decide() is the only writer of
 * verdict transitions outside init_dmabuf_support_flag (which stores the
 * disabled / missing-symbol / config-fast-path outcomes before any probe):
 *   mr_ok                      -> SUPPORTED (CAS from UNDECIDED only)
 *   NO-family err, UNDECIDED   -> UNSUPPORTED (CAS)
 *   NO-family err, SUPPORTED   -> UNSUPPORTED (demotion, D6: measured
 *                                 refusal outranks the config prediction;
 *                                 terminal - never re-promoted)
 *   other err                  -> unchanged (caller-side/transient)
 *   already UNSUPPORTED        -> unchanged (terminal)
 * The demotion is a SECOND CAS: a naive single CAS-from-UNDECIDED would
 * silently no-op it (the failed first CAS leaves `expected` holding the
 * current value - retry from SUPPORTED). */
struct DmabufVerdictLatch {
  std::atomic<int> v_{DMABUF_UNDECIDED};

  void store(int v) {
    v_.store(v, std::memory_order_relaxed);
  }
  int load() const {
    return v_.load(std::memory_order_relaxed);
  }

  DmabufOutcome decide(bool mr_ok, int err) {
    if (mr_ok) {
      int expected = DMABUF_UNDECIDED;
      if (v_.compare_exchange_strong(expected, DMABUF_SUPPORTED,
                                     std::memory_order_relaxed))
        return DMABUF_OUTCOME_LATCHED_SUPPORTED;
      return DMABUF_OUTCOME_UNCHANGED;
    }
    if (dmabuf_classify_errno(err) == DMABUF_ERRNO_NO_FAMILY) {
      int expected = DMABUF_UNDECIDED;
      if (v_.compare_exchange_strong(expected, DMABUF_UNSUPPORTED,
                                     std::memory_order_relaxed))
        return DMABUF_OUTCOME_LATCHED_UNSUPPORTED;
      expected = DMABUF_SUPPORTED;
      if (v_.compare_exchange_strong(expected, DMABUF_UNSUPPORTED,
                                     std::memory_order_relaxed))
        return DMABUF_OUTCOME_DEMOTED;
      return DMABUF_OUTCOME_UNCHANGED;
    }
    return DMABUF_OUTCOME_UNCHANGED;
  }
};

} // namespace rdma_ep
} // namespace xio

#endif // ROCM_XIO_DMABUF_VERDICT_HPP