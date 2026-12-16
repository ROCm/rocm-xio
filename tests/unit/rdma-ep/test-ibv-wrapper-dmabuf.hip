/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Unit tests for how IBVWrapper::reg_mr() and its neighbours use dma-buf:
 * the attempt, the fall-back to plain registration, the file descriptor of
 * a failed attempt, and the verdict that the outcome leaves behind.
 *
 * CPU-only. The verbs functions, the pointer query and the dma-buf export
 * are replaced by fakes, so no GPU, NIC or libibverbs is needed. The
 * helpers these build on are in test-dmabuf-verdict.hip.
 */

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <type_traits>
#include <vector>

#include <fcntl.h>
#include <unistd.h>

#include "ibv-wrapper.hpp"
#include "xio-test-assert.h"

namespace xio {
namespace rdma_ep {

/* Befriended by IBVWrapper: what a test may reach. */
struct IBVWrapperTestAccess {
  static auto& funcs(IBVWrapper& w) {
    return w.funcs_;
  }
  static auto& hooks(IBVWrapper& w) {
    return w.hooks_;
  }
  static auto& verdict(IBVWrapper& w) {
    return w.dmabuf_verdict_;
  }
  static auto& fd_map(IBVWrapper& w) {
    return w.dmabuf_fd_map_;
  }
};

} // namespace rdma_ep
} // namespace xio

using namespace xio::rdma_ep;
using Access = xio::rdma_ep::IBVWrapperTestAccess;

namespace {

constexpr uint32_t kDmabufLkey = 1; /* an MR made by reg_dmabuf_mr */
constexpr uint32_t kPlainLkey = 2;  /* an MR made by reg_mr */
constexpr int kExportFailed = 4100; /* an HSA status, not an errno */

/* What the next calls do, and what the last ones did. */
struct Fake {
  bool host = false;         /* is_host_memory() answers this */
  int export_status = 0;     /* nonzero: the export fails with it */
  int dmabuf_errno = 0;      /* nonzero: reg_dmabuf_mr fails with it */
  bool plain_ok = true;      /* false: plain registration fails */
  bool errno_clobber = true; /* close_fd() leaves errno changed */

  int exports = 0;
  int closes = 0;
  int dmabuf_regs = 0;
  int plain_regs = 0;
  int deregs = 0;
  std::vector<int> fds; /* every fd the fake export made */
  ibv_mr dmabuf_mrs[16];
  ibv_mr plain_mrs[16];
  int ndmabuf = 0;
  int nplain = 0;
};

Fake F;

bool fake_is_host(void*) {
  return F.host;
}

int fake_export(const void*, size_t, int* fd, uint64_t* offset) {
  F.exports++;
  if (F.export_status)
    return F.export_status;
  *fd = open("/dev/null", O_RDONLY);
  *offset = 0;
  F.fds.push_back(*fd);
  return 0;
}

void fake_close(int fd) {
  F.closes++;
  close(fd);
  /* What a real close path may do to errno: the caller must have taken
   * its copy of errno already. */
  if (F.errno_clobber)
    errno = EBADF;
}

struct ibv_mr* fake_reg_dmabuf(struct ibv_pd*, uint64_t, size_t, uint64_t, int,
                               int) {
  F.dmabuf_regs++;
  if (F.dmabuf_errno) {
    errno = F.dmabuf_errno;
    return nullptr;
  }
  ibv_mr* mr = &F.dmabuf_mrs[F.ndmabuf++];
  mr->lkey = kDmabufLkey;
  return mr;
}

struct ibv_mr* plain(void) {
  F.plain_regs++;
  if (!F.plain_ok) {
    errno = EFAULT;
    return nullptr;
  }
  ibv_mr* mr = &F.plain_mrs[F.nplain++];
  mr->lkey = kPlainLkey;
  return mr;
}

/* reg_mr() calls one of these, by whether its access flags are a
 * compile-time constant; both are the plain path. */
struct ibv_mr* fake_reg_mr(struct ibv_pd*, void*, size_t, int) {
  return plain();
}

struct ibv_mr* fake_reg_mr_iova2(struct ibv_pd*, void*, size_t, uint64_t,
                                 unsigned int) {
  return plain();
}

int fake_dereg(struct ibv_mr*) {
  F.deregs++;
  return 0;
}

constexpr int kAccess = IBV_ACCESS_LOCAL_WRITE | IBV_ACCESS_REMOTE_WRITE;
int g_buffer; /* an address to register; never dereferenced */

/* One wrapper for every case: constructing it tries libibverbs, which
 * this machine may not have, and none of it is used here. */
IBVWrapper& wrapper() {
  static IBVWrapper w;
  return w;
}

struct ibv_pd g_pd;

/* A fresh state: the fakes in place, this verdict, nothing registered. */
IBVWrapper& fresh(int verdict, bool initialized = true) {
  IBVWrapper& w = wrapper();
  F = Fake();
  auto& f = Access::funcs(w);
  f = std::remove_reference_t<decltype(f)>{};
  f.reg_dmabuf_mr = &fake_reg_dmabuf;
  f.reg_mr = &fake_reg_mr;
  f.reg_mr_iova2 = &fake_reg_mr_iova2;
  f.dereg_mr = &fake_dereg;
  auto& h = Access::hooks(w);
  h.is_host_memory = &fake_is_host;
  h.export_fd = &fake_export;
  h.close_fd = &fake_close;
  Access::fd_map(w).clear();
  Access::verdict(w).store(verdict);
  w.is_initialized = initialized;
  return w;
}

bool fd_is_open(int fd) {
  return fcntl(fd, F_GETFD) != -1;
}

int open_fds_made() {
  int n = 0;
  for (int fd : F.fds)
    n += fd_is_open(fd) ? 1 : 0;
  return n;
}

ibv_mr* reg_gpu(IBVWrapper& w) {
  return w.reg_mr(&g_pd, &g_buffer, 4096, kAccess);
}

int test_attempt_succeeds() {
  IBVWrapper& w = fresh(DMABUF_UNDECIDED);
  ibv_mr* mr = reg_gpu(w);
  /* The dma-buf MR is what comes back, and its fd is kept for dereg. */
  ASSERT_TRUE(mr != nullptr);
  ASSERT_EQ(mr->lkey, kDmabufLkey);
  ASSERT_EQ(F.exports, 1);
  ASSERT_EQ(F.plain_regs, 0);
  ASSERT_EQ(F.closes, 0);
  ASSERT_EQ(open_fds_made(), 1);
  ASSERT_EQ((int)Access::fd_map(w).size(), 1);
  ASSERT_EQ(Access::verdict(w).load(), DMABUF_SUPPORTED);
  /* Releasing the MR releases the fd. */
  ASSERT_EQ(w.dereg_mr(mr), 0);
  ASSERT_EQ(F.closes, 1);
  ASSERT_EQ(open_fds_made(), 0);
  ASSERT_EQ((int)Access::fd_map(w).size(), 0);
  return 0;
}

int test_refused_falls_back_and_latches() {
  IBVWrapper& w = fresh(DMABUF_UNDECIDED);
  F.dmabuf_errno = EOPNOTSUPP;
  ibv_mr* mr = reg_gpu(w);
  /* The kernel said no: the plain path answers the same call, and the fd
   * the export made is closed. errno was changed by the close, and the
   * verdict is still the refusal's. */
  ASSERT_TRUE(mr != nullptr);
  ASSERT_EQ(mr->lkey, kPlainLkey);
  ASSERT_EQ(F.closes, 1);
  ASSERT_EQ(open_fds_made(), 0);
  ASSERT_EQ((int)Access::fd_map(w).size(), 0);
  ASSERT_EQ(Access::verdict(w).load(), DMABUF_UNSUPPORTED);
  ASSERT_EQ(w.is_dmabuf_supported(), 0);
  /* From here on nothing is attempted. */
  ibv_mr* again = reg_gpu(w);
  ASSERT_EQ(again->lkey, kPlainLkey);
  ASSERT_EQ(F.exports, 1);
  ASSERT_EQ(F.dmabuf_regs, 1);
  return 0;
}

int test_other_errno_is_not_a_verdict() {
  IBVWrapper& w = fresh(DMABUF_UNDECIDED);
  F.dmabuf_errno = EINVAL;
  ibv_mr* mr = reg_gpu(w);
  ASSERT_EQ(mr->lkey, kPlainLkey);
  ASSERT_EQ(F.closes, 1);
  ASSERT_EQ(open_fds_made(), 0);
  ASSERT_EQ(Access::verdict(w).load(), DMABUF_UNDECIDED);
  ASSERT_EQ(w.is_dmabuf_supported(), 1);
  /* So the next registration tries again, and can succeed. */
  F.dmabuf_errno = 0;
  ibv_mr* second = reg_gpu(w);
  ASSERT_EQ(second->lkey, kDmabufLkey);
  ASSERT_EQ(F.exports, 2);
  ASSERT_EQ(Access::verdict(w).load(), DMABUF_SUPPORTED);
  ASSERT_EQ(w.dereg_mr(second), 0);
  ASSERT_EQ(open_fds_made(), 0);
  return 0;
}

int test_refusal_demotes_and_dereg_still_closes() {
  IBVWrapper& w = fresh(DMABUF_SUPPORTED);
  ibv_mr* first = reg_gpu(w);
  ASSERT_EQ(first->lkey, kDmabufLkey);
  ASSERT_EQ(open_fds_made(), 1);
  /* A later registration is refused: the verdict drops to unsupported. */
  F.dmabuf_errno = ENOSYS;
  ibv_mr* second = reg_gpu(w);
  ASSERT_EQ(second->lkey, kPlainLkey);
  ASSERT_EQ(Access::verdict(w).load(), DMABUF_UNSUPPORTED);
  /* The first MR was made while dma-buf was supported; its fd must still
   * be closed now that it is not. */
  ASSERT_EQ(open_fds_made(), 1);
  ASSERT_EQ(w.dereg_mr(first), 0);
  ASSERT_EQ(open_fds_made(), 0);
  ASSERT_EQ((int)Access::fd_map(w).size(), 0);
  /* The plain MR has no fd to close. */
  int closes = F.closes;
  ASSERT_EQ(w.dereg_mr(second), 0);
  ASSERT_EQ(F.closes, closes);
  return 0;
}

int test_host_memory_is_not_attempted() {
  IBVWrapper& w = fresh(DMABUF_UNDECIDED);
  F.host = true;
  ibv_mr* mr = reg_gpu(w);
  ASSERT_EQ(mr->lkey, kPlainLkey);
  ASSERT_EQ(F.exports, 0);
  ASSERT_EQ(F.dmabuf_regs, 0);
  /* And it settles nothing: a later device buffer still decides. */
  ASSERT_EQ(Access::verdict(w).load(), DMABUF_UNDECIDED);
  F.host = false;
  ibv_mr* gpu = reg_gpu(w);
  ASSERT_EQ(gpu->lkey, kDmabufLkey);
  ASSERT_EQ(Access::verdict(w).load(), DMABUF_SUPPORTED);
  ASSERT_EQ(w.dereg_mr(gpu), 0);
  return 0;
}

int test_export_failure_is_not_a_verdict() {
  IBVWrapper& w = fresh(DMABUF_UNDECIDED);
  F.export_status = kExportFailed;
  ibv_mr* mr = reg_gpu(w);
  /* An HSA status is not an errno: nothing is learned about the kernel,
   * there is no fd to close, and the plain path answers. */
  ASSERT_EQ(mr->lkey, kPlainLkey);
  ASSERT_EQ(F.dmabuf_regs, 0);
  ASSERT_EQ(F.closes, 0);
  ASSERT_EQ(Access::verdict(w).load(), DMABUF_UNDECIDED);
  return 0;
}

int test_unsupported_goes_straight_to_plain() {
  IBVWrapper& w = fresh(DMABUF_UNSUPPORTED);
  ibv_mr* mr = reg_gpu(w);
  ASSERT_EQ(mr->lkey, kPlainLkey);
  ASSERT_EQ(F.exports, 0);
  /* GPU memory the plain path cannot register comes back null, which is
   * what QueuePair checks for. */
  F.plain_ok = false;
  ASSERT_TRUE(reg_gpu(w) == nullptr);
  return 0;
}

int test_both_paths_fail() {
  IBVWrapper& w = fresh(DMABUF_UNDECIDED);
  F.dmabuf_errno = EOPNOTSUPP;
  F.plain_ok = false;
  ASSERT_TRUE(reg_gpu(w) == nullptr);
  ASSERT_EQ(open_fds_made(), 0);
  ASSERT_EQ(Access::verdict(w).load(), DMABUF_UNSUPPORTED);
  return 0;
}

int test_register_an_fd_directly() {
  IBVWrapper& w = fresh(DMABUF_UNDECIDED);
  int fd = open("/dev/null", O_RDONLY);
  /* The caller owns this fd: a failure is a verdict, and the wrapper does
   * not close it. */
  F.dmabuf_errno = EOPNOTSUPP;
  ASSERT_TRUE(w.reg_dmabuf_fd(&g_pd, &g_buffer, 4096, fd, kAccess) == nullptr);
  ASSERT_EQ(Access::verdict(w).load(), DMABUF_UNSUPPORTED);
  ASSERT_EQ(F.closes, 0);
  ASSERT_TRUE(fd_is_open(fd));
  close(fd);

  /* Without the symbol there is no call to learn from, and a stale errno
   * must not become a verdict. */
  IBVWrapper& w2 = fresh(DMABUF_UNDECIDED);
  Access::funcs(w2).reg_dmabuf_mr = nullptr;
  errno = EOPNOTSUPP;
  ASSERT_TRUE(w2.reg_dmabuf_fd(&g_pd, &g_buffer, 4096, 0, kAccess) == nullptr);
  ASSERT_EQ(Access::verdict(w2).load(), DMABUF_UNDECIDED);

  IBVWrapper& w3 = fresh(DMABUF_UNDECIDED);
  ibv_mr* mr = w3.reg_dmabuf_fd(&g_pd, &g_buffer, 4096, 0, kAccess);
  ASSERT_TRUE(mr != nullptr);
  ASSERT_EQ(Access::verdict(w3).load(), DMABUF_SUPPORTED);
  return 0;
}

int test_what_callers_are_told() {
  /* An attempt is allowed until dma-buf is refused; only a confirmed
   * verdict unlocks consumers with no fall-back (BNXT's CQ memory). */
  struct {
    int verdict;
    int allowed;
    int confirmed;
  } rows[] = {
    {DMABUF_UNDECIDED, 1, 0},
    {DMABUF_SUPPORTED, 1, 1},
    {DMABUF_UNSUPPORTED, 0, 0},
  };
  for (auto& r : rows) {
    IBVWrapper& w = fresh(r.verdict);
    ASSERT_EQ(w.is_dmabuf_supported(), r.allowed);
    ASSERT_EQ(w.is_dmabuf_confirmed(), r.confirmed);
  }
  /* A wrapper that did not initialize never says yes. */
  IBVWrapper& w = fresh(DMABUF_SUPPORTED, false);
  ASSERT_EQ(w.is_dmabuf_supported(), 0);
  ASSERT_EQ(w.is_dmabuf_confirmed(), 0);
  w.is_initialized = false;
  return 0;
}

} // namespace

int main() {
  test_attempt_succeeds();
  test_refused_falls_back_and_latches();
  test_other_errno_is_not_a_verdict();
  test_refusal_demotes_and_dereg_still_closes();
  test_host_memory_is_not_attempted();
  test_export_failure_is_not_a_verdict();
  test_unsupported_goes_straight_to_plain();
  test_both_paths_fail();
  test_register_an_fd_directly();
  test_what_callers_are_told();
  printf("test-ibv-wrapper-dmabuf: all passed\n");
  return 0;
}
