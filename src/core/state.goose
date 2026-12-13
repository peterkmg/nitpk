// Owning protocol entity pools, generation-checked handles, and request call metadata.
namespace core;

const MAX_PENDING_FRAME_CBS: i64 = 16;
const MAX_SURFACE_FRAME_BATCHES: i64 = 16;
const MAX_FRAME_BATCHES: i64 = 256;
const MAX_PENDING_SERIALS: i64 = 64;

// Generation-checked handle referencing an entity slot in a core::State pool.
struct Handle {
  slot: i32 = -1,
  gen: u32 = 0,
}

// Signed integer width/height pair used for size hints and dimensions.
struct Size {
  width: i32 = 0,
  height: i32 = 0,
}

// Signed integer rectangle used for window geometry and popup anchor rects.
struct Rect {
  x: i32 = 0,
  y: i32 = 0,
  width: i32 = 0,
  height: i32 = 0,
}

// Outcome of interface-level request decoding and dispatch, handled centrally by `dispatch_message`.
enum DispatchResult {
  Ok,
  BadArgs,
  BadOpcode,
}

// Expected wire object variant for `resolve_object`.
enum ObjectKind {
  Surface,
  Region,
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

// Core wl_surface entity storing role linkage, visibility, pending callbacks, and committed batches.
struct Surface {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  xdg_surface: Handle = Handle {},
  role: SurfaceRole = SurfaceRole.None,
  visible: bool = true,
  first_batch: Handle = Handle {},
  last_batch: Handle = Handle {},
  batch_count: i64 = 0,
  pending_frame_cbs: u32[..16] = [],
}

// Core wl_region entity slot.
struct Region {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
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

// Core xdg_surface entity storing role handles, configure serial queue, and window geometry.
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
  pending_serials: u32[..64] = [],
  pending_head: i64 = 0,
  acked_serial: u32 = 0,
  has_acked: bool = false,
  geometry: Rect = Rect {},
  has_geometry: bool = false,
}

// Core xdg_toplevel entity storing parent linkage, size hints, and requested window states.
struct XdgToplevel {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  xdg_surface: Handle = Handle {},
  parent: Handle = Handle {},
  min_w: i32 = 0,
  min_h: i32 = 0,
  max_w: i32 = 0,
  max_h: i32 = 0,
  maximized: bool = false,
  fullscreen: bool = false,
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
  next_serial_val: u32 = 1,
  surfaces: Surface[>..] = [],
  free_surfaces: i64[>..<] = [],
  live_surfaces: i64 = 0,
  regions: Region[>..] = [],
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

// Reports whether a handle is non-null (has a non-negative slot and non-zero generation).
//
// **Parameters**
//
// - `h` — Generation-checked entity handle to test.
//
// **Returns**
//
// `true` if `h` is non-null, `false` for a default or cleared `Handle`.
fn is_valid(h: Handle) -> bool { h.slot >= 0 && h.gen != 0 }

// Reports whether two handles identify the same non-null slot and generation.
//
// **Parameters**
//
// - `a` — First handle to compare.
// - `b` — Second handle to compare.
//
// **Returns**
//
// `true` if both handles are non-null and match in slot and generation.
fn same_handle(a: Handle, b: Handle) -> bool { a.slot == b.slot && a.gen == b.gen && a.slot >= 0 }

// Advances a pool slot generation counter, wrapping from `0xFFFFFFFF` to `1` so `0` stays reserved.
//
// **Parameters**
//
// - `g` — Previous generation counter stored in the recycled slot.
//
// **Returns**
//
// Next non-zero generation counter.
fn next_gen(g: u32) -> u32 {
  if g == 0xFFFFFFFF { 1 } else { g + 1 }
}

// Allocates the next non-zero Wayland event serial, wrapping from `0xFFFFFFFF` back to `1`.
//
// **Parameters**
//
// - `s` — Core state owning the global serial counter.
//
// **Returns**
//
// Monotonically increasing non-zero serial number.
fn next_serial(s: State&) -> u32 {
  let val = s.next_serial_val;
  s.next_serial_val = if val == 0xFFFFFFFF { 1 } else { val + 1 };

  return val;
}

// Returns the sum of all active core protocol entities across every pool.
//
// **Parameters**
//
// - `s` — Core state whose live entity counters are summed.
//
// **Returns**
//
// Total live core object count.
fn live_core_object_count(s: State&) -> i64 {
  s.live_surfaces
    + s.live_regions
    + s.live_wm_bases
    + s.live_positioners
    + s.live_xdg_surfaces
    + s.live_toplevels
    + s.live_popups
    + s.live_frame_batches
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
fn peek_next_handle<T>(items: T[>..]&, free: i64[>..<]&) -> Handle {
  if free.len == 0 {
    return Handle {
      slot: items.len as i32,
      gen: 1
    };
  }

  let slot = free[free.len - 1] as i32;

  return Handle {
    slot: slot,
    gen: next_gen(items[slot].gen)
  };
}

// Commits a new entity into the slot previously peeked by `peek_next_handle` and increments `live`.
//
// **Parameters**
//
// - `items` — Entity pool backing array.
// - `free` — Free-list of recycled slot indices for `items`.
// - `live` — Live entity count incremented after insertion.
// - `value` — Initialized entity record to store in the slot.
fn commit_slot<T>(items: T[>..]&, free: i64[>..<]&, live: i64&, value: T) {
  if free.len > 0 {
    let idx = free.pop();
    items[idx] = value;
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
// - `h` — Generation-checked handle to validate.
//
// **Returns**
//
// `true` if `h.slot` is in bounds, active, and matches `h.gen`.
fn has_slot<T>(items: T[>..]&, h: Handle) -> bool {
  h.slot >= 0 && h.slot < items.len && items[h.slot].active && items[h.slot].gen == h.gen
}

// Deactivates a generation-checked entity slot, decrements its live counter, and recycles it.
// No-ops safely if the slot is out of bounds, already inactive, or has a mismatched generation.
//
// **Parameters**
//
// - `items` — Entity pool backing array.
// - `free` — Pool free-list receiving the recycled slot index.
// - `live` — Live entity count for this pool.
// - `h` — Generation-checked handle to release.
fn release_handle_slot<T>(items: T[>..]&, free: i64[>..<]&, live: i64&, h: Handle) {
  // if slot is invalid, inactive, or generation mismatched, ignore release
  guard has_slot(items, h);

  items[h.slot].active = false;
  live -= 1;

  free.push(h.slot);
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
      Surface s => {
        let h = make_handle(s.slot, s.gen);
        return h, has_slot(state.surfaces, h);
      },
      _ => { return Handle {}, false; },
    },
    Region => match entry.obj {
      Region reg => {
        let h = make_handle(reg.slot, reg.gen);
        return h, has_slot(state.regions, h);
      },
      _ => { return Handle {}, false; },
    },
    XdgPositioner => match entry.obj {
      XdgPositioner p => {
        let h = make_handle(p.slot, p.gen);
        return h, has_slot(state.positioners, h);
      },
      _ => { return Handle {}, false; },
    },
    XdgSurface => match entry.obj {
      XdgSurface xs => {
        let h = make_handle(xs.slot, xs.gen);
        return h, has_slot(state.xdg_surfaces, h);
      },
      _ => { return Handle {}, false; },
    },
    XdgToplevel => match entry.obj {
      XdgToplevel top => {
        let h = make_handle(top.slot, top.gen);
        return h, has_slot(state.toplevels, h);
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

// Posts a fatal `wl_display.invalid_method` error for a malformed request argument payload.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and staging buffer.
// - `tx` — Shared transmit byte pool.
// - `call` — Incoming request metadata identifying the offending client and object ID.
fn bad_args(srv: wire::Server&, tx: slice_pool<u8>&, call: Call) {
  post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_METHOD, "malformed request payload");
}

// Posts a fatal `wl_display.invalid_method` error for an unsupported opcode on `call.obj_id`.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and staging buffer.
// - `tx` — Shared transmit byte pool.
// - `call` — Incoming request metadata identifying the offending client and object ID.
fn bad_opcode(srv: wire::Server&, tx: slice_pool<u8>&, call: Call) {
  post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_METHOD, "unknown opcode for interface");
}
