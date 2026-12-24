// Raw memfd, mmap, and guarded SHM copy C ABI bindings.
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
  base: u64,
  size: i64,
  src_off: i64,
  dest: u64,
  layout: const ShmRectLayout&,
) -> i32 = "shim_copy_shm_rect";

extern fn pread_shm_rect(
  fd: i32,
  src_off: i64,
  dest: u64,
  layout: const ShmRectLayout&,
) -> i32 = "shim_pread_shm_rect";

// Source mapping bounds and destination pointer for a guarded SHM copy.
struct ShmCopyRange {
  base: u64 = 0,
  size: i64 = 0,
  src_off: i64 = 0,
  dest: u64 = 0,
}

// Packed descriptor for single-wake pipelined band submissions from the main thread during copy.
struct ShmPipeDesc {
  submit_bands: i32 = 0,
  strips_per_band: i32 = 0,
  submit_fn: u64 = 0,
  queue: u64 = 0,
  cmds: u64[8] = default<u64[8]>(),
  submitted: i32 = 0,
  failed: i32 = 0,
}

extern fn preadv_padded(
  fd: i32,
  dst_addr: u64,
  file_off: i64,
  row_bytes: i64,
  stride: i64,
  height: i64,
) -> i32 = "shim_preadv_padded";

extern fn copy_shm_rect_pipe(
  range: const ShmCopyRange&, layout: const ShmRectLayout&, pipe: ShmPipeDesc&,
) -> i32 = "shim_copy_shm_rect_pipe";

extern fn invoke_pipe_wait(fn_token: u64, queue: u64) -> i32 = "shim_invoke_pipe_wait";
