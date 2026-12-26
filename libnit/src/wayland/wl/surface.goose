// Surface state, visibility, and lifecycle for wl_surface.
namespace wayland;

import src.log.log;

// Content change requested by the last attach since commit.
enum AttachmentKind {
  Unchanged,
  Detach,
  Replace,
}

// Pending buffer identity and relative displacement for the next commit. No backing is retained until commit.
struct Attachment {
  kind: AttachmentKind = AttachmentKind.Unchanged,
  buffer: ds::Handle = ds::Handle {},
  x: i32 = 0,
  y: i32 = 0,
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
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  xdg_surface: ds::Handle = ds::Handle {},
  subsurface: ds::Handle = ds::Handle {},
  children: SubsurfaceOrder[2] = default<SubsurfaceOrder[2]>(),
  role: SurfaceRole = SurfaceRole.None,
  painted: u64 = 0,
  window: Window = Window {},
  commit_seq: u64 = 0,
  attachment: Attachment = Attachment {},
  image: ds::Handle = ds::Handle {},
  viewport_id: u32 = 0,
  fractional_id: u32 = 0,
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
  batches: ds::HandleList = ds::HandleList {},
  batch_count: i64 = 0,
  pending_frame_cbs: u32[..MAX_PENDING_FRAME_CBS] = [],
  trace: CommitTrace = CommitTrace {},
  unlatched_commits: u64 = 0,
}

// Updates repaint visibility for a live surface so invisible surfaces hold committed frame batches.
//
// **Parameters**
//
// - `state` — Core state owning the surface pool.
// - `surface` — Generation-checked surface handle.
// - `visible` — `true` when the surface is eligible for repaint opportunities, `false` when hidden.
//
// **Returns**
//
// `true` if the surface handle was live and updated, `false` otherwise.
fn set_surface_visible(state: State&, surface: ds::Handle, visible: bool) -> bool {
  let target = state.surfaces.live_slot(surface);
  guard target else { return false; }

  if target.visible != visible
    && (target.role == SurfaceRole.XdgToplevel
      || target.role == SurfaceRole.XdgPopup
      || target.role == SurfaceRole.Subsurface) {
        state.desktop.revision += 1;
  }

  target.visible = visible;

  return true;
}

// Slow path for `is_surface_visible` covering subsurfaces, popups, and non-toplevel roles.
fn is_non_toplevel_visible(state: State&, surface: ds::Handle, target: const Surface&) -> bool {
  match target.role {
    None => { return target.visible; },
    Cursor => { return target.visible; },
    DragIcon => { return target.visible; },
    Subsurface => { return state.is_tree_visible(surface, true); },
    XdgPopup => {},
    XdgToplevel => {},
  }

  return state.is_tree_visible(surface)
    && state.xdg_surfaces.is_live(target.xdg_surface)
    && state.shm_images.is_live(target.image);
}

// Reports whether a live surface is currently eligible to receive repaint frame callbacks.
//
// **Parameters**
//
// - `state` — Core state owning the surface pool.
// - `surface` — Generation-checked surface handle.
//
// **Returns**
//
// `true` if the surface is live and visible, `false` otherwise.
inline fn is_surface_visible(state: State&, surface: ds::Handle) -> bool {
  let target = state.surfaces.live_slot(surface);
  guard target else { return false; }

  return state.is_surface_visible(surface, target);
}

// Checks repaint eligibility when the caller has already resolved the surface.
//
// **Parameters**
//
// - `state` - Core state owning the surface pool.
// - `surface` - Generation-checked surface handle.
// - `target` - Live surface resolved from `surface`.
//
// **Returns**
//
// `true` when the surface is visible, `false` otherwise.
inline fn is_surface_visible(state: State&, surface: ds::Handle, target: const Surface&) -> bool {
  if target.role == SurfaceRole.XdgToplevel {
    return target.visible
      && state.xdg_surfaces.is_live(target.xdg_surface)
      && state.shm_images.is_live(target.image);
  }

  return state.is_non_toplevel_visible(surface, target);
}

// Reinitializes a `Surface` slot in place to avoid zero-initializing and copying a 325 B temporary.
//
// **Parameters**
//
// - `surface` — Fresh or recycled surface slot to initialize.
// - `gen` — Non-zero generation counter assigned to this slot lifecycle.
// - `client_slot` — Owning client slot index.
// - `object_id` — Bound `wl_surface` wire object ID.
fn init_surface_slot(surface: Surface&, gen: u32, client_slot: i32, object_id: u32) {
  surface.init_resource(gen, client_slot, object_id);

  surface.xdg_surface = ds::Handle {};
  surface.subsurface = ds::Handle {};
  surface.children = default<SubsurfaceOrder[2]>();
  surface.role = SurfaceRole.None;
  surface.commit_seq = 0;
  surface.painted = 0;
  surface.window = Window {};
  surface.attachment = Attachment {};
  surface.image = ds::Handle {};
  surface.viewport_id = 0;
  surface.fractional_id = 0;
  surface.pending_mapping = geom::BufferMapping {};
  surface.mapping = geom::BufferMapping {};
  surface.buffer_damage.clear_region();
  surface.offset_x = 0;
  surface.offset_y = 0;

  surface.pending.clear_surface_regions();
  surface.current.clear_surface_regions();
  surface.input_changed = false;
  surface.opaque_changed = false;
  surface.visible = true;

  surface.batches = ds::HandleList {};
  surface.batch_count = 0;
  surface.pending_frame_cbs.clear();
  surface.trace = CommitTrace {};
  surface.unlatched_commits = 0;
}

// Releases all native storage owned by one set of surface regions and restores default input.
//
// **Parameters**
//
// - `regions` - Pending or current region values to release.
fn clear_surface_regions(regions: SurfaceRegions&) {
  regions.input.clear_region();
  regions.opaque.clear_region();
  regions.damage.clear_region();
  regions.default_input = true;
}

// Allocates a `wl_surface` entity and binds `new_id` in the client's wire object table.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the surface pool.
// - `call` — Request metadata for the owning `wl_compositor` (supplies `client_slot` and `version`).
// - `new_id` — Newly allocated client object ID for `wl_surface`.
fn create_surface(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_id: u32) {
  let handle = state.surfaces.next_handle();

  guard srv.bind_object(tx, call.client_slot, new_id, server::Object.Surface {
    slot: handle.slot, gen: handle.gen
  }, call.version);

  state.surfaces.claim_slot().init_surface_slot(handle.gen, call.client_slot, new_id);
}

// Drops the surface's image reference and discards any uncommitted attachment.
//
// **Parameters**
//
// - `state` - Owner of the surface and private images.
// - `handle` - Surface whose content is being discarded.
fn clear_surface_content(state: State&, handle: ds::Handle) {
  let surface = state.surfaces.live_slot(handle);
  guard surface;

  let image = surface.image;

  surface.image = ds::Handle {};
  surface.attachment = Attachment {};
  surface.offset_x = 0;
  surface.offset_y = 0;

  state.release_shm_image(image);
}

// Releases pending and committed values before a surface slot can be reused.
// Returns the unmapped root toplevel record so teardown can deliver `WindowEvent.Unmapped`.
fn release_surface_raw(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  handle: ds::Handle,
  client_slot: i32,
  notify_client: bool,
) -> UnmapRecord {
  let surface = state.surfaces.live_slot(handle);
  guard surface else { return UnmapRecord {}; }

  if state.seat.cursor.same_handle(handle) { state.seat.cursor = ds::Handle {}; }
  let had_image = surface.image.is_set();
  let sub_handle = surface.subsurface;

  if had_image {
    log::debug("surface", "release") {
      it.int("slot", handle.slot)
        .uint("gen", handle.gen);
    };
  }

  if sub_handle.is_set() {
    srv.detach_subsurface_surface(tx, state, sub_handle, notify_client);
  }

  srv.orphan_child_subsurfaces(tx, state, handle, notify_client);

  let rec = if had_image { srv.unlink_mapped_window(tx, state, handle, notify_client) } else { UnmapRecord {} };

  state.clear_surface_content(handle);
  srv.retire_surface_callbacks(tx, state, handle, client_slot, notify_client);

  surface.buffer_damage.clear_region();
  surface.pending.clear_surface_regions();
  surface.current.clear_surface_regions();

  state.surfaces.release_slot(handle);

  return rec;
}

// Releases a surface and emits `WindowEvent.Unmapped` before reconciling focus.
fn release_surface<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  handle: ds::Handle,
  client_slot: i32,
  notify_client: bool,
) {
  let rec = srv.release_surface_raw(tx, state, handle, client_slot, notify_client);
  if notify_client {
    srv.emit_unmapped(tx, state, rec, OnWindow);
    srv.sync_focus(tx, state);
  }
}

// Destroys a `wl_surface` after verifying no `xdg_surface` still references it,
// retires all outstanding frame callbacks (`delete_id` without `done`), and frees the wire entry.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the surface pool.
// - `call` — Request metadata targeting the `wl_surface` to destroy.
fn destroy_surface<OnWindow>(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  let surface = state.surfaces.live_slot(call.handle);
  guard surface;

  guard !surface.xdg_surface.is_set() else {
    post_error(
      srv,
      tx,
      call,
      wl::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT,
      "wl_surface destroyed before its xdg_surface role",
    );

    return;
  }

  guard !surface.subsurface.is_set() else {
    post_error(
      srv,
      tx,
      call,
      wl::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT,
      "wl_surface destroyed before its wl_subsurface role",
    );

    return;
  }

  srv.release_surface(tx, state, call.handle, call.client_slot, true, OnWindow);
  srv.destroy_object(tx, call.client_slot, call.obj_id, true);
}
