// Subsurface geometry synchronization, unmap cascades, paint order, hit testing, and output membership.
namespace core;

// Unmaps `surface_h` (when it is a subsurface) and all mapped descendants, sending output leave.
recursive fn unmap_subtree(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  surface_h: Handle,
  notify: bool,
  depth: i32,
) -> bool {
  guard depth <= MAX_SUBSURFACE_DEPTH else { return false; }

  let surf = live_slot(state.surfaces, surface_h);
  guard surf else { return false; }

  var any_mapped = false;
  if surf.role == SurfaceRole.Subsurface && is_set(surf.window.toplevel) {
    any_mapped = true;
    if same_handle(state.seat.drag.surface, surface_h) {
      state.seat.drag = Drag {};
      state.seat.buttons.clear();
    }
    if notify && surf.window.member { send_crossing(srv, tx, state, surface_h, false); }
    let cleared = live_slot(state.surfaces, surface_h);
    if cleared { cleared.window = Window {}; }
  }

  // keep `depth` unchanged here; `unmap_subtree_children` increments once per parent-child edge
  if unmap_subtree_children(srv, tx, state, surface_h, notify, depth) { any_mapped = true; }
  return any_mapped;
}

// Unmaps all mapped child subsurfaces under `parent_h` without clearing `parent_h` itself.
recursive fn unmap_subtree_children(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  parent_h: Handle,
  notify: bool,
  depth: i32,
) -> bool {
  guard depth <= MAX_SUBSURFACE_DEPTH else { return false; }

  var any_mapped = false;
  for half in 2 {
    let parent = live_slot(state.surfaces, parent_h);
    guard parent else { return any_mapped; }
    var cur = parent.children[LANE_CURRENT].halves[half].first;

    while is_set(cur) {
      let sub = live_slot(state.subsurfaces, cur);
      guard sub else { break; }
      let next = sub.links[LANE_CURRENT].next;
      if unmap_subtree(srv, tx, state, sub.surface, notify, depth + 1) { any_mapped = true; }
      cur = next;
    }
  }
  return any_mapped;
}

// Updates a mapped xdg root's implicit default window geometry when `set_window_geometry` was never called.
fn sync_root_default_geometry(state: State&, root_h: Handle) {
  let root = live_slot(state.surfaces, root_h);
  guard root && is_set(root.window.toplevel);

  let shell = live_slot(state.xdg_surfaces, root.xdg_surface);
  guard shell && shell.pending_geometry.width == 0;

  let bounds = applied_tree_bounds(state, root_h);
  guard bounds.width > 0 && bounds.height > 0;

  let old = root.window.geometry;
  if bounds.x != old.x || bounds.y != old.y || bounds.width != old.width || bounds.height != old.height {
    // adjust anchor by the origin shift so default bounding-box growth never shifts the root surface
    root.window.anchor_x += (bounds.x as i64) - old.x;
    root.window.anchor_y += (bounds.y as i64) - old.y;
    root.window.geometry = bounds;
    shell.current_geometry = bounds;
  }
}

// Recomputes desktop visual bounds, root toplevel identity, and output membership for `parent_h`'s subtree.
recursive fn sync_tree_geometry(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  parent_h: Handle,
  depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH;

  let parent = live_slot(state.surfaces, parent_h);
  guard parent && is_set(parent.window.toplevel);

  let root_top = parent.window.toplevel;
  let origin_x = parent.window.visual.x as i64;
  let origin_y = parent.window.visual.y as i64;

  for half in 2 {
    let cur_parent = live_slot(state.surfaces, parent_h);
    guard cur_parent else { return; }
    var cur = cur_parent.children[LANE_CURRENT].halves[half].first;

    while is_set(cur) {
      let sub = live_slot(state.subsurfaces, cur);
      guard sub else { break; }
      let next = sub.links[LANE_CURRENT].next;
      let child_h = sub.surface;
      let added = sub.added;
      let off_x = sub.current_x;
      let off_y = sub.current_y;

      let child = live_slot(state.surfaces, child_h);
      if child {
        let img = live_slot(state.shm_images, child.image);
        if added && img {
          let size = geom::logical_size(child.mapping, geom::Size {
            width: img.width,
            height: img.height
          });
          let vx = geom::clamp_i32(origin_x + off_x);
          let vy = geom::clamp_i32(origin_y + off_y);
          child.window.toplevel = root_top;
          child.window.visual = geom::rect(vx, vy, size.width, size.height);
          child.window.geometry = geom::rect(0, 0, size.width, size.height);
          if state.output.width > 0 { update_membership(srv, tx, state, child_h, child.window); }
          sync_tree_geometry(srv, tx, state, child_h, depth + 1);
        } else {
          let _ = unmap_subtree(srv, tx, state, child_h, true, depth + 1);
        }
      }

      cur = next;
    }
  }
}

// Appends mapped visible surfaces in `handle`'s subtree to `out` in bottom-to-top paint order.
recursive fn collect_surface_paint_order(
  srv: wire::Server&,
  state: State&,
  handle: Handle,
  out: Handle[>..]&,
  depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH;

  let surf = live_slot(state.surfaces, handle);
  guard surf && surf.visible && is_set(surf.window.toplevel) && !srv.clients[surf.client_slot].closing;

  var below = surf.children[LANE_CURRENT].halves[HALF_BELOW].first;
  while is_set(below) {
    let sub = live_slot(state.subsurfaces, below);
    guard sub else { break; }
    let next = sub.links[LANE_CURRENT].next;
    collect_surface_paint_order(srv, state, sub.surface, out, depth + 1);
    below = next;
  }

  out.push(handle);

  let after = live_slot(state.surfaces, handle);
  guard after;
  var above = after.children[LANE_CURRENT].halves[HALF_ABOVE].first;
  while is_set(above) {
    let sub = live_slot(state.subsurfaces, above);
    guard sub else { break; }
    let next = sub.links[LANE_CURRENT].next;
    collect_surface_paint_order(srv, state, sub.surface, out, depth + 1);
    above = next;
  }
}

// Collects every mapped visible desktop surface (toplevels, popups, and subsurfaces) in bottom-to-top paint order.
//
// **Parameters**
//
// - `srv` - Wire server supplying live client closing state.
// - `state` - Core state owning the desktop stack and subsurface trees.
// - `out` - Scratch array cleared and filled with generation-checked surface handles.
fn collect_paint_order(srv: wire::Server&, state: State&, out: Handle[>..]&) {
  out.clear();
  var next = state.desktop.bottom;
  while is_set(next) {
    let handle = next;
    let surf = live_slot(state.surfaces, handle);
    guard surf else { break; }
    next = surf.window.above;
    collect_surface_paint_order(srv, state, handle, out, 0);
  }
}

// Hit-tests `handle` and its applied subsurface tree in top-to-bottom order.
recursive fn hit_test_tree(srv: wire::Server&, state: State&, handle: Handle, x: i32, y: i32, depth: i32) -> Hit {
  let miss = Hit {
    revision: state.desktop.revision,
    ..
  };
  guard depth <= MAX_SUBSURFACE_DEPTH else { return miss; }

  let surf = live_slot(state.surfaces, handle);
  guard surf && surf.visible && is_set(surf.window.toplevel) && !srv.clients[surf.client_slot].closing else {
    return miss;
  }

  var above = surf.children[LANE_CURRENT].halves[HALF_ABOVE].last;
  while is_set(above) {
    let sub = live_slot(state.subsurfaces, above);
    guard sub else { break; }
    let prev = sub.links[LANE_CURRENT].prev;
    let hit = hit_test_tree(srv, state, sub.surface, x, y, depth + 1);
    if is_set(hit.surface) { return hit; }
    above = prev;
  }

  let cur = live_slot(state.surfaces, handle);
  guard cur else { return miss; }
  let win .= cur.window;
  let dx = (x as i64) - win.visual.x;
  let dy = (y as i64) - win.visual.y;
  if dx >= 0 && dy >= 0 && dx < win.visual.width && dy < win.visual.height {
    let regions .= cur.current;
    if regions.default_input || geom::region_contains(regions.input, dx as i32, dy as i32) {
      let g = win.geometry;
      return Hit {
        revision: state.desktop.revision,
        target: win.toplevel,
        surface: handle,
        x: dx as i32,
        y: dy as i32,
        grip: dx < g.x || dy < g.y || dx >= (g.x as i64) + g.width || dy >= (g.y as i64) + g.height,
      };
    }
  }

  var below = cur.children[LANE_CURRENT].halves[HALF_BELOW].last;
  while is_set(below) {
    let sub = live_slot(state.subsurfaces, below);
    guard sub else { break; }
    let prev = sub.links[LANE_CURRENT].prev;
    let hit = hit_test_tree(srv, state, sub.surface, x, y, depth + 1);
    if is_set(hit.surface) { return hit; }
    below = prev;
  }

  return miss;
}

// Replays `wl_surface.enter` for mapped subsurfaces in `handle`'s tree owned by `client_slot`.
recursive fn replay_tree_enter(
  srv: wire::Server&,
  state: State&,
  client_slot: i32,
  output_id: u32,
  handle: Handle,
  depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH;

  let surf = live_slot(state.surfaces, handle);
  guard surf && is_set(surf.window.toplevel);

  if surf.window.member && surf.client_slot == client_slot {
    wl::send_surface_enter(srv.out_buf, surf.object_id, output_id);
  }

  for half in 2 {
    let cur_surf = live_slot(state.surfaces, handle);
    guard cur_surf else { return; }
    var cur = cur_surf.children[LANE_CURRENT].halves[half].first;
    while is_set(cur) {
      let sub = live_slot(state.subsurfaces, cur);
      guard sub else { break; }
      let next = sub.links[LANE_CURRENT].next;
      replay_tree_enter(srv, state, client_slot, output_id, sub.surface, depth + 1);
      cur = next;
    }
  }
}

// Refreshes output enter/leave membership across `handle` and all mapped subsurfaces in its tree.
recursive fn refresh_tree_membership(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  handle: Handle,
  depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH;

  let surf = live_slot(state.surfaces, handle);
  guard surf && is_set(surf.window.toplevel);

  update_membership(srv, tx, state, handle, surf.window);

  for half in 2 {
    let cur_surf = live_slot(state.surfaces, handle);
    guard cur_surf else { return; }
    var cur = cur_surf.children[LANE_CURRENT].halves[half].first;
    while is_set(cur) {
      let sub = live_slot(state.subsurfaces, cur);
      guard sub else { break; }
      let next = sub.links[LANE_CURRENT].next;
      refresh_tree_membership(srv, tx, state, sub.surface, depth + 1);
      cur = next;
    }
  }
}
