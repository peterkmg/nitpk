// Platform shared-memory files, seals, memory mappings, and positioned pixel I/O.
namespace platform;

type ShmRectLayout = linux::ShmRectLayout;
type ShmCopyRange = linux::ShmCopyRange;
type ShmPipeDesc = linux::ShmPipeDesc;

// Creates a close-on-exec sealable anonymous memory file (`name` must be NUL-terminated).
inline fn create_memfd_sealable(name: const u8[:]) -> i32 {
  guard name.len > 0 else { return -1; }
  return linux::memfd_create(name[0], linux::MFD_CLOEXEC | linux::MFD_ALLOW_SEALING);
}

inline fn add_seals(fd: i32, seals: i32) -> bool {
  return linux::add_seals(fd, seals) == 0;
}

inline fn get_fd_seals(fd: i32) -> i32 {
  return linux::get_fd_seals(fd);
}

inline fn mmap_anon(len: u64) -> u64 {
  return linux::mmap_anon(len);
}

inline fn munmap_anon(addr: u64, len: u64) -> i32 {
  return linux::munmap_anon(addr, len);
}

inline fn map_shm_source(fd: i32, len: u64) -> u64 {
  return linux::map_shm_source(fd, len);
}

inline fn copy_mapping(dst: u64, src: u64, len: u64) {
  linux::copy_mapping(dst, src, len);
}

inline fn read_mapped(addr: u64, src_off: u64, dst: u8&, len: u64) {
  linux::read_mapped(addr, src_off, dst, len);
}

inline fn write_mapped(addr: u64, dst_off: u64, src: const u8&, len: u64) {
  linux::write_mapped(addr, dst_off, src, len);
}

// Performs a single positional read at `offset` without changing the file cursor, retrying `EINTR`.
//
// **Parameters**
//
// - `fd` — Readable seekable file descriptor.
// - `buf` — Destination buffer slice.
// - `offset` — Nonnegative byte offset into the file.
//
// **Returns**
//
// Nonnegative byte count read (`0` on EOF or empty destination slice), or `-1` on error.
fn pread_once(fd: i32, buf: u8[:], offset: i64) -> i64 {
  guard fd >= 0 && offset >= 0 else { return -1; }
  guard buf.len > 0 else { return 0; }

  let len = buf.len as u64;
  let head .= buf[0];

  loop {
    let n = linux::pread(fd, head, len, offset);
    if n >= 0 {
      return n;
    }

    if linux::errno() != linux::EINTR {
      return -1;
    }
  }
}

// Performs a single positional read into an owned anonymous mapping at `dst_off`, retrying `EINTR`.
//
// **Parameters**
//
// - `fd` — Readable seekable file descriptor.
// - `addr` — Base address returned by `mmap_anon`.
// - `dst_off` — Byte offset within the mapping to write into.
// - `len` — Nonnegative byte count to read.
// - `file_off` — Nonnegative byte offset in `fd`.
//
// **Returns**
//
// Nonnegative byte count read (`0` on EOF or zero `len`), or `-1` on error or invalid arguments.
fn pread_mapped_once(fd: i32, addr: u64, dst_off: u64, len: i64, file_off: i64) -> i64 {
  guard fd >= 0 && addr != 0 && len >= 0 && file_off >= 0 else { return -1; }
  guard len > 0 else { return 0; }

  loop {
    let n = linux::pread_mapped_raw(fd, addr, dst_off, len as u64, file_off);
    if n >= 0 {
      return n;
    }

    if linux::errno() != linux::EINTR {
      return -1;
    }
  }
}

// Writes all bytes of `buf` at `offset` without moving the file cursor, retrying short and interrupted writes.
//
// **Parameters**
//
// - `fd` — Writable seekable file descriptor.
// - `buf` — Source byte slice to write.
// - `offset` — Nonnegative byte offset into the file.
//
// **Returns**
//
// `true` if all bytes were written, `false` on error or early stop.
fn pwrite_all(fd: i32, buf: const u8[:], offset: i64) -> bool {
  guard fd >= 0 && offset >= 0 else { return false; }

  var written: i64 = 0;
  while written < buf.len {
    let n = linux::pwrite(fd, buf[written], (buf.len - written) as u64, offset + written);
    if n > 0 {
      written += n;
    } else if n == 0 || linux::errno() != linux::EINTR {
      return false;
    }
  }

  return true;
}

inline fn preadv_padded(
  fd: i32,
  dst_addr: u64,
  file_off: i64,
  row_bytes: i64,
  stride: i64,
  height: i64,
) -> i32 {
  return linux::preadv_padded(fd, dst_addr, file_off, row_bytes, stride, height);
}

inline fn pread_shm_rect(fd: i32, src_off: i64, dest: u64, layout: const ShmRectLayout&) -> i32 {
  return linux::pread_shm_rect(fd, src_off, dest, layout);
}

inline fn copy_shm_rect(
  base: u64,
  size: i64,
  src_off: i64,
  dest: u64,
  layout: const ShmRectLayout&,
) -> i32 {
  return linux::copy_shm_rect(base, size, src_off, dest, layout);
}

inline fn copy_shm_rect_pipe(
  range: const ShmCopyRange&, layout: const ShmRectLayout&, pipe: ShmPipeDesc&,
) -> i32 {
  return linux::copy_shm_rect_pipe(range, layout, pipe);
}

inline fn invoke_pipe_wait(fn_token: u64, queue: u64) -> i32 {
  return linux::invoke_pipe_wait(fn_token, queue);
}
