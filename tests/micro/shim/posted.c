/* Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
 *
 * SPDX-License-Identifier: MIT
 *
 * posted.so: an LD_PRELOAD for a vfio-user server built on libvfio-user that
 * sends every server-initiated VFIO_USER_DMA_WRITE as a posted message, one
 * the client does not reply to.
 *
 * Why. A device stores to guest memory it cannot map, such as a register in
 * another device's BAR, by sending the client a DMA_WRITE command. The
 * library sends it and then blocks reading the reply on the same socket
 * (tran_sock_msg_iovec() in lib/tran_sock.c). A vfio-user connection is one
 * socket unless the client negotiates twin_socket, and QEMU's client does
 * not. So when a guest access to the device is already in the socket, the
 * library reads that command's header as the reply, fails the store with
 * EPROTO ("Protocol error") and leaves the command's body in the stream; the
 * next read takes the body for a header ("not a command req") and the
 * connection never recovers. The vCPU that made the access then waits in QEMU
 * for the whole message timeout.
 *
 * What. The shim wraps three libc calls:
 *
 *   sendmsg  A DMA_WRITE command leaves with VFIO_USER_F_NO_REPLY set. QEMU
 *            honours the flag: a store that succeeds is not answered.
 *   recvmsg  The read of the reply header that follows on the same thread is
 *            answered here, with the header a successful reply would have
 *            had, and never reaches the socket.
 *   recv     The same for the reply body, which echoes the address and count
 *            of the request.
 *
 * The server therefore reads the socket only where it expects commands, in
 * vfu_run_ctx(), and a command that crosses a store is served as usual.
 *
 * QEMU does answer a posted store that fails, with an error reply that has
 * no body. The library has no place for it either, so recvmsg drops it on
 * the way to vfu_run_ctx() and says so on stderr.
 *
 * What it gives up. The device no longer learns whether its store completed:
 * vfu_sgl_write() returns success once the message is sent, before the client
 * has performed the store, and a store the client refuses is reported only by
 * the line on stderr.
 *
 * This is a workaround for the micro-VM test rig, where the stores are
 * doorbell rings and need no completion. Delete it once QEMU's vfio-user
 * client negotiates twin_socket, or once the device servers post the store
 * themselves.
 *
 *   cc -O2 -Wall -Wextra -fPIC -shared -o posted.so posted.c -ldl
 *   LD_PRELOAD=/path/to/posted.so rocjitsu --vfio-socket ...
 */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include <dlfcn.h>
#include <sys/socket.h>
#include <sys/types.h>

/* The vfio-user wire format: every message starts with this header, and a
 * DMA_WRITE command and its reply both continue with vfu_dma_access. */
struct vfu_header {
  uint16_t msg_id;
  uint16_t cmd;
  uint32_t msg_size;
  uint32_t flags;
  uint32_t error_no;
};

struct vfu_dma_access {
  uint64_t addr;
  uint64_t count;
};

#define VFU_DMA_WRITE 12u
#define VFU_F_TYPE_MASK 0xfu
#define VFU_F_TYPE_COMMAND 0x0u
#define VFU_F_TYPE_REPLY 0x1u
#define VFU_F_NO_REPLY 0x10u
#define VFU_F_ERROR 0x20u

/* The reply the library is about to read for the store this thread posted
 * last: its header first, then its body. */
enum reply_stage {
  REPLY_NONE,
  REPLY_HEADER,
  REPLY_BODY,
};

static __thread struct {
  enum reply_stage stage;
  int fd;
  uint16_t msg_id;
  struct vfu_dma_access access;
} pending;

/* One bit for each descriptor a store was posted on. An error reply is read
 * by the thread that serves the socket, not the one that posted the store,
 * so this cannot be per thread. A descriptor above the range is not tracked
 * and an error reply on it is left for the library to complain about. */
#define MAX_FD 65536
static uint8_t posted_fds[MAX_FD / 8];
static int announced;

static ssize_t (*real_sendmsg)(int, const struct msghdr*, int);
static ssize_t (*real_recvmsg)(int, struct msghdr*, int);
static ssize_t (*real_recv)(int, void*, size_t, int);

/* Resolved on first use rather than in a constructor: another library's
 * constructor may use a socket before this one's would have run. */
static void resolve(void) {
  if (real_recv != NULL)
    return;
  real_sendmsg = dlsym(RTLD_NEXT, "sendmsg");
  real_recvmsg = dlsym(RTLD_NEXT, "recvmsg");
  real_recv = dlsym(RTLD_NEXT, "recv");
}

static void mark_posted(int fd) {
  if (fd >= 0 && fd < MAX_FD)
    __atomic_fetch_or(&posted_fds[fd / 8], (uint8_t)(1u << (fd % 8)),
                      __ATOMIC_RELAXED);
}

static int was_posted(int fd) {
  return fd >= 0 && fd < MAX_FD &&
         (__atomic_load_n(&posted_fds[fd / 8], __ATOMIC_RELAXED) >> (fd % 8) &
          1u);
}

/* Whether msg is the library's DMA_WRITE command: the header in one iovec
 * and the access with its data in a second, with every length agreeing. The
 * lengths are checked so that an unrelated 16-byte send is never altered. */
static int is_dma_write(const struct msghdr* msg, struct vfu_header* hdr,
                        struct vfu_dma_access* access) {
  const struct iovec* iov;

  if (msg == NULL || msg->msg_iovlen != 2)
    return 0;
  iov = msg->msg_iov;
  if (iov[0].iov_len != sizeof(*hdr) || iov[1].iov_len < sizeof(*access))
    return 0;
  memcpy(hdr, iov[0].iov_base, sizeof(*hdr));
  memcpy(access, iov[1].iov_base, sizeof(*access));
  return hdr->cmd == VFU_DMA_WRITE && hdr->flags == VFU_F_TYPE_COMMAND &&
         hdr->msg_size == sizeof(*hdr) + iov[1].iov_len &&
         access->count == iov[1].iov_len - sizeof(*access);
}

/* Whether msg is a read of exactly one message header. */
static int reads_header(const struct msghdr* msg) {
  return msg != NULL && msg->msg_iovlen == 1 &&
         msg->msg_iov[0].iov_len == sizeof(struct vfu_header);
}

ssize_t sendmsg(int fd, const struct msghdr* msg, int flags) {
  struct vfu_header hdr;
  struct vfu_dma_access access;
  struct msghdr posted;
  struct iovec iov[2];
  ssize_t sent;

  resolve();
  if (!is_dma_write(msg, &hdr, &access))
    return real_sendmsg(fd, msg, flags);

  /* The flag goes into a copy: the caller's header is not the shim's to
   * change. */
  hdr.flags |= VFU_F_NO_REPLY;
  iov[0].iov_base = &hdr;
  iov[0].iov_len = sizeof(hdr);
  iov[1] = msg->msg_iov[1];
  posted = *msg;
  posted.msg_iov = iov;
  sent = real_sendmsg(fd, &posted, flags);

  /* The library reads a reply only after a complete send. */
  if (sent == (ssize_t)hdr.msg_size) {
    pending.stage = REPLY_HEADER;
    pending.fd = fd;
    pending.msg_id = hdr.msg_id;
    pending.access = access;
    mark_posted(fd);
    if (!__atomic_exchange_n(&announced, 1, __ATOMIC_RELAXED))
      fprintf(stderr, "posted-shim: DMA_WRITE sent posted (NO_REPLY)\n");
  }
  return sent;
}

ssize_t recvmsg(int fd, struct msghdr* msg, int flags) {
  struct vfu_header hdr;
  size_t controllen;
  ssize_t got;

  resolve();
  if (pending.stage == REPLY_HEADER && pending.fd == fd && reads_header(msg)) {
    hdr.msg_id = pending.msg_id;
    hdr.cmd = VFU_DMA_WRITE;
    hdr.msg_size = sizeof(hdr) + sizeof(pending.access);
    hdr.flags = VFU_F_TYPE_REPLY;
    hdr.error_no = 0;
    memcpy(msg->msg_iov[0].iov_base, &hdr, sizeof(hdr));
    msg->msg_controllen = 0;
    msg->msg_flags = 0;
    pending.stage = REPLY_BODY;
    return sizeof(hdr);
  }

  /* A peek leaves the message in the socket, so dropping it would never
   * end. */
  if (!reads_header(msg) || !was_posted(fd) || (flags & MSG_PEEK))
    return real_recvmsg(fd, msg, flags);

  controllen = msg->msg_controllen;
  for (;;) {
    got = real_recvmsg(fd, msg, flags);
    if (got != (ssize_t)sizeof(hdr))
      return got;
    memcpy(&hdr, msg->msg_iov[0].iov_base, sizeof(hdr));
    if (hdr.cmd != VFU_DMA_WRITE || hdr.msg_size != sizeof(hdr) ||
        (hdr.flags & VFU_F_TYPE_MASK) != VFU_F_TYPE_REPLY)
      return got;
    fprintf(stderr,
            "posted-shim: the client refused posted DMA_WRITE %#x: %s\n",
            (unsigned)hdr.msg_id,
            (hdr.flags & VFU_F_ERROR) ? strerror((int)hdr.error_no)
                                      : "no error given");
    msg->msg_controllen = controllen;
  }
}

ssize_t recv(int fd, void* buf, size_t len, int flags) {
  resolve();
  if (pending.stage == REPLY_BODY && pending.fd == fd) {
    pending.stage = REPLY_NONE;
    if (len == sizeof(pending.access)) {
      memcpy(buf, &pending.access, sizeof(pending.access));
      return sizeof(pending.access);
    }
  }
  return real_recv(fd, buf, len, flags);
}
