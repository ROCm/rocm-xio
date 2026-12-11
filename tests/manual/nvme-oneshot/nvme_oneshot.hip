/*
 * nvme_oneshot.hip
 *
 * One-shot GPU NVMe test:
 *   1. Use the existing kmod path (kmodRegQueue) to set up queue addresses —
 *      the same path that has worked for months.
 *   2. Launch a GPU kernel that writes N SQEs into the SQ and rings the SQ
 *      tail doorbell, then EXITS.
 *   3. hipDeviceSynchronize() flushes stores → rocjitsu vfu_mmio_write fires.
 *   4. Report NVMe SMART host_read_commands before/after.
 *
 * Usage: sudo ./nvme_oneshot /dev/nvme0 <N>
 *        N = number of SQEs (1–16, default 4)
 */

#include <errno.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>

#include <hip/hip_runtime.h>

#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

/* Pull in the existing rocm-xio UAPI (kmodRegQueue etc.) */
extern "C" {
#include "rocm-xio-uapi.h" /* ROCM_XIO_REGISTER_QUEUE_ADDR */
}

/* ---- NVMe SQE layout (64 bytes) ---- */
struct __attribute__((packed)) NvmeSqe {
  uint8_t opcode;
  uint8_t flags;
  uint16_t command_id;
  uint32_t nsid;
  uint64_t rsvd2;
  uint64_t mptr;
  uint64_t prp1;
  uint64_t prp2;
  uint32_t cdw10; /* slba low  / nlb */
  uint32_t cdw11; /* slba high */
  uint32_t cdw12; /* nlb (0-based, 0 = 1 LBA) */
  uint32_t cdw13;
  uint32_t cdw14;
  uint32_t cdw15;
};
static_assert(sizeof(NvmeSqe) == 64, "SQE must be 64 bytes");

/* ---- GPU kernel ---- */
__global__ void oneshot(volatile NvmeSqe* sq, /* SQ base (GPU ptr) */
                        void* bar0_gpu,       /* NVMe BAR0 GPU ptr */
                        uint32_t sq_db_off,   /* SQ tail doorbell offset */
                        uint32_t cq_db_off,   /* CQ head doorbell offset */
                        uint32_t q_depth,     /* SQ depth           */
                        uint32_t N,           /* number of SQEs     */
                        uint64_t data_dma)    /* data buffer DMA PA */
{
  for (uint32_t i = 0; i < N; i++) {
    NvmeSqe sqe = {};
    sqe.opcode = 0x02; /* NVMe Read */
    sqe.command_id = (uint16_t)i;
    sqe.nsid = 1;
    sqe.prp1 = data_dma;           /* single 4 KiB page */
    sqe.cdw10 = (uint32_t)(i * 8); /* slba low */
    sqe.cdw12 = 7;                 /* nlb = 8 LBAs (4 KiB) */
    memcpy((void*)&sq[i % q_depth], &sqe, sizeof(sqe));
  }
  __threadfence_system();

  /* Ring SQ tail doorbell: tell NVMe there are N new SQEs */
  volatile uint32_t* sq_db = reinterpret_cast<volatile uint32_t*>(
    static_cast<char*>(bar0_gpu) + sq_db_off);
  *sq_db = N;
  __threadfence_system();

  /* Wait for NVMe to process all N commands (~0.5s at 100KHz wall clock) */
  for (volatile uint64_t delay = 0; delay < 50000ULL; delay++) {
  }

  /* Ring CQ head doorbell blindly: tell NVMe we consumed N completions */
  volatile uint32_t* cq_db = reinterpret_cast<volatile uint32_t*>(
    static_cast<char*>(bar0_gpu) + cq_db_off);
  *cq_db = N;
  __threadfence_system();
  /* Kernel exits — both doorbells flushed via vfu_mmio_write */
}

/* ---- helpers ---- */

static uint64_t read_bar0_gpa(const char* bdf) {
  char path[256];
  snprintf(path, sizeof(path), "/sys/bus/pci/devices/%s/resource", bdf);
  FILE* f = fopen(path, "r");
  if (!f)
    return 0;
  unsigned long start, end, flags;
  if (fscanf(f, "0x%lx 0x%lx 0x%lx", &start, &end, &flags) != 3)
    start = 0;
  fclose(f);
  return (uint64_t)start;
}

static uint64_t get_phys_addr(void* virt) {
  int fd = open("/proc/self/pagemap", O_RDONLY);
  if (fd < 0)
    return 0;
  uint64_t vpn = (uint64_t)virt / 4096;
  uint64_t entry = 0;
  pread(fd, &entry, 8, (off_t)(vpn * 8));
  close(fd);
  if (!(entry >> 63))
    return 0; /* page not present */
  return ((entry & 0x7fffffffffffffULL) * 4096);
}

static void print_smart(const char* dev) {
  char cmd[256];
  snprintf(cmd, sizeof(cmd),
           "nvme smart-log %s 2>/dev/null | grep -E 'host_read|host_write'",
           dev);
  system(cmd);
}

/* ---- kmodRegQueue wrapper ---- */
static int kmod_reg_queue(int kmod_fd, void* virt, uint64_t phys, size_t size,
                          uint8_t type, uint32_t bdf) {
  struct rocm_xio_register_queue_addr_req req = {};
  req.virt_addr = (uint64_t)virt;
  req.phys_addr = phys;
  req.size = (uint32_t)size;
  req.queue_type = type; /* 0=SQ 1=CQ */
  req.nvme_bdf = bdf;
  return ioctl(kmod_fd, ROCM_XIO_REGISTER_QUEUE_ADDR, &req);
}

/* ---- main ---- */
int main(int argc, char** argv) {
  const char* nvme_dev = (argc > 1) ? argv[1] : "/dev/nvme0";
  int N = (argc > 2) ? atoi(argv[2]) : 4;
  if (N < 1 || N > 16) {
    fprintf(stderr, "N must be 1–16\n");
    return 1;
  }

  printf("nvme_oneshot: device=%s  N=%d\n", nvme_dev, N);

  /* --- open kmod --- */
  int kmod_fd = open("/dev/rocm-xio", O_RDWR);
  if (kmod_fd < 0) {
    perror("open /dev/rocm-xio");
    return 1;
  }

  /* --- find BDF from sysfs --- */
  char bdf[64] = {};
  {
    char link[256];
    char sysfs[512];
    snprintf(sysfs, sizeof(sysfs), "/sys/class/nvme/%s/device",
             nvme_dev + 5); /* strip /dev/ */
    ssize_t n = readlink(sysfs, link, sizeof(link) - 1);
    if (n > 0) {
      link[n] = '\0';
      const char* p = strrchr(link, '/');
      strncpy(bdf, p ? p + 1 : link, sizeof(bdf) - 1);
    }
  }
  if (!bdf[0]) {
    snprintf(bdf, sizeof(bdf), "0000:00:06.0"); /* fallback */
  }
  printf("BDF: %s\n", bdf);

  /* --- get BAR0 GPA (for GPU doorbell) --- */
  uint64_t bar0_gpa = read_bar0_gpa(bdf);
  printf("BAR0 GPA: 0x%lx\n", bar0_gpa);
  if (!bar0_gpa) {
    fprintf(stderr, "cannot read BAR0 GPA\n");
    return 1;
  }

  /* --- allocate SQ + data buffer in guest RAM via mmap --- */
  const int Q_DEPTH = 16;
  const int SQ_BYTES = Q_DEPTH * 64;
  const int DATA_BYTES = 4096;

  /* Use posix_memalign so pages are in normal guest RAM */
  void* sq_mem = nullptr;
  void* data_mem = nullptr;
  posix_memalign(&sq_mem, 4096, SQ_BYTES);
  posix_memalign(&data_mem, 4096, DATA_BYTES);
  memset(sq_mem, 0, SQ_BYTES);
  memset(data_mem, 0, DATA_BYTES);

  /* Lock into RAM so pagemap returns real GPAs */
  mlock(sq_mem, SQ_BYTES);
  mlock(data_mem, DATA_BYTES);

  uint64_t sq_gpa = get_phys_addr(sq_mem);
  uint64_t data_gpa = get_phys_addr(data_mem);
  printf("SQ:   virt=%p  phys=0x%lx\n", sq_mem, sq_gpa);
  printf("Data: virt=%p  phys=0x%lx\n", data_mem, data_gpa);
  if (!sq_gpa || !data_gpa) {
    fprintf(stderr, "pagemap lookup failed\n");
    return 1;
  }

  /* --- register SQ with kmod (kprobe will inject GPA on CREATE_SQ) --- */
  uint32_t bdf_enc = 0;
  { /* encode BDF */
    unsigned dom, bus, dev_fn, fn;
    sscanf(bdf, "%x:%x:%x.%x", &dom, &bus, &dev_fn, &fn);
    bdf_enc = (dom << 16) | (bus << 8) | ((dev_fn & 0x1f) << 3) | (fn & 7);
  }
  if (kmod_reg_queue(kmod_fd, sq_mem, sq_gpa, SQ_BYTES, 0, bdf_enc) < 0) {
    perror("kmod_reg_queue SQ");
    return 1;
  }
  printf("SQ registered with kmod\n");

  /* --- SQ tail doorbell offset for queue 8: 0x1000 + 8*2*stride --- */
  /* stride = (1 << CAP.DSTRD), default 4 bytes */
  const uint32_t QUEUEID = 8;
  const uint32_t STRIDE = 4;
  const uint32_t DB_OFF = 0x1000 + QUEUEID * 2 * STRIDE;
  printf("SQ tail doorbell offset: 0x%x\n", DB_OFF);

  /* --- get GPU pointers --- */
  void* sq_gpu = sq_mem; /* flat aperture on rocjitsu */
  void* bar0_gpu = (void*)bar0_gpa;

  /* --- SMART before --- */
  printf("\nSMART before:\n");
  print_smart(nvme_dev);

  const uint32_t CQ_DB_OFF = DB_OFF + STRIDE; /* CQ head doorbell */

  /* --- launch one-shot GPU kernel --- */
  printf("\nLaunching one-shot GPU kernel (N=%d)...\n", N);
  printf("  SQ doorbell offset: 0x%x\n", DB_OFF);
  printf("  CQ doorbell offset: 0x%x\n", CQ_DB_OFF);
  oneshot<<<1, 1>>>((volatile NvmeSqe*)sq_gpu, bar0_gpu, DB_OFF, CQ_DB_OFF,
                    (uint32_t)Q_DEPTH, (uint32_t)N, data_gpa);

  hipError_t err = hipDeviceSynchronize();
  printf("hipDeviceSynchronize() = %s\n", hipGetErrorString(err));
  printf("GPU kernel exited — SQ + CQ doorbells flushed via vfu_mmio_write\n");

  sleep(1); /* let SMART update */

  /* --- SMART after --- */
  printf("\nSMART after:\n");
  print_smart(nvme_dev);

  close(kmod_fd);
  free(sq_mem);
  free(data_mem);
  return (err == hipSuccess) ? 0 : 1;
}
