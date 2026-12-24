// Lifecycle and request dispatch for wl_subcompositor v1 and wl_subsurface v1.
namespace wayland;

import src.log.log;

// Core wl_subsurface entity owning parent linkage, sync mode, double-buffered position, and cached commits.
struct Subsurface {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  surface: ds::Handle = ds::Handle {},
  parent: ds::Handle = ds::Handle {},
  sync: bool = true,
  added: bool = false,
  pending_x: i32 = 0,
  pending_y: i32 = 0,
  current_x: i32 = 0,
  current_y: i32 = 0,
  links: SubsurfaceLink[2] = default<SubsurfaceLink[2]>(),
  staged: ds::Handle = ds::Handle {},
  cached_commits: ds::HandleList = ds::HandleList {},
}

// Reinitializes a `Subsurface` slot in place without copying a large struct temporary.
fn init_subsurface_slot(
  sub: Subsurface&,
  gen: u32,
  client_slot: i32,
  object_id: u32,
  surface: ds::Handle,
  parent: ds::Handle,
) {
  sub.init_resource(gen, client_slot, object_id);
  sub.surface = surface;
  sub.parent = parent;
  sub.sync = true;
  sub.added = false;
  sub.pending_x = 0;
  sub.pending_y = 0;
  sub.current_x = 0;
  sub.current_y = 0;
  sub.links = default<SubsurfaceLink[2]>();
  sub.staged = ds::Handle {};
  sub.cached_commits = ds::HandleList {};
}

// Reports whether `sub`'s child and parent surfaces are both still live.
inline fn is_subsurface_attached(state: State&, sub: const Subsurface&) -> bool {
  return state.surfaces.is_live(sub.surface) && state.surfaces.is_live(sub.parent);
}

// Validates and creates a `wl_subsurface` attaching `req.surface` to `req.parent` in `LANE_PENDING`.
fn create_subsurface(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::SubcompositorGetSubsurface,
) {
  let surf_h, surf_ok = srv.resolve_object(state, call.client_slot, req.surface, ObjectKind.Surface);
  guard surf_ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown child wl_surface");
    return;
  }

  let parent_h, parent_ok = srv.resolve_object(state, call.client_slot, req.parent, ObjectKind.Surface);
  guard parent_ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown parent wl_surface");
    return;
  }

  // parent must differ from surface and must not be a descendant of surface (forbids cycles)
  let parent_depth, has_cycle = state.walk_ancestors(parent_h, surf_h);
  guard !has_cycle else {
    post_error(srv, tx, call, wl::SUBCOMPOSITOR_ERROR_BAD_PARENT, "subsurface parent creates a cycle");
    return;
  }

  let surf = state.surfaces.live_slot(surf_h);
  guard surf;

  let role_ok = !surf.subsurface.is_set()
    && !surf.xdg_surface.is_set()
    && (surf.role == SurfaceRole.None || surf.role == SurfaceRole.Subsurface);

  guard role_ok else {
    post_error(srv, tx, call, wl::SUBCOMPOSITOR_ERROR_BAD_SURFACE, "surface already has a role");
    return;
  }

  let total_depth = parent_depth + 1 + state.descendant_depth(surf_h, MAX_SUBSURFACE_DEPTH);
  guard total_depth <= MAX_SUBSURFACE_DEPTH else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "subsurface nesting limit exceeded");
    return;
  }

  let handle = state.subsurfaces.next_handle();

  guard srv.bind_object(tx, call.client_slot, req.id, server::Object.Subsurface {
    slot: handle.slot, gen: handle.gen
  }, call.version);

  let sub .= state.subsurfaces.claim_slot();
  sub.init_subsurface_slot(handle.gen, call.client_slot, req.id, surf_h, parent_h);

  surf.role = SurfaceRole.Subsurface;
  surf.subsurface = handle;
  surf.offset_x = 0;
  surf.offset_y = 0;

  // resolve_object validated the parent and only the subsurface pool grew
  let parent .= state.surfaces.items[parent_h.slot];
  state.append_subsurface_lane(parent, handle, sub, LANE_PENDING, true);

  log::debug("wayland", "created subsurface") {
    it.int("client", call.client_slot)
      .uint("object", req.id)
      .int("surface", surf_h.slot)
      .int("parent", parent_h.slot);
  };
}

// Unlinks `sub_h` from both order lanes on its parent, clears its parent link,
// discards its cached commits, and unmaps its subtree.
fn unlink_and_unmap_subsurface(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  sub_h: ds::Handle,
  notify: bool,
) -> bool {
  let sub = state.subsurfaces.live_slot(sub_h);
  guard sub else { return false; }

  let parent_h = sub.parent;
  let surf_h = sub.surface;
  sub.parent = ds::Handle {};
  sub.added = false;

  let parent = state.surfaces.live_slot(parent_h);
  for lane in 2 {
    state.unlink_subsurface_lane(parent, sub_h, sub, lane);
  }

  srv.discard_subsurface_commits(tx, state, sub_h, notify);

  return srv.unmap_subtree(tx, state, surf_h, notify, 0);
}

// Reconciles root default geometry, desktop revision, and seat focus after a mapped subsurface unmaps.
fn finish_subsurface_unmap(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  parent_h: ds::Handle,
  notify: bool,
) {
  if parent_h.is_set() {
    state.sync_root_default_geometry(state.subsurface_root(parent_h));
  }

  state.desktop.revision += 1;

  if notify {
    srv.sync_focus(tx, state);
  }
}

// Detaches a `Subsurface` from its parent during client disconnect when its child `wl_surface` releases first.
fn detach_subsurface_surface(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  sub_h: ds::Handle,
  notify: bool,
) {
  let sub = state.subsurfaces.live_slot(sub_h);
  guard sub;

  let parent_h = sub.parent;
  let was_mapped = srv.unlink_and_unmap_subsurface(tx, state, sub_h, notify);

  sub.surface = ds::Handle {};

  if was_mapped {
    srv.finish_subsurface_unmap(tx, state, parent_h, notify);
  }
}

// Destroys a `Subsurface`, unmaps its subtree, reconciles surviving desync children, and frees its slot.
fn release_subsurface(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  sub_h: ds::Handle,
  notify: bool,
) {
  let sub = state.subsurfaces.live_slot(sub_h);
  guard sub;

  let parent_h = sub.parent;
  let surf_h = sub.surface;

  let was_eff_sync = state.is_effectively_sync(surf_h);
  let was_mapped = srv.unlink_and_unmap_subsurface(tx, state, sub_h, notify);

  let surf = state.surfaces.live_slot(surf_h);
  if surf && surf.subsurface.same_handle(sub_h) {
    surf.subsurface = ds::Handle {};
  }

  state.subsurfaces.release_slot(sub_h);

  // destroying a synchronized role makes its surviving desync children effectively desync
  if was_eff_sync && state.surfaces.is_live(surf_h) {
    let _ = srv.flush_desync_children(tx, state, surf_h, 0);
  }

  if was_mapped {
    srv.finish_subsurface_unmap(tx, state, parent_h, notify);
  }
}

// Orphans every direct child subsurface when its parent `wl_surface` is destroyed,
// immediately unmapping each child subtree and discarding unapplied cached state.
fn orphan_child_subsurfaces(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  parent_h: ds::Handle,
  notify: bool,
) {
  guard state.surfaces.is_live(parent_h);

  var any_mapped = false;
  for half in 2 {
    loop {
      let cur_parent = state.surfaces.live_slot(parent_h);
      guard cur_parent else { break; }

      let sub_h = cur_parent.children[LANE_PENDING].halves[half].first;
      if !sub_h.is_set() || !state.subsurfaces.is_live(sub_h) { break; }

      if srv.unlink_and_unmap_subsurface(tx, state, sub_h, notify) {
        any_mapped = true;
      }
    }
  }

  let parent = state.surfaces.live_slot(parent_h);
  guard parent;
  for lane in 2 {
    state.clear_order_lane(parent, lane);
  }

  if any_mapped {
    srv.finish_subsurface_unmap(tx, state, ds::Handle {}, notify);
  }
}

// Decodes and executes `wl_subcompositor` v1 requests (`destroy` and `get_subsurface`).
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `tx` - Shared transmit byte pool.
// - `state` - Core protocol entity state.
// - `call` - Request metadata targeting the bound `wl_subcompositor`.
// - `reader` - Payload reader positioned at request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_subcompositor(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::SUBCOMPOSITOR_REQ_DESTROY => {
      guard wl::decode_subcompositor_destroy(reader) else { return DispatchResult.BadArgs; }
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    wl::SUBCOMPOSITOR_REQ_GET_SUBSURFACE => {
      let req, ok = wl::decode_subcompositor_get_subsurface(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.create_subsurface(tx, state, call, req);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Decodes and executes `wl_subsurface` v1 requests.
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `tx` - Shared transmit byte pool.
// - `state` - Core protocol entity state.
// - `call` - Request metadata targeting the bound `wl_subsurface`.
// - `reader` - Payload reader positioned at request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_subsurface(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::SUBSURFACE_REQ_DESTROY => {
      guard wl::decode_subsurface_destroy(reader) else { return DispatchResult.BadArgs; }

      srv.release_subsurface(tx, state, call.handle, true);
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    wl::SUBSURFACE_REQ_SET_POSITION => {
      let req, ok = wl::decode_subsurface_set_position(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let sub = state.subsurfaces.live_slot(call.handle);
      if sub && state.is_subsurface_attached(sub) {
        sub.pending_x = req.x;
        sub.pending_y = req.y;
      }
    },
    wl::SUBSURFACE_REQ_PLACE_ABOVE => {
      let req, ok = wl::decode_subsurface_place_above(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.place_subsurface(tx, state, call, req.sibling, true);
    },
    wl::SUBSURFACE_REQ_PLACE_BELOW => {
      let req, ok = wl::decode_subsurface_place_below(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.place_subsurface(tx, state, call, req.sibling, false);
    },
    wl::SUBSURFACE_REQ_SET_SYNC => {
      guard wl::decode_subsurface_set_sync(reader) else { return DispatchResult.BadArgs; }

      let sub = state.subsurfaces.live_slot(call.handle);
      if sub {
        sub.sync = true;
      }
    },
    wl::SUBSURFACE_REQ_SET_DESYNC => {
      guard wl::decode_subsurface_set_desync(reader) else { return DispatchResult.BadArgs; }

      srv.handle_set_desync(tx, state, call.handle);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
