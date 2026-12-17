#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#define _FILE_OFFSET_BITS 64
#include <errno.h>
#include <linux/futex.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/vfs.h>
#include <unistd.h>

constexpr uint64_t tmpfs_magic = 0x01021994ull;
constexpr size_t pread_scratch_bytes = 32768;
constexpr size_t preadv_discard_bytes = 65536;
constexpr int64_t preadv_max_rows = 256;
constexpr size_t preadv_max_iov = 512;

constexpr int ws_helpers = 3;
constexpr uint64_t ws_gate_open = UINT64_C(1) << 15;
constexpr uint64_t ws_gate_active_mask = 0x7FFFull;
constexpr uint64_t ws_epoch_mask = 0xFFFFFFFFFFFFull;

uint64_t shim_mmap_anon(uint64_t len)
{
  if (len == 0) {
    return 0;
  }

  void* ptr
      = mmap(nullptr, (size_t)len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (ptr == MAP_FAILED) {
    return 0;
  }

  return (uint64_t)(uintptr_t)ptr;
}

int32_t shim_munmap_anon(uint64_t addr, uint64_t len)
{
  if (addr == 0 || len == 0) {
    return 0;
  }

  return munmap((void*)(uintptr_t)addr, (size_t)len);
}

int64_t shim_pread_mapped(int32_t fd, uint64_t addr, uint64_t dst_off, uint64_t len,
                          int64_t file_off)
{
  unsigned char* dst = (unsigned char*)(uintptr_t)addr + dst_off;
  return (int64_t)pread(fd, dst, (size_t)len, (off_t)file_off);
}

void shim_write_mapped(uint64_t addr, uint64_t dst_off, const uint8_t* src, uint64_t len)
{
  if (len == 0) {
    return;
  }

  memcpy((unsigned char*)(uintptr_t)addr + dst_off, src, (size_t)len);
}

void shim_read_mapped(uint64_t addr, uint64_t src_off, uint8_t* dst, uint64_t len)
{
  if (len == 0) {
    return;
  }

  memcpy(dst, (const unsigned char*)(uintptr_t)addr + src_off, (size_t)len);
}

void shim_copy_mapping(uint64_t dst, uint64_t src, uint64_t len)
{
  if (len != 0) {
    memcpy((void*)(uintptr_t)dst, (const void*)(uintptr_t)src, (size_t)len);
  }
}

// Guarded client SHM mapping reader. Only catches BUS_ADRERR within the calling thread's
// active source range and chains every other SIGBUS to Goose's runtime fault handler.
static pthread_once_t source_once = PTHREAD_ONCE_INIT;
static bool source_ready = false;
typedef void (*FaultHandler)(int, siginfo_t*, void*);
static _Atomic(FaultHandler) prior_fault;
static thread_local sigjmp_buf source_escape;
static thread_local _Atomic uintptr_t source_start;
static thread_local _Atomic uintptr_t source_limit;
static_assert(ATOMIC_POINTER_LOCK_FREE == 2, "Signal guard requires lock-free pointers");

static void source_fault(int sig, siginfo_t* info, void* context)
{
  if (info && info->si_code == BUS_ADRERR) {
    uintptr_t fault = (uintptr_t)info->si_addr;
    uintptr_t lo = atomic_load_explicit(&source_start, memory_order_relaxed);
    uintptr_t hi = atomic_load_explicit(&source_limit, memory_order_relaxed);
    if (fault >= lo && fault < hi) {
      atomic_store_explicit(&source_limit, 0, memory_order_relaxed);
      siglongjmp(source_escape, 1);
    }
  }

  FaultHandler handler = atomic_load_explicit(&prior_fault, memory_order_relaxed);
  if (handler) {
    handler(sig, info, context);
    return;
  }
  signal(sig, SIG_DFL);
  raise(sig);
}

static void install_source_guard()
{
  struct sigaction current;
  if (sigaction(SIGBUS, nullptr, &current) || current.sa_handler == SIG_IGN
      || (current.sa_flags & (SA_NODEFER | SA_RESETHAND))) {
    return;
  }
  if (current.sa_handler != SIG_DFL) {
    if (!(current.sa_flags & SA_SIGINFO)) {
      return;
    }
    atomic_store_explicit(&prior_fault, current.sa_sigaction, memory_order_relaxed);
  }
  struct sigaction action = current;
  action.sa_flags |= SA_SIGINFO;
  action.sa_sigaction = source_fault;
  source_ready = sigaction(SIGBUS, &action, nullptr) == 0;
}

uint64_t shim_map_shm_source(int32_t fd, uint64_t len)
{
  if (fd < 0 || !len || len > SIZE_MAX || pthread_once(&source_once, install_source_guard)
      || !source_ready) {
    return 0;
  }
  struct statfs sfs;
  // restrict cached mappings to ordinary tmpfs/shmem (reject hugetlbfs where munmap needs huge-page
  // alignment)
  if (fstatfs(fd, &sfs) != 0 || (uint64_t)sfs.f_type != tmpfs_magic) {
    return 0;
  }
  void* ptr = mmap(nullptr, (size_t)len, PROT_READ, MAP_SHARED, fd, 0);
  return ptr == MAP_FAILED ? 0 : (uint64_t)(uintptr_t)ptr;
}

#if defined(__x86_64__)
#include <emmintrin.h>

static void stream_span_sse2(uint8_t* dst, const uint8_t* src, size_t len, bool opaque)
{
  const __m128i mask = _mm_set1_epi32(opaque ? (int)0xff000000u : 0);
  for (size_t i = 0; i < len; i += 128) {
    for (size_t j = 0; j < 128; j += 16) {
      __m128i v = _mm_loadu_si128((const __m128i*)(src + i + j));
      _mm_stream_si128((__m128i*)(dst + i + j), _mm_or_si128(v, mask));
    }
  }
}

static void copy_row_sse2(uint8_t* dst, const uint8_t* src, size_t len, bool opaque)
{
  if (!opaque) {
    memcpy(dst, src, len);
    return;
  }
  const __m128i mask = _mm_set1_epi32((int)0xff000000u);
  size_t i = 0;
  for (; i + 16 <= len; i += 16) {
    __m128i v = _mm_loadu_si128((const __m128i*)(src + i));
    _mm_storeu_si128((__m128i*)(dst + i), _mm_or_si128(v, mask));
  }
  for (; i + 4 <= len; i += 4) {
    uint32_t px;
    memcpy(&px, src + i, 4);
    px |= 0xff000000u;
    memcpy(dst + i, &px, 4);
  }
}
#else
static void copy_row_scalar(uint8_t* dst, const uint8_t* src, size_t len, bool opaque)
{
  if (!opaque) {
    memcpy(dst, src, len);
    return;
  }
  constexpr uint64_t mask = 0xff000000ff000000ull;
  size_t i = 0;
  for (; i + 8 <= len; i += 8) {
    uint64_t px;
    memcpy(&px, src + i, 8);
    px |= mask;
    memcpy(dst + i, &px, 8);
  }
  for (; i + 4 <= len; i += 4) {
    uint32_t px;
    memcpy(&px, src + i, 4);
    px |= 0xff000000u;
    memcpy(dst + i, &px, 4);
  }
}
#endif

static void unblock_sigbus()
{
  sigset_t mask;
  sigemptyset(&mask);
  sigaddset(&mask, SIGBUS);
  pthread_sigmask(SIG_UNBLOCK, &mask, nullptr);
}

static void write_row(uint8_t* dst, const uint8_t* src, size_t len, bool opaque, bool* streamed)
{
#if defined(__x86_64__)
  if (len >= 128) {
    const uintptr_t mis = (uintptr_t)dst & 15u;
    size_t off = 0;
    if (mis != 0) {
      off = 16u - mis;
      copy_row_sse2(dst, src, off, opaque);
    }
    const size_t body = (len - off) & ~(size_t)127u;
    if (body > 0) {
      stream_span_sse2(dst + off, src + off, body, opaque);
      *streamed = true;
      off += body;
    }
    if (off < len) {
      copy_row_sse2(dst + off, src + off, len - off, opaque);
    }
    return;
  }
  copy_row_sse2(dst, src, len, opaque);
  return;
#else
  (void)streamed;
  copy_row_scalar(dst, src, len, opaque);
#endif
}

static int32_t pread_exact(int32_t fd, uint8_t* buf, size_t len, int64_t off)
{
  size_t done = 0;
  while (done < len) {
    ssize_t n = pread(fd, buf + done, len - done, (off_t)(off + (int64_t)done));
    if (n > 0) {
      done += (size_t)n;
    } else if (n == 0) {
      return 1;
    } else if (errno != EINTR) {
      return -1;
    }
  }
  return 0;
}

static void copy_mapped_rows_body(const uint8_t* src_base, uint8_t* dst_base, int64_t y0,
                                  int64_t y1, int64_t row_bytes, int64_t src_stride,
                                  int64_t dst_stride, bool opaque, bool* streamed)
{
  const int64_t rows = y1 - y0;
  const uint8_t* src = src_base + (size_t)y0 * (size_t)src_stride;
  uint8_t* dst = dst_base + (size_t)y0 * (size_t)dst_stride;
  const size_t src_span = (size_t)(rows - 1) * (size_t)src_stride + (size_t)row_bytes;

  atomic_store_explicit(&source_start, (uintptr_t)src, memory_order_relaxed);
  atomic_store_explicit(&source_limit, (uintptr_t)src + src_span, memory_order_relaxed);

  if (src_stride == row_bytes && dst_stride == row_bytes) {
    write_row(dst, src, (size_t)rows * (size_t)row_bytes, opaque, streamed);
  } else {
    for (int64_t y = 0; y < rows; ++y) {
      write_row(dst + (size_t)y * (size_t)dst_stride, src + (size_t)y * (size_t)src_stride,
                (size_t)row_bytes, opaque, streamed);
    }
  }

  atomic_store_explicit(&source_limit, 0, memory_order_relaxed);
}

static int32_t copy_mapped_rows(const uint8_t* src_base, uint8_t* dst_base, int64_t y0, int64_t y1,
                                int64_t row_bytes, int64_t src_stride, int64_t dst_stride,
                                bool opaque)
{
  if (sigsetjmp(source_escape, 0)) {
    unblock_sigbus();
#if defined(__x86_64__)
    _mm_sfence();
#endif
    return 1;
  }

  bool streamed = false;
  copy_mapped_rows_body(src_base, dst_base, y0, y1, row_bytes, src_stride, dst_stride, opaque,
                        &streamed);
#if defined(__x86_64__)
  if (streamed) {
    _mm_sfence();
  }
#endif
  return 0;
}

static int32_t pread_rows_span(int32_t fd, int64_t base_off, uint8_t* dst_base, int64_t y0,
                               int64_t y1, int64_t row_bytes, int64_t src_stride,
                               int64_t dst_stride, bool opaque)
{
  const int64_t rows = y1 - y0;
  uint8_t* dst = dst_base + (size_t)y0 * (size_t)dst_stride;
  const int64_t src_off = base_off + y0 * src_stride;
  uint8_t scratch[pread_scratch_bytes];
  bool streamed = false;

  if (src_stride == row_bytes && dst_stride == row_bytes) {
    const int64_t total = rows * row_bytes;
    int64_t pos = 0;
    while (pos < total) {
      size_t chunk
          = (size_t)(total - pos) < sizeof(scratch) ? (size_t)(total - pos) : sizeof(scratch);
      int32_t st = pread_exact(fd, scratch, chunk, src_off + pos);
      if (st != 0) {
#if defined(__x86_64__)
        if (streamed) _mm_sfence();
#endif
        return st;
      }
      write_row(dst + pos, scratch, chunk, opaque, &streamed);
      pos += (int64_t)chunk;
    }
  } else if (src_stride <= (int64_t)sizeof(scratch) && src_stride <= row_bytes * 2) {
    const int64_t batch = (int64_t)sizeof(scratch) / src_stride;
    int64_t y = 0;
    while (y < rows) {
      int64_t cnt = (rows - y) < batch ? (rows - y) : batch;
      size_t extent = (size_t)(cnt - 1) * (size_t)src_stride + (size_t)row_bytes;
      int32_t st = pread_exact(fd, scratch, extent, src_off + y * src_stride);
      if (st != 0) {
#if defined(__x86_64__)
        if (streamed) _mm_sfence();
#endif
        return st;
      }
      for (int64_t i = 0; i < cnt; ++i) {
        write_row(dst + (size_t)(y + i) * (size_t)dst_stride,
                  scratch + (size_t)i * (size_t)src_stride, (size_t)row_bytes, opaque, &streamed);
      }
      y += cnt;
    }
  } else {
    for (int64_t y = 0; y < rows; ++y) {
      int64_t pos = 0;
      while (pos < row_bytes) {
        size_t chunk = (size_t)(row_bytes - pos) < sizeof(scratch) ? (size_t)(row_bytes - pos)
                                                                   : sizeof(scratch);
        int32_t st = pread_exact(fd, scratch, chunk, src_off + y * src_stride + pos);
        if (st != 0) {
#if defined(__x86_64__)
          if (streamed) _mm_sfence();
#endif
          return st;
        }
        write_row(dst + (size_t)y * (size_t)dst_stride + pos, scratch, chunk, opaque, &streamed);
        pos += (int64_t)chunk;
      }
    }
  }

#if defined(__x86_64__)
  if (streamed) {
    _mm_sfence();
  }
#endif
  return 0;
}

// Active-reader-gated work-stealing helper pool (helpers sleep in FUTEX_WAIT_PRIVATE at idle).
// Gate layout: [63..16] = 48-bit monotonic epoch, [15] = open bit, [14..0] = active helper count.
// The caller closes the open bit and drains active == 0 before returning, guaranteeing zero
// slot-reuse ABA races and zero dangling accesses to src/dst mappings after return.
struct ws_job {
  _Atomic uint64_t gate;
  _Atomic int64_t next_strip;
  _Atomic int32_t status;
  bool use_pread;
  int32_t fd;
  int64_t base_off;
  const uint8_t* src;
  uint8_t* dst;
  int64_t rows;
  int64_t row_bytes;
  int64_t src_stride;
  int64_t dst_stride;
  int64_t strip_rows;
  int64_t num_strips;
  bool opaque;
};

static _Atomic uint64_t g_ws_epoch64;
static _Atomic uint32_t g_ws_futex;
static _Atomic bool g_ws_quit;
static struct ws_job g_ws_job;
static pthread_t g_ws_threads[ws_helpers];
static pthread_once_t g_ws_once = PTHREAD_ONCE_INIT;
static bool g_ws_ready = false;

static void ws_execute_strips(struct ws_job* job)
{
  const int64_t nstrips = job->num_strips;
  const int64_t strip_rows = job->strip_rows;
  bool streamed = false;

  if (!job->use_pread && sigsetjmp(source_escape, 0)) {
    unblock_sigbus();
#if defined(__x86_64__)
    _mm_sfence();
#endif
    int32_t expected = 0;
    atomic_compare_exchange_strong_explicit(&job->status, &expected, 1, memory_order_acq_rel,
                                            memory_order_relaxed);
    return;
  }

  for (;;) {
    int64_t s = atomic_fetch_add_explicit(&job->next_strip, 1, memory_order_acq_rel);
    if (s >= nstrips) {
      break;
    }

    if (atomic_load_explicit(&job->status, memory_order_acquire) == 0) {
      int64_t y0 = s * strip_rows;
      int64_t y1 = y0 + strip_rows;
      if (y1 > job->rows) y1 = job->rows;

      if (!job->use_pread) {
        copy_mapped_rows_body(job->src, job->dst, y0, y1, job->row_bytes, job->src_stride,
                              job->dst_stride, job->opaque, &streamed);
      } else {
        int32_t rc = pread_rows_span(job->fd, job->base_off, job->dst, y0, y1, job->row_bytes,
                                     job->src_stride, job->dst_stride, job->opaque);
        if (rc != 0) {
          int32_t expected = 0;
          atomic_compare_exchange_strong_explicit(&job->status, &expected, rc, memory_order_acq_rel,
                                                  memory_order_relaxed);
        }
      }
    }
  }

#if defined(__x86_64__)
  if (streamed) {
    _mm_sfence();
  }
#endif
}

static void ws_helper_try_enter(uint64_t seen)
{
  uint64_t g = atomic_load_explicit(&g_ws_job.gate, memory_order_acquire);
  for (;;) {
    if ((g >> 16) != seen || (g & ws_gate_open) == 0) {
      return;
    }
    if (atomic_compare_exchange_weak_explicit(&g_ws_job.gate, &g, g + 1, memory_order_acquire,
                                              memory_order_acquire)) {
      break;
    }
  }
  ws_execute_strips(&g_ws_job);
  atomic_fetch_sub_explicit(&g_ws_job.gate, 1, memory_order_release);
}

static void* ws_helper_main(void*)
{
  uint64_t seen = 0;
  for (;;) {
    for (;;) {
      uint64_t cur = atomic_load_explicit(&g_ws_epoch64, memory_order_acquire);
      if (cur != seen) {
        seen = cur;
        break;
      }
      if (atomic_load_explicit(&g_ws_quit, memory_order_acquire)) {
        return nullptr;
      }
      syscall(SYS_futex, &g_ws_futex, FUTEX_WAIT_PRIVATE, (uint32_t)seen, nullptr, nullptr, 0);
    }
    if (atomic_load_explicit(&g_ws_quit, memory_order_acquire)) {
      return nullptr;
    }
    ws_helper_try_enter(seen);
  }
}

static void ws_shutdown_atexit()
{
  if (!g_ws_ready) return;
  atomic_store_explicit(&g_ws_quit, true, memory_order_release);
  uint64_t next = atomic_fetch_add_explicit(&g_ws_epoch64, 1, memory_order_acq_rel) + 1;
  atomic_store_explicit(&g_ws_futex, (uint32_t)next, memory_order_release);
  syscall(SYS_futex, &g_ws_futex, FUTEX_WAKE_PRIVATE, ws_helpers, nullptr, nullptr, 0);
  for (int i = 0; i < ws_helpers; ++i) {
    pthread_join(g_ws_threads[i], nullptr);
  }
  g_ws_ready = false;
}

static void ws_init()
{
  bool ok = true;
  int created = 0;
  for (int i = 0; i < ws_helpers; ++i) {
    if (pthread_create(&g_ws_threads[i], nullptr, ws_helper_main, nullptr) != 0) {
      ok = false;
      break;
    }
    created++;
  }
  if (!ok) {
    atomic_store_explicit(&g_ws_quit, true, memory_order_release);
    uint64_t next = atomic_fetch_add_explicit(&g_ws_epoch64, 1, memory_order_acq_rel) + 1;
    atomic_store_explicit(&g_ws_futex, (uint32_t)next, memory_order_release);
    syscall(SYS_futex, &g_ws_futex, FUTEX_WAKE_PRIVATE, created, nullptr, nullptr, 0);
    for (int i = 0; i < created; ++i) {
      pthread_join(g_ws_threads[i], nullptr);
    }
    return;
  }
  g_ws_ready = true;
  atexit(ws_shutdown_atexit);
}

static int32_t ws_run_parallel(bool use_pread, int32_t fd, int64_t base_off, const uint8_t* src,
                               uint8_t* dst, int64_t rows, int64_t row_bytes, int64_t src_stride,
                               int64_t dst_stride, int64_t strip_rows, bool opaque)
{
  pthread_once(&g_ws_once, ws_init);
  if (!g_ws_ready || strip_rows <= 0 || rows <= strip_rows) {
    return !use_pread
        ? copy_mapped_rows(src, dst, 0, rows, row_bytes, src_stride, dst_stride, opaque)
        : pread_rows_span(fd, base_off, dst, 0, rows, row_bytes, src_stride, dst_stride, opaque);
  }

  const uint64_t next_epoch
      = (atomic_load_explicit(&g_ws_epoch64, memory_order_relaxed) + 1) & ws_epoch_mask;
  const uint64_t epoch = next_epoch == 0 ? 1 : next_epoch;
  const int64_t nstrips = (rows + strip_rows - 1) / strip_rows;

  g_ws_job.use_pread = use_pread;
  g_ws_job.fd = fd;
  g_ws_job.base_off = base_off;
  g_ws_job.src = src;
  g_ws_job.dst = dst;
  g_ws_job.rows = rows;
  g_ws_job.row_bytes = row_bytes;
  g_ws_job.src_stride = src_stride;
  g_ws_job.dst_stride = dst_stride;
  g_ws_job.strip_rows = strip_rows;
  g_ws_job.num_strips = nstrips;
  g_ws_job.opaque = opaque;
  atomic_store_explicit(&g_ws_job.status, 0, memory_order_relaxed);
  atomic_store_explicit(&g_ws_job.next_strip, 0, memory_order_relaxed);

  // Publish job descriptor before opening gate and waking helpers.
  atomic_store_explicit(&g_ws_job.gate, (epoch << 16) | ws_gate_open, memory_order_release);
  atomic_store_explicit(&g_ws_epoch64, epoch, memory_order_release);
  atomic_store_explicit(&g_ws_futex, (uint32_t)epoch, memory_order_release);
  syscall(SYS_futex, &g_ws_futex, FUTEX_WAKE_PRIVATE, ws_helpers, nullptr, nullptr, 0);

  // Main thread immediately participates — zero wait for sleeping helpers.
  ws_execute_strips(&g_ws_job);

  // Close gate so late-waking helpers skip immediately, then wait only for entered helpers to exit.
  atomic_fetch_and_explicit(&g_ws_job.gate, ~ws_gate_open, memory_order_acq_rel);
  while ((atomic_load_explicit(&g_ws_job.gate, memory_order_acquire) & ws_gate_active_mask) != 0) {
#if defined(__x86_64__)
    _mm_pause();
#endif
  }

  return atomic_load_explicit(&g_ws_job.status, memory_order_acquire);
}

// Copies a full frame or sub-rectangle from a read-only client SHM mapping into private/WC memory.
// layout = [row_bytes, src_stride, rows, dst_stride, opaque, strip_rows].
// Returns 0 on success, 1 on SIGBUS truncation, -1 on invalid arguments.
int32_t shim_copy_shm_rect(uint64_t base, int64_t size, int64_t src_off, uint64_t dest,
                           const void* layout)
{
  int64_t g[6];
  memcpy(g, layout, sizeof(g));
  const int64_t row_bytes = g[0], src_stride = g[1], rows = g[2], dst_stride = g[3];
  const bool opaque = g[4] != 0;
  const int64_t strip_rows = g[5];
  if (!base || !dest || src_off < 0 || size <= src_off || row_bytes <= 0 || src_stride < row_bytes
      || rows <= 0 || dst_stride < row_bytes || (opaque && (row_bytes % 4) != 0)
      || (rows - 1) > (size - src_off - row_bytes) / src_stride || !source_ready) {
    return -1;
  }

  const uint8_t* src = (const uint8_t*)(uintptr_t)base + src_off;
  uint8_t* dst = (uint8_t*)(uintptr_t)dest;
  if (strip_rows > 0 && rows > strip_rows) {
    return ws_run_parallel(false, -1, 0, src, dst, rows, row_bytes, src_stride, dst_stride,
                           strip_rows, opaque);
  }
  return copy_mapped_rows(src, dst, 0, rows, row_bytes, src_stride, dst_stride, opaque);
}

// Copies a full frame or sub-rectangle via positional pread into private/WC memory without mmap.
// layout = [row_bytes, src_stride, rows, dst_stride, opaque, strip_rows].
// Returns 0 on success, 1 on premature EOF (truncated), -1 on I/O or layout error.
int32_t shim_pread_shm_rect(int32_t fd, int64_t src_off, uint64_t dest, const void* layout)
{
  int64_t g[6];
  memcpy(g, layout, sizeof(g));
  const int64_t row_bytes = g[0], src_stride = g[1], rows = g[2], dst_stride = g[3];
  const bool opaque = g[4] != 0;
  const int64_t strip_rows = g[5];
  if (fd < 0 || !dest || src_off < 0 || row_bytes <= 0 || src_stride < row_bytes || rows <= 0
      || dst_stride < row_bytes || (opaque && (row_bytes % 4) != 0)) {
    return -1;
  }

  uint8_t* dst = (uint8_t*)(uintptr_t)dest;
  if (strip_rows > 0 && rows > strip_rows) {
    return ws_run_parallel(true, fd, src_off, nullptr, dst, rows, row_bytes, src_stride, dst_stride,
                           strip_rows, opaque);
  }
  return pread_rows_span(fd, src_off, dst, 0, rows, row_bytes, src_stride, dst_stride, opaque);
}

// Collapses padded-stride row copies via preadv(2) scatter-skip into a thread-local discard pad.
int32_t shim_preadv_padded(int32_t fd, uint64_t dst_addr, int64_t file_off, int64_t row_bytes,
                           int64_t stride, int64_t height)
{
  static thread_local uint8_t discard[preadv_discard_bytes];
  if (fd < 0 || !dst_addr || file_off < 0 || row_bytes <= 0 || stride <= row_bytes || height <= 0) {
    return -1;
  }
  const int64_t pad = stride - row_bytes;
  if (pad > (int64_t)sizeof(discard)) {
    return -1;
  }

  uint8_t* dst = (uint8_t*)(uintptr_t)dst_addr;
  struct iovec iov[preadv_max_iov];
  int64_t y = 0;
  while (y < height) {
    int64_t batch = (height - y) < preadv_max_rows ? (height - y) : preadv_max_rows;
    int nvec = 0;
    size_t expected = 0;
    for (int64_t i = 0; i < batch; ++i) {
      iov[nvec].iov_base = dst + (size_t)(y + i) * (size_t)row_bytes;
      iov[nvec].iov_len = (size_t)row_bytes;
      expected += (size_t)row_bytes;
      nvec++;
      if (i + 1 < batch) {
        iov[nvec].iov_base = discard;
        iov[nvec].iov_len = (size_t)pad;
        expected += (size_t)pad;
        nvec++;
      }
    }
    int64_t off = file_off + y * stride;
    ssize_t n = preadv(fd, iov, nvec, (off_t)off);
    if (n == (ssize_t)expected) {
      y += batch;
      continue;
    }
    if (n == 0) {
      return 1;
    }
    if (n < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    // Fall back to exact per-row pread on short read so we never misalign iovecs.
    for (int64_t i = y; i < height; ++i) {
      int32_t st = pread_exact(fd, dst + (size_t)i * (size_t)row_bytes, (size_t)row_bytes,
                               file_off + i * stride);
      if (st != 0) return st;
    }
    return 0;
  }
  return 0;
}
