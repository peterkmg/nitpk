// Validated wl_shm types, limits, refcounted backing FDs, and bounded memory accounting.
namespace wayland;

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
  client_gen: u32[server::MAX_CLIENTS] = default<u32[server::MAX_CLIENTS]>(),
  client_backings: i32[server::MAX_CLIENTS] = default<i32[server::MAX_CLIENTS]>(),
  client_backing_bytes: i64[server::MAX_CLIENTS] = default<i64[server::MAX_CLIENTS]>(),
  client_copy_bytes: i64[server::MAX_CLIENTS] = default<i64[server::MAX_CLIENTS]>(),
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
  next_free: i32 = -1,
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
const PIPE_MAX_BANDS: i64 = 8;

// Optional renderer-installed hook for pipelined band DMA submission during full-frame SHM copy.
struct PipeUpload {
  enabled: bool = false,
  active: bool = false,
  aborted: bool = false,
  drain_failed: bool = false,
  surface: ds::Handle = ds::Handle {},
  bands: i32 = 0,
  width: i32 = 0,
  height: i32 = 0,
  format: ShmFormat = ShmFormat.Argb8888,
  slot_idx: i32 = -1,
  submitted: i32 = 0,
  queue_token: u64 = 0,
  submit_fn: u64 = 0,
  wait_fn: u64 = 0,
  cmds: u64[16] = default<u64[16]>(),
}

// Single renderer-owned WC staging slot shared with core on the main thread (no Vulkan imports).
struct DirectSlot {
  addr: u64 = 0,
  capacity: i64 = 0,
  in_flight: bool = false,
  live_refs: i32 = 0,
  opaque: bool = false,
  surface: ds::Handle = ds::Handle {},
  revision: u64 = 0,
  width: i32 = 0,
  height: i32 = 0,
  format: ShmFormat = ShmFormat.Xrgb8888,
}

// Main-thread pool of renderer-owned staging slots for zero-handoff resident shmem ingestion.
struct DirectSlotPool {
  enabled: bool = false,
  slots: DirectSlot[DIRECT_SLOT_COUNT] = default<DirectSlot[DIRECT_SLOT_COUNT]>(),
  pipe: PipeUpload = PipeUpload {},
  direct_copies: u64 = 0,
  direct_repairs: u64 = 0,
  repair_bytes: u64 = 0,
}

// Core wl_shm_pool protocol resource referencing a live ShmBacking.
struct ShmPool {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  backing: ds::Handle = ds::Handle {},
}

// Core wl_buffer protocol resource retaining a reference to its ShmBacking and validated layout.
struct ShmBuffer {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  backing: ds::Handle = ds::Handle {},
  offset: i32 = 0,
  width: i32 = 0,
  height: i32 = 0,
  stride: i32 = 0,
  format: ShmFormat = ShmFormat.Xrgb8888,
}

// Enables SHM buffer imports and binds `pixels` as the compositor-owned pixel backing pool.
// One-time setup: returns `false` if SHM is already bound, pools/images are live, or workers are running.
fn enable_shm(srv: server::Server&, state: State&, pixels: slice_pool<u8>&) -> bool {
  guard !state.pixels && state.shm_images.live == 0 && state.shm_pools.live == 0 && !state.shm_workers.started else {
    return false;
  }
  state.pixels .= pixels;
  srv.allow_client_fds = true;
  return true;
}

// Resets per-client SHM accounting counters and binds them to `client_gen` (`0` on disconnect).
fn reset_shm_client(state: State&, client_slot: i32, client_gen: u32) {
  state.shm.client_gen[client_slot] = client_gen;
  state.shm.client_backings[client_slot] = 0;
  state.shm.client_backing_bytes[client_slot] = 0;
  state.shm.client_copy_bytes[client_slot] = 0;
}

// Synchronizes per-client SHM accounting when a client slot is bound to a new connection generation.
//
// **Parameters**
//
// - `state` — Core state owning SHM accounting.
// - `client_slot` — Client slot index.
// - `client_gen` — Live client connection generation counter.
fn sync_shm_client(state: State&, client_slot: i32, client_gen: u32) {
  guard client_slot >= 0 && client_slot < server::MAX_CLIENTS && client_gen != 0;

  if state.shm.client_gen[client_slot] != client_gen {
    state.reset_shm_client(client_slot, client_gen);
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
  guard client_slot >= 0 && client_slot < server::MAX_CLIENTS;

  state.reset_shm_client(client_slot, 0);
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
  guard platform::is_fd_readable(fd) else { return false; }

  var status = platform::FileStatus {};
  guard platform::stat_fd(fd, status) else { return false; }

  return platform::is_regular_file(status) && status.size >= min_size;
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
  guard client_slot >= 0 && client_slot < server::MAX_CLIENTS && delta_bytes >= 0 else { return false; }

  let lim = state.shm.limits;
  guard state.shm.client_backings[client_slot] + add_backing <= lim.max_client_backings else { return false; }
  guard state.shm_backings.live + add_backing <= lim.max_server_backings else { return false; }
  guard delta_bytes <= lim.max_client_backing_bytes - state.shm.client_backing_bytes[client_slot] else {
    return false;
  }

  return delta_bytes <= lim.max_server_backing_bytes - state.shm.total_backing_bytes;
}

// Releases any cached read-only `MAP_SHARED` mapping held by `backing`.
fn unmap_shm_backing(backing: ShmBacking&) {
  if backing.map_addr != 0 && backing.map_len > 0 {
    let _ = platform::munmap_anon(backing.map_addr, backing.map_len as u64);
    backing.map_addr = 0;
    backing.map_len = 0;
  }
}

// Decrements the reference count on a `ShmBacking` and closes its FD and accounting when the last user ends.
//
// **Parameters**
//
// - `state` — Core state owning SHM backings and accounting.
// - `handle` — Generation-checked `ShmBacking` handle.
fn release_shm_backing(state: State&, handle: ds::Handle) {
  let backing = state.shm_backings.live_slot(handle);
  guard backing;

  if backing.ref_count > 1 {
    backing.ref_count -= 1;
    return;
  }

  let fd = backing.fd;
  let size = backing.size;
  let slot = backing.client_slot;
  let gen = backing.client_gen;

  backing.unmap_shm_backing();
  backing.fd = -1;
  backing.size = 0;
  backing.commits = 0;
  backing.ref_count = 0;

  if fd >= 0 {
    platform::close_fd(fd);
    state.shm.live_fds -= 1;
  }

  state.shm.total_backing_bytes -= size;

  if slot >= 0 && slot < server::MAX_CLIENTS && state.shm.client_gen[slot] == gen {
    state.shm.client_backings[slot] -= 1;
    state.shm.client_backing_bytes[slot] -= size;
  }

  state.shm_backings.release_slot(handle);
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
fn release_shm_pool(state: State&, handle: ds::Handle) -> bool {
  let pool = state.shm_pools.live_slot(handle);
  guard pool else { return false; }

  let backing = pool.backing;
  pool.backing = ds::Handle {};

  state.shm_pools.release_slot(handle);
  state.release_shm_backing(backing);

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
fn release_shm_buffer(state: State&, handle: ds::Handle) -> bool {
  let buffer = state.shm_buffers.live_slot(handle);
  guard buffer else { return false; }

  let backing = buffer.backing;
  buffer.backing = ds::Handle {};

  state.shm_buffers.release_slot(handle);
  state.release_shm_backing(backing);

  return true;
}
