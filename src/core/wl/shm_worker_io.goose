// Worker-thread SHM backing verification, anonymous pixel mapping, and positional pixel copying.
namespace core;

import os;

import .shm_copy;
import native.linux;

const SHM_WORKER_NAME = "shm-copy\0";

// Flat job descriptor sent from the dispatch thread to a bounded SHM copy worker.
struct ShmCopyJob {
  quit: bool = false,
  job_id: u64 = 0,
  fd: i32 = -1,
  offset: i32 = 0,
  width: i32 = 0,
  height: i32 = 0,
  stride: i32 = 0,
  row_bytes: i64 = 0,
  copy_bytes: i64 = 0,
  end_offset: i64 = 0,
  shrink_sealed: bool = false,
  tracing: bool = false,
}

// Flat terminal completion returned by a bounded SHM copy worker.
struct ShmCopyResult {
  job_id: u64 = 0,
  addr: u64 = 0,
  byte_len: i64 = 0,
  status: ShmCopyStatus = ShmCopyStatus.ReadError,
  fstat_ns: i64 = 0,
  alloc_ns: i64 = 0,
  read_ns: i64 = 0,
}

// Flat exit notice posted by copy and metadata workers immediately before returning.
struct ShmWorkerExit {
  slot: i32 = -1,
}

// Reads `len` bytes from `fd` at `file_off` into anonymous mapping `(addr, dst_off)` via `ReadAt`,
// retrying short reads and rejecting premature EOF or read errors.
//
// **Parameters**
//
// - `fd` — Readable regular backing file descriptor.
// - `addr` — Base address returned by `linux::mmap_anon`.
// - `dst_off` — Starting byte offset inside the mapping.
// - `len` — Exact byte count to read.
// - `file_off` — Starting byte offset in `fd`.
// - `ReadAt` — Positional reader `(fd, addr, dst_off, rem_len, file_off) -> bytes_read_or_neg1`.
//
// **Returns**
//
// `ShmCopyStatus.Ok`, `BackingTruncated`, or `ReadError`.
checkfree fn read_exact_mapped_with<ReadAt>(
  fd: i32,
  addr: u64,
  dst_off: i64,
  len: i64,
  file_off: i64,
) -> ShmCopyStatus {
  var done: i64 = 0;

  while done < len {
    let n = ReadAt(fd, addr, (dst_off + done) as u64, len - done, file_off + done);
    if n > 0 {
      guard n <= len - done else { return ShmCopyStatus.ReadError; }
      done += n;
    } else if n == 0 {
      return ShmCopyStatus.BackingTruncated;
    } else {
      return ShmCopyStatus.ReadError;
    }
  }

  return ShmCopyStatus.Ok;
}

// Reads short padded rows in 8 KiB strips and unpacks visible pixels into `addr`.
//
// **Parameters**
//
// - `fd` — Readable SHM backing descriptor.
// - `addr` — Base address of the tightly packed destination mapping.
// - `job` — Validated layout with a short positive stride.
// - `ReadSlice` — Positional reader into a stack strip slice.
//
// **Returns**
//
// `ShmCopyStatus.Ok`, `BackingTruncated`, or `ReadError`.
fn read_shm_strips_mapped<ReadSlice>(fd: i32, addr: u64, job: ShmCopyJob) -> ShmCopyStatus {
  var strip: u8[8192] = [0; 8192];
  let stride = job.stride as i64;
  let row_bytes = job.row_bytes;
  guard stride > 0 && stride <= strip.len && row_bytes > 0 else { return ShmCopyStatus.ReadError; }

  let capacity = strip.len / stride;
  var remaining = job.height as i64;
  var src_off = job.offset as i64;
  var dst_off: i64 = 0;

  while remaining > 0 {
    let rows = if remaining < capacity { remaining } else { capacity };
    let span = (rows - 1) * stride + row_bytes;
    guard span > 0 && span <= strip.len else { return ShmCopyStatus.ReadError; }

    let status = read_exact_at(fd, strip[..span], src_off, ReadSlice);
    guard status == ShmCopyStatus.Ok else { return status; }

    var strip_off: i64 = 0;
    for _ in rows {
      guard dst_off + row_bytes <= job.copy_bytes && strip_off + row_bytes <= strip.len else {
        return ShmCopyStatus.ReadError;
      }

      linux::write_mapped(addr, dst_off as u64, strip[strip_off], row_bytes as u64);
      strip_off += stride;
      dst_off += row_bytes;
    }

    remaining -= rows;
    src_off += rows * stride;
  }

  return ShmCopyStatus.Ok;
}

// Copies every visible pixel described by `job` into mapping `addr`, matching synchronous grouping.
//
// **Parameters**
//
// - `fd` — Readable regular backing file descriptor.
// - `addr` — Base address of the tightly packed destination mapping (`job.copy_bytes` bytes).
// - `job` — Validated copy layout metadata.
// - `ReadMapped` — Direct positional reader into `addr`.
// - `ReadSlice` — Positional reader into the 8 KiB strip scratch buffer.
//
// **Returns**
//
// `ShmCopyStatus.Ok`, `BackingTruncated`, or `ReadError`.
fn copy_shm_pixels_mapped_with<ReadMapped, ReadSlice>(
  fd: i32,
  addr: u64,
  job: ShmCopyJob,
) -> ShmCopyStatus {
  let row_bytes = job.row_bytes;
  guard row_bytes > 0 && job.copy_bytes > 0 else { return ShmCopyStatus.ReadError; }

  if job.stride == row_bytes {
    return read_exact_mapped_with(fd, addr, 0, job.copy_bytes, job.offset, ReadMapped);
  }

  // match synchronous short-row strip grouping with at most 2x read amplification
  if job.stride > row_bytes && job.stride <= 256 && job.stride <= 2 * row_bytes && job.height > 1 {
    return read_shm_strips_mapped(fd, addr, job, ReadSlice);
  }

  // collapse wide padded rows via preadv(2) scatter-skip when padding fits in the 64 KiB discard pad
  let gap = (job.stride as i64) - row_bytes;
  if gap > 0 && gap <= 65536 && job.height > 1 {
    let rc = linux::preadv_padded(fd, addr, job.offset as i64, row_bytes, job.stride as i64, job.height as i64);
    if rc == 0 { return ShmCopyStatus.Ok; }
    if rc == 1 { return ShmCopyStatus.BackingTruncated; }
    return ShmCopyStatus.ReadError;
  }

  var dst_off: i64 = 0;
  var src_off = job.offset as i64;

  for _ in job.height as i64 {
    guard dst_off + row_bytes <= job.copy_bytes else { return ShmCopyStatus.ReadError; }

    let status = read_exact_mapped_with(fd, addr, dst_off, row_bytes, src_off, ReadMapped);
    guard status == ShmCopyStatus.Ok else { return status; }

    dst_off += row_bytes;
    src_off += job.stride;
  }

  return ShmCopyStatus.Ok;
}

// Executes one offloaded SHM copy job on a worker thread, always closing `job.fd` and releasing
// any temporary mapping on error before returning a terminal `ShmCopyResult`.
//
// **Parameters**
//
// - `job` — Job descriptor owning duplicated `job.fd`.
//
// **Returns**
//
// Terminal `ShmCopyResult` transferring `(addr, byte_len)` on `Ok`, or `addr == 0` on failure.
fn execute_shm_copy_job(job: ShmCopyJob) -> ShmCopyResult {
  defer linux::close_fd(job.fd);

  var result = ShmCopyResult {
    job_id: job.job_id,
    byte_len: job.copy_bytes,
    status: ShmCopyStatus.ReadError,
    ..
  };

  var fstat_ns: i64 = 0;
  let stat_status = verify_shm_backing_size(job.fd, job.end_offset, job.shrink_sealed, job.tracing, fstat_ns);
  guard stat_status == ShmCopyStatus.Ok else {
    result.status = stat_status;
    return result;
  }
  result.fstat_ns = fstat_ns;

  let alloc_start = if job.tracing { clock_ns() } else { 0 };
  let addr = linux::mmap_anon(job.copy_bytes as u64);
  let alloc_end = if job.tracing { clock_ns() } else { 0 };
  guard addr != 0 else {
    result.status = ShmCopyStatus.LimitExceeded;
    return result;
  }

  var keep_map = false;
  defer if !keep_map {
    let _ = linux::munmap_anon(addr, job.copy_bytes as u64);
  }

  let read_start = if job.tracing { clock_ns() } else { 0 };
  let copy_status = copy_shm_pixels_mapped_with(
    job.fd,
    addr,
    job,
    linux::pread_mapped_once,
    linux::pread_once,
  );
  let read_end = if job.tracing { clock_ns() } else { 0 };

  guard copy_status == ShmCopyStatus.Ok else {
    result.status = copy_status;
    return result;
  }

  keep_map = true;
  result.addr = addr;
  result.status = ShmCopyStatus.Ok;
  if job.tracing {
    result.alloc_ns = alloc_end - alloc_start;
    result.read_ns = read_end - read_start;
  }

  return result;
}

// Worker thread entry point processing bounded SHM copy jobs until a quit sentinel arrives.
//
// **Parameters**
//
// - `wake_fd` — Eventfd signaled on each completed job to wake the compositor epoll loop.
// - `exit_slot` — Worker exit slot index reported on `ShmWorkerExit` before returning.
thread_fn shm_copy_worker(wake_fd: i32, exit_slot: i32) {
  let _ = linux::set_thread_name(SHM_WORKER_NAME[0]);

  loop {
    let job = qget<ShmCopyJob>();
    if job.quit {
      break;
    }

    let result = execute_shm_copy_job(job);
    qput(result);
    let _ = linux::eventfd_signal(wake_fd);
  }

  let _ = qput(ShmWorkerExit {
    slot: exit_slot
  });
}
