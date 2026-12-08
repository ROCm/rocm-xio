/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * xio-ublk -- ublk server that exposes a rocm-xio backend as a
 * /dev/ublkbN block device.
 *
 * One thread serves each ublk queue. It takes block requests from the
 * ublk driver through io_uring passthrough commands on /dev/ublkcN,
 * hands them to its QueueBackend, and commits the results. With the
 * nvme backend the I/O itself is issued by a persistent GPU kernel.
 */

#include <atomic>
#include <cerrno>
#include <climits>
#include <condition_variable>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <fcntl.h>
#include <getopt.h>
#include <liburing.h>
#include <linux/ublk_cmd.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "ublk-backend.h"

namespace {

using xio::ublk::BackendFactory;
using xio::ublk::BackendOptions;
using xio::ublk::Geometry;
using xio::ublk::QueueBackend;

constexpr const char* kCtrlDev = "/dev/ublk-control";
constexpr unsigned kSpinsBeforeYield = 256;
constexpr long kIdleWaitNs = 100 * 1000 * 1000;

struct Options {
  std::string backend = "nvme";
  BackendOptions be;
  int devId = -1;
  std::string name; /* /dev/xio-<name>; empty selects ublk<N> */
  unsigned queues = 1;
  unsigned depth = 32;
  unsigned maxIoBytes = 128 * 1024;
};

bool isPow2(uint64_t v) {
  return v && !(v & (v - 1));
}

/* ------------------------------------------------------------------ */
/* Control device                                                      */
/* ------------------------------------------------------------------ */

class Control {
public:
  ~Control() {
    if (ringReady_)
      io_uring_queue_exit(&ring_);
    if (fd_ >= 0)
      close(fd_);
  }

  int open() {
    fd_ = ::open(kCtrlDev, O_RDWR | O_CLOEXEC);
    if (fd_ < 0) {
      int e = errno;
      fprintf(stderr, "xio-ublk: open %s: %s (is ublk_drv loaded?)\n", kCtrlDev,
              strerror(e));
      return -e;
    }
    int rc = io_uring_queue_init(4, &ring_, IORING_SETUP_SQE128);
    if (rc < 0) {
      fprintf(stderr, "xio-ublk: control io_uring init: %s\n", strerror(-rc));
      return rc;
    }
    ringReady_ = true;
    return 0;
  }

  int command(unsigned op, uint32_t devId, void* buf = nullptr,
              uint16_t len = 0, uint64_t data = 0) {
    struct io_uring_sqe* sqe = io_uring_get_sqe(&ring_);
    if (!sqe)
      return -EBUSY;
    memset(sqe, 0, 2 * sizeof(*sqe));
    sqe->opcode = IORING_OP_URING_CMD;
    sqe->fd = fd_;
    sqe->cmd_op = op;

    struct ublksrv_ctrl_cmd cmd = {};
    cmd.dev_id = devId;
    cmd.queue_id = static_cast<__u16>(-1);
    cmd.len = len;
    cmd.addr = reinterpret_cast<__u64>(buf);
    cmd.data[0] = data;
    memcpy(sqe->cmd, &cmd, sizeof(cmd));

    int rc = io_uring_submit_and_wait(&ring_, 1);
    if (rc < 0)
      return rc;
    struct io_uring_cqe* cqe = nullptr;
    rc = io_uring_wait_cqe(&ring_, &cqe);
    if (rc < 0)
      return rc;
    rc = cqe->res;
    io_uring_cqe_seen(&ring_, cqe);
    return rc;
  }

private:
  int fd_ = -1;
  struct io_uring ring_ = {};
  bool ringReady_ = false;
};

/* ------------------------------------------------------------------ */
/* Queue thread                                                        */
/* ------------------------------------------------------------------ */

struct Shared {
  std::mutex lock;
  std::condition_variable cv;
  unsigned reported = 0;
  int error = 0;
  Geometry geometry;
  std::atomic<bool> stop{false};
};

class Queue {
public:
  Queue(unsigned qid, const Options& o, int charFd, BackendFactory* factory,
        Shared* shared)
    : qid_(qid), opts_(o), charFd_(charFd), factory_(factory), shared_(shared) {
  }

  void run() {
    int rc = init();
    {
      std::lock_guard<std::mutex> g(shared_->lock);
      if (rc < 0 && !shared_->error)
        shared_->error = rc;
      if (rc == 0 && qid_ == 0)
        shared_->geometry = backend_->geometry();
      shared_->reported++;
    }
    shared_->cv.notify_all();

    if (rc == 0)
      loop();
    cleanup();
  }

private:
  int init() {
    backend_ = factory_->create();
    if (!backend_)
      return -ENOMEM;
    int rc = backend_->setup(qid_, opts_.depth, opts_.maxIoBytes);
    if (rc < 0) {
      fprintf(stderr, "xio-ublk: queue %u backend setup: %s\n", qid_,
              strerror(-rc));
      return rc;
    }
    backendUp_ = true;

    long page = sysconf(_SC_PAGESIZE);
    size_t maxDescBytes = UBLK_MAX_QUEUE_DEPTH * sizeof(struct ublksrv_io_desc);
    maxDescBytes = (maxDescBytes + page - 1) & ~static_cast<size_t>(page - 1);
    descBytes_ = opts_.depth * sizeof(struct ublksrv_io_desc);
    descBytes_ = (descBytes_ + page - 1) & ~static_cast<size_t>(page - 1);
    void* p = mmap(nullptr, descBytes_, PROT_READ, MAP_SHARED | MAP_POPULATE,
                   charFd_,
                   static_cast<off_t>(UBLKSRV_CMD_BUF_OFFSET +
                                      qid_ * maxDescBytes));
    if (p == MAP_FAILED) {
      rc = -errno;
      fprintf(stderr, "xio-ublk: queue %u mmap descriptors: %s\n", qid_,
              strerror(-rc));
      return rc;
    }
    descs_ = static_cast<const struct ublksrv_io_desc*>(p);

    rc = io_uring_queue_init(opts_.depth, &ring_, 0);
    if (rc < 0) {
      fprintf(stderr, "xio-ublk: queue %u io_uring init: %s\n", qid_,
              strerror(-rc));
      return rc;
    }
    ringReady_ = true;

    for (unsigned tag = 0; tag < opts_.depth; tag++)
      queueCommand(UBLK_U_IO_FETCH_REQ, tag, 0);
    rc = io_uring_submit(&ring_);
    if (rc < 0) {
      fprintf(stderr, "xio-ublk: queue %u submit fetch: %s\n", qid_,
              strerror(-rc));
      return rc;
    }
    unsubmitted_ = 0;
    return 0;
  }

  void queueCommand(unsigned op, unsigned tag, int result) {
    struct io_uring_sqe* sqe = io_uring_get_sqe(&ring_);
    if (!sqe) {
      io_uring_submit(&ring_);
      unsubmitted_ = 0;
      sqe = io_uring_get_sqe(&ring_);
    }
    if (!sqe) {
      /* Cannot happen: each tag has at most one command outstanding. */
      fprintf(stderr, "xio-ublk: queue %u out of SQEs\n", qid_);
      abort();
    }
    memset(sqe, 0, sizeof(*sqe));
    sqe->opcode = IORING_OP_URING_CMD;
    sqe->fd = charFd_;
    sqe->cmd_op = op;
    sqe->user_data = tag;

    struct ublksrv_io_cmd cmd = {};
    cmd.q_id = static_cast<__u16>(qid_);
    cmd.tag = static_cast<__u16>(tag);
    cmd.result = result;
    cmd.addr = reinterpret_cast<__u64>(backend_->buffer(tag));
    memcpy(sqe->cmd, &cmd, sizeof(cmd));
    unsubmitted_++;
  }

  void commit(unsigned tag, int result) {
    queueCommand(UBLK_U_IO_COMMIT_AND_FETCH_REQ, tag, result);
  }

  /** @return false when the backend asked us to retry later. */
  bool dispatch(unsigned tag) {
    const struct ublksrv_io_desc* iod = &descs_[tag];
    unsigned op = ublksrv_get_op(iod);
    if (op != UBLK_IO_OP_READ && op != UBLK_IO_OP_WRITE) {
      commit(tag, -EOPNOTSUPP);
      return true;
    }
    uint64_t offset = static_cast<uint64_t>(iod->start_sector) << 9;
    uint32_t length = iod->nr_sectors << 9;
    int rc = backend_->submit(tag, op == UBLK_IO_OP_WRITE, offset, length);
    if (rc == -EAGAIN)
      return false;
    if (rc < 0) {
      commit(tag, rc);
      return true;
    }
    inflight_++;
    return true;
  }

  void handleCqe(const struct io_uring_cqe* cqe) {
    unsigned tag = static_cast<unsigned>(cqe->user_data);
    if (cqe->res == UBLK_IO_RES_OK) {
      deferred_.push_back(tag);
      return;
    }
    if (cqe->res != UBLK_IO_RES_ABORT)
      fprintf(stderr, "xio-ublk: queue %u tag %u command failed: %s\n", qid_,
              tag, strerror(-cqe->res));
  }

  unsigned drainCqes() {
    struct io_uring_cqe* cqe;
    unsigned head, n = 0;
    io_uring_for_each_cqe(&ring_, head, cqe) {
      handleCqe(cqe);
      n++;
    }
    if (n)
      io_uring_cq_advance(&ring_, n);
    return n;
  }

  void loop() {
    unsigned idleSpins = 0;
    for (;;) {
      unsigned progress = drainCqes();

      while (!deferred_.empty() && dispatch(deferred_.front())) {
        deferred_.pop_front();
        progress++;
      }

      unsigned tag;
      int result;
      while (backend_->reap(&tag, &result) == 1) {
        inflight_--;
        commit(tag, result);
        progress++;
      }

      bool busy = inflight_ || !deferred_.empty();
      if (!busy && shared_->stop.load(std::memory_order_relaxed))
        break;

      if (busy) {
        /* The backend completes by polling, so do not sleep in the
         * kernel while it has work outstanding. */
        if (unsubmitted_) {
          io_uring_submit(&ring_);
          unsubmitted_ = 0;
        }
        if (progress) {
          idleSpins = 0;
        } else if (++idleSpins >= kSpinsBeforeYield) {
          std::this_thread::yield();
          idleSpins = 0;
        }
        continue;
      }

      struct __kernel_timespec ts = {0, kIdleWaitNs};
      struct io_uring_cqe* cqe = nullptr;
      int rc = io_uring_submit_and_wait_timeout(&ring_, &cqe, 1, &ts, nullptr);
      unsubmitted_ = 0;
      if (rc < 0 && rc != -ETIME && rc != -EINTR && rc != -EAGAIN) {
        fprintf(stderr, "xio-ublk: queue %u io_uring wait: %s\n", qid_,
                strerror(-rc));
        break;
      }
    }
  }

  void cleanup() {
    if (ringReady_)
      io_uring_queue_exit(&ring_);
    if (descs_)
      munmap(const_cast<struct ublksrv_io_desc*>(descs_), descBytes_);
    if (backendUp_)
      backend_->teardown();
  }

  unsigned qid_;
  const Options& opts_;
  int charFd_;
  BackendFactory* factory_;
  Shared* shared_;

  std::unique_ptr<QueueBackend> backend_;
  bool backendUp_ = false;
  const struct ublksrv_io_desc* descs_ = nullptr;
  size_t descBytes_ = 0;
  struct io_uring ring_ = {};
  bool ringReady_ = false;
  unsigned unsubmitted_ = 0;
  unsigned inflight_ = 0;
  std::deque<unsigned> deferred_;
};

/* ------------------------------------------------------------------ */
/* Device lifecycle                                                    */
/* ------------------------------------------------------------------ */

int openCharDev(uint32_t devId) {
  char path[64];
  snprintf(path, sizeof(path), "/dev/ublkc%u", devId);
  /* The node is created by udev shortly after ADD_DEV returns. */
  for (int i = 0; i < 500; i++) {
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd >= 0)
      return fd;
    if (errno != ENOENT && errno != EACCES)
      break;
    usleep(10 * 1000);
  }
  int e = errno;
  fprintf(stderr, "xio-ublk: open %s: %s\n", path, strerror(e));
  return -e;
}

/**
 * The ublk driver only offers the fixed name ublkb<N>, so give the device
 * a recognisable alias. A dangling alias left by a crashed server is
 * replaced; one that still resolves belongs to a live device.
 */
int createAlias(const std::string& alias, uint32_t devId) {
  char target[32];
  snprintf(target, sizeof(target), "ublkb%u", devId);
  struct stat st;
  if (lstat(alias.c_str(), &st) == 0) {
    if (!S_ISLNK(st.st_mode) || stat(alias.c_str(), &st) == 0) {
      fprintf(stderr, "xio-ublk: %s is already in use\n", alias.c_str());
      return -EEXIST;
    }
    unlink(alias.c_str());
  }
  if (symlink(target, alias.c_str()) < 0) {
    int e = errno;
    fprintf(stderr, "xio-ublk: symlink %s: %s\n", alias.c_str(), strerror(e));
    return -e;
  }
  return 0;
}

int serve(const Options& o, BackendFactory* factory) {
  sigset_t sigs;
  sigemptyset(&sigs);
  sigaddset(&sigs, SIGINT);
  sigaddset(&sigs, SIGTERM);
  pthread_sigmask(SIG_BLOCK, &sigs, nullptr);

  Control ctrl;
  int rc = ctrl.open();
  if (rc < 0)
    return rc;

  struct ublksrv_ctrl_dev_info info = {};
  info.nr_hw_queues = static_cast<__u16>(o.queues);
  info.queue_depth = static_cast<__u16>(o.depth);
  info.max_io_buf_bytes = o.maxIoBytes;
  info.dev_id = static_cast<__u32>(o.devId);
  info.ublksrv_pid = getpid();
  info.flags = UBLK_F_CMD_IOCTL_ENCODE;
  rc = ctrl.command(UBLK_U_CMD_ADD_DEV, info.dev_id, &info, sizeof(info));
  if (rc < 0) {
    fprintf(stderr, "xio-ublk: ADD_DEV: %s\n", strerror(-rc));
    return rc;
  }
  uint32_t devId = info.dev_id;

  Shared shared;
  std::vector<std::unique_ptr<Queue>> queues;
  std::vector<std::thread> threads;
  bool started = false;

  int charFd = openCharDev(devId);
  rc = charFd < 0 ? charFd : 0;

  if (rc == 0) {
    for (unsigned q = 0; q < o.queues; q++) {
      queues.push_back(std::make_unique<Queue>(q, o, charFd, factory, &shared));
      threads.emplace_back(&Queue::run, queues.back().get());
    }
    std::unique_lock<std::mutex> g(shared.lock);
    shared.cv.wait(g, [&] {
      return shared.reported == o.queues;
    });
    rc = shared.error;
  }

  if (rc == 0) {
    const Geometry& geo = shared.geometry;
    long page = sysconf(_SC_PAGESIZE);
    if (!isPow2(geo.lbaSize) || geo.lbaSize < 512 ||
        geo.lbaSize > static_cast<unsigned long>(page) ||
        o.maxIoBytes % geo.lbaSize || geo.capacityBytes < geo.lbaSize) {
      fprintf(stderr,
              "xio-ublk: unusable geometry (lba %u, capacity %llu, "
              "max I/O %u)\n",
              geo.lbaSize, static_cast<unsigned long long>(geo.capacityBytes),
              o.maxIoBytes);
      rc = -EINVAL;
    } else {
      struct ublk_params params = {};
      params.len = sizeof(params);
      params.types = UBLK_PARAM_TYPE_BASIC;
      params.basic.logical_bs_shift = static_cast<__u8>(
        __builtin_ctz(geo.lbaSize));
      params.basic.physical_bs_shift = params.basic.logical_bs_shift;
      params.basic.io_min_shift = params.basic.logical_bs_shift;
      params.basic.io_opt_shift = params.basic.logical_bs_shift;
      params.basic.max_sectors = o.maxIoBytes >> 9;
      params.basic.dev_sectors = geo.capacityBytes >> 9;
      rc = ctrl.command(UBLK_U_CMD_SET_PARAMS, devId, &params, sizeof(params));
      if (rc < 0)
        fprintf(stderr, "xio-ublk: SET_PARAMS: %s\n", strerror(-rc));
    }
  }

  if (rc == 0) {
    rc = ctrl.command(UBLK_U_CMD_START_DEV, devId, nullptr, 0,
                      static_cast<uint64_t>(getpid()));
    if (rc < 0)
      fprintf(stderr, "xio-ublk: START_DEV: %s\n", strerror(-rc));
    else
      started = true;
  }

  std::string alias = "/dev/xio-" + (o.name.empty()
                                       ? "ublk" + std::to_string(devId)
                                       : o.name);
  bool aliased = false;
  if (started) {
    rc = createAlias(alias, devId);
    aliased = rc == 0;
  }

  if (aliased) {
    const char* kind = o.backend == "ram" ? "ram"
                       : o.be.cpuEngine   ? "nvme/cpu"
                                          : "nvme/gpu";
    printf("xio-ublk: %s -> /dev/ublkb%u ready (%s backend, %u queue%s, "
           "depth %u, %llu bytes, %u-byte blocks)\n",
           alias.c_str(), devId, kind, o.queues, o.queues == 1 ? "" : "s",
           o.depth,
           static_cast<unsigned long long>(shared.geometry.capacityBytes),
           shared.geometry.lbaSize);
    fflush(stdout);
    int sig = 0;
    sigwait(&sigs, &sig);
    printf("xio-ublk: %s, removing %s\n", strsignal(sig), alias.c_str());
    unlink(alias.c_str());
  }

  /* STOP_DEV returns once the block device is gone and every request
   * the queue threads were serving has been committed. */
  int stopRc = ctrl.command(UBLK_U_CMD_STOP_DEV, devId);
  if (stopRc < 0)
    fprintf(stderr, "xio-ublk: STOP_DEV: %s\n", strerror(-stopRc));
  shared.stop.store(true);
  for (auto& t : threads)
    t.join();
  if (charFd >= 0)
    close(charFd);

  int delRc = ctrl.command(UBLK_U_CMD_DEL_DEV, devId);
  if (delRc < 0)
    fprintf(stderr, "xio-ublk: DEL_DEV: %s\n", strerror(-delRc));
  return rc;
}

/* ------------------------------------------------------------------ */
/* Command line                                                        */
/* ------------------------------------------------------------------ */

void usage(FILE* out) {
  fprintf(out,
          "Usage: xio-ublk [options]\n"
          "\n"
          "Expose a rocm-xio backend as a /dev/ublkbN block device. Runs\n"
          "in the foreground; SIGINT or SIGTERM removes the device.\n"
          "\n"
          "  -b, --backend NAME        nvme (default) or ram\n"
          "  -c, --controller PATH     NVMe controller node, e.g. /dev/nvme1\n"
          "                            (nvme backend)\n"
          "  -n, --dev-id N            ublk device number (default: auto)\n"
          "  -N, --name NAME           alias the device as /dev/xio-NAME\n"
          "                            (default: ublk<dev-id>)\n"
          "  -q, --queues N            ublk queues, one thread each "
          "(default 1)\n"
          "  -d, --depth N             ublk queue depth, power of two "
          "(default 32)\n"
          "  -m, --max-io-size BYTES   largest request, a multiple of 4096 up\n"
          "                            to 512k (default 128k)\n"
          "  -e, --engine NAME         gpu (default) or cpu: what drives the\n"
          "                            NVMe queue and doorbell (nvme backend)\n"
          "  -g, --gpu-id N            HIP device index (default 0)\n"
          "      --nvme-queue-id N     NVMe queue for ublk queue 0; queue k\n"
          "                            uses N-k (default 0: highest queue "
          "IDs)\n"
          "      --nvme-queue-size N   NVMe SQ/CQ entries (default 64)\n"
          "      --memory-mode N       XIO_MEM_MODE_* flags (default 0)\n"
          "      --ram-size BYTES      ram backend capacity (default 64M)\n"
          "  -h, --help\n"
          "\n"
          "Sizes accept k, m and g suffixes.\n");
}

bool parseNumber(const char* s, uint64_t max, uint64_t* out) {
  if (!s || !*s || *s == '-')
    return false;
  char* end = nullptr;
  errno = 0;
  unsigned long long v = strtoull(s, &end, 0);
  if (errno || end == s)
    return false;
  unsigned shift = 0;
  switch (*end) {
    case 'k':
    case 'K':
      shift = 10;
      end++;
      break;
    case 'm':
    case 'M':
      shift = 20;
      end++;
      break;
    case 'g':
    case 'G':
      shift = 30;
      end++;
      break;
    default:
      break;
  }
  if (*end || (shift && v > (ULLONG_MAX >> shift)))
    return false;
  v <<= shift;
  if (v > max)
    return false;
  *out = v;
  return true;
}

enum { OPT_NVME_QID = 256, OPT_NVME_QSIZE, OPT_MEM_MODE, OPT_RAM_SIZE };

int parseArgs(int argc, char** argv, Options* o) {
  static const struct option longOpts[] = {
    {"backend", required_argument, nullptr, 'b'},
    {"controller", required_argument, nullptr, 'c'},
    {"dev-id", required_argument, nullptr, 'n'},
    {"name", required_argument, nullptr, 'N'},
    {"queues", required_argument, nullptr, 'q'},
    {"depth", required_argument, nullptr, 'd'},
    {"max-io-size", required_argument, nullptr, 'm'},
    {"engine", required_argument, nullptr, 'e'},
    {"gpu-id", required_argument, nullptr, 'g'},
    {"nvme-queue-id", required_argument, nullptr, OPT_NVME_QID},
    {"nvme-queue-size", required_argument, nullptr, OPT_NVME_QSIZE},
    {"memory-mode", required_argument, nullptr, OPT_MEM_MODE},
    {"ram-size", required_argument, nullptr, OPT_RAM_SIZE},
    {"help", no_argument, nullptr, 'h'},
    {nullptr, 0, nullptr, 0},
  };

  int c;
  while ((c = getopt_long(argc, argv, "b:c:n:N:q:d:m:e:g:h", longOpts,
                          nullptr)) != -1) {
    uint64_t v = 0;
    bool ok = true;
    switch (c) {
      case 'b':
        o->backend = optarg;
        break;
      case 'c':
        o->be.controller = optarg;
        break;
      case 'n':
        ok = parseNumber(optarg, INT_MAX, &v);
        o->devId = static_cast<int>(v);
        break;
      case 'N':
        o->name = optarg;
        ok = !o->name.empty() && o->name.size() <= 64 &&
             o->name.find_first_not_of("abcdefghijklmnopqrstuvwxyz"
                                       "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                                       "0123456789._-") == std::string::npos &&
             o->name[0] != '.';
        break;
      case 'q':
        ok = parseNumber(optarg, UBLK_MAX_NR_QUEUES, &v) && v >= 1;
        o->queues = static_cast<unsigned>(v);
        break;
      case 'd':
        ok = parseNumber(optarg, UBLK_MAX_QUEUE_DEPTH, &v) && isPow2(v);
        o->depth = static_cast<unsigned>(v);
        break;
      case 'm':
        ok = parseNumber(optarg, 512 * 1024, &v) && v && v % 4096 == 0;
        o->maxIoBytes = static_cast<unsigned>(v);
        break;
      case 'e':
        ok = !strcmp(optarg, "gpu") || !strcmp(optarg, "cpu");
        o->be.cpuEngine = !strcmp(optarg, "cpu");
        break;
      case 'g':
        ok = parseNumber(optarg, INT_MAX, &v);
        o->be.gpuId = static_cast<unsigned>(v);
        break;
      case OPT_NVME_QID:
        ok = parseNumber(optarg, UINT16_MAX, &v);
        o->be.nvmeQueueId = static_cast<unsigned>(v);
        break;
      case OPT_NVME_QSIZE:
        ok = parseNumber(optarg, 4096, &v);
        o->be.nvmeQueueSize = static_cast<unsigned>(v);
        break;
      case OPT_MEM_MODE:
        ok = parseNumber(optarg, UINT_MAX, &v);
        o->be.memoryMode = static_cast<unsigned>(v);
        break;
      case OPT_RAM_SIZE:
        ok = parseNumber(optarg, UINT64_MAX, &v);
        o->be.ramBytes = v;
        break;
      case 'h':
        usage(stdout);
        return 1;
      default:
        usage(stderr);
        return -EINVAL;
    }
    if (!ok) {
      fprintf(stderr, "xio-ublk: invalid option value '%s'\n", optarg);
      return -EINVAL;
    }
  }
  if (optind < argc) {
    fprintf(stderr, "xio-ublk: unexpected argument '%s'\n", argv[optind]);
    return -EINVAL;
  }
  if (o->be.cpuEngine && o->depth >= o->be.nvmeQueueSize) {
    fprintf(stderr, "xio-ublk: the cpu engine needs --depth below "
                    "--nvme-queue-size\n");
    return -EINVAL;
  }
  if (o->backend != "nvme" && o->backend != "ram") {
    fprintf(stderr, "xio-ublk: unknown backend '%s'\n", o->backend.c_str());
    return -EINVAL;
  }
  return 0;
}

} // anonymous namespace

int main(int argc, char** argv) {
  Options opts;
  int rc = parseArgs(argc, argv, &opts);
  if (rc)
    return rc > 0 ? EXIT_SUCCESS : EXIT_FAILURE;

  std::unique_ptr<BackendFactory> factory =
    opts.backend == "ram" ? xio::ublk::makeRamBackendFactory(opts.be)
                          : xio::ublk::makeNvmeBackendFactory(opts.be);
  if (!factory)
    return EXIT_FAILURE;

  return serve(opts, factory.get()) < 0 ? EXIT_FAILURE : EXIT_SUCCESS;
}
