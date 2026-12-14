// Owning protocol entity pools, generation-checked handles, and request call metadata.
namespace core;

import slice_pool;

import .geometry;

const MAX_PENDING_FRAME_CBS: i64 = 16;
const MAX_SURFACE_FRAME_BATCHES: i64 = 16;
const MAX_FRAME_BATCHES: i64 = 256;
const MAX_PENDING_CONFIGURES: i64 = 64;

// Generation-checked handle referencing an entity slot in a core::State pool.
struct Handle {
  slot: i32 = -1,
  gen: u32 = 0,
}

// Outcome of interface-level request decoding and dispatch, handled centrally by `dispatch_request`.
enum DispatchResult {
  Ok,
  NeedFds,
  BadArgs,
  BadOpcode,
}

// Expected wire object variant for `resolve_object`.
enum ObjectKind {
  Surface,
  Region,
  ShmPool,
  Buffer,
  XdgPositioner,
  XdgSurface,
  XdgToplevel,
}

// Permanent role kind assigned to a wl_surface (Wayland forbids switching roles).
enum SurfaceRole {
  None,
  XdgToplevel,
  XdgPopup,
}

// Outcome of attempting to deliver or retire a committed frame callback batch.
enum FrameDelivery {
  Delivered,
  Held,
  Stale,
  AlreadyRetired,
}

// Committed `wl_surface.frame` callback batch owned independently of pending surface requests.
struct CommittedFrameBatch {
  active: bool = false,
  gen: u32 = 0,
  client: Handle = Handle {},
  surface: Handle = Handle {},
  prev: Handle = Handle {},
  next: Handle = Handle {},
  detached: bool = false,
  ready: bool = false,
  callbacks: u32[..16] = [],
}

// Independently owned surface-local values. Default input covers the entire surface.
struct SurfaceRegions {
  input: RegionValue = RegionValue {},
  opaque: RegionValue = RegionValue {},
  damage: RegionValue = RegionValue {},
  default_input: bool = true,
}

// Core wl_surface entity storing role linkage, visibility, pending callbacks, and committed batches.
struct Surface {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  xdg_surface: Handle = Handle {},
  role: SurfaceRole = SurfaceRole.None,
  commit_seq: u64 = 0,
  attachment: Attachment = Attachment {},
  image: Handle = Handle {},
  // version 1 displacement for this revision only
  offset_x: i32 = 0,
  offset_y: i32 = 0,
  pending: SurfaceRegions = SurfaceRegions {},
  current: SurfaceRegions = SurfaceRegions {},
  input_changed: bool = false,
  opaque_changed: bool = false,
  visible: bool = true,
  first_batch: Handle = Handle {},
  last_batch: Handle = Handle {},
  batch_count: i64 = 0,
  pending_frame_cbs: u32[..16] = [],
}

// Core wl_region entity slot.
struct RegionResource {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  value: RegionValue = RegionValue {},
}

// Core xdg_wm_base entity tracking live child xdg_surface count for defunct_surfaces checks.
struct XdgWmBase {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  live_surfaces: i32 = 0,
}

// Core xdg_positioner entity storing popup size, anchor rect, gravity, and offset rules.
struct XdgPositioner {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  width: i32 = 0,
  height: i32 = 0,
  anchor_rect: Rect = Rect {},
  anchor: u32 = 0,
  gravity: u32 = 0,
  constraint_adjustment: u32 = 0,
  offset_x: i32 = 0,
  offset_y: i32 = 0,
  has_size: bool = false,
  has_anchor_rect: bool = false,
}

// Core xdg_surface entity storing role handles, configure queue, and window geometry.
struct XdgSurface {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  wm_base: Handle = Handle {},
  surface: Handle = Handle {},
  toplevel: Handle = Handle {},
  popup: Handle = Handle {},
  initial_commit_done: bool = false,
  configure_deferred: bool = false,
  pending_configures: XdgConfigure[..64] = [],
  configure_head: i64 = 0,
  acked_configure: XdgConfigure = XdgConfigure {},
  current_configure: XdgConfigure = XdgConfigure {},
  geometry_changed: bool = false,
  pending_geometry: Rect = Rect {},
  current_geometry: Rect = Rect {},
}

// Core xdg_toplevel entity storing parent linkage, size hints, and requested window states.
struct XdgToplevel {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  xdg_surface: Handle = Handle {},
  parent: Handle = Handle {},
  pending_limits: SizeLimits = SizeLimits {},
  current_limits: SizeLimits = SizeLimits {},
  requested_maximized: bool = false,
  requested_fullscreen: bool = false,
}

// Core xdg_popup entity storing parent surface linkage and computed popup geometry.
struct XdgPopup {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  xdg_surface: Handle = Handle {},
  parent: Handle = Handle {},
  rect: Rect = Rect {},
}

// Root owner for all Wayland and xdg-shell protocol entity pools and free-lists.
root struct State {
  next_serial: u32 = 1,
  surfaces: Surface[>..] = [],
  free_surfaces: i64[>..<] = [],
  live_surfaces: i64 = 0,
  regions: RegionResource[>..] = [],
  free_regions: i64[>..<] = [],
  live_regions: i64 = 0,
  wm_bases: XdgWmBase[>..] = [],
  free_wm_bases: i64[>..<] = [],
  live_wm_bases: i64 = 0,
  positioners: XdgPositioner[>..] = [],
  free_positioners: i64[>..<] = [],
  live_positioners: i64 = 0,
  xdg_surfaces: XdgSurface[>..] = [],
  free_xdg_surfaces: i64[>..<] = [],
  live_xdg_surfaces: i64 = 0,
  toplevels: XdgToplevel[>..] = [],
  free_toplevels: i64[>..<] = [],
  live_toplevels: i64 = 0,
  popups: XdgPopup[>..] = [],
  free_popups: i64[>..<] = [],
  live_popups: i64 = 0,
  frame_batches: CommittedFrameBatch[>..] = [],
  free_frame_batches: i64[>..<] = [],
  live_frame_batches: i64 = 0,
  max_frame_batches: i64 = 0,
  frame_queue: Handle[>..] = [],
  // bound once for the lifetime of an SHM-capable server
  pixels: slice_pool<u8>&? = null,
  shm: ShmAccounting = ShmAccounting {},
  shm_backings: ShmBacking[>..] = [],
  free_shm_backings: i64[>..<] = [],
  live_shm_backings: i64 = 0,
  shm_pools: ShmPool[>..] = [],
  free_shm_pools: i64[>..<] = [],
  live_shm_pools: i64 = 0,
  shm_buffers: ShmBuffer[>..] = [],
  free_shm_buffers: i64[>..<] = [],
  live_shm_buffers: i64 = 0,
  shm_images: ShmImage[>..] = [],
  free_shm_images: i64[>..<] = [],
  live_shm_images: i64 = 0,
}

// Pure-value metadata identifying the client, wire object, opcode, version, and entity handle
// of an incoming Wayland request.
struct Call {
  client_slot: i32,
  obj_id: u32 = 0,
  opcode: u16 = 0,
  version: u32 = 0,
  handle: Handle = Handle {},
}

// Constructs a generation-checked handle from a pool slot index and generation counter.
//
// **Parameters**
//
// - `slot` — Zero-based entity pool slot index.
// - `gen` — Non-zero slot generation counter.
//
// **Returns**
//
// `Handle` containing `(slot, gen)`.
fn make_handle(slot: i32, gen: u32) -> Handle {
  Handle {
    slot: slot,
    gen: gen
  }
}

// Checks for a non-null handle. Use `is_live` to validate it against its pool.
//
// **Parameters**
//
// - `handle` — Generation-checked entity handle to test.
//
// **Returns**
//
// `true` if `handle` is non-null, `false` for a default or cleared `Handle`.
fn is_set(handle: Handle) -> bool { handle.slot >= 0 && handle.gen != 0 }

// Reports whether two handles identify the same non-null slot and generation.
//
// **Parameters**
//
// - `left` — First handle to compare.
// - `right` — Second handle to compare.
//
// **Returns**
//
// `true` if both handles are non-null and match in slot and generation.
fn same_handle(left: Handle, right: Handle) -> bool {
  is_set(left) && left.slot == right.slot && left.gen == right.gen
}

// Advances a pool slot generation counter, wrapping from `0xFFFFFFFF` to `1` so `0` stays reserved.
//
// **Parameters**
//
// - `gen` — Previous generation counter stored in the recycled slot.
//
// **Returns**
//
// Next non-zero generation counter.
fn next_gen(gen: u32) -> u32 {
  if gen == 0xFFFFFFFF { 1 } else { gen + 1 }
}

// Allocates the next non-zero Wayland event serial, wrapping from `0xFFFFFFFF` back to `1`.
//
// **Parameters**
//
// - `state` — Core state owning the global serial counter.
//
// **Returns**
//
// Monotonically increasing non-zero serial number.
fn allocate_serial(state: State&) -> u32 {
  let serial = state.next_serial;
  state.next_serial = if serial == 0xFFFFFFFF { 1 } else { serial + 1 };

  return serial;
}

// Returns the sum of all active core protocol entities across every pool.
//
// **Parameters**
//
// - `state` — Core state whose live entity counters are summed.
//
// **Returns**
//
// Total live core object count.
fn object_count(state: State&) -> i64 {
  state.live_surfaces
    + state.live_regions
    + state.live_wm_bases
    + state.live_positioners
    + state.live_xdg_surfaces
    + state.live_toplevels
    + state.live_popups
    + state.live_frame_batches
    + state.live_shm_backings
    + state.live_shm_pools
    + state.live_shm_buffers
    + state.live_shm_images
}

// Peeks the exact `Handle` (`slot`, `gen`) that `commit_slot` will populate next without mutating the pool.
// Callers bind the wire object using this handle first so bind failures need no pool rollback.
//
// **Parameters**
//
// - `items` — Entity pool backing array.
// - `free` — Free-list of recycled slot indices for `items`.
//
// **Returns**
//
// `Handle` for the next slot (`gen = 1` if fresh, or `next_gen` of the top recycled slot).
fn next_handle<T>(items: T[>..]&, free: i64[>..<]&) -> Handle {
  if free.len == 0 {
    return make_handle(items.len as i32, 1);
  }

  let slot = free[free.len - 1] as i32;

  return make_handle(slot, next_gen(items[slot].gen));
}

// Commits a new entity into the slot previously peeked by `next_handle` and increments `live`.
//
// **Parameters**
//
// - `items` — Entity pool backing array.
// - `free` — Free-list of recycled slot indices for `items`.
// - `live` — Live entity count incremented after insertion.
// - `value` — Initialized entity record to store in the slot.
fn commit_slot<T>(items: T[>..]&, free: i64[>..<]&, live: i64&, value: T) {
  if free.len > 0 {
    let slot = free.pop();
    items[slot] = value;
  } else {
    items.push(value);
  }

  live += 1;
}

// Checks whether a generation-checked handle points to an active entry in `items`.
//
// **Parameters**
//
// - `items` — Entity pool backing array.
// - `handle` — Generation-checked handle to validate.
//
// **Returns**
//
// `true` for a non-null handle matching an active slot and its generation.
// `false` for a missing, stale or out-of-range handle.
fn is_live<T>(items: T[>..]&, handle: Handle) -> bool {
  is_set(handle) && handle.slot < items.len && items[handle.slot].active && items[handle.slot].gen == handle.gen
}

// Deactivates a generation-checked entity slot, decrements its live counter, and recycles it.
// No-ops safely if the slot is out of bounds, already inactive, or has a mismatched generation.
//
// **Parameters**
//
// - `items` — Entity pool backing array.
// - `free` — Pool free-list receiving the recycled slot index.
// - `live` — Live entity count for this pool.
// - `handle` — Generation-checked handle to release.
fn release_slot<T>(items: T[>..]&, free: i64[>..<]&, live: i64&, handle: Handle) {
  // if slot is invalid, inactive, or generation mismatched, ignore release
  guard is_live(items, handle);

  items[handle.slot].active = false;
  live -= 1;

  free.push(handle.slot);
}

// Resolves a client wire object ID against `expected` and verifies its core entity slot is live.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `state` — Core state owning protocol entity pools.
// - `client_slot` — Owning client slot index.
// - `obj_id` — Client-supplied Wayland object ID to look up.
// - `expected` — Required wire object variant.
//
// **Returns**
//
// Validated entity handle and `true`, or `(Handle {}, false)` if missing, wrong type, or defunct.
fn resolve_object(
  srv: wire::Server&,
  state: State&,
  client_slot: i32,
  obj_id: u32,
  expected: ObjectKind,
) -> Handle, bool {
  let entry = wire::lookup_object(srv, client_slot, obj_id);

  // if object id is unbound, return invalid handle and false
  guard entry else { return Handle {}, false; }

  match expected {
    Surface => match entry.obj {
      Surface surface => {
        let handle = make_handle(surface.slot, surface.gen);
        return handle, is_live(state.surfaces, handle);
      },
      _ => { return Handle {}, false; },
    },
    Region => match entry.obj {
      Region region => {
        let handle = make_handle(region.slot, region.gen);
        return handle, is_live(state.regions, handle);
      },
      _ => { return Handle {}, false; },
    },
    ShmPool => match entry.obj {
      ShmPool pool => {
        let handle = make_handle(pool.slot, pool.gen);
        return handle, is_live(state.shm_pools, handle);
      },
      _ => { return Handle {}, false; },
    },
    Buffer => match entry.obj {
      Buffer buffer => {
        let handle = make_handle(buffer.slot, buffer.gen);
        return handle, is_live(state.shm_buffers, handle);
      },
      _ => { return Handle {}, false; },
    },
    XdgPositioner => match entry.obj {
      XdgPositioner positioner => {
        let handle = make_handle(positioner.slot, positioner.gen);
        return handle, is_live(state.positioners, handle);
      },
      _ => { return Handle {}, false; },
    },
    XdgSurface => match entry.obj {
      XdgSurface xdg_surface => {
        let handle = make_handle(xdg_surface.slot, xdg_surface.gen);
        return handle, is_live(state.xdg_surfaces, handle);
      },
      _ => { return Handle {}, false; },
    },
    XdgToplevel => match entry.obj {
      XdgToplevel toplevel => {
        let handle = make_handle(toplevel.slot, toplevel.gen);
        return handle, is_live(state.toplevels, handle);
      },
      _ => { return Handle {}, false; },
    },
  }
}

// Posts a fatal `wl_display.error` targeting `call.obj_id`.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and staging buffer.
// - `tx` — Shared transmit byte pool.
// - `call` — Incoming request metadata supplying `client_slot` and `obj_id`.
// - `code` — Interface-specific protocol error code.
// - `msg` — Human-readable UTF-8 error description.
fn post_error(srv: wire::Server&, tx: slice_pool<u8>&, call: Call, code: u32, msg: const u8[:]) {
  wire::post_error(srv, tx, call.client_slot, call.obj_id, code, msg);
}
