/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * Unit tests for the initial packet sequence number of an rdma-ep QP:
 * ROCXIO_LOCAL_PSN is the PSN this side sends from, it is advertised to the
 * peer in the local DestInfo, and the peer's value is the one this side
 * expects to receive from. The two had been confused: sq_psn was always 0 and
 * the local DestInfo always said 0, so a peer expecting another PSN could not
 * be connected to.
 *
 * CPU-only. The verbs modify_qp is replaced by a fake that records the
 * attributes it is given, so no GPU, NIC or libibverbs is needed. Providers
 * that go through their own modify function (BNXT, ERNIC) are not covered;
 * the generic path is the one that programs sq_psn and rq_psn.
 */

#include <cstdlib>
#include <cstring>
#include <vector>

#include "gda-backend.hpp"
#include "ibv-wrapper.hpp"
#include "xio-test-assert.h"

namespace xio {
namespace rdma_ep {

/* Befriended by IBVWrapper and by Backend: what a test may reach. */
struct IBVWrapperTestAccess {
  static auto& funcs(IBVWrapper& w) {
    return w.funcs_;
  }
};

struct BackendTestAccess {
  static void init_to_rtr(Backend& b, const DestInfo& remote) {
    b.modify_qp_init_to_rtr(remote);
  }
  static void rtr_to_rts(Backend& b) {
    b.modify_qp_rtr_to_rts();
  }
  static void loopback(Backend& b) {
    b.setup_qp_loopback();
  }
  static void set_qp(Backend& b, struct ibv_qp* qp) {
    b.qp_ = qp;
  }
  static uint32_t local_psn(const Backend& b) {
    return b.local_psn_;
  }
};

} // namespace rdma_ep
} // namespace xio

using namespace xio::rdma_ep;
using Access = xio::rdma_ep::IBVWrapperTestAccess;
using BAccess = xio::rdma_ep::BackendTestAccess;

namespace {

/** One modify_qp call, as the fake saw it. */
struct Call {
  struct ibv_qp_attr attr;
  int mask;
};

std::vector<Call> g_calls;

int fake_modify_qp(struct ibv_qp*, struct ibv_qp_attr* attr, int mask) {
  Call c;
  c.attr = *attr;
  c.mask = mask;
  g_calls.push_back(c);
  return 0;
}

/** The wrapper's function table, with modify_qp the fake. The wrapper is one
 *  for the whole process; constructing it tries libibverbs, which this
 *  machine may not have, and none of it is used here. */
void install_fake() {
  Access::funcs(ibv).modify_qp = &fake_modify_qp;
  g_calls.clear();
}

/** A backend with ROCXIO_LOCAL_PSN set to `env`, or unset. The provider is
 *  the generic one, whose transitions go through ibv.modify_qp. */
struct Env {
  explicit Env(const char* env) {
    if (env)
      setenv("ROCXIO_LOCAL_PSN", env, 1);
    else
      unsetenv("ROCXIO_LOCAL_PSN");
  }
  ~Env() {
    unsetenv("ROCXIO_LOCAL_PSN");
  }
};

BackendConfig generic() {
  BackendConfig cfg;
  cfg.provider = Provider::UNKNOWN;
  return cfg;
}

int test_default_is_zero() {
  Env env(nullptr);
  install_fake();
  Backend b(generic());
  ASSERT_EQ(BAccess::local_psn(b), 0u);
  ASSERT_EQ(b.get_local_dest_info().psn, 0);
  BAccess::rtr_to_rts(b);
  ASSERT_EQ(g_calls.size(), 1u);
  ASSERT_TRUE(g_calls[0].mask & IBV_QP_SQ_PSN);
  ASSERT_EQ(g_calls[0].attr.sq_psn, 0u);
  return 0;
}

int test_local_psn_is_sent_from_and_advertised() {
  Env env("111111");
  install_fake();
  Backend b(generic());
  ASSERT_EQ(b.get_local_dest_info().psn, 111111);
  BAccess::rtr_to_rts(b);
  ASSERT_EQ(g_calls.size(), 1u);
  ASSERT_EQ(g_calls[0].attr.qp_state, IBV_QPS_RTS);
  ASSERT_TRUE(g_calls[0].mask & IBV_QP_SQ_PSN);
  ASSERT_EQ(g_calls[0].attr.sq_psn, 111111u);
  return 0;
}

int test_peer_psn_is_the_one_expected() {
  /* The case that did not work: the two sides' PSNs differ. */
  Env env("111111");
  install_fake();
  Backend b(generic());
  DestInfo remote{};
  remote.qpn = 7;
  remote.psn = 222222;
  BAccess::init_to_rtr(b, remote);
  BAccess::rtr_to_rts(b);
  ASSERT_EQ(g_calls.size(), 2u);
  ASSERT_EQ(g_calls[0].attr.qp_state, IBV_QPS_RTR);
  ASSERT_TRUE(g_calls[0].mask & IBV_QP_RQ_PSN);
  ASSERT_EQ(g_calls[0].attr.rq_psn, 222222u);
  ASSERT_EQ(g_calls[0].attr.dest_qp_num, 7u);
  ASSERT_EQ(g_calls[1].attr.sq_psn, 111111u);
  ASSERT_NE(g_calls[0].attr.rq_psn, g_calls[1].attr.sq_psn);
  return 0;
}

int test_loopback_expects_what_it_sends() {
  /* A QP connected to itself must expect to receive from the PSN it sends
   * from. */
  Env env("123456");
  install_fake();
  Backend b(generic());
  struct ibv_qp qp = {};
  qp.qp_num = 42;
  BAccess::set_qp(b, &qp);
  BAccess::loopback(b);
  BAccess::set_qp(b, nullptr);
  ASSERT_EQ(g_calls.size(), 3u);
  ASSERT_EQ(g_calls[1].attr.qp_state, IBV_QPS_RTR);
  ASSERT_EQ(g_calls[1].attr.rq_psn, 123456u);
  ASSERT_EQ(g_calls[1].attr.dest_qp_num, 42u);
  ASSERT_EQ(g_calls[2].attr.qp_state, IBV_QPS_RTS);
  ASSERT_EQ(g_calls[2].attr.sq_psn, 123456u);
  return 0;
}

int test_the_psn_is_24_bits() {
  struct {
    const char* env;
    uint32_t want;
  } rows[] = {
    {"16777215", 0xFFFFFFu}, /* the largest PSN */
    {"16777216", 0u},        /* one past it wraps */
    {"16777217", 1u},
    {"0", 0u},
    {"abc", 0u}, /* not a number: the default */
    {"", 0u},
    {"12abc", 0u},
  };
  for (auto& r : rows) {
    Env env(r.env);
    install_fake();
    Backend b(generic());
    ASSERT_EQ(BAccess::local_psn(b), r.want);
    ASSERT_EQ((uint32_t)b.get_local_dest_info().psn, r.want);
    BAccess::rtr_to_rts(b);
    ASSERT_EQ(g_calls[0].attr.sq_psn, r.want);
  }
  return 0;
}

} // namespace

int main() {
  test_default_is_zero();
  test_local_psn_is_sent_from_and_advertised();
  test_peer_psn_is_the_one_expected();
  test_loopback_expects_what_it_sends();
  test_the_psn_is_24_bits();
  printf("test-rdma-psn: all passed\n");
  return 0;
}
