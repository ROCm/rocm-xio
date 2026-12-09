/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 */

#include "xio-spdk-client.h"

#include <cerrno>
#include <cstdlib>
#include <cstring>

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

namespace xio::spdk {

namespace {

constexpr size_t kHugePage = 2UL * 1024 * 1024;

/* The target's replies are flat objects with unique keys, so locating a
 * key textually is enough and avoids a JSON library dependency. */
const char* findValue(const std::string& json, const char* key) {
  std::string needle = std::string("\"") + key + "\"";
  size_t pos = json.find(needle);
  if (pos == std::string::npos)
    return nullptr;
  pos = json.find(':', pos + needle.size());
  if (pos == std::string::npos)
    return nullptr;
  const char* p = json.c_str() + pos + 1;
  while (*p == ' ' || *p == '\t' || *p == '\n')
    p++;
  return p;
}

bool getU64(const std::string& json, const char* key, uint64_t* out) {
  const char* p = findValue(json, key);
  if (!p || *p < '0' || *p > '9')
    return false;
  *out = strtoull(p, nullptr, 10);
  return true;
}

bool getString(const std::string& json, const char* key, std::string* out) {
  const char* p = findValue(json, key);
  if (!p || *p != '"')
    return false;
  const char* end = strchr(p + 1, '"');
  if (!end)
    return false;
  out->assign(p + 1, end);
  return true;
}

bool getU64Array(const std::string& json, const char* key,
                 std::vector<uint64_t>* out) {
  const char* p = findValue(json, key);
  if (!p || *p != '[')
    return false;
  out->clear();
  p++;
  for (;;) {
    while (*p == ' ' || *p == ',' || *p == '\n')
      p++;
    if (*p == ']')
      return true;
    if (*p < '0' || *p > '9')
      return false;
    char* end = nullptr;
    out->push_back(strtoull(p, &end, 10));
    p = end;
  }
}

/** True once @p text holds one complete top-level JSON object. */
bool jsonComplete(const std::string& text) {
  int depth = 0;
  bool inString = false, seen = false;
  for (size_t i = 0; i < text.size(); i++) {
    char c = text[i];
    if (inString) {
      if (c == '\\')
        i++;
      else if (c == '"')
        inString = false;
    } else if (c == '"') {
      inString = true;
    } else if (c == '{' || c == '[') {
      depth++;
      seen = true;
    } else if (c == '}' || c == ']') {
      depth--;
    }
  }
  return seen && depth == 0 && !inString;
}

} // anonymous namespace

int Client::call(const std::string& method, const std::string& params,
                 std::string* response) {
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0)
    return -errno;

  struct sockaddr_un addr = {};
  addr.sun_family = AF_UNIX;
  if (socketPath_.size() >= sizeof(addr.sun_path)) {
    close(fd);
    return -ENAMETOOLONG;
  }
  strcpy(addr.sun_path, socketPath_.c_str());
  if (connect(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) <
      0) {
    int e = errno;
    lastError_ = "connect " + socketPath_ + ": " + strerror(e);
    close(fd);
    return -e;
  }

  std::string req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"" + method +
                    "\"";
  if (!params.empty())
    req += ",\"params\":" + params;
  req += "}";

  int rc = 0;
  for (size_t sent = 0; sent < req.size();) {
    ssize_t n = send(fd, req.data() + sent, req.size() - sent, MSG_NOSIGNAL);
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0) {
      rc = -EIO;
      break;
    }
    sent += static_cast<size_t>(n);
  }

  response->clear();
  char buf[4096];
  while (rc == 0 && !jsonComplete(*response)) {
    ssize_t n = recv(fd, buf, sizeof(buf), 0);
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0) {
      rc = -EIO;
      break;
    }
    response->append(buf, static_cast<size_t>(n));
  }
  close(fd);

  if (rc < 0) {
    lastError_ = method + ": connection to target lost";
    return rc;
  }
  if (findValue(*response, "error")) {
    std::string message = "unknown error";
    getString(*response, "message", &message);
    lastError_ = method + ": " + message;
    return -EPROTO;
  }
  return 0;
}

int Client::registerMemory(size_t size, Memory* mem) {
  size = (size + kHugePage - 1) & ~(kHugePage - 1);

  int fd = memfd_create("xio-spdk", MFD_CLOEXEC | MFD_HUGETLB);
  if (fd < 0) {
    int e = errno;
    lastError_ = std::string("memfd_create(MFD_HUGETLB): ") + strerror(e);
    return -e;
  }
  void* addr = MAP_FAILED;
  if (ftruncate(fd, static_cast<off_t>(size)) == 0)
    addr = mmap(nullptr, size, PROT_READ | PROT_WRITE,
                MAP_SHARED | MAP_POPULATE, fd, 0);
  if (addr == MAP_FAILED) {
    int e = errno;
    lastError_ = "allocating " + std::to_string(size / kHugePage) +
                 " hugepages: " + strerror(e);
    close(fd);
    return -e;
  }
  memset(addr, 0, size);

  /* The target, which runs as root, reopens the memfd through procfs. */
  std::string params = "{\"path\":\"/proc/" + std::to_string(getpid()) +
                       "/fd/" + std::to_string(fd) +
                       "\",\"size\":" + std::to_string(size) +
                       ",\"pid\":" + std::to_string(getpid()) + "}";
  std::string resp;
  uint64_t id = 0, chunk = 0;
  std::vector<uint64_t> iovas;
  int rc = call("xio_mem_register", params, &resp);
  if (rc == 0 &&
      (!getU64(resp, "mem_id", &id) || !getU64(resp, "chunk_size", &chunk) ||
       chunk == 0 || !getU64Array(resp, "iovas", &iovas) ||
       iovas.size() != size / chunk)) {
    lastError_ = "xio_mem_register: malformed reply";
    rc = -EPROTO;
  }
  if (rc < 0) {
    munmap(addr, size);
    close(fd);
    return rc;
  }

  mem->fd = fd;
  mem->addr = static_cast<uint8_t*>(addr);
  mem->size = size;
  mem->memId = static_cast<uint32_t>(id);
  mem->chunkSize = chunk;
  mem->iovas = std::move(iovas);
  return 0;
}

void Client::unregisterMemory(Memory* mem) {
  if (!mem->addr)
    return;
  std::string resp;
  call("xio_mem_unregister", "{\"mem_id\":" + std::to_string(mem->memId) + "}",
       &resp);
  munmap(mem->addr, mem->size);
  close(mem->fd);
  *mem = Memory();
}

int Client::allocQueue(const std::string& bdev, const Memory& mem,
                       size_t sqOffset, size_t cqOffset, uint32_t qsize,
                       Queue* queue) {
  std::string params = "{\"bdev\":\"" + bdev +
                       "\",\"mem_id\":" + std::to_string(mem.memId) +
                       ",\"sq_offset\":" + std::to_string(sqOffset) +
                       ",\"cq_offset\":" + std::to_string(cqOffset) +
                       ",\"qsize\":" + std::to_string(qsize) +
                       ",\"pid\":" + std::to_string(getpid()) + "}";
  std::string resp;
  int rc = call("xio_queue_alloc", params, &resp);
  if (rc < 0)
    return rc;

  uint64_t id, qid, size, sqDb, cqDb, nsid, lba, lbas, xfer;
  Queue q;
  if (!getU64(resp, "queue_id", &id) || !getU64(resp, "qid", &qid) ||
      !getU64(resp, "qsize", &size) || !getString(resp, "traddr", &q.traddr) ||
      !getU64(resp, "sq_doorbell", &sqDb) ||
      !getU64(resp, "cq_doorbell", &cqDb) || !getU64(resp, "nsid", &nsid) ||
      !getU64(resp, "lba_size", &lba) || !getU64(resp, "num_lbas", &lbas) ||
      !getU64(resp, "max_xfer_size", &xfer)) {
    lastError_ = "xio_queue_alloc: malformed reply";
    return -EPROTO;
  }
  q.queueId = static_cast<uint32_t>(id);
  q.qid = static_cast<uint16_t>(qid);
  q.qsize = static_cast<uint32_t>(size);
  q.sqDoorbell = static_cast<uint32_t>(sqDb);
  q.cqDoorbell = static_cast<uint32_t>(cqDb);
  q.nsid = static_cast<uint32_t>(nsid);
  q.lbaSize = static_cast<uint32_t>(lba);
  q.numLbas = lbas;
  q.maxXferSize = static_cast<uint32_t>(xfer);
  *queue = q;
  return 0;
}

void Client::freeQueue(Queue* queue) {
  if (!queue->queueId)
    return;
  std::string resp;
  call("xio_queue_free",
       "{\"queue_id\":" + std::to_string(queue->queueId) + "}", &resp);
  *queue = Queue();
}

void* mapBar0(const std::string& traddr, size_t length) {
  std::string path = "/sys/bus/pci/devices/" + traddr + "/resource0";
  int fd = open(path.c_str(), O_RDWR | O_CLOEXEC);
  if (fd < 0)
    return nullptr;
  void* p = mmap(nullptr, length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  int e = errno;
  close(fd);
  errno = e;
  return p == MAP_FAILED ? nullptr : p;
}

} // namespace xio::spdk
