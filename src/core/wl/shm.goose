// Validated wl_shm v1 types, limits, refcounted backing FDs, and bounded memory accounting.
namespace core;

const SHM_BYTES_PER_PIXEL: i64 = 4;
const DEFAULT_MAX_SHM_POOL_BYTES: i64 = 128 * 1024 * 1024;
const DEFAULT_MAX_CLIENT_BACKING_BYTES: i64 = 128 * 1024 * 1024;
const DEFAULT_MAX_SERVER_BACKING_BYTES: i64 = 512 * 1024 * 1024;
const DEFAULT_MAX_CLIENT_COPY_BYTES: i64 = 64 * 1024 * 1024;
const DEFAULT_MAX_SERVER_COPY_BYTES: i64 = 256 * 1024 * 1024;
const DEFAULT_MAX_CLIENT_BACKINGS: i32 = 64;
const DEFAULT_MAX_SERVER_BACKINGS: i32 = 256;
const DEFAULT_MAX_SHM_IMAGES: i64 = 256;

// Configurable per-client and server-wide byte and object caps for wl_shm resources and copies.
struct ShmLimits {
  max_pool_bytes: i64 = DEFAULT_MAX_SHM_POOL_BYTES,
  max_client_backing_bytes: i64 = DEFAULT_MAX_CLIENT_BACKING_BYTES,
  max_server_backing_bytes: i64 = DEFAULT_MAX_SERVER_BACKING_BYTES,
  max_client_copy_bytes: i64 = DEFAULT_MAX_CLIENT_COPY_BYTES,
  max_server_copy_bytes: i64 = DEFAULT_MAX_SERVER_COPY_BYTES,
  max_client_backings: i32 = DEFAULT_MAX_CLIENT_BACKINGS,
  max_server_backings: i32 = DEFAULT_MAX_SERVER_BACKINGS,
  max_images: i64 = DEFAULT_MAX_SHM_IMAGES,
}

// Bounded per-client and server-wide SHM capacity, copy byte, and live FD accounting.
struct ShmAccounting {
  limits: ShmLimits = ShmLimits {},
  client_gen: u32[64] = [0; 64],
  client_backings: i32[64] = [0; 64],
  client_backing_bytes: i64[64] = [0; 64],
  client_copy_bytes: i64[64] = [0; 64],
  total_backing_bytes: i64 = 0,
  total_copy_bytes: i64 = 0,
  total_copied_bytes: u64 = 0,
  live_fds: i64 = 0,
  last_fstat_ns: i64 = 0,
  last_alloc_ns: i64 = 0,
  last_pread_ns: i64 = 0,
}

// Refcounted SHM backing descriptor shared by a wl_shm_pool and every wl_buffer created from it.
struct ShmBacking {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  client_gen: u32 = 0,
  fd: i32 = -1,
  size: i64 = 0,
  ref_count: i32 = 0,
  is_shmem: bool = false,
  shrink_sealed: bool = false,
  map_addr: u64 = 0,
  map_len: i64 = 0,
  commits: u32 = 0,
}

const DIRECT_SLOT_COUNT: i64 = 2;
const DIRECT_MAX_BYTES: i64 = 64 * 1024 * 1024;

// Single renderer-owned WC staging slot shared with core on the main thread (no Vulkan imports).
struct DirectSlot {
  addr: u64 = 0,
  capacity: i64 = 0,
  in_flight: bool = false,
  live_refs: i32 = 0,
  opaque: bool = false,
  surface: Handle = Handle {},
  revision: u64 = 0,
  width: i32 = 0,
  height: i32 = 0,
  format: ShmFormat = ShmFormat.Xrgb8888,
}

// Main-thread pool of renderer-owned staging slots for zero-handoff resident shmem ingestion.
struct DirectSlotPool {
  enabled: bool = false,
  selected: Handle = Handle {},
  slots: DirectSlot[DIRECT_SLOT_COUNT] = [DirectSlot {}; DIRECT_SLOT_COUNT],
  direct_copies: u64 = 0,
  direct_repairs: u64 = 0,
  repair_bytes: u64 = 0,
}

// Core wl_shm_pool protocol resource referencing a live ShmBacking.
struct ShmPool {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  backing: Handle = Handle {},
}

// Core wl_buffer protocol resource retaining a reference to its ShmBacking and validated layout.
struct ShmBuffer {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  backing: Handle = Handle {},
  offset: i32 = 0,
  width: i32 = 0,
  height: i32 = 0,
  stride: i32 = 0,
  format: ShmFormat = ShmFormat.Xrgb8888,
}

// Synchronizes per-client SHM accounting when a client slot is bound to a new connection generation.
//
// **Parameters**
//
// - `state` — Core state owning SHM accounting.
// - `client_slot` — Client slot index.
// - `client_gen` — Live client connection generation counter.
fn sync_shm_client(state: State&, client_slot: i32, client_gen: u32) {
  guard client_slot >= 0 && client_slot < wire::MAX_CLIENTS && client_gen != 0;

  if state.shm.client_gen[client_slot] != client_gen {
    state.shm.client_gen[client_slot] = client_gen;
    state.shm.client_backings[client_slot] = 0;
    state.shm.client_backing_bytes[client_slot] = 0;
    state.shm.client_copy_bytes[client_slot] = 0;
  }
}

// Clears per-client SHM accounting after all pools and buffers for `client_slot` have been released.
// Retained compositor-owned images stay counted in `total_copy_bytes` until their last use releases them.
//
// **Parameters**
//
// - `state` — Core state owning SHM accounting.
// - `client_slot` — Disconnecting client slot index.
fn disconnect_shm_client(state: State&, client_slot: i32) {
  guard client_slot >= 0 && client_slot < wire::MAX_CLIENTS;

  state.shm.client_gen[client_slot] = 0;
  state.shm.client_backings[client_slot] = 0;
  state.shm.client_backing_bytes[client_slot] = 0;
  state.shm.client_copy_bytes[client_slot] = 0;
}

// Parses a client-supplied Wayland `wl_shm.format` enum value into a supported `ShmFormat`.
//
// **Parameters**
//
// - `raw` — Wire `wl_shm.format` value.
//
// **Returns**
//
// `(format, true)` for `ARGB8888` or `XRGB8888`, or `(ShmFormat.Xrgb8888, false)` for unsupported values.
fn parse_shm_format(raw: u32) -> ShmFormat, bool {
  match raw {
    wl::SHM_FORMAT_ARGB8888 => { return ShmFormat.Argb8888, true; },
    wl::SHM_FORMAT_XRGB8888 => { return ShmFormat.Xrgb8888, true; },
    _ => { return ShmFormat.Xrgb8888, false; },
  }
}

// Verifies that `fd` is a readable regular file whose current byte size is at least `min_size`.
//
// **Parameters**
//
// - `fd` — Candidate backing file descriptor.
// - `min_size` — Required minimum file size in bytes.
//
// **Returns**
//
// `true` if `fd` is readable, regular, and at least `min_size` bytes long.
// `false` otherwise.
fn validate_shm_fd(fd: i32, min_size: i64) -> bool {
  guard fd >= 0 && min_size > 0 else { return false; }
  guard linux::is_fd_readable(fd) else { return false; }

  var status = linux::FileStatus {};
  guard linux::fstat(fd, status) == 0 else { return false; }

  return (status.mode & linux::FILE_TYPE) == linux::REGULAR_FILE && status.size >= min_size;
}

// Validates SHM buffer layout fields in widened `i64` arithmetic against `pool_size`.
//
// **Parameters**
//
// - `offset` — Byte offset from the start of the backing pool.
// - `width` — Buffer width in pixels.
// - `height` — Buffer height in pixels.
// - `stride` — Bytes from the start of one row to the start of the next.
// - `pool_size` — Declared byte capacity of the backing pool.
//
// **Returns**
//
// `(end_offset, true)` if the layout is positive, non-overlapping, and within `pool_size`.
// `(0, false)` if any dimension, stride, offset, or extent is out of range.
fn validate_shm_layout(offset: i32, width: i32, height: i32, stride: i32, pool_size: i64) -> i64, bool {
  guard offset >= 0 && width > 0 && height > 0 else { return 0, false; }

  let row_bytes: i64 = width * SHM_BYTES_PER_PIXEL;
  guard stride >= row_bytes else { return 0, false; }

  let span = (stride as i64) * height;
  let end_offset = offset + span;
  guard end_offset <= pool_size else { return 0, false; }

  return end_offset, true;
}

// Checks whether reserving `delta_bytes` and `add_backing` stays within per-client and server SHM caps.
//
// **Parameters**
//
// - `state` — Core state owning SHM limits and live accounting.
// - `client_slot` — Requesting client slot index.
// - `delta_bytes` — Additional backing bytes requested (`>= 0`).
// - `add_backing` — Additional backing FD count (`0` for resize, `1` for create_pool).
//
// **Returns**
//
// `true` if all per-client and server-wide backing limits allow the reservation.
// `false` if any limit would be exceeded.
fn can_reserve_backing(state: State&, client_slot: i32, delta_bytes: i64, add_backing: i32) -> bool {
  guard client_slot >= 0 && client_slot < wire::MAX_CLIENTS && delta_bytes >= 0 else { return false; }

  let lim = state.shm.limits;
  guard state.shm.client_backings[client_slot] + add_backing <= lim.max_client_backings else { return false; }
  guard state.live_shm_backings + add_backing <= lim.max_server_backings else { return false; }
  guard delta_bytes <= lim.max_client_backing_bytes - state.shm.client_backing_bytes[client_slot] else {
    return false;
  }

  return delta_bytes <= lim.max_server_backing_bytes - state.shm.total_backing_bytes;
}

// Decrements the reference count on a `ShmBacking` and closes its FD and accounting when the last user ends.
//
// **Parameters**
//
// - `state` — Core state owning SHM backings and accounting.
// - `handle` — Generation-checked `ShmBacking` handle.
fn release_shm_backing(state: State&, handle: Handle) {
  let backing = live_slot(state.shm_backings, handle);
  guard backing;

  if backing.ref_count > 1 {
    backing.ref_count -= 1;
    return;
  }

  let fd = backing.fd;
  let size = backing.size;
  let map_addr = backing.map_addr;
  let map_len = backing.map_len;
  let slot = backing.client_slot;
  let gen = backing.client_gen;
  backing.fd = -1;
  backing.size = 0;
  backing.map_addr = 0;
  backing.map_len = 0;
  backing.commits = 0;
  backing.ref_count = 0;

  if map_addr != 0 && map_len > 0 {
    let _ = linux::munmap_anon(map_addr, map_len as u64);
  }

  if fd >= 0 {
    linux::close_fd(fd);
    state.shm.live_fds -= 1;
  }

  state.shm.total_backing_bytes -= size;
  if slot >= 0 && slot < wire::MAX_CLIENTS && state.shm.client_gen[slot] == gen {
    state.shm.client_backings[slot] -= 1;
    state.shm.client_backing_bytes[slot] -= size;
  }

  release_slot(state.shm_backings, state.free_shm_backings, state.live_shm_backings, handle);
}

// Releases a `ShmPool` slot and drops its reference to its underlying `ShmBacking`.
//
// **Parameters**
//
// - `state` — Core state owning SHM pools and backings.
// - `handle` — Generation-checked `ShmPool` handle.
//
// **Returns**
//
// `true` if the live pool slot was released.
// `false` if `handle` was stale.
fn release_shm_pool(state: State&, handle: Handle) -> bool {
  let pool = live_slot(state.shm_pools, handle);
  guard pool else { return false; }

  let backing = pool.backing;
  pool.backing = Handle {};

  release_slot(state.shm_pools, state.free_shm_pools, state.live_shm_pools, handle);
  release_shm_backing(state, backing);

  return true;
}

// Releases a `ShmBuffer` slot and drops its reference to its underlying `ShmBacking`.
//
// **Parameters**
//
// - `state` — Core state owning SHM buffers and backings.
// - `handle` — Generation-checked `ShmBuffer` handle.
//
// **Returns**
//
// `true` if the live buffer slot was released.
// `false` if `handle` was stale.
fn release_shm_buffer(state: State&, handle: Handle) -> bool {
  let buffer = live_slot(state.shm_buffers, handle);
  guard buffer else { return false; }

  let backing = buffer.backing;
  buffer.backing = Handle {};

  release_slot(state.shm_buffers, state.free_shm_buffers, state.live_shm_buffers, handle);
  release_shm_backing(state, backing);

  return true;
}
