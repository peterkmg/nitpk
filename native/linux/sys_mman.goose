// Anonymous file descriptors, stable private mappings, and guarded SHM copy shims.
namespace linux;

const MFD_CLOEXEC: u32 = 1;
const MFD_ALLOW_SEALING: u32 = 2;

// Packed geometry descriptor passed to C SHM rect copy shims.
// `strip_rows <= 0` runs single-threaded; `strip_rows > 0` enables work-stealing strips of that height.
struct ShmRectLayout {
  row_bytes: i64,
  src_stride: i64,
  rows: i64,
  dst_stride: i64,
  opaque: i64,
  strip_rows: i64 = 0,
}

extern fn memfd_create(name: const u8&, flags: u32) -> i32;

extern fn mmap_anon(len: u64) -> u64 = "shim_mmap_anon";

extern fn munmap_anon(addr: u64, len: u64) -> i32 = "shim_munmap_anon";

extern fn pread_mapped_raw(fd: i32, addr: u64, dst_off: u64, len: u64, file_off: i64) -> i64 = "shim_pread_mapped";

extern fn write_mapped(addr: u64, dst_off: u64, src: const u8&, len: u64) = "shim_write_mapped";

extern fn read_mapped(addr: u64, src_off: u64, dst: u8&, len: u64) = "shim_read_mapped";

extern fn copy_mapping(dst: u64, src: u64, len: u64) = "shim_copy_mapping";

extern fn map_shm_source(fd: i32, len: u64) -> u64 = "shim_map_shm_source";

extern fn copy_shm_rect(
  base: u64, size: i64, src_off: i64, dest: u64, layout: const ShmRectLayout&,
) -> i32 = "shim_copy_shm_rect";

extern fn pread_shm_rect(
  fd: i32, src_off: i64, dest: u64, layout: const ShmRectLayout&,
) -> i32 = "shim_pread_shm_rect";

extern fn preadv_padded(
  fd: i32, dst_addr: u64, file_off: i64, row_bytes: i64, stride: i64, height: i64,
) -> i32 = "shim_preadv_padded";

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
// Nonnegative byte count read (`0` on EOF or zero `len`).
// `-1` on a non-`EINTR` I/O error or invalid arguments.
fn pread_mapped_once(fd: i32, addr: u64, dst_off: u64, len: i64, file_off: i64) -> i64 {
  guard fd >= 0 && addr != 0 && len >= 0 && file_off >= 0 else { return -1; }
  guard len > 0 else { return 0; }

  loop {
    let n = pread_mapped_raw(fd, addr, dst_off, len as u64, file_off);
    if n >= 0 {
      return n;
    }

    if errno() != EINTR {
      return -1;
    }
  }
}
