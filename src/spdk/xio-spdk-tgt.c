/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * xio-spdk-tgt -- SPDK target that owns an NVMe controller in user
 * space and shares it three ways:
 *
 *   - SPDK's ublk target exposes a namespace as /dev/ublkbN for
 *     ordinary block I/O (stock ublk_* RPCs); xio_ublk_alias adds a
 *     /dev/xio-NAME alias for it.
 *   - The xio_* RPCs below hand out NVMe I/O queue pairs to other
 *     processes. The queue memory belongs to the client; SPDK creates
 *     the queue on the controller and then never touches it, so the
 *     client (a CPU thread or a GPU kernel) builds SQEs, rings the BAR0
 *     doorbells and reaps CQEs on its own.
 *
 * Memory the controller performs DMA on must be known to SPDK, so a
 * client first registers a hugepage-backed file with xio_mem_register
 * and then places its queues and data buffers inside it.
 */

#include "spdk/bdev.h"
#include "spdk/env.h"
#include "spdk/event.h"
#include "spdk/log.h"
#include "spdk/nvme.h"
#include "spdk/queue.h"
#include "spdk/rpc.h"
#include "spdk/stdinc.h"
#include "spdk/string.h"
#include "spdk/thread.h"
#include "spdk/util.h"

/* Exported by SPDK's bdev_nvme module but not declared in a public header. */
struct spdk_nvme_ctrlr* bdev_nvme_get_ctrlr(struct spdk_bdev* bdev);

#define XIO_CHUNK_SIZE (2ULL * 1024 * 1024)
#define XIO_NVME_PAGE 4096ULL
#define XIO_DOORBELL_BASE 0x1000U
#define XIO_REAP_PERIOD_US (1000 * 1000)

struct xio_mem {
  uint32_t id;
  void* vaddr;
  uint64_t size;
  pid_t owner;
  uint32_t queues;
  char* path;
  TAILQ_ENTRY(xio_mem) link;
};

struct xio_queue {
  uint32_t id;
  struct spdk_nvme_qpair* qpair;
  struct xio_mem* mem;
  pid_t owner;
  uint16_t qid;
  uint32_t qsize;
  void* cq;
  uint64_t cq_bytes;
  char* bdev_name;
  char traddr[SPDK_NVMF_TRADDR_MAX_LEN + 1];
  TAILQ_ENTRY(xio_queue) link;
};

struct xio_alias {
  char path[96];
  TAILQ_ENTRY(xio_alias) link;
};

static TAILQ_HEAD(, xio_alias) g_aliases = TAILQ_HEAD_INITIALIZER(g_aliases);
static TAILQ_HEAD(, xio_mem) g_mems = TAILQ_HEAD_INITIALIZER(g_mems);
static TAILQ_HEAD(, xio_queue) g_queues = TAILQ_HEAD_INITIALIZER(g_queues);
static uint32_t g_next_id = 1;
static struct spdk_poller* g_reaper;

static struct xio_mem* xio_mem_find(uint32_t id) {
  struct xio_mem* m;

  TAILQ_FOREACH(m, &g_mems, link) {
    if (m->id == id) {
      return m;
    }
  }
  return NULL;
}

static struct xio_queue* xio_queue_find(uint32_t id) {
  struct xio_queue* q;

  TAILQ_FOREACH(q, &g_queues, link) {
    if (q->id == id) {
      return q;
    }
  }
  return NULL;
}

static void xio_mem_release(struct xio_mem* m) {
  TAILQ_REMOVE(&g_mems, m, link);
  spdk_mem_unregister(m->vaddr, m->size);
  munmap(m->vaddr, m->size);
  free(m->path);
  free(m);
}

static void xio_queue_release(struct xio_queue* q) {
  TAILQ_REMOVE(&g_queues, q, link);
  /* SPDK drains the CQ while deleting the queue and would report every
   * completion the client already consumed as unexpected. */
  memset(q->cq, 0, q->cq_bytes);
  spdk_nvme_ctrlr_free_io_qpair(q->qpair);
  q->mem->queues--;
  free(q->bdev_name);
  free(q);
}

static bool xio_owner_gone(pid_t pid) {
  return pid > 0 && kill(pid, 0) < 0 && errno == ESRCH;
}

/* Reclaim queues and memory whose owning process exited without freeing. */
static int xio_reap(void* ctx) {
  struct xio_queue *q, *qtmp;
  struct xio_mem *m, *mtmp;
  int n = 0;

  TAILQ_FOREACH_SAFE(q, &g_queues, link, qtmp) {
    if (xio_owner_gone(q->owner)) {
      SPDK_NOTICELOG("xio: reclaiming queue %u (qid %u) from pid %d\n", q->id,
                     q->qid, q->owner);
      xio_queue_release(q);
      n++;
    }
  }
  TAILQ_FOREACH_SAFE(m, &g_mems, link, mtmp) {
    if (m->queues == 0 && xio_owner_gone(m->owner)) {
      SPDK_NOTICELOG("xio: reclaiming memory %u from pid %d\n", m->id,
                     m->owner);
      xio_mem_release(m);
      n++;
    }
  }
  return n ? SPDK_POLLER_BUSY : SPDK_POLLER_IDLE;
}

/* ------------------------------------------------------------------ */
/* xio_mem_register / xio_mem_unregister                               */
/* ------------------------------------------------------------------ */

struct rpc_mem_register {
  char* path;
  uint64_t size;
  int32_t pid;
};

static const struct spdk_json_object_decoder rpc_mem_register_decoders[] = {
  {"path", offsetof(struct rpc_mem_register, path), spdk_json_decode_string},
  {"size", offsetof(struct rpc_mem_register, size), spdk_json_decode_uint64},
  {"pid", offsetof(struct rpc_mem_register, pid), spdk_json_decode_int32, true},
};

static void rpc_xio_mem_register(struct spdk_jsonrpc_request* request,
                                 const struct spdk_json_val* params) {
  struct rpc_mem_register req = {};
  struct spdk_json_write_ctx* w;
  struct xio_mem* m = NULL;
  void* vaddr = MAP_FAILED;
  uint64_t off;
  int fd = -1, rc;

  if (spdk_json_decode_object(params, rpc_mem_register_decoders,
                              SPDK_COUNTOF(rpc_mem_register_decoders), &req)) {
    spdk_jsonrpc_send_error_response(request, SPDK_JSONRPC_ERROR_INVALID_PARAMS,
                                     "path and size are required");
    goto out;
  }
  if (req.size == 0 || req.size % XIO_CHUNK_SIZE) {
    spdk_jsonrpc_send_error_response(request, SPDK_JSONRPC_ERROR_INVALID_PARAMS,
                                     "size must be a multiple of 2 MiB");
    goto out;
  }

  fd = open(req.path, O_RDWR | O_CLOEXEC);
  if (fd < 0) {
    spdk_jsonrpc_send_error_response_fmt(request, -errno, "open %s: %s",
                                         req.path, spdk_strerror(errno));
    goto out;
  }
  vaddr = mmap(NULL, req.size, PROT_READ | PROT_WRITE,
               MAP_SHARED | MAP_POPULATE, fd, 0);
  if (vaddr == MAP_FAILED) {
    spdk_jsonrpc_send_error_response_fmt(request, -errno, "mmap %s: %s",
                                         req.path, spdk_strerror(errno));
    goto out;
  }
  if ((uintptr_t)vaddr % XIO_CHUNK_SIZE) {
    spdk_jsonrpc_send_error_response(request, SPDK_JSONRPC_ERROR_INVALID_PARAMS,
                                     "file is not backed by 2 MiB hugepages");
    goto out;
  }

  /* Makes the range a valid DMA target: with an IOMMU this installs the
   * mapping, without one it records the physical address of each page. */
  rc = spdk_mem_register(vaddr, req.size);
  if (rc) {
    spdk_jsonrpc_send_error_response_fmt(request, rc, "spdk_mem_register: %s",
                                         spdk_strerror(-rc));
    goto out;
  }

  m = calloc(1, sizeof(*m));
  if (m == NULL) {
    spdk_mem_unregister(vaddr, req.size);
    spdk_jsonrpc_send_error_response(request, -ENOMEM, "out of memory");
    goto out;
  }
  m->id = g_next_id++;
  m->vaddr = vaddr;
  m->size = req.size;
  m->owner = req.pid;
  m->path = req.path;
  req.path = NULL;
  vaddr = MAP_FAILED;
  TAILQ_INSERT_TAIL(&g_mems, m, link);

  w = spdk_jsonrpc_begin_result(request);
  spdk_json_write_object_begin(w);
  spdk_json_write_named_uint32(w, "mem_id", m->id);
  spdk_json_write_named_uint64(w, "chunk_size", XIO_CHUNK_SIZE);
  spdk_json_write_named_array_begin(w, "iovas");
  for (off = 0; off < m->size; off += XIO_CHUNK_SIZE) {
    spdk_json_write_uint64(w, spdk_vtophys((uint8_t*)m->vaddr + off, NULL));
  }
  spdk_json_write_array_end(w);
  spdk_json_write_object_end(w);
  spdk_jsonrpc_end_result(request, w);

out:
  if (vaddr != MAP_FAILED) {
    munmap(vaddr, req.size);
  }
  if (fd >= 0) {
    close(fd);
  }
  free(req.path);
}
SPDK_RPC_REGISTER("xio_mem_register", rpc_xio_mem_register, SPDK_RPC_RUNTIME)

struct rpc_id {
  uint32_t id;
};

static const struct spdk_json_object_decoder rpc_mem_id_decoders[] = {
  {"mem_id", offsetof(struct rpc_id, id), spdk_json_decode_uint32},
};

static void rpc_xio_mem_unregister(struct spdk_jsonrpc_request* request,
                                   const struct spdk_json_val* params) {
  struct rpc_id req = {};
  struct xio_mem* m;

  if (spdk_json_decode_object(params, rpc_mem_id_decoders,
                              SPDK_COUNTOF(rpc_mem_id_decoders), &req)) {
    spdk_jsonrpc_send_error_response(request, SPDK_JSONRPC_ERROR_INVALID_PARAMS,
                                     "mem_id is required");
    return;
  }
  m = xio_mem_find(req.id);
  if (m == NULL) {
    spdk_jsonrpc_send_error_response(request, -ENOENT, "no such mem_id");
    return;
  }
  if (m->queues) {
    spdk_jsonrpc_send_error_response(request, -EBUSY,
                                     "memory still holds NVMe queues");
    return;
  }
  xio_mem_release(m);
  spdk_jsonrpc_send_bool_response(request, true);
}
SPDK_RPC_REGISTER("xio_mem_unregister", rpc_xio_mem_unregister,
                  SPDK_RPC_RUNTIME)

/* ------------------------------------------------------------------ */
/* xio_queue_alloc / xio_queue_free                                    */
/* ------------------------------------------------------------------ */

struct rpc_queue_alloc {
  char* bdev;
  uint32_t mem_id;
  uint64_t sq_offset;
  uint64_t cq_offset;
  uint32_t qsize;
  int32_t pid;
};

static const struct spdk_json_object_decoder rpc_queue_alloc_decoders[] = {
  {"bdev", offsetof(struct rpc_queue_alloc, bdev), spdk_json_decode_string},
  {"mem_id", offsetof(struct rpc_queue_alloc, mem_id), spdk_json_decode_uint32},
  {"sq_offset", offsetof(struct rpc_queue_alloc, sq_offset),
   spdk_json_decode_uint64},
  {"cq_offset", offsetof(struct rpc_queue_alloc, cq_offset),
   spdk_json_decode_uint64},
  {"qsize", offsetof(struct rpc_queue_alloc, qsize), spdk_json_decode_uint32},
  {"pid", offsetof(struct rpc_queue_alloc, pid), spdk_json_decode_int32, true},
};

/* A ring must be page aligned and physically contiguous, which a single
 * hugepage guarantees. */
static bool xio_ring_fits(const struct xio_mem* m, uint64_t off,
                          uint64_t bytes) {
  return off % XIO_NVME_PAGE == 0 && bytes <= m->size &&
         off <= m->size - bytes &&
         off / XIO_CHUNK_SIZE == (off + bytes - 1) / XIO_CHUNK_SIZE;
}

/* bdev_nvme names its bdevs <controller>n<nsid>, which is the only public
 * link from a bdev back to its namespace. */
static uint32_t xio_bdev_nsid(struct spdk_nvme_ctrlr* ctrlr, const char* bdev) {
  const char* n = strrchr(bdev, 'n');
  uint32_t nsid = n ? (uint32_t)strtoul(n + 1, NULL, 10) : 0;

  if (nsid != 0 && spdk_nvme_ctrlr_is_active_ns(ctrlr, nsid)) {
    return nsid;
  }
  return spdk_nvme_ctrlr_get_first_active_ns(ctrlr);
}

static void rpc_xio_queue_alloc(struct spdk_jsonrpc_request* request,
                                const struct spdk_json_val* params) {
  struct rpc_queue_alloc req = {};
  struct spdk_nvme_io_qpair_opts opts;
  const struct spdk_nvme_ctrlr_data* cdata;
  union spdk_nvme_cap_register cap;
  struct spdk_json_write_ctx* w;
  struct spdk_nvme_ctrlr* ctrlr;
  struct spdk_nvme_ns* ns;
  struct spdk_bdev* bdev;
  struct xio_queue* q = NULL;
  struct xio_mem* m;
  uint64_t sq_bytes, cq_bytes;
  uint32_t nsid, stride;

  if (spdk_json_decode_object(params, rpc_queue_alloc_decoders,
                              SPDK_COUNTOF(rpc_queue_alloc_decoders), &req)) {
    spdk_jsonrpc_send_error_response(
      request, SPDK_JSONRPC_ERROR_INVALID_PARAMS,
      "bdev, mem_id, sq_offset, cq_offset and qsize are required");
    goto out;
  }

  bdev = spdk_bdev_get_by_name(req.bdev);
  ctrlr = bdev ? bdev_nvme_get_ctrlr(bdev) : NULL;
  if (ctrlr == NULL) {
    spdk_jsonrpc_send_error_response_fmt(request, -ENODEV,
                                         "%s is not an NVMe bdev", req.bdev);
    goto out;
  }
  if (spdk_nvme_ctrlr_get_transport_id(ctrlr)->trtype !=
      SPDK_NVME_TRANSPORT_PCIE) {
    spdk_jsonrpc_send_error_response(request, -ENOTSUP,
                                     "only PCIe controllers have doorbells");
    goto out;
  }
  cdata = spdk_nvme_ctrlr_get_data(ctrlr);
  if (cdata->oacs.dbcs) {
    /* SPDK enables shadow doorbells on such controllers, and a client
     * writing BAR0 directly would then be ignored. */
    spdk_jsonrpc_send_error_response(
      request, -ENOTSUP, "controller uses shadow doorbells (DBBUF)");
    goto out;
  }

  m = xio_mem_find(req.mem_id);
  if (m == NULL) {
    spdk_jsonrpc_send_error_response(request, -ENOENT, "no such mem_id");
    goto out;
  }
  cap = spdk_nvme_ctrlr_get_regs_cap(ctrlr);
  if (req.qsize < 2 || req.qsize > (uint32_t)cap.bits.mqes + 1) {
    spdk_jsonrpc_send_error_response_fmt(request,
                                         SPDK_JSONRPC_ERROR_INVALID_PARAMS,
                                         "qsize must be 2..%u",
                                         (uint32_t)cap.bits.mqes + 1);
    goto out;
  }
  sq_bytes = (uint64_t)req.qsize * sizeof(struct spdk_nvme_cmd);
  cq_bytes = (uint64_t)req.qsize * sizeof(struct spdk_nvme_cpl);
  if (!xio_ring_fits(m, req.sq_offset, sq_bytes) ||
      !xio_ring_fits(m, req.cq_offset, cq_bytes) ||
      (req.sq_offset < req.cq_offset + cq_bytes &&
       req.cq_offset < req.sq_offset + sq_bytes)) {
    spdk_jsonrpc_send_error_response(
      request, SPDK_JSONRPC_ERROR_INVALID_PARAMS,
      "SQ and CQ must be 4 KiB aligned, disjoint, and each inside one 2 MiB "
      "chunk of the registered memory");
    goto out;
  }

  q = calloc(1, sizeof(*q));
  if (q == NULL) {
    spdk_jsonrpc_send_error_response(request, -ENOMEM, "out of memory");
    goto out;
  }

  spdk_nvme_ctrlr_get_default_io_qpair_opts(ctrlr, &opts, sizeof(opts));
  opts.io_queue_size = req.qsize;
  opts.io_queue_requests = req.qsize;
  opts.sq.vaddr = (struct spdk_nvme_cmd*)((uint8_t*)m->vaddr + req.sq_offset);
  opts.sq.paddr = spdk_vtophys(opts.sq.vaddr, NULL);
  opts.sq.buffer_size = sq_bytes;
  opts.cq.vaddr = (struct spdk_nvme_cpl*)((uint8_t*)m->vaddr + req.cq_offset);
  opts.cq.paddr = spdk_vtophys(opts.cq.vaddr, NULL);
  opts.cq.buffer_size = cq_bytes;

  /* Creates the CQ and SQ on the controller. The qpair is never added to
   * a poll group, so SPDK does not submit to it or reap from it. */
  q->qpair = spdk_nvme_ctrlr_alloc_io_qpair(ctrlr, &opts, sizeof(opts));
  if (q->qpair == NULL) {
    spdk_jsonrpc_send_error_response(request, -EIO,
                                     "controller refused the queue pair");
    goto out;
  }

  q->id = g_next_id++;
  q->mem = m;
  q->owner = req.pid;
  q->qid = spdk_nvme_qpair_get_id(q->qpair);
  q->qsize = req.qsize;
  q->cq = opts.cq.vaddr;
  q->cq_bytes = cq_bytes;
  q->bdev_name = req.bdev;
  req.bdev = NULL;
  snprintf(q->traddr, sizeof(q->traddr), "%s",
           spdk_nvme_ctrlr_get_transport_id(ctrlr)->traddr);
  m->queues++;
  TAILQ_INSERT_TAIL(&g_queues, q, link);

  nsid = xio_bdev_nsid(ctrlr, q->bdev_name);
  ns = spdk_nvme_ctrlr_get_ns(ctrlr, nsid);
  stride = 4U << cap.bits.dstrd;

  w = spdk_jsonrpc_begin_result(request);
  spdk_json_write_object_begin(w);
  spdk_json_write_named_uint32(w, "queue_id", q->id);
  spdk_json_write_named_uint32(w, "qid", q->qid);
  spdk_json_write_named_uint32(w, "qsize", q->qsize);
  spdk_json_write_named_string(w, "traddr", q->traddr);
  spdk_json_write_named_uint32(w, "sq_doorbell",
                               XIO_DOORBELL_BASE + (2U * q->qid) * stride);
  spdk_json_write_named_uint32(w, "cq_doorbell",
                               XIO_DOORBELL_BASE + (2U * q->qid + 1) * stride);
  spdk_json_write_named_uint32(w, "nsid", nsid);
  spdk_json_write_named_uint32(w, "lba_size",
                               ns ? spdk_nvme_ns_get_sector_size(ns) : 0);
  spdk_json_write_named_uint64(w, "num_lbas",
                               ns ? spdk_nvme_ns_get_num_sectors(ns) : 0);
  spdk_json_write_named_uint32(w, "max_xfer_size",
                               spdk_nvme_ctrlr_get_max_xfer_size(ctrlr));
  spdk_json_write_object_end(w);
  spdk_jsonrpc_end_result(request, w);
  q = NULL;

out:
  free(q);
  free(req.bdev);
}
SPDK_RPC_REGISTER("xio_queue_alloc", rpc_xio_queue_alloc, SPDK_RPC_RUNTIME)

static const struct spdk_json_object_decoder rpc_queue_id_decoders[] = {
  {"queue_id", offsetof(struct rpc_id, id), spdk_json_decode_uint32},
};

static void rpc_xio_queue_free(struct spdk_jsonrpc_request* request,
                               const struct spdk_json_val* params) {
  struct rpc_id req = {};
  struct xio_queue* q;

  if (spdk_json_decode_object(params, rpc_queue_id_decoders,
                              SPDK_COUNTOF(rpc_queue_id_decoders), &req)) {
    spdk_jsonrpc_send_error_response(request, SPDK_JSONRPC_ERROR_INVALID_PARAMS,
                                     "queue_id is required");
    return;
  }
  q = xio_queue_find(req.id);
  if (q == NULL) {
    spdk_jsonrpc_send_error_response(request, -ENOENT, "no such queue_id");
    return;
  }
  xio_queue_release(q);
  spdk_jsonrpc_send_bool_response(request, true);
}
SPDK_RPC_REGISTER("xio_queue_free", rpc_xio_queue_free, SPDK_RPC_RUNTIME)

static void rpc_xio_get_queues(struct spdk_jsonrpc_request* request,
                               const struct spdk_json_val* params) {
  struct spdk_json_write_ctx* w;
  struct xio_queue* q;

  if (params != NULL) {
    spdk_jsonrpc_send_error_response(request, SPDK_JSONRPC_ERROR_INVALID_PARAMS,
                                     "xio_get_queues takes no parameters");
    return;
  }
  w = spdk_jsonrpc_begin_result(request);
  spdk_json_write_array_begin(w);
  TAILQ_FOREACH(q, &g_queues, link) {
    spdk_json_write_object_begin(w);
    spdk_json_write_named_uint32(w, "queue_id", q->id);
    spdk_json_write_named_string(w, "bdev", q->bdev_name);
    spdk_json_write_named_string(w, "traddr", q->traddr);
    spdk_json_write_named_uint32(w, "qid", q->qid);
    spdk_json_write_named_uint32(w, "qsize", q->qsize);
    spdk_json_write_named_uint32(w, "mem_id", q->mem->id);
    spdk_json_write_named_int32(w, "pid", q->owner);
    spdk_json_write_object_end(w);
  }
  spdk_json_write_array_end(w);
  spdk_jsonrpc_end_result(request, w);
}
SPDK_RPC_REGISTER("xio_get_queues", rpc_xio_get_queues, SPDK_RPC_RUNTIME)

/* ------------------------------------------------------------------ */
/* xio_ublk_alias / xio_ublk_unalias                                   */
/* ------------------------------------------------------------------ */

struct rpc_ublk_alias {
  uint32_t ublk_id;
  char* name;
};

static const struct spdk_json_object_decoder rpc_ublk_alias_decoders[] = {
  {"ublk_id", offsetof(struct rpc_ublk_alias, ublk_id),
   spdk_json_decode_uint32},
  {"name", offsetof(struct rpc_ublk_alias, name), spdk_json_decode_string,
   true},
};

static bool xio_alias_name_ok(const char* name) {
  size_t len = strlen(name);

  return len > 0 && len <= 64 && name[0] != '.' &&
         strspn(name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
                      "0123456789._-") == len;
}

/* The ublk driver always names its disks ublkb<N>; give one a
 * recognisable /dev/xio-<name> alias for as long as the target runs. */
static void rpc_xio_ublk_alias(struct spdk_jsonrpc_request* request,
                               const struct spdk_json_val* params) {
  struct rpc_ublk_alias req = {};
  struct spdk_json_write_ctx* w;
  struct xio_alias* a = NULL;
  char target[32], disk[48];
  struct stat st;

  if (spdk_json_decode_object(params, rpc_ublk_alias_decoders,
                              SPDK_COUNTOF(rpc_ublk_alias_decoders), &req)) {
    spdk_jsonrpc_send_error_response(request, SPDK_JSONRPC_ERROR_INVALID_PARAMS,
                                     "ublk_id is required");
    goto out;
  }
  snprintf(target, sizeof(target), "ublkb%u", req.ublk_id);
  snprintf(disk, sizeof(disk), "/dev/%s", target);
  if (access(disk, F_OK) != 0) {
    spdk_jsonrpc_send_error_response_fmt(request, -ENODEV, "%s does not exist",
                                         disk);
    goto out;
  }
  if (req.name && !xio_alias_name_ok(req.name)) {
    spdk_jsonrpc_send_error_response(request, SPDK_JSONRPC_ERROR_INVALID_PARAMS,
                                     "name may hold letters, digits, '.', '_' "
                                     "and '-' only");
    goto out;
  }

  a = calloc(1, sizeof(*a));
  if (a == NULL) {
    spdk_jsonrpc_send_error_response(request, -ENOMEM, "out of memory");
    goto out;
  }
  if (req.name) {
    snprintf(a->path, sizeof(a->path), "/dev/xio-%s", req.name);
  } else {
    snprintf(a->path, sizeof(a->path), "/dev/xio-ublk%u", req.ublk_id);
  }

  /* Replace an alias left dangling by an earlier run, but not one that
   * still resolves to a device. */
  if (lstat(a->path, &st) == 0) {
    if (!S_ISLNK(st.st_mode) || stat(a->path, &st) == 0) {
      spdk_jsonrpc_send_error_response_fmt(request, -EEXIST,
                                           "%s is already in use", a->path);
      goto out;
    }
    unlink(a->path);
  }
  if (symlink(target, a->path) < 0) {
    spdk_jsonrpc_send_error_response_fmt(request, -errno, "symlink %s: %s",
                                         a->path, spdk_strerror(errno));
    goto out;
  }
  TAILQ_INSERT_TAIL(&g_aliases, a, link);

  w = spdk_jsonrpc_begin_result(request);
  spdk_json_write_string(w, a->path);
  spdk_jsonrpc_end_result(request, w);
  a = NULL;

out:
  free(a);
  free(req.name);
}
SPDK_RPC_REGISTER("xio_ublk_alias", rpc_xio_ublk_alias, SPDK_RPC_RUNTIME)

struct rpc_path {
  char* path;
};

static const struct spdk_json_object_decoder rpc_path_decoders[] = {
  {"path", offsetof(struct rpc_path, path), spdk_json_decode_string},
};

static void rpc_xio_ublk_unalias(struct spdk_jsonrpc_request* request,
                                 const struct spdk_json_val* params) {
  struct rpc_path req = {};
  struct xio_alias* a;

  if (spdk_json_decode_object(params, rpc_path_decoders,
                              SPDK_COUNTOF(rpc_path_decoders), &req)) {
    spdk_jsonrpc_send_error_response(request, SPDK_JSONRPC_ERROR_INVALID_PARAMS,
                                     "path is required");
    return;
  }
  TAILQ_FOREACH(a, &g_aliases, link) {
    if (strcmp(a->path, req.path) == 0) {
      break;
    }
  }
  free(req.path);
  if (a == NULL) {
    spdk_jsonrpc_send_error_response(request, -ENOENT, "no such alias");
    return;
  }
  TAILQ_REMOVE(&g_aliases, a, link);
  unlink(a->path);
  free(a);
  spdk_jsonrpc_send_bool_response(request, true);
}
SPDK_RPC_REGISTER("xio_ublk_unalias", rpc_xio_ublk_unalias, SPDK_RPC_RUNTIME)

/* ------------------------------------------------------------------ */
/* Application                                                         */
/* ------------------------------------------------------------------ */

static void xio_tgt_started(void* arg) {
  g_reaper = SPDK_POLLER_REGISTER(xio_reap, NULL, XIO_REAP_PERIOD_US);
  SPDK_NOTICELOG("xio-spdk-tgt ready\n");
}

/* Client queues must be deleted before bdev_nvme detaches the controller. */
static void xio_tgt_shutdown(void) {
  struct xio_alias* a;
  struct xio_queue* q;
  struct xio_mem* m;

  spdk_poller_unregister(&g_reaper);
  while ((a = TAILQ_FIRST(&g_aliases)) != NULL) {
    TAILQ_REMOVE(&g_aliases, a, link);
    unlink(a->path);
    free(a);
  }
  while ((q = TAILQ_FIRST(&g_queues)) != NULL) {
    xio_queue_release(q);
  }
  while ((m = TAILQ_FIRST(&g_mems)) != NULL) {
    xio_mem_release(m);
  }
  spdk_app_stop(0);
}

int main(int argc, char** argv) {
  struct spdk_app_opts opts = {};
  int rc;

  spdk_app_opts_init(&opts, sizeof(opts));
  opts.name = "xio-spdk-tgt";
  opts.shutdown_cb = xio_tgt_shutdown;

  rc = spdk_app_parse_args(argc, argv, &opts, NULL, NULL, NULL, NULL);
  if (rc != SPDK_APP_PARSE_ARGS_SUCCESS) {
    return rc == SPDK_APP_PARSE_ARGS_HELP ? 0 : 1;
  }
  rc = spdk_app_start(&opts, xio_tgt_started, NULL);
  spdk_app_fini();
  return rc;
}
