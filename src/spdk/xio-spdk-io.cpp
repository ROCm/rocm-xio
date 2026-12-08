/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * xio-spdk-io -- obtain an NVMe queue pair and its doorbells from
 * xio-spdk-tgt and drive I/O on it directly, from the CPU or from a
 * GPU kernel, while the target keeps serving the same namespace
 * through ublk.
 */

#include <cerrno>
#include <chrono>
#include <climits>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <string>
#include <vector>

#include <getopt.h>

#include "xio-spdk-client.h"
#include "xio-spdk-engine.h"

namespace {

using xio::spdk::Client;
using xio::spdk::Engine;
using xio::spdk::kNvmePage;
using xio::spdk::Layout;
using xio::spdk::Memory;
using xio::spdk::Queue;

constexpr size_t kChunk = 2UL * 1024 * 1024;
constexpr uint32_t kMaxBlockSize = 1024 * 1024;

volatile sig_atomic_t g_stop = 0;

void onSignal(int) {
  g_stop = 1;
}

struct Options {
  std::string socket = "/var/tmp/spdk.sock";
  std::string bdev;
  std::string engine = "cpu";
  std::string rw = "verify";
  uint32_t bs = 4096;
  uint32_t depth = 16;
  uint32_t qsize = 64;
  uint64_t offset = 0;
  uint64_t size = 64ULL << 20;
  uint32_t runtime = 10;
  uint64_t seed = 1;
  int gpuId = 0;
};

bool isPow2(uint64_t v) {
  return v && !(v & (v - 1));
}

size_t roundUp(size_t v, size_t to) {
  return (v + to - 1) / to * to;
}

/* Data that identifies the device byte offset it belongs at, so a
 * misdirected or stale block is caught on read-back. */
uint64_t patternWord(uint64_t deviceOffset, uint64_t seed) {
  return (deviceOffset + seed) * 0x9E3779B97F4A7C15ULL;
}

void fillPattern(uint8_t* buf, uint64_t deviceOffset, size_t bytes,
                 uint64_t seed) {
  for (size_t i = 0; i < bytes; i += sizeof(uint64_t)) {
    uint64_t w = patternWord(deviceOffset + i, seed);
    memcpy(buf + i, &w, sizeof(w));
  }
}

bool checkPattern(const uint8_t* buf, uint64_t deviceOffset, size_t bytes,
                  uint64_t seed) {
  for (size_t i = 0; i < bytes; i += sizeof(uint64_t)) {
    uint64_t w;
    memcpy(&w, buf + i, sizeof(w));
    if (w != patternWord(deviceOffset + i, seed))
      return false;
  }
  return true;
}

struct Totals {
  uint64_t ops = 0;
  uint64_t ioErrors = 0;
  uint64_t mismatches = 0;
  double seconds = 0;
};

struct Pass {
  bool isWrite;
  bool fill;      /* write the pattern into the buffer before a write */
  bool check;     /* compare the buffer with the pattern after a read */
  bool random;    /* random offsets until the deadline, else one sweep */
  double seconds; /* deadline for random passes */
};

class Runner {
public:
  Runner(const Options& o, const Layout& l, Engine* e)
    : o_(o), l_(l), engine_(e), rng_(o.seed) {
    blocks_ = o_.bs / l_.queue->lbaSize;
    ops_ = o_.size / o_.bs;
    for (uint32_t s = 0; s < l_.depth; s++)
      freeSlots_.push_back(l_.depth - 1 - s);
    slotOffset_.resize(l_.depth);
  }

  Totals run(const Pass& pass) {
    Totals t;
    uint64_t next = 0, inflight = 0;
    auto begin = std::chrono::steady_clock::now();
    auto elapsed = [&] {
      return std::chrono::duration<double>(std::chrono::steady_clock::now() -
                                           begin)
        .count();
    };

    for (;;) {
      bool more = !g_stop &&
                  (pass.random ? elapsed() < pass.seconds : next < ops_);
      while (more && !freeSlots_.empty()) {
        uint32_t slot = freeSlots_.back();
        uint64_t index = pass.random ? rng_() % ops_ : next;
        uint64_t devOff = o_.offset + index * o_.bs;
        if (pass.fill)
          fillPattern(buffer(slot), devOff, o_.bs, o_.seed);
        if (engine_->submit(slot, devOff / l_.queue->lbaSize, blocks_,
                            pass.isWrite) != 0)
          break;
        freeSlots_.pop_back();
        slotOffset_[slot] = devOff;
        inflight++;
        next++;
        more = !g_stop &&
               (pass.random ? elapsed() < pass.seconds : next < ops_);
      }
      if (!more && inflight == 0)
        break;

      uint32_t slot;
      uint16_t status;
      while (engine_->reap(&slot, &status) == 1) {
        if (status)
          t.ioErrors++;
        else if (pass.check &&
                 !checkPattern(buffer(slot), slotOffset_[slot], o_.bs, o_.seed))
          t.mismatches++;
        freeSlots_.push_back(slot);
        inflight--;
        t.ops++;
      }
    }
    t.seconds = elapsed();
    return t;
  }

private:
  uint8_t* buffer(uint32_t slot) {
    return l_.mem->addr + l_.dataOffset +
           static_cast<size_t>(slot) * l_.slotBytes;
  }

  const Options& o_;
  const Layout& l_;
  Engine* engine_;
  std::mt19937_64 rng_;
  uint32_t blocks_ = 0;
  uint64_t ops_ = 0;
  std::vector<uint32_t> freeSlots_;
  std::vector<uint64_t> slotOffset_;
};

void report(const char* what, const Options& o, const Totals& t) {
  double secs = t.seconds > 0 ? t.seconds : 1e-9;
  printf("%-9s ops=%llu IOPS=%.0f BW=%.1fMiB/s io_errors=%llu "
         "mismatches=%llu (%.2fs)\n",
         what, static_cast<unsigned long long>(t.ops), t.ops / secs,
         t.ops * static_cast<double>(o.bs) / secs / (1 << 20),
         static_cast<unsigned long long>(t.ioErrors),
         static_cast<unsigned long long>(t.mismatches), t.seconds);
}

int runWorkload(const Options& o, const Layout& l, Engine* engine) {
  Runner runner(o, l, engine);
  uint64_t bad = 0;

  if (o.rw == "verify") {
    Totals w = runner.run({true, true, false, false, 0});
    report("write", o, w);
    Totals r = runner.run({false, false, true, false, 0});
    report("read", o, r);
    bad = w.ioErrors + r.ioErrors + r.mismatches;
    if (!g_stop && (w.ops != o.size / o.bs || r.ops != o.size / o.bs))
      bad++;
  } else if (o.rw == "check") {
    Totals r = runner.run({false, false, true, false, 0});
    report("read", o, r);
    bad = r.ioErrors + r.mismatches;
  } else if (o.rw == "randread") {
    Totals r = runner.run({false, false, false, true, double(o.runtime)});
    report("randread", o, r);
    bad = r.ioErrors;
  } else {
    Totals w = runner.run({true, true, false, true, double(o.runtime)});
    report("randwrite", o, w);
    bad = w.ioErrors;
  }
  return bad ? -EIO : 0;
}

void usage(FILE* out) {
  fprintf(out,
          "Usage: xio-spdk-io --bdev NAME [options]\n"
          "\n"
          "Get an NVMe queue pair and doorbells from xio-spdk-tgt and run\n"
          "I/O on them directly.\n"
          "\n"
          "  -b, --bdev NAME      SPDK NVMe bdev, e.g. Nvme0n1 (required)\n"
          "  -s, --socket PATH    target RPC socket "
          "(default /var/tmp/spdk.sock)\n"
          "  -e, --engine NAME    cpu (default) or gpu: what builds the\n"
          "                       commands and rings the doorbells\n"
          "  -w, --rw MODE        verify (default): write a pattern over the\n"
          "                       range, read it back and compare\n"
          "                       check: only read back and compare\n"
          "                       randread, randwrite: timed random I/O\n"
          "  -B, --bs BYTES       I/O size (default 4k, up to 1m)\n"
          "  -d, --depth N        commands in flight, power of two "
          "(default 16)\n"
          "  -q, --qsize N        NVMe queue entries (default 64)\n"
          "  -o, --offset BYTES   start of the range on the device "
          "(default 0)\n"
          "  -S, --size BYTES     length of the range (default 64m)\n"
          "  -t, --runtime SECS   duration of timed modes (default 10)\n"
          "      --seed N         pattern and random seed (default 1)\n"
          "  -g, --gpu-id N       HIP device index for the gpu engine\n"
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
      break;
    case 'm':
    case 'M':
      shift = 20;
      break;
    case 'g':
    case 'G':
      shift = 30;
      break;
    default:
      break;
  }
  if (shift)
    end++;
  if (*end || (shift && v > (ULLONG_MAX >> shift)))
    return false;
  v <<= shift;
  if (v > max)
    return false;
  *out = v;
  return true;
}

enum { OPT_SEED = 256 };

int parseArgs(int argc, char** argv, Options* o) {
  static const struct option longOpts[] = {
    {"bdev", required_argument, nullptr, 'b'},
    {"socket", required_argument, nullptr, 's'},
    {"engine", required_argument, nullptr, 'e'},
    {"rw", required_argument, nullptr, 'w'},
    {"bs", required_argument, nullptr, 'B'},
    {"depth", required_argument, nullptr, 'd'},
    {"qsize", required_argument, nullptr, 'q'},
    {"offset", required_argument, nullptr, 'o'},
    {"size", required_argument, nullptr, 'S'},
    {"runtime", required_argument, nullptr, 't'},
    {"seed", required_argument, nullptr, OPT_SEED},
    {"gpu-id", required_argument, nullptr, 'g'},
    {"help", no_argument, nullptr, 'h'},
    {nullptr, 0, nullptr, 0},
  };

  int c;
  while ((c = getopt_long(argc, argv, "b:s:e:w:B:d:q:o:S:t:g:h", longOpts,
                          nullptr)) != -1) {
    uint64_t v = 0;
    bool ok = true;
    switch (c) {
      case 'b':
        o->bdev = optarg;
        break;
      case 's':
        o->socket = optarg;
        break;
      case 'e':
        o->engine = optarg;
        ok = o->engine == "cpu" || o->engine == "gpu";
        break;
      case 'w':
        o->rw = optarg;
        ok = o->rw == "verify" || o->rw == "check" || o->rw == "randread" ||
             o->rw == "randwrite";
        break;
      case 'B':
        ok = parseNumber(optarg, kMaxBlockSize, &v) && v >= 512;
        o->bs = static_cast<uint32_t>(v);
        break;
      case 'd':
        ok = parseNumber(optarg, 256, &v) && isPow2(v);
        o->depth = static_cast<uint32_t>(v);
        break;
      case 'q':
        ok = parseNumber(optarg, 4096, &v) && v >= 2;
        o->qsize = static_cast<uint32_t>(v);
        break;
      case 'o':
        ok = parseNumber(optarg, UINT64_MAX, &v);
        o->offset = v;
        break;
      case 'S':
        ok = parseNumber(optarg, UINT64_MAX, &v) && v;
        o->size = v;
        break;
      case 't':
        ok = parseNumber(optarg, 86400, &v) && v;
        o->runtime = static_cast<uint32_t>(v);
        break;
      case OPT_SEED:
        ok = parseNumber(optarg, UINT64_MAX, &v);
        o->seed = v;
        break;
      case 'g':
        ok = parseNumber(optarg, INT_MAX, &v);
        o->gpuId = static_cast<int>(v);
        break;
      case 'h':
        usage(stdout);
        return 1;
      default:
        usage(stderr);
        return -EINVAL;
    }
    if (!ok) {
      fprintf(stderr, "xio-spdk-io: invalid option value '%s'\n", optarg);
      return -EINVAL;
    }
  }
  if (optind < argc || o->bdev.empty()) {
    usage(stderr);
    return -EINVAL;
  }
  if (o->bdev.find_first_of("\"\\") != std::string::npos) {
    fprintf(stderr, "xio-spdk-io: invalid bdev name\n");
    return -EINVAL;
  }
  if (o->depth >= o->qsize) {
    fprintf(stderr, "xio-spdk-io: --depth must be below --qsize\n");
    return -EINVAL;
  }
  return 0;
}

int run(const Options& o) {
  Client client(o.socket);
  Memory mem;
  Queue queue;
  Layout l;

  /* The first hugepage holds the SQ, the CQ and one PRP list page per
   * slot; the data buffers follow. */
  l.depth = o.depth;
  l.slotBytes = static_cast<uint32_t>(roundUp(o.bs, kNvmePage));
  l.sqOffset = 0;
  l.cqOffset = roundUp(o.qsize * 64UL, kNvmePage);
  l.prpOffset = l.cqOffset + roundUp(o.qsize * 16UL, kNvmePage);
  l.dataOffset = kChunk;
  if (l.prpOffset + o.depth * kNvmePage > kChunk) {
    fprintf(stderr, "xio-spdk-io: --qsize and --depth are too large\n");
    return -EINVAL;
  }

  int rc = client.registerMemory(l.dataOffset +
                                   static_cast<size_t>(o.depth) * l.slotBytes,
                                 &mem);
  if (rc < 0) {
    fprintf(stderr, "xio-spdk-io: %s\n", client.lastError().c_str());
    return rc;
  }

  rc = client.allocQueue(o.bdev, mem, l.sqOffset, l.cqOffset, o.qsize, &queue);
  if (rc < 0) {
    fprintf(stderr, "xio-spdk-io: %s\n", client.lastError().c_str());
    client.unregisterMemory(&mem);
    return rc;
  }
  l.mem = &mem;
  l.queue = &queue;

  uint64_t capacity = queue.numLbas * queue.lbaSize;
  if (!queue.lbaSize || o.bs % queue.lbaSize || o.offset % queue.lbaSize ||
      o.size < o.bs || o.offset > capacity || o.size > capacity - o.offset ||
      (queue.maxXferSize && o.bs > queue.maxXferSize)) {
    fprintf(stderr,
            "xio-spdk-io: --bs, --offset or --size does not fit the device "
            "(%u-byte blocks, %llu bytes, max transfer %u)\n",
            queue.lbaSize, static_cast<unsigned long long>(capacity),
            queue.maxXferSize);
    rc = -EINVAL;
  }

  std::unique_ptr<Engine> engine;
  if (rc == 0) {
    for (uint32_t s = 0; s < l.depth; s++) {
      uint64_t list[kNvmePage / sizeof(uint64_t)];
      size_t data = l.dataOffset + static_cast<size_t>(s) * l.slotBytes;
      size_t pages = l.slotBytes / kNvmePage;
      for (size_t p = 1; p < pages; p++)
        list[p - 1] = mem.iova(data + p * kNvmePage);
      memcpy(mem.addr + l.prpOffset + s * kNvmePage, list,
             (pages - 1) * sizeof(uint64_t));
    }

    engine = o.engine == "gpu" ? xio::spdk::makeGpuEngine(o.gpuId)
                               : xio::spdk::makeCpuEngine();
    rc = engine ? engine->start(l) : -ENOTSUP;
    if (rc < 0)
      fprintf(stderr, "xio-spdk-io: %s engine failed to start: %s\n",
              o.engine.c_str(), strerror(-rc));
  }

  if (rc == 0) {
    printf("xio-spdk-io: %s engine on %s (%s) NVMe qid %u, SQ doorbell 0x%x, "
           "CQ doorbell 0x%x\n",
           o.engine.c_str(), o.bdev.c_str(), queue.traddr.c_str(), queue.qid,
           queue.sqDoorbell, queue.cqDoorbell);
    rc = runWorkload(o, l, engine.get());
  }

  if (engine)
    engine->stop();
  client.freeQueue(&queue);
  client.unregisterMemory(&mem);
  return rc;
}

} // anonymous namespace

int main(int argc, char** argv) {
  Options opts;
  int rc = parseArgs(argc, argv, &opts);
  if (rc)
    return rc > 0 ? EXIT_SUCCESS : EXIT_FAILURE;

  struct sigaction sa = {};
  sa.sa_handler = onSignal;
  sigaction(SIGINT, &sa, nullptr);
  sigaction(SIGTERM, &sa, nullptr);

  return run(opts) < 0 ? EXIT_FAILURE : EXIT_SUCCESS;
}
