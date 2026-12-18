// Lifecycle and request dispatch for wl_subcompositor v1 and wl_subsurface v1.
namespace core;

import src.log.log;

const MAX_SUBSURFACE_DEPTH: i32 = 64;

// Core wl_subsurface entity owning parent linkage, sync mode, double-buffered position, and cached commits.
struct Subsurface {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  surface: Handle = Handle {},
  parent: Handle = Handle {},
  sync: bool = true,
  added: bool = false,
  pending_x: i32 = 0,
  pending_y: i32 = 0,
  current_x: i32 = 0,
  current_y: i32 = 0,
  links: SubsurfaceLink[2] = [SubsurfaceLink {}; 2],
  staged: Handle = Handle {},
  cached_head: Handle = Handle {},
  cached_tail: Handle = Handle {},
}

// Reinitializes a `Subsurface` slot in place without copying a large struct temporary.
fn init_subsurface_slot(
  sub: Subsurface&,
  gen: u32,
  client_slot: i32,
  object_id: u32,
  surface: Handle,
  parent: Handle,
) {
  sub.active = true;
  sub.gen = gen;
  sub.client_slot = client_slot;
  sub.object_id = object_id;
  sub.surface = surface;
  sub.parent = parent;
  sub.sync = true;
  sub.added = false;
  sub.pending_x = 0;
  sub.pending_y = 0;
  sub.current_x = 0;
  sub.current_y = 0;
  sub.links = [SubsurfaceLink {}; 2];
  sub.staged = Handle {};
  sub.cached_head = Handle {};
  sub.cached_tail = Handle {};
}

// Checks whether `target_h` is `start_h` or an ancestor of `start_h` along subsurface parent links.
fn has_subsurface_ancestor(state: State&, start_h: Handle, target_h: Handle) -> bool {
  var cur = start_h;
  for _ in MAX_SUBSURFACE_DEPTH + 1 {
    if !is_set(cur) { return false; }
    if same_handle(cur, target_h) { return true; }
    let surf = live_slot(state.surfaces, cur);
    if !surf || !is_set(surf.subsurface) { return false; }
    let sub = live_slot(state.subsurfaces, surf.subsurface);
    if !sub { return false; }
    cur = sub.parent;
  }
  return true;
}

// Counts ancestor hops above `surface_h`.
fn ancestor_depth(state: State&, surface_h: Handle) -> i32 {
  var depth: i32 = 0;
  var cur = surface_h;
  while depth < MAX_SUBSURFACE_DEPTH + 1 {
    let surf = live_slot(state.surfaces, cur);
    if !surf || !is_set(surf.subsurface) { break; }
    let sub = live_slot(state.subsurfaces, surf.subsurface);
    if !sub || !is_set(sub.parent) { break; }
    cur = sub.parent;
    depth += 1;
  }
  return depth;
}

// Computes maximum pending subtree depth below `surface_h`.
recursive fn descendant_depth(state: State&, surface_h: Handle, limit: i32) -> i32 {
  if limit <= 0 { return 0; }
  let surf = live_slot(state.surfaces, surface_h);
  guard surf else { return 0; }

  var deepest: i32 = 0;
  for half in 2 {
    var cur = surf.children[LANE_PENDING].halves[half].first;
    while is_set(cur) {
      let sub = live_slot(state.subsurfaces, cur);
      guard sub else { break; }
      let next = sub.links[LANE_PENDING].next;
      let d = 1 + descendant_depth(state, sub.surface, limit - 1);
      if d > deepest { deepest = d; }
      cur = next;
    }
  }
  return deepest;
}

// Validates and creates a `wl_subsurface` attaching `req.surface` to `req.parent` in `LANE_PENDING`.
fn create_subsurface(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::SubcompositorGetSubsurface,
) {
  let surf_h, surf_ok = resolve_object(srv, state, call.client_slot, req.surface, ObjectKind.Surface);
  guard surf_ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown child wl_surface");
    return;
  }

  let parent_h, parent_ok = resolve_object(srv, state, call.client_slot, req.parent, ObjectKind.Surface);
  guard parent_ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown parent wl_surface");
    return;
  }

  // parent must differ from surface and must not be a descendant of surface (forbids cycles)
  guard !has_subsurface_ancestor(state, parent_h, surf_h) else {
    post_error(srv, tx, call, wl::SUBCOMPOSITOR_ERROR_BAD_PARENT, "subsurface parent creates a cycle");
    return;
  }

  let surf = live_slot(state.surfaces, surf_h);
  guard surf;

  let role_ok = !is_set(surf.subsurface) && !is_set(surf.xdg_surface) &&
    (surf.role == SurfaceRole.None || surf.role == SurfaceRole.Subsurface);
  guard role_ok else {
    post_error(srv, tx, call, wl::SUBCOMPOSITOR_ERROR_BAD_SURFACE, "surface already has a role");
    return;
  }

  let total_depth = ancestor_depth(state, parent_h) + 1 + descendant_depth(state, surf_h, MAX_SUBSURFACE_DEPTH);
  guard total_depth <= MAX_SUBSURFACE_DEPTH else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "subsurface nesting limit exceeded");
    return;
  }

  let handle = next_handle(state.subsurfaces, state.free_subsurfaces);
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    req.id,
    wire::Object.Subsurface { slot: handle.slot, gen: handle.gen },
    call.version,
  );

  if state.free_subsurfaces.len > 0 {
    let _ = state.free_subsurfaces.pop();
  } else {
    state.subsurfaces.push(Subsurface {});
  }
  init_subsurface_slot(state.subsurfaces[handle.slot], handle.gen, call.client_slot, req.id, surf_h, parent_h);
  state.live_subsurfaces += 1;

  let target = live_slot(state.surfaces, surf_h);
  if target {
    target.role = SurfaceRole.Subsurface;
    target.subsurface = handle;
    target.offset_x = 0;
    target.offset_y = 0;
  }

  // a new subsurface starts at the top of its parent's pending stack
  append_subsurface_lane(state, parent_h, handle, LANE_PENDING, true);

  log::debug("core", "created subsurface") {
    it.int("client", call.client_slot).uint("object", req.id).int("surface", surf_h.slot).int("parent", parent_h.slot);
  };
}

// Detaches a `Subsurface` from its parent during client disconnect when its child `wl_surface` releases first.
fn detach_subsurface_surface(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  sub_h: Handle,
  notify: bool,
) {
  let sub = live_slot(state.subsurfaces, sub_h);
  guard sub;

  let parent_h = sub.parent;
  let surf_h = sub.surface;
  for lane in 2 { unlink_subsurface_lane(state, parent_h, sub_h, lane); }

  discard_subsurface_commits(srv, tx, state, sub_h, notify);
  let was_mapped = unmap_subtree(srv, tx, state, surf_h, notify, 0);

  let updated = live_slot(state.subsurfaces, sub_h);
  if updated {
    updated.surface = Handle {};
    updated.parent = Handle {};
    updated.added = false;
  }

  if was_mapped {
    sync_root_default_geometry(state, subsurface_root(state, parent_h));
    state.desktop.revision += 1;
    if notify { sync_focus(srv, tx, state); }
  }
}

// Destroys a `Subsurface`, unmaps its subtree, reconciles surviving desync children, and frees its slot.
fn release_subsurface(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  sub_h: Handle,
  notify: bool,
) {
  let sub = live_slot(state.subsurfaces, sub_h);
  guard sub;

  let parent_h = sub.parent;
  let surf_h = sub.surface;
  let was_eff_sync = is_effectively_sync(state, surf_h);
  for lane in 2 { unlink_subsurface_lane(state, parent_h, sub_h, lane); }

  discard_subsurface_commits(srv, tx, state, sub_h, notify);
  let was_mapped = unmap_subtree(srv, tx, state, surf_h, notify, 0);

  let surf = live_slot(state.surfaces, surf_h);
  if surf && same_handle(surf.subsurface, sub_h) {
    surf.subsurface = Handle {};
  }

  release_slot(state.subsurfaces, state.free_subsurfaces, state.live_subsurfaces, sub_h);

  // destroying a synchronized role makes its surviving desync children effectively desync
  if was_eff_sync && is_live(state.surfaces, surf_h) {
    let _ = flush_desync_children(srv, tx, state, surf_h, 0);
  }

  if was_mapped {
    sync_root_default_geometry(state, subsurface_root(state, parent_h));
    state.desktop.revision += 1;
    if notify { sync_focus(srv, tx, state); }
  }
}

// Orphans every direct child subsurface when its parent `wl_surface` is destroyed,
// immediately unmapping each child subtree and discarding unapplied cached state.
fn orphan_child_subsurfaces(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  parent_h: Handle,
  notify: bool,
) {
  let parent = live_slot(state.surfaces, parent_h);
  guard parent;

  var any_mapped = false;
  for half in 2 {
    loop {
      let cur_parent = live_slot(state.surfaces, parent_h);
      guard cur_parent else { break; }
      let sub_h = cur_parent.children[LANE_PENDING].halves[half].first;
      if !is_set(sub_h) { break; }

      for lane in 2 { unlink_subsurface_lane(state, parent_h, sub_h, lane); }
      let sub = live_slot(state.subsurfaces, sub_h);
      guard sub else { break; }

      let child_surf = sub.surface;
      sub.parent = Handle {};
      sub.added = false;

      discard_subsurface_commits(srv, tx, state, sub_h, notify);
      if unmap_subtree(srv, tx, state, child_surf, notify, 0) { any_mapped = true; }
    }
  }

  for lane in 2 { clear_order_lane(state, parent_h, lane); }

  if any_mapped {
    state.desktop.revision += 1;
    if notify { sync_focus(srv, tx, state); }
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::SUBCOMPOSITOR_REQ_DESTROY => {
      guard wl::decode_subcompositor_destroy(reader) else { return DispatchResult.BadArgs; }
      wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
    },

    wl::SUBCOMPOSITOR_REQ_GET_SUBSURFACE => {
      let req, ok = wl::decode_subcompositor_get_subsurface(reader);
      guard ok else { return DispatchResult.BadArgs; }
      create_subsurface(srv, tx, state, call, req);
    },

    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Handles `wl_subsurface.set_desync`, immediately applying cached state when transitioning
// from effectively synchronized to effectively desynchronized.
fn handle_set_desync(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, sub_h: Handle) {
  let sub = live_slot(state.subsurfaces, sub_h);
  guard sub;

  let surf_h = sub.surface;
  guard is_live(state.surfaces, surf_h) && is_live(state.surfaces, sub.parent);

  let was_sync = is_effectively_sync(state, surf_h);
  sub.sync = false;
  if !was_sync || is_effectively_sync(state, surf_h) { return; }

  let applied = apply_desync_transition(srv, tx, state, sub_h, 0);
  if !applied { return; }

  let root_h = subsurface_root(state, surf_h);
  let root = live_slot(state.surfaces, root_h);
  if root && is_set(root.window.toplevel) {
    sync_tree_geometry(srv, tx, state, root_h, 0);
    sync_root_default_geometry(state, root_h);
    state.desktop.revision += 1;
    sync_focus(srv, tx, state);
  }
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::SUBSURFACE_REQ_DESTROY => {
      guard wl::decode_subsurface_destroy(reader) else { return DispatchResult.BadArgs; }
      release_subsurface(srv, tx, state, call.handle, true);
      wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
    },

    wl::SUBSURFACE_REQ_SET_POSITION => {
      let req, ok = wl::decode_subsurface_set_position(reader);
      guard ok else { return DispatchResult.BadArgs; }
      let sub = live_slot(state.subsurfaces, call.handle);
      if sub && is_live(state.surfaces, sub.surface) && is_live(state.surfaces, sub.parent) {
        sub.pending_x = req.x;
        sub.pending_y = req.y;
      }
    },

    wl::SUBSURFACE_REQ_PLACE_ABOVE => {
      let req, ok = wl::decode_subsurface_place_above(reader);
      guard ok else { return DispatchResult.BadArgs; }
      place_subsurface(srv, tx, state, call, req.sibling, true);
    },

    wl::SUBSURFACE_REQ_PLACE_BELOW => {
      let req, ok = wl::decode_subsurface_place_below(reader);
      guard ok else { return DispatchResult.BadArgs; }
      place_subsurface(srv, tx, state, call, req.sibling, false);
    },

    wl::SUBSURFACE_REQ_SET_SYNC => {
      guard wl::decode_subsurface_set_sync(reader) else { return DispatchResult.BadArgs; }
      let sub = live_slot(state.subsurfaces, call.handle);
      if sub { sub.sync = true; }
    },

    wl::SUBSURFACE_REQ_SET_DESYNC => {
      guard wl::decode_subsurface_set_desync(reader) else { return DispatchResult.BadArgs; }
      handle_set_desync(srv, tx, state, call.handle);
    },

    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
