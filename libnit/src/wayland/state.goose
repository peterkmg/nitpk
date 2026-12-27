// Owning protocol entity pools, request call metadata, and wire object resolution.
namespace wayland;

import slice_pool;

import .dispatch;
import src.ds.handle;
import src.ds.handle_list;
import src.ds.slot_queue;
import src.geom.geom;
import src.server.lifecycle;

const MAX_WAYLAND_SERIAL: u32 = 0xFFFFFFFF;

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

// Root owner for all Wayland and xdg-shell protocol entity pools and free-lists.
root struct State {
  seat: Seat = Seat {},
  pointer_devices: FocusDevices = FocusDevices {},
  keyboard_devices: FocusDevices = FocusDevices {},
  desktop: Desktop = Desktop {},
  frame_style: FrameStyle = FrameStyle {},
  caption_bytes: i64 = 0,
  frame_rebuilds: u64 = 0,
  output: OutputState = OutputState {},
  next_serial: u32 = 1,
  registries: ds::HandlePool<Registry> = ds::HandlePool<Registry> {},
  removed_globals: ds::HandlePool<RemovedGlobal> = ds::HandlePool<RemovedGlobal> {},
  registry_tombstones: ds::HandlePool<RegistryTombstone> = ds::HandlePool<RegistryTombstone> {},
  surfaces: ds::HandlePool<Surface> = ds::HandlePool<Surface> {},
  regions: ds::HandlePool<RegionResource> = ds::HandlePool<RegionResource> {},
  subsurfaces: ds::HandlePool<Subsurface> = ds::HandlePool<Subsurface> {},
  cached_commits: ds::HandlePool<CachedCommit> = ds::HandlePool<CachedCommit> {},
  cached_children: ds::HandlePool<CachedChild> = ds::HandlePool<CachedChild> {},
  data_devices: ds::HandlePool<DataDevice> = ds::HandlePool<DataDevice> {},
  data_sources: ds::HandlePool<DataSource> = ds::HandlePool<DataSource> {},
  wm_bases: ds::HandlePool<XdgWmBase> = ds::HandlePool<XdgWmBase> {},
  positioners: ds::HandlePool<XdgPositioner> = ds::HandlePool<XdgPositioner> {},
  xdg_surfaces: ds::HandlePool<XdgSurface> = ds::HandlePool<XdgSurface> {},
  toplevels: ds::HandlePool<XdgToplevel> = ds::HandlePool<XdgToplevel> {},
  popups: ds::HandlePool<XdgPopup> = ds::HandlePool<XdgPopup> {},
  frame_batches: ds::HandlePool<CommittedFrameBatch> = ds::HandlePool<CommittedFrameBatch> {},
  max_frame_batches: i64 = 0,
  frame_queue: ds::Handle[>..] = [],
  unmapped_scratch: UnmapRecord[>..] = [],
  // bound once for the lifetime of an SHM-capable server
  pixels: slice_pool<u8>&? = null,
  dma_device: u64 = 0,
  dma_params: ds::HandlePool<DmaParams> = ds::HandlePool<DmaParams> {},
  dma_storage: ds::HandlePool<DmaStorage> = ds::HandlePool<DmaStorage> {},
  dma_jobs: ds::Handle[>..] = [],
  dma_finished: ds::Handle[>..] = [],
  dma_waits: DmaWait[server::MAX_CLIENTS] = default<DmaWait[server::MAX_CLIENTS]>(),
  dma_bytes: i64 = 0,
  dma_peak: i64 = 0,
  dma_imports: u64 = 0,
  dma_failures: u64 = 0,
  dma_pending_fds: i32 = 0,
  shm: ShmAccounting = ShmAccounting {},
  direct_slots: DirectSlotPool = DirectSlotPool {},
  shm_workers: ShmWorkerPool = ShmWorkerPool {},
  shm_meta: ShmMetaPool = ShmMetaPool {},
  shm_backings: ds::HandlePool<ShmBacking> = ds::HandlePool<ShmBacking> {},
  shm_pools: ds::HandlePool<ShmPool> = ds::HandlePool<ShmPool> {},
  buffers: ds::HandlePool<ClientBuffer> = ds::HandlePool<ClientBuffer> {},
  contents: ds::HandlePool<Content> = ds::HandlePool<Content> {},
}

// Pure-value metadata identifying the client, wire object, opcode, version, and entity handle
// of an incoming Wayland request.
struct Call {
  client_slot: i32,
  obj_id: u32 = 0,
  opcode: u16 = 0,
  version: u32 = 0,
  handle: ds::Handle = ds::Handle {},
}

// Activates a Wayland resource without resetting its type-specific fields.
inline fn init_resource<T>(item: T&, gen: u32, client_slot: i32, object_id: u32) {
  item.active = true;
  item.gen = gen;
  item.client_slot = client_slot;
  item.object_id = object_id;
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
  state.next_serial = if serial == MAX_WAYLAND_SERIAL { 1 } else { serial + 1 };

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
  state.registries.live
    + state.removed_globals.live
    + state.registry_tombstones.live
    + state.surfaces.live
    + state.regions.live
    + state.subsurfaces.live
    + state.cached_commits.live
    + state.cached_children.live
    + state.data_devices.live
    + state.data_sources.live
    + state.wm_bases.live
    + state.positioners.live
    + state.xdg_surfaces.live
    + state.toplevels.live
    + state.popups.live
    + state.frame_batches.live
    + state.shm_backings.live
    + state.shm_pools.live
    + state.buffers.live
    + state.dma_params.live
    + state.dma_storage.live
    + state.contents.live
}

// Constructs a handle from `(slot, gen)` and checks liveness in `pool`.
checkfree inline fn live_handle<T>(pool: const ds::HandlePool<T>&, slot: i32, gen: u32) -> ds::Handle, bool {
  let handle = ds::Handle { slot: slot, gen: gen };
  return handle, pool.is_live(handle);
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
  srv: server::Server&,
  state: State&,
  client_slot: i32,
  obj_id: u32,
  expected: ObjectKind,
) -> ds::Handle, bool {
  let entry = srv.lookup_object(client_slot, obj_id);
  guard entry else { return ds::Handle {}, false; }

  match expected {
    Registry => match entry.obj {
      Registry registry => { return state.registries.live_handle(registry.slot, registry.gen); },
      _ => { return ds::Handle {}, false; },
    },
    Surface => match entry.obj {
      Surface surface => { return state.surfaces.live_handle(surface.slot, surface.gen); },
      _ => { return ds::Handle {}, false; },
    },
    Region => match entry.obj {
      Region region => { return state.regions.live_handle(region.slot, region.gen); },
      _ => { return ds::Handle {}, false; },
    },
    ShmPool => match entry.obj {
      ShmPool pool => { return state.shm_pools.live_handle(pool.slot, pool.gen); },
      _ => { return ds::Handle {}, false; },
    },
    Buffer => match entry.obj {
      Buffer buffer => { return state.buffers.live_handle(buffer.slot, buffer.gen); },
      _ => { return ds::Handle {}, false; },
    },
    DataDevice => match entry.obj {
      DataDevice dev => { return state.data_devices.live_handle(dev.slot, dev.gen); },
      _ => { return ds::Handle {}, false; },
    },
    DataSource => match entry.obj {
      DataSource src => { return state.data_sources.live_handle(src.slot, src.gen); },
      _ => { return ds::Handle {}, false; },
    },
    XdgPositioner => match entry.obj {
      XdgPositioner positioner => { return state.positioners.live_handle(positioner.slot, positioner.gen); },
      _ => { return ds::Handle {}, false; },
    },
    XdgSurface => match entry.obj {
      XdgSurface xdg_surface => { return state.xdg_surfaces.live_handle(xdg_surface.slot, xdg_surface.gen); },
      _ => { return ds::Handle {}, false; },
    },
    XdgToplevel => match entry.obj {
      XdgToplevel toplevel => { return state.toplevels.live_handle(toplevel.slot, toplevel.gen); },
      _ => { return ds::Handle {}, false; },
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
fn post_error(srv: server::Server&, tx: slice_pool<u8>&, call: Call, code: u32, msg: const u8[:]) {
  srv.post_error(tx, call.client_slot, call.obj_id, code, msg);
}
