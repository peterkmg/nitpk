// Subsurface geometry synchronization, unmap cascades, paint order, hit testing, and output membership.
namespace wayland;

// Unmaps `surface_h` (when it is a subsurface) and all mapped descendants, sending output leave.
recursive fn unmap_subtree(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  surface_h: ds::Handle,
  notify: bool,
  depth: i32,
) -> bool {
  guard depth <= MAX_SUBSURFACE_DEPTH else { return false; }

  let surf = state.surfaces.live_slot(surface_h);
  guard surf else { return false; }

  var any_mapped = false;
  if surf.role == SurfaceRole.Subsurface && surf.window.toplevel.is_set() {
    any_mapped = true;
    if state.seat.drag.surface.same_handle(surface_h) {
      state.seat.drag = Drag {};
      state.seat.buttons.clear();
    }
    if notify && surf.window.member { srv.send_crossing(tx, state, surface_h, false); }
    surf.window = Window {};
  }

  // keep `depth` unchanged here; `unmap_subtree_children` increments once per parent-child edge
  if srv.unmap_subtree_children(tx, state, surface_h, notify, depth) { any_mapped = true; }
  return any_mapped;
}

// Unmaps all mapped child subsurfaces under `parent_h` without clearing `parent_h` itself.
recursive fn unmap_subtree_children(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  parent_h: ds::Handle,
  notify: bool,
  depth: i32,
) -> bool {
  guard depth <= MAX_SUBSURFACE_DEPTH else { return false; }

  let parent = state.surfaces.live_slot(parent_h);
  guard parent else { return false; }

  var any_mapped = false;
  for half in 2 {
    var cur = parent.children[LANE_CURRENT].halves[half].first;

    while cur.is_set() {
      let sub = state.subsurfaces.live_slot(cur);
      guard sub else { break; }
      let next = sub.links[LANE_CURRENT].link.next;
      if srv.unmap_subtree(tx, state, sub.surface, notify, depth + 1) { any_mapped = true; }
      cur = next;
    }
  }
  return any_mapped;
}

// Updates a mapped xdg root's implicit default window geometry when `set_window_geometry` was never called.
fn sync_root_default_geometry(state: State&, root_h: ds::Handle) {
  let root = state.surfaces.live_slot(root_h);
  guard root && root.window.toplevel.is_set();

  let shell = state.xdg_surfaces.live_slot(root.xdg_surface);
  guard shell && shell.pending_geometry.width == 0;

  let bounds = state.applied_tree_bounds(root_h);
  guard bounds.width > 0 && bounds.height > 0;

  let old = root.window.geometry;
  if bounds.x != old.x || bounds.y != old.y || bounds.width != old.width || bounds.height != old.height {
    // adjust anchor by the origin shift so default bounding-box growth never shifts the root surface
    root.window.anchor_x += (bounds.x as i64) - old.x;
    root.window.anchor_y += (bounds.y as i64) - old.y;
    root.window.geometry = bounds;
    if root.window.frame.outer.width > 0 { state.refresh_frame(root.window, true); }
    shell.current_geometry = bounds;
  }
}

// Recomputes desktop visual bounds, root toplevel identity, and output membership for `parent_h`'s subtree.
recursive fn sync_tree_geometry(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  parent_h: ds::Handle,
  depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH;

  let parent = state.surfaces.live_slot(parent_h);
  guard parent && parent.window.toplevel.is_set();

  let root_top = parent.window.toplevel;
  let origin_x = parent.window.visual.x as i64;
  let origin_y = parent.window.visual.y as i64;

  for half in 2 {
    var cur = parent.children[LANE_CURRENT].halves[half].first;

    while cur.is_set() {
      let sub = state.subsurfaces.live_slot(cur);
      guard sub else { break; }

      let next = sub.links[LANE_CURRENT].link.next;
      let child_h = sub.surface;
      let added = sub.added;
      let off_x = sub.current_x;
      let off_y = sub.current_y;

      let child = state.surfaces.live_slot(child_h);
      if child {
        let img = state.shm_images.live_slot(child.image);
        if added && img {
          let size = child.mapping.logical_size(geom::Size { width: img.width, height: img.height });
          let vx = geom::clamp_i32(origin_x + off_x);
          let vy = geom::clamp_i32(origin_y + off_y);

          child.window.toplevel = root_top;
          child.window.visual = geom::Rect { x: vx, y: vy, width: size.width, height: size.height };
          child.window.geometry = geom::Rect { width: size.width, height: size.height };

          if state.output.width > 0 {
            srv.update_membership(tx, state, child_h, child.window);
          }

          srv.sync_tree_geometry(tx, state, child_h, depth + 1);
        } else {
          let _ = srv.unmap_subtree(tx, state, child_h, true, depth + 1);
        }
      }

      cur = next;
    }
  }
}

// Reports whether a live surface belongs to an active mapped window and can be painted or hit-tested.
inline fn is_paintable_surface(srv: const server::Server&, surf: const Surface&) -> bool {
  return surf.visible && surf.window.toplevel.is_set() && !srv.clients[surf.client_slot].closing;
}

// Appends mapped visible surfaces in `handle`'s subtree to `out` in bottom-to-top paint order.
recursive fn collect_surface_paint_order(
  srv: server::Server&,
  state: State&,
  handle: ds::Handle,
  surf: const Surface&,
  out: ds::Handle[>..]&,
  depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH && srv.is_paintable_surface(surf);

  var below = surf.children[LANE_CURRENT].halves[HALF_BELOW].first;
  while below.is_set() {
    let sub = state.subsurfaces.live_slot(below);
    guard sub else { break; }

    let next = sub.links[LANE_CURRENT].link.next;

    let child = state.surfaces.live_slot(sub.surface);
    if child { srv.collect_surface_paint_order(state, sub.surface, child, out, depth + 1); }

    below = next;
  }

  out.push(handle);

  var above = surf.children[LANE_CURRENT].halves[HALF_ABOVE].first;
  while above.is_set() {
    let sub = state.subsurfaces.live_slot(above);
    guard sub else { break; }

    let next = sub.links[LANE_CURRENT].link.next;

    let child = state.surfaces.live_slot(sub.surface);
    if child { srv.collect_surface_paint_order(state, sub.surface, child, out, depth + 1); }

    above = next;
  }
}

// Appends mapped visible surfaces in `root`'s subsurface tree in bottom-to-top paint order.
fn collect_root_paint_order(srv: server::Server&, state: State&, root: ds::Handle, out: ds::Handle[>..]&) {
  let surf = state.surfaces.live_slot(root);
  guard surf;

  guard surf.role != SurfaceRole.XdgPopup || state.is_tree_visible(root);

  srv.collect_surface_paint_order(state, root, surf, out, 0);
}

// Collects every mapped visible desktop surface (toplevels, popups, and subsurfaces) in bottom-to-top paint order.
//
// **Parameters**
//
// - `srv` - Wire server supplying live client closing state.
// - `state` - Core state owning the desktop stack and subsurface trees.
// - `out` - Scratch array cleared and filled with generation-checked surface handles.
fn collect_paint_order(srv: server::Server&, state: State&, out: ds::Handle[>..]&) {
  out.clear();

  let no_subs = state.subsurfaces.live == 0;
  var next = state.desktop.stack.first;
  while next.is_set() {
    let handle = next;
    let surf = state.surfaces.live_slot(handle);
    guard surf else { break; }

    next = surf.window.link.next;

    if surf.role == SurfaceRole.XdgPopup && !state.is_tree_visible(handle) { continue; }

    if no_subs {
      if srv.is_paintable_surface(surf) {
        out.push(handle);
      }
    } else {
      srv.collect_surface_paint_order(state, handle, surf, out, 0);
    }
  }
}

// Desktop coordinates shared by all surfaces in a hit test.
struct HitPoint {
  x: i32,
  y: i32,
}

// Hit-tests `handle` and its applied subsurface tree in top-to-bottom order.
recursive fn hit_test_tree(
  srv: server::Server&,
  state: State&,
  handle: ds::Handle,
  surf: const Surface&,
  point: HitPoint,
  depth: i32,
) -> Hit {
  let miss = Hit { revision: state.desktop.revision, .. };
  guard depth <= MAX_SUBSURFACE_DEPTH && srv.is_paintable_surface(surf) else { return miss; }

  if depth == 0 && surf.role == SurfaceRole.XdgPopup && !state.is_tree_visible(handle) {
    return miss;
  }

  var above = surf.children[LANE_CURRENT].halves[HALF_ABOVE].last;
  while above.is_set() {
    let sub = state.subsurfaces.live_slot(above);
    guard sub else { break; }

    let prev = sub.links[LANE_CURRENT].link.prev;
    let child = state.surfaces.live_slot(sub.surface);
    if child {
      let hit = srv.hit_test_tree(state, sub.surface, child, point, depth + 1);
      if hit.surface.is_set() { return hit; }
    }

    above = prev;
  }

  let win .= surf.window;
  let dx = (point.x as i64) - win.visual.x;
  let dy = (point.y as i64) - win.visual.y;

  if win.frame.outer.width > 0 {
    let edges, found = win.frame.frame_hit(dx, dy);
    if found {
      return Hit { revision: state.desktop.revision, target: win.toplevel, frame: true, edges: edges, .. };
    }
  }

  if dx >= 0 && dy >= 0 && dx < win.visual.width && dy < win.visual.height {
    let regions .= surf.current;
    if regions.default_input || regions.input.region_contains(dx as i32, dy as i32) {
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

  var below = surf.children[LANE_CURRENT].halves[HALF_BELOW].last;
  while below.is_set() {
    let sub = state.subsurfaces.live_slot(below);
    guard sub else { break; }

    let prev = sub.links[LANE_CURRENT].link.prev;
    let child = state.surfaces.live_slot(sub.surface);
    if child {
      let hit = srv.hit_test_tree(state, sub.surface, child, point, depth + 1);
      if hit.surface.is_set() { return hit; }
    }

    below = prev;
  }

  return miss;
}

// Visits `handle` and its mapped subsurfaces in `LANE_CURRENT` order up to `MAX_SUBSURFACE_DEPTH`.
recursive fn visit_mapped_tree<Visit>(state: State&, handle: ds::Handle, depth: i32) {
  guard depth <= MAX_SUBSURFACE_DEPTH;

  let surf = state.surfaces.live_slot(handle);
  guard surf && surf.window.toplevel.is_set();

  Visit(state, handle, surf);

  for half in 2 {
    let cur_surf = state.surfaces.live_slot(handle);
    guard cur_surf else { return; }

    var cur = cur_surf.children[LANE_CURRENT].halves[half].first;
    while cur.is_set() {
      let sub = state.subsurfaces.live_slot(cur);
      guard sub else { break; }

      let next = sub.links[LANE_CURRENT].link.next;

      state.visit_mapped_tree(sub.surface, depth + 1, Visit);

      cur = next;
    }
  }
}

// Replays `wl_surface.enter` for mapped subsurfaces in `handle`'s tree owned by `client_slot`.
fn replay_tree_enter(
  srv: server::Server&,
  state: State&,
  client_slot: i32,
  output_id: u32,
  handle: ds::Handle,
  depth: i32,
) {
  state.visit_mapped_tree(handle, depth) {
    state,
    h,
    surf => {
      guard surf.window.member && surf.client_slot == client_slot;

      wl::send_surface_enter(srv.out_buf, surf.object_id, output_id);
    }
  };
}

// Refreshes output enter/leave membership across `handle` and all mapped subsurfaces in its tree.
fn refresh_tree_membership(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  handle: ds::Handle,
  depth: i32,
) {
  state.visit_mapped_tree(handle, depth) {
    state,
    h,
    surf => {
      let was_member = surf.window.member;
      srv.update_membership(tx, state, h, surf.window);

      if was_member && surf.window.member {
        srv.send_preferences(state.output, surf.client_slot, surf.object_id);
        srv.queue_events(tx, surf.client_slot);
      }
    }
  };
}
