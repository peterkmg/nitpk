// Owning protocol entity pools, request call metadata, and wire object resolution.
namespace core;

import slice_pool;

import .handle;
import src.geom.geom;

const MAX_PENDING_FRAME_CBS: i64 = 16;
const MAX_SURFACE_FRAME_BATCHES: i64 = 16;
const MAX_FRAME_BATCHES: i64 = 256;
const MAX_PENDING_CONFIGURES: i64 = 64;

// Outcome of interface-level request decoding and dispatch, handled centrally by `dispatch_request`.
enum DispatchResult {
  Ok,
  NeedFds,
  BadArgs,
  BadOpcode,
}

// Expected wire object variant for `resolve_object`.
enum ObjectKind {
  Registry,
  Surface,
  Region,
  ShmPool,
  Buffer,
  DataDevice,
  DataSource,
  XdgPositioner,
  XdgSurface,
  XdgToplevel,
}

// Dynamic global kind retained in tombstones until every live registry acknowledges removal.
enum GlobalKind {
  Output,
}

// Tombstoned dynamic global awaiting `wl_fixes.ack_global_remove` from live registries.
struct RemovedGlobal {
  active: bool = false,
  gen: u32 = 0,
  name: u32 = 0,
  kind: GlobalKind = GlobalKind.Output,
  max_version: u32 = 0,
  pending_registries: i32 = 0,
}

// Per-registry link to a tombstoned global awaiting acknowledgement from that registry.
struct RegistryTombstone {
  active: bool = false,
  gen: u32 = 0,
  removed: Handle = Handle {},
  prev: Handle = Handle {},
  next: Handle = Handle {},
}

// Core `wl_registry` entity tracking unacknowledged dynamic global removals for one binding.
struct Registry {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  first_tombstone: Handle = Handle {},
}

// Permanent role kind assigned to a wl_surface (Wayland forbids switching roles).
enum SurfaceRole {
  None,
  XdgToplevel,
  XdgPopup,
  Cursor,
  DragIcon,
  Subsurface,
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
  commit: u64 = 0,
  detached: bool = false,
  ready: bool = false,
  cached_commit: Handle = Handle {},
  callbacks: u32[..16] = [],
}

// Independently owned surface-local values. Default input covers the entire surface.
struct SurfaceRegions {
  input: geom::Region = geom::Region {},
  opaque: geom::Region = geom::Region {},
  damage: geom::Region = geom::Region {},
  default_input: bool = true,
}

// Per-commit stage timings captured when frame tracing is enabled.
struct CommitTrace {
  arrival_ns: i64 = 0,
  fstat_ns: i64 = 0,
  alloc_ns: i64 = 0,
  pread_ns: i64 = 0,
  release_ns: i64 = 0,
  copied_bytes: i64 = 0,
  read_bytes: i64 = 0,
}

// Core wl_surface entity storing role linkage, visibility, pending callbacks, and committed batches.
struct Surface {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  xdg_surface: Handle = Handle {},
  subsurface: Handle = Handle {},
  children: SubsurfaceOrder[2] = [SubsurfaceOrder {}; 2],
  role: SurfaceRole = SurfaceRole.None,
  painted: u64 = 0,
  window: Window = Window {},
  commit_seq: u64 = 0,
  attachment: Attachment = Attachment {},
  image: Handle = Handle {},
  pending_mapping: geom::BufferMapping = geom::BufferMapping {},
  mapping: geom::BufferMapping = geom::BufferMapping {},
  buffer_damage: geom::Region = geom::Region {},
  // accumulated surface origin in logical output coordinates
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
  trace: CommitTrace = CommitTrace {},
  unlatched_commits: u64 = 0,
}

// Core wl_region entity slot.
struct RegionResource {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  value: geom::Region = geom::Region {},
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
  anchor_rect: geom::Rect = geom::Rect {},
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
  pending_geometry: geom::Rect = geom::Rect {},
  current_geometry: geom::Rect = geom::Rect {},
}

// Core xdg_toplevel entity storing parent linkage, size hints, and requested window states.
struct XdgToplevel {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  xdg_surface: Handle = Handle {},
  parent: Handle = Handle {},
  title: u8[..256] = [],
  app_id: u8[..256] = [],
  pending_limits: SizeLimits = SizeLimits {},
  current_limits: SizeLimits = SizeLimits {},
  requested_maximized: bool = false,
  requested_fullscreen: bool = false,
  resize: Resize = Resize {},
  last_popup: Handle = Handle {},
}

// Core xdg_popup entity storing parent surface linkage and computed popup geometry.
struct XdgPopup {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  xdg_surface: Handle = Handle {},
  parent: Handle = Handle {},
  root: Handle = Handle {},
  previous: Handle = Handle {},
  rules: XdgPositioner = XdgPositioner {},
  dismissed: bool = false,
  grabbed: bool = false,
  rect: geom::Rect = geom::Rect {},
}

// Root owner for all Wayland and xdg-shell protocol entity pools and free-lists.
root struct State {
  seat: Seat = Seat {},
  desktop: Desktop = Desktop {},
  output: OutputState = OutputState {},
  next_serial: u32 = 1,
  registries: Registry[>..] = [],
  free_registries: i64[>..<] = [],
  live_registries: i64 = 0,
  removed_globals: RemovedGlobal[>..] = [],
  free_removed_globals: i64[>..<] = [],
  live_removed_globals: i64 = 0,
  registry_tombstones: RegistryTombstone[>..] = [],
  free_registry_tombstones: i64[>..<] = [],
  live_registry_tombstones: i64 = 0,
  surfaces: Surface[>..] = [],
  free_surfaces: i64[>..<] = [],
  live_surfaces: i64 = 0,
  regions: RegionResource[>..] = [],
  free_regions: i64[>..<] = [],
  live_regions: i64 = 0,
  subsurfaces: Subsurface[>..] = [],
  free_subsurfaces: i64[>..<] = [],
  live_subsurfaces: i64 = 0,
  cached_commits: CachedCommit[>..] = [],
  free_cached_commits: i64[>..<] = [],
  live_cached_commits: i64 = 0,
  cached_children: CachedChild[>..] = [],
  free_cached_children: i64[>..<] = [],
  live_cached_children: i64 = 0,
  data_devices: DataDevice[>..] = [],
  free_data_devices: i64[>..<] = [],
  live_data_devices: i64 = 0,
  data_sources: DataSource[>..] = [],
  free_data_sources: i64[>..<] = [],
  live_data_sources: i64 = 0,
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
  direct_slots: DirectSlotPool = DirectSlotPool {},
  shm_workers: ShmWorkerPool = ShmWorkerPool {},
  shm_meta: ShmMetaPool = ShmMetaPool {},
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
  state.live_registries
    + state.live_removed_globals
    + state.live_registry_tombstones
    + state.live_surfaces
    + state.live_regions
    + state.live_subsurfaces
    + state.live_cached_commits
    + state.live_cached_children
    + state.live_data_devices
    + state.live_data_sources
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

// Constructs a handle from `(slot, gen)` and checks liveness in `items`.
checkfree inline fn live_handle<T>(items: T[>..]&, slot: i32, gen: u32) -> Handle, bool {
  let handle = make_handle(slot, gen);
  return handle, is_live(items, handle);
}

// Resolves a client wire object ID against `expected` and verifies its core entity slot is live.
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `state` - Core state owning protocol entity pools.
// - `client_slot` - Owning client slot index.
// - `obj_id` - Client-supplied Wayland object ID to look up.
// - `expected` - Required wire object variant.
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
  guard entry else { return Handle {}, false; }

  match expected {
    Registry => match entry.obj {
      Registry registry => { return live_handle(state.registries, registry.slot, registry.gen); },
      _ => { return Handle {}, false; },
    },
    Surface => match entry.obj {
      Surface surface => { return live_handle(state.surfaces, surface.slot, surface.gen); },
      _ => { return Handle {}, false; },
    },
    Region => match entry.obj {
      Region region => { return live_handle(state.regions, region.slot, region.gen); },
      _ => { return Handle {}, false; },
    },
    ShmPool => match entry.obj {
      ShmPool pool => { return live_handle(state.shm_pools, pool.slot, pool.gen); },
      _ => { return Handle {}, false; },
    },
    Buffer => match entry.obj {
      Buffer buffer => { return live_handle(state.shm_buffers, buffer.slot, buffer.gen); },
      _ => { return Handle {}, false; },
    },
    DataDevice => match entry.obj {
      DataDevice dev => { return live_handle(state.data_devices, dev.slot, dev.gen); },
      _ => { return Handle {}, false; },
    },
    DataSource => match entry.obj {
      DataSource src => { return live_handle(state.data_sources, src.slot, src.gen); },
      _ => { return Handle {}, false; },
    },
    XdgPositioner => match entry.obj {
      XdgPositioner positioner => { return live_handle(state.positioners, positioner.slot, positioner.gen); },
      _ => { return Handle {}, false; },
    },
    XdgSurface => match entry.obj {
      XdgSurface xdg_surface => { return live_handle(state.xdg_surfaces, xdg_surface.slot, xdg_surface.gen); },
      _ => { return Handle {}, false; },
    },
    XdgToplevel => match entry.obj {
      XdgToplevel toplevel => { return live_handle(state.toplevels, toplevel.slot, toplevel.gen); },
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
