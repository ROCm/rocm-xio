/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * xmt: the rocm-xio micro test framework.
 *
 * One header, no dependencies beyond libc and libstdc++, so a test binary
 * stays small enough to pack into an initramfs. A binary holds many cases;
 * each case is a name, the things it needs, and a function. Cases are
 * registered at start-up, usually from loops, so that one source file
 * covers a whole matrix of combinations.
 *
 * Output is TAP 14 on stdout: the plan first, then one line per case.
 * A case that needs something the environment does not have is reported as
 * a skip, unless XMT_REQUIRE names that need, in which case it fails: a
 * micro VM that was booted with a ringee must not quietly skip the ringee
 * cases because the device did not show up.
 *
 * Each case runs under a watchdog, and so does the probe of a need. A case
 * that hangs is reported as failed and the process exits with status 124,
 * since a hung GPU dispatch cannot be recovered in-process; one that
 * crashes exits with 125. A case that says it left a kernel running
 * (Ctx::abandon) is reported in full and then the process exits with 124
 * as well. Run the binary again with --resume to continue after that case;
 * the runner does this.
 */
#pragma once

#include <cerrno>
#include <cinttypes>
#include <csignal>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <functional>
#include <string>
#include <vector>

#include <fcntl.h>
#include <fnmatch.h>
#include <unistd.h>

/* The profile runtime's dump, present only in a binary built for coverage.
 * The watchdog leaves with _exit, which skips the dump at normal exit. */
extern "C" int __llvm_profile_write_file(void) __attribute__((weak));

namespace xmt {

/** What a case needs from the environment. */
enum Need : unsigned {
  kNone = 0,
  kGpu = 1u << 0,    /**< A HIP device. */
  kRingee = 1u << 1, /**< The vfu-doorbell ringee on the PCI bus. */
  kRinger = 1u << 2, /**< The vfu-doorbell ringer on the PCI bus. */
  kKmod = 1u << 3,   /**< /dev/rocm-xio. */
  kKfd = 1u << 4,    /**< A real KFD device: a VM, not the local emulator. */
  kGpu2 = 1u << 5,   /**< At least two HIP devices. */
  kNvme = 1u << 6,   /**< The QEMU NVMe controller, with no driver bound. */
  kNeedLast = kNvme, /**< The highest need: where the loop over needs ends. */
};

/** The result of one case, and the way a case reports. */
class Ctx {
public:
  Ctx() {
    detail_.reserve(kMaxDetail);
  }

  /** Record a failure; the case keeps running. */
  void fail(const char* file, int line, const char* fmt, ...)
    __attribute__((format(printf, 4, 5))) {
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    if (failures_ < kMaxReported)
      append(std::string("#   ") + base(file) + ":" + std::to_string(line) +
             ": " + msg + "\n");
    failures_++;
  }

  /** Mark the case skipped, with the reason. */
  void skip(const std::string& why) {
    skipped_ = true;
    skip_reason_ = why;
  }

  /** Add a diagnostic line to the case's output. */
  void note(const char* fmt, ...) __attribute__((format(printf, 2, 3))) {
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    append(std::string("#   ") + msg + "\n");
  }

  /**
   * Say that the case left a GPU kernel running, which nothing in this
   * process can stop. The runner reports the case and then leaves as it
   * does after a hang, so the next case starts in a new process.
   */
  void abandon() {
    abandoned_ = true;
  }

  bool failed() const {
    return failures_ != 0;
  }
  bool skipped() const {
    return skipped_;
  }
  bool abandoned() const {
    return abandoned_;
  }
  unsigned failures() const {
    return failures_;
  }
  const std::string& detail() const {
    return detail_;
  }
  const std::string& skip_reason() const {
    return skip_reason_;
  }

private:
  static constexpr unsigned kMaxReported = 8;
  static constexpr size_t kMaxDetail = 8192;
  /* The detail never outgrows what the constructor reserved, so the
   * watchdog can read it from a signal handler at any moment. */
  void append(const std::string& text) {
    if (detail_.size() + text.size() <= kMaxDetail)
      detail_ += text;
  }
  static const char* base(const char* path) {
    const char* slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
  }
  unsigned failures_ = 0;
  bool skipped_ = false;
  bool abandoned_ = false;
  std::string detail_;
  std::string skip_reason_;
};

struct Case {
  std::string name;
  unsigned needs;
  std::function<void(Ctx&)> fn;
};

/** Reports whether one Need is met; returns the reason when it is not. */
using Probe = std::function<std::string()>;

struct Registry {
  std::vector<Case> cases;
  std::vector<std::pair<unsigned, Probe>> probes;
  static Registry& get() {
    static Registry r;
    return r;
  }
};

/** Register one case. The name is "suite/case" with any parameters. */
inline void add(const std::string& name, unsigned needs,
                std::function<void(Ctx&)> fn) {
  Registry::get().cases.push_back({name, needs, std::move(fn)});
}

/** Register the check for one Need. */
inline void probe(unsigned need, Probe p) {
  Registry::get().probes.emplace_back(need, std::move(p));
}

/** printf into a std::string, for case names. */
inline std::string fmt(const char* f, ...)
  __attribute__((format(printf, 1, 2)));
inline std::string fmt(const char* f, ...) {
  char buf[256];
  va_list ap;
  va_start(ap, f);
  vsnprintf(buf, sizeof(buf), f, ap);
  va_end(ap);
  return buf;
}

struct Registrar {
  explicit Registrar(void (*fn)()) {
    fn();
  }
};

namespace detail {

inline const char* need_name(unsigned need) {
  switch (need) {
    case kGpu:
      return "gpu";
    case kRingee:
      return "ringee";
    case kRinger:
      return "ringer";
    case kKmod:
      return "kmod";
    case kKfd:
      return "kfd";
    case kGpu2:
      return "gpu2";
    case kNvme:
      return "nvme";
    default:
      return "?";
  }
}

inline bool required(const char* name) {
  const char* req = getenv("XMT_REQUIRE");
  if (!req)
    return false;
  size_t n = strlen(name);
  for (const char* p = req; *p;) {
    const char* comma = strchrnul(p, ',');
    if ((size_t)(comma - p) == n && strncmp(p, name, n) == 0)
      return true;
    p = *comma ? comma + 1 : comma;
  }
  return false;
}

inline double now_ms() {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

/** What the watchdog knows about the case that is running. */
struct Watch {
  unsigned index = 0;
  const char* name = "";
  const Ctx* ctx = nullptr;
  const char* state_path = nullptr;
  unsigned probing = 0;     /**< The need being probed, or 0. */
  unsigned dead = 0;        /**< Needs whose probe hung or crashed. */
  volatile int leaving = 0; /**< The exit status, once a handler runs. */
};
inline Watch& watch() {
  static Watch w;
  return w;
}

/**
 * Record the running case, and the needs whose probe must not be tried
 * again, in the state file. open and write only: the handlers call this.
 * @return false when the file cannot be written.
 */
inline bool save_state(const char* path, unsigned index, unsigned dead) {
  if (!path)
    return true;
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0)
    return false;
  char line[32];
  int n = snprintf(line, sizeof(line), "%u %u\n", index, dead);
  bool ok = write(fd, line, (size_t)n) == n;
  return close(fd) == 0 && ok;
}

/** @return false when there is no state file or it does not parse. */
inline bool load_state(const char* path, unsigned* index, unsigned* dead) {
  FILE* f = path ? fopen(path, "r") : nullptr;
  if (!f)
    return false;
  int n = fscanf(f, "%u %u", index, dead);
  fclose(f);
  return n == 2;
}

/* The end of a case that hung or crashed: its TAP line, what it had
 * collected, the profile, and out. Until the profile it formats into a
 * buffer on the stack and calls write(2), no stdio stream; the profile is
 * not async-signal-safe, and if it faults or blocks, the handler is entered
 * again (SA_NODEFER, and the alarm set here) and leaves at once. */
inline void leave(int status, const char* what, const char* verb, int sig) {
  Watch& w = watch();
  if (w.leaving)
    _exit(w.leaving);
  w.leaving = status;
  char line[512];
  int n = 0;
  if (w.index) {
    n = snprintf(line, sizeof(line), "not ok %u - %s # %s", w.index, w.name,
                 what);
    if (sig && n > 0 && (size_t)n < sizeof(line))
      n += snprintf(line + n, sizeof(line) - (size_t)n, " signal %d", sig);
    if (n > 0 && (size_t)n < sizeof(line))
      n += snprintf(line + n, sizeof(line) - (size_t)n, "\n");
    if (n > 0)
      (void)!write(STDOUT_FILENO, line, strnlen(line, sizeof(line)));
    if (w.ctx)
      (void)!write(STDOUT_FILENO, w.ctx->detail().data(),
                   w.ctx->detail().size());
  }
  if (w.probing) {
    n = snprintf(line, sizeof(line), "#   while probing for %s\n",
                 need_name(w.probing));
    if (n > 0)
      (void)!write(STDOUT_FILENO, line, strnlen(line, sizeof(line)));
    (void)save_state(w.state_path, w.index, w.dead | w.probing);
  }
  n = snprintf(line, sizeof(line), "Bail out! %s %s\n",
               w.index ? w.name : "the binary, outside any case,", verb);
  if (n > 0)
    (void)!write(STDOUT_FILENO, line, strnlen(line, sizeof(line)));
  alarm(5);
  if (__llvm_profile_write_file)
    (void)__llvm_profile_write_file();
  _exit(status);
}

inline void on_alarm(int) {
  leave(124, "TIMEOUT", "hung", 0);
}

/* A case that crashes takes the process with it; say which one, so the
 * runner can carry on after it. */
inline void on_crash(int sig) {
  leave(125, "CRASH", "crashed", sig);
}

/* The handlers run on a stack of their own, so that a case which overran
 * the main stack is still reported. */
inline void install_handlers() {
  static char stack[1 << 16];
  stack_t alt = {};
  alt.ss_sp = stack;
  alt.ss_size = sizeof(stack);
  sigaltstack(&alt, nullptr);
  struct sigaction sa = {};
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = SA_ONSTACK | SA_NODEFER;
  sa.sa_handler = on_alarm;
  sigaction(SIGALRM, &sa, nullptr);
  sa.sa_handler = on_crash;
  for (int sig : {SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT})
    sigaction(sig, &sa, nullptr);
}

/** A time-out in seconds; 0 or no number means the default. */
inline unsigned parse_timeout(const char* text, unsigned fallback) {
  unsigned long v = strtoul(text, nullptr, 0);
  return v > 0 && v <= 86400 ? (unsigned)v : fallback;
}

} // namespace detail

namespace detail {

/** One line of the exclude file: a glob, a tab, the reason. */
struct Exclude {
  std::string glob, reason;
};

/* XMT_EXCLUDE_FILE names cases not to run: ones known to hang, which
 * would each cost a watchdog period. They are reported as skipped, with
 * the reason, so a run still accounts for every case. */
inline std::vector<Exclude> load_excludes() {
  std::vector<Exclude> out;
  const char* path = getenv("XMT_EXCLUDE_FILE");
  FILE* f = path ? fopen(path, "r") : nullptr;
  if (!f)
    return out;
  char line[512];
  while (fgets(line, sizeof(line), f)) {
    line[strcspn(line, "\n")] = 0;
    if (!line[0] || line[0] == '#')
      continue;
    char* tab = strchr(line, '\t');
    if (tab)
      *tab = 0;
    out.push_back({line, tab ? tab + 1 : "excluded"});
  }
  fclose(f);
  return out;
}

} // namespace detail

/**
 * Run the registered cases.
 *
 *   --list           print the case names and exit
 *   --filter GLOB    run only the cases whose name matches (fnmatch)
 *   --timeout SEC    per-case watchdog (default 30, XMT_CASE_TIMEOUT);
 *                    0 means the default, never "no watchdog"
 *   --state FILE     record the index of the running case in FILE
 *   --resume         start after the case recorded in the state file
 *
 * @return 0 when no case failed, 1 when one did, 2 when the arguments or
 *         the state file are unusable.
 */
inline int run(int argc, char** argv) {
  auto& reg = Registry::get();
  const char* filter = nullptr;
  const char* state = nullptr;
  bool list = false;
  bool resume = false;
  const unsigned default_timeout_s = 30;
  unsigned timeout_s = default_timeout_s;
  if (const char* t = getenv("XMT_CASE_TIMEOUT"))
    timeout_s = detail::parse_timeout(t, default_timeout_s);
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i];
    if (a == "--list") {
      list = true;
    } else if (a == "--resume") {
      resume = true;
    } else if (a == "--filter" && i + 1 < argc) {
      filter = argv[++i];
    } else if (a == "--timeout" && i + 1 < argc) {
      timeout_s = detail::parse_timeout(argv[++i], default_timeout_s);
    } else if (a == "--state" && i + 1 < argc) {
      state = argv[++i];
    } else {
      fprintf(stderr,
              "usage: %s [--list] [--filter GLOB] [--timeout SEC] "
              "[--state FILE [--resume]]\n",
              argv[0]);
      return 2;
    }
  }
  setvbuf(stdout, nullptr, _IOLBF, 0);

  std::vector<const Case*> plan;
  for (const auto& c : reg.cases)
    if (!filter || fnmatch(filter, c.name.c_str(), 0) == 0)
      plan.push_back(&c);
  if (list) {
    for (const auto* c : plan)
      printf("%s\n", c->name.c_str());
    return 0;
  }

  /* A run that cannot record where it is cannot be resumed, and one told
   * to resume with nothing recorded would start again from the first case
   * and meet the same hang: both are errors, not something to work round. */
  detail::Watch& w = detail::watch();
  unsigned first = 1;
  if (resume) {
    unsigned last = 0;
    if (!detail::load_state(state, &last, &w.dead)) {
      printf("Bail out! --resume: no usable state file (%s)\n",
             state ? state : "--state was not given");
      return 2;
    }
    first = last + 1;
  } else if (!detail::save_state(state, 0, 0)) {
    printf("Bail out! cannot write the state file %s: %s\n", state,
           strerror(errno));
    return 2;
  }
  w.state_path = state;

  /* Each need is probed once, the first time a case asks for it. */
  std::vector<std::pair<unsigned, std::string>> probed;
  auto unmet = [&](unsigned need) -> std::string {
    for (auto& p : probed)
      if (p.first == need)
        return p.second;
    std::string why = std::string("no probe for ") + detail::need_name(need);
    if (w.dead & need) {
      why = std::string("the probe for ") + detail::need_name(need) +
            " hung or crashed earlier in this run";
    } else {
      w.probing = need;
      for (auto& p : reg.probes)
        if (p.first == need)
          why = p.second();
      w.probing = 0;
    }
    probed.emplace_back(need, why);
    return why;
  };

  std::vector<detail::Exclude> excludes = detail::load_excludes();
  unsigned pass = 0, failed = 0, skipped = 0;
  double t_all = detail::now_ms();
  if (first <= 1)
    printf("TAP version 14\n1..%zu\n", plan.size());
  detail::install_handlers();

  for (unsigned i = first; i <= plan.size(); i++) {
    const Case& c = *plan[i - 1];
    Ctx ctx;
    double t0 = detail::now_ms();
    const detail::Exclude* excluded = nullptr;
    for (const auto& x : excludes)
      if (fnmatch(x.glob.c_str(), c.name.c_str(), 0) == 0) {
        excluded = &x;
        break;
      }
    if (excluded) {
      ctx.skip("excluded: " + excluded->reason);
    } else {
      /* The watchdog covers the probes as well as the case, so it is told
       * about the case before anything of the case's runs. */
      w.index = i;
      w.name = c.name.c_str();
      w.ctx = &ctx;
      if (!detail::save_state(state, i, w.dead)) {
        printf("Bail out! cannot write the state file %s: %s\n", state,
               strerror(errno));
        return 2;
      }
      alarm(timeout_s);
      std::string missing;
      unsigned lacks = 0;
      for (unsigned bit = 1; bit <= kNeedLast && missing.empty(); bit <<= 1)
        if (c.needs & bit) {
          missing = unmet(bit);
          lacks = bit;
        }
      if (missing.empty())
        c.fn(ctx);
      else if (detail::required(detail::need_name(lacks)))
        ctx.fail(__FILE__, __LINE__, "required but missing: %s",
                 missing.c_str());
      else
        ctx.skip(missing);
      alarm(0);
      w.ctx = nullptr;
    }
    double ms = detail::now_ms() - t0;
    if (ctx.failed()) {
      failed++;
      printf("not ok %u - %s # time=%.1fms\n%s", i, c.name.c_str(), ms,
             ctx.detail().c_str());
      if (ctx.failures() > 8)
        printf("#   ... %u failed checks in all\n", ctx.failures());
    } else if (ctx.skipped()) {
      skipped++;
      printf("ok %u - %s # SKIP %s\n", i, c.name.c_str(),
             ctx.skip_reason().c_str());
    } else {
      pass++;
      printf("ok %u - %s # time=%.1fms\n%s", i, c.name.c_str(), ms,
             ctx.detail().c_str());
    }
    /* The case has reported. What goes wrong from here, in a case that is
     * not run or when the process ends, is not this case's. */
    w.index = 0;
    w.name = nullptr;
    if (ctx.abandoned()) {
      printf("Bail out! %s left a kernel running\n", c.name.c_str());
      fflush(stdout);
      if (__llvm_profile_write_file)
        (void)__llvm_profile_write_file();
      _exit(124);
    }
  }
  printf("# xmt: pass=%u fail=%u skip=%u time=%.0fms\n", pass, failed, skipped,
         detail::now_ms() - t_all);
  return failed ? 1 : 0;
}

} // namespace xmt

/** Define a function that registers cases; it runs before main. */
#define XMT_REGISTER(id)                                                       \
  static void xmt_register_##id();                                             \
  static xmt::Registrar xmt_registrar_##id{xmt_register_##id};                 \
  static void xmt_register_##id()

#define XMT_MAIN()                                                             \
  int main(int argc, char** argv) {                                            \
    return xmt::run(argc, argv);                                               \
  }

/** Record a failure when cond is false; the case continues. */
#define XMT_CHECK(ctx, cond)                                                   \
  do {                                                                         \
    if (!(cond))                                                               \
      (ctx).fail(__FILE__, __LINE__, "%s", #cond);                             \
  } while (0)

/** Record a failure, with both values, when a != b. */
#define XMT_CHECK_EQ(ctx, a, b)                                                \
  do {                                                                         \
    unsigned long long xmt_a = (unsigned long long)(a);                        \
    unsigned long long xmt_b = (unsigned long long)(b);                        \
    if (xmt_a != xmt_b)                                                        \
      (ctx).fail(__FILE__, __LINE__, "%s == %s: 0x%llx vs 0x%llx", #a, #b,     \
                 xmt_a, xmt_b);                                                \
  } while (0)

/** As XMT_CHECK, and return from the case when cond is false. */
#define XMT_REQUIRE(ctx, cond)                                                 \
  do {                                                                         \
    if (!(cond)) {                                                             \
      (ctx).fail(__FILE__, __LINE__, "%s", #cond);                             \
      return;                                                                  \
    }                                                                          \
  } while (0)
