// Compositor-facing window placement, stacking, focus, and close operations on `Desktop`.
namespace wayland;

// Reject desktop requests for a client that has already started disconnecting.
fn open_toplevel(srv: server::Server&, state: State&, toplevel: ds::Handle) -> XdgToplevel? {
  let top = state.toplevels.live_slot(toplevel);
  guard top && !srv.clients[top.client_slot].closing && !srv.clients[top.client_slot].peer_hup else {
    return null;
  }

  return top;
}

// Return the mapped root and its handle together so callers can use the validated borrow.
fn mapped_root(state: State&, toplevel: ds::Handle, top: const XdgToplevel?, handle: ds::Handle&) -> Surface? {
  guard top else { return null; }

  let shell = state.xdg_surfaces.live_slot(top.xdg_surface);
  guard shell else { return null; }

  let surface = state.surfaces.live_slot(shell.surface);
  guard surface && surface.window.toplevel.same_handle(toplevel) else { return null; }

  handle = shell.surface;

  return surface;
}

fn resolve_window(srv: server::Server&, state: State&, toplevel: ds::Handle, handle: ds::Handle&) -> Surface? {
  return state.mapped_root(toplevel, srv.open_toplevel(state, toplevel), handle);
}

// Publishes batched desktop stack/focus/geometry mutations with one revision bump and one seat sync.
fn commit_desktop(srv: server::Server&, tx: slice_pool<u8>&, state: State&) {
  state.desktop.revision += 1;
  srv.sync_focus(tx, state);
}

// Validate the visual origin before changing either coordinate of the window.
fn position_window(surface: Surface&, x: i32, y: i32) -> bool {
  let win .= surface.window;

  let vx = (x as i64) - win.geometry.x;
  let vy = (y as i64) - win.geometry.y;

  guard vx == geom::clamp_i32(vx) && vy == geom::clamp_i32(vy) else { return false; }

  win.anchor_x = (x as i64) - surface.offset_x;
  win.anchor_y = (y as i64) - surface.offset_y;
  win.visual.x = vx as i32;
  win.visual.y = vy as i32;

  return true;
}

// Moves a mapped toplevel's window geometry to `(x, y)` and reconciles output membership, subtrees, and popups
// without bumping `desktop.revision` or calling `sync_focus` (call `commit_desktop` after batching).
fn move_window_staged(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  toplevel: ds::Handle,
  x: i32,
  y: i32,
) -> bool {
  var handle = ds::Handle {};
  let surface = srv.resolve_window(state, toplevel, handle);
  guard surface && surface.position_window(x, y) else { return false; }

  srv.sync_moved_window(tx, state, handle, surface);

  return true;
}

// Propagate the new origin only to branches that exist on the mapped root.
fn sync_moved_window(srv: server::Server&, tx: slice_pool<u8>&, state: State&, handle: ds::Handle, surface: Surface&) {
  srv.update_membership(tx, state, handle, surface.window);

  let children .= surface.children[LANE_CURRENT];
  if !children.halves[HALF_BELOW].list_is_empty() || !children.halves[HALF_ABOVE].list_is_empty() {
    srv.sync_tree_geometry(tx, state, handle, 0);
  }

  if surface.window.link.next.is_set() {
    srv.follow_popups(tx, state, handle);
  }
}

// Moves a mapped toplevel's window geometry to `(x, y)` and commits the desktop update immediately.
fn move_window(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  toplevel: ds::Handle,
  x: i32,
  y: i32,
) -> bool {
  guard srv.move_window_staged(tx, state, toplevel, x, y) else { return false; }

  srv.commit_desktop(tx, state);

  return true;
}

// Popup layers form a contiguous group above the root in the desktop list.
fn group_end(state: State&, first: ds::Handle, win: const Window&) -> ds::Handle {
  var last = first;
  var next_h = win.link.next;

  while next_h.is_set() {
    let next = state.surfaces.live_slot(next_h);
    guard next && next.window.toplevel.same_handle(win.toplevel) else { break; }

    last = next_h;
    next_h = next.window.link.next;
  }

  return last;
}

// Moves a mapped toplevel (and its popup group) to the top or bottom of the paint stack.
fn restack_window_edge(srv: server::Server&, state: State&, toplevel: ds::Handle, to_top: bool) -> bool {
  var handle = ds::Handle {};
  let surface = srv.resolve_window(state, toplevel, handle);
  guard surface else { return false; }

  let group = ds::HandleList { first: handle, last: state.group_end(handle, surface.window) };

  if to_top {
    state.desktop.stack.list_move_range_to_back(state.surfaces, group);
  } else {
    state.desktop.stack.list_move_range_to_front(state.surfaces, group);
  }

  return true;
}

// Places a mapped toplevel (and its popup group) directly above or below `sibling`'s group in paint order.
fn restack_window_relative(
  srv: server::Server&,
  state: State&,
  toplevel: ds::Handle,
  sibling: ds::Handle,
  above: bool,
) -> bool {
  var handle = ds::Handle {};
  let surface = srv.resolve_window(state, toplevel, handle);
  guard surface else { return false; }

  var anchor = ds::Handle {};
  let sibling_surface = srv.resolve_window(state, sibling, anchor);
  guard sibling_surface else { return false; }

  if !handle.same_handle(anchor) {
    let group = ds::HandleList { first: handle, last: state.group_end(handle, surface.window) };

    if above {
      let anchor_last = state.group_end(anchor, sibling_surface.window);
      state.desktop.stack.list_move_range_after(state.surfaces, group, anchor_last);
    } else {
      state.desktop.stack.list_move_range_before(state.surfaces, group, anchor);
    }
  }

  return true;
}

// Moves a mapped toplevel (and its popup group) to the top of the paint stack without changing focus.
fn raise_window(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  toplevel: ds::Handle,
  sync: bool = true,
) -> bool {
  guard srv.restack_window_edge(state, toplevel, true) else { return false; }

  if sync {
    srv.commit_desktop(tx, state);
  }

  return true;
}

// Moves a mapped toplevel (and its popup group) to the bottom of the paint stack without changing focus.
fn lower_window(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  toplevel: ds::Handle,
  sync: bool = true,
) -> bool {
  guard srv.restack_window_edge(state, toplevel, false) else { return false; }

  if sync {
    srv.commit_desktop(tx, state);
  }

  return true;
}

// Places a mapped toplevel (and its popup group) directly above `sibling`'s group in paint order.
fn place_window_above(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  toplevel: ds::Handle,
  sibling: ds::Handle,
  sync: bool = true,
) -> bool {
  guard srv.restack_window_relative(state, toplevel, sibling, true) else { return false; }

  if sync {
    srv.commit_desktop(tx, state);
  }

  return true;
}

// Places a mapped toplevel (and its popup group) directly below `sibling` in paint order.
fn place_window_below(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  toplevel: ds::Handle,
  sibling: ds::Handle,
  sync: bool = true,
) -> bool {
  guard srv.restack_window_relative(state, toplevel, sibling, false) else { return false; }

  if sync {
    srv.commit_desktop(tx, state);
  }

  return true;
}

// Assigns desktop keyboard focus to a live visible mapped toplevel without altering stacking order.
fn set_focus(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  toplevel: ds::Handle,
  sync: bool = true,
) -> bool {
  var handle = ds::Handle {};
  let surface = srv.resolve_window(state, toplevel, handle);
  guard surface && state.is_surface_visible(handle, surface) else { return false; }

  state.desktop.focus = toplevel;

  if sync {
    srv.commit_desktop(tx, state);
  }

  return true;
}

// Clears desktop keyboard focus without altering stacking order.
fn clear_focus(srv: server::Server&, tx: slice_pool<u8>&, state: State&, sync: bool = true) {
  state.desktop.focus = ds::Handle {};

  if sync {
    srv.commit_desktop(tx, state);
  }
}

// Sends `xdg_toplevel.close` to a live mapped toplevel without altering focus or stack state.
fn request_close(srv: server::Server&, tx: slice_pool<u8>&, state: State&, toplevel: ds::Handle) -> bool {
  let top = srv.open_toplevel(state, toplevel);
  var handle = ds::Handle {};
  guard top && state.mapped_root(toplevel, top, handle) != null else { return false; }

  xdg::send_toplevel_close(srv.out_buf, top.object_id);
  srv.queue_events(tx, top.client_slot);

  return !srv.clients[top.client_slot].closing;
}

// Resolves a live mapped root surface for `toplevel`, or returns `null` when stale or unmapped.
checkfree inline fn live_window_surface(state: State&, toplevel: ds::Handle) -> Surface? {
  var handle = ds::Handle {};
  return state.mapped_root(toplevel, state.toplevels.live_slot(toplevel), handle);
}

// Places a newly mapped toplevel's effective geometry at `(x, y)` without bumping revision a second time.
// Call during initial map handling; use `move_window` for post-map relocation.
fn place_toplevel(state: State&, toplevel: ds::Handle, x: i32, y: i32) -> bool {
  let surface = state.live_window_surface(toplevel);
  return surface != null && surface.position_window(x, y);
}

// Returns a zero-copy nullable borrow of `toplevel`'s committed window geometry, or `null` if stale.
fn window_geometry(state: State&, toplevel: ds::Handle) -> const geom::Rect? {
  let surface = state.live_window_surface(toplevel);
  guard surface else { return null; }

  return surface.window.geometry;
}
