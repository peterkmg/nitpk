// Pointer-driven shell operations borrow one live press from the logical seat.
namespace wayland;

import src.log.log;

// Active pointer-driven move (`edges == 0`) or resize (`edges != 0`) session.
struct Drag {
  surface: ds::Handle = ds::Handle {},
  x: i32 = 0,
  y: i32 = 0,
  bounds: geom::Rect = geom::Rect {},
  edges: u32 = 0,
}

// In-progress interactive resize target tracked on an `XdgToplevel`.
struct Resize {
  rect: geom::Rect = geom::Rect {},
  edges: u32 = 0,
  active: bool = false,
}

// Resolves the root toplevel surface under the pointer if it matches `toplevel_handle` and is live.
fn resolve_drag_root(state: State&, toplevel_handle: ds::Handle) -> ds::Handle {
  let root_h = state.subsurface_root(state.seat.pointer.surface);
  let surface = state.surfaces.live_slot(root_h);

  guard surface
    && surface.role == SurfaceRole.XdgToplevel
    && surface.window.toplevel.same_handle(toplevel_handle)
    && state.toplevels.is_live(toplevel_handle) else { return ds::Handle {}; }

  return root_h;
}

// Validates authority for an interactive move/resize request and notifies `OnWindow`.
// The compositor approves by calling `accept_interactive_drag` synchronously from `OnWindow`.
fn request_drag<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: xdg::ToplevelResize,
) {
  let edges = req.edges;
  let seat .= state.seat;

  guard !seat.popup.is_set()
    && srv.owns_seat(call.client_slot, req.seat)
    && srv.owns_press(seat, call.client_slot, req.serial);

  let root_h = state.resolve_drag_root(call.handle);
  guard root_h.is_set();

  if edges == 0 {
    OnWindow(srv, tx, state, WindowEvent.MoveRequest {
      toplevel: call.handle,
      surface: root_h,
    });
  } else {
    OnWindow(srv, tx, state, WindowEvent.ResizeRequest {
      toplevel: call.handle,
      surface: root_h,
      edges: edges,
    });
  }
}

// Send the current resize state while the role still has a live configure queue.
fn configure_resize(srv: server::Server&, tx: slice_pool<u8>&, state: State&, top: XdgToplevel&) {
  let shell = state.xdg_surfaces.live_slot(top.xdg_surface);
  guard shell;

  srv.emit_toplevel_configure(tx, state, top.client_slot, shell, top);
}

// Starts a validated interactive move (`edges == 0`) or resize (`edges != 0`) after compositor approval.
// Compositors enforce their own maximized/fullscreen eligibility (e.g. rejecting or detaching first).
fn accept_interactive_drag(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  toplevel_handle: ds::Handle,
  edges: u32,
) -> bool {
  let seat .= state.seat;
  guard !seat.popup.is_set() && seat.grab_serial != 0 && seat.buttons.len > 0 else { return false; }
  guard state.resolve_drag_root(toplevel_handle).is_set() else { return false; }
  return srv.start_drag(tx, state, toplevel_handle, edges);
}

// Compositor chrome owns the press without minting a client grab serial.
fn start_drag(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  toplevel_handle: ds::Handle,
  edges: u32,
) -> bool {
  let seat .= state.seat;

  var root_h = ds::Handle {};
  let top = srv.open_toplevel(state, toplevel_handle);
  let surface = state.mapped_root(toplevel_handle, top, root_h);
  guard surface && top else { return false; }

  let win .= surface.window;
  let bounds = geom::Rect {
    x: geom::clamp_i32(win.anchor_x + surface.offset_x),
    y: geom::clamp_i32(win.anchor_y + surface.offset_y),
    width: win.geometry.width,
    height: win.geometry.height,
  };

  log::trace("xdg", "interactive grab") {
    it.uint("edges", edges)
      .sanitized_str("app_id", top.app_id)
      .sanitized_str("title", top.title);
  };

  seat.drag = Drag { surface: root_h, x: seat.x, y: seat.y, bounds: bounds, edges: edges };

  srv.send_pointer(tx, state, PointerEvent.Leave { serial: state.allocate_serial() });

  seat.pointer = Focus {};
  seat.cursor = ds::Handle {};
  seat.grab_serial = 0;

  if edges != 0 {
    top.resize = Resize { rect: bounds, edges: edges, active: true };
    srv.configure_resize(tx, state, top);
  }

  return true;
}

// Maps an active resize-edge pair `(neg, pos)` to its signed delta direction (`-1`, `1`, or `0`).
fn edge_sign(edges: u32, neg: u32, pos: u32) -> i64 {
  if (edges & neg) != 0 { return -1; }
  if (edges & pos) != 0 { return 1; }

  return 0;
}

// Applies a signed resize delta along one axis, clamping to `[max(lower, 1), upper]`.
fn resize_axis(extent: i32, delta: i64, sign: i64, lower: i32, upper: i32) -> i32 {
  if sign == 0 { return extent; }

  let limit = if upper > 0 { upper } else { geom::I32_MAX as i32 };
  return min(limit, max(max(lower, 1), geom::clamp_i32(extent + sign * delta)));
}

// Updates an active interactive move or resize from the latest pointer position.
fn drag_motion(srv: server::Server&, tx: slice_pool<u8>&, state: State&) {
  let drag = state.seat.drag;
  let surface = state.surfaces.live_slot(drag.surface);
  guard surface;

  let target = surface.window.toplevel;

  let dx = ((state.seat.x as i64) - drag.x) / WL_FIXED_SCALE;
  let dy = ((state.seat.y as i64) - drag.y) / WL_FIXED_SCALE;

  let edges = drag.edges;
  if edges == 0 {
    let x = geom::clamp_i32(drag.bounds.x + dx);
    let y = geom::clamp_i32(drag.bounds.y + dy);
    // fractional pointer motion can leave the window at the same logical pixel
    if surface.window.anchor_x + surface.offset_x == x && surface.window.anchor_y + surface.offset_y == y {
      return;
    }

    // validate the reverse mapping while retaining the drag's live root
    let owner = srv.open_toplevel(state, target);
    guard owner else { return; }
    let shell = state.xdg_surfaces.live_slot(owner.xdg_surface);
    guard shell && shell.surface.same_handle(drag.surface) && surface.position_window(x, y) else { return; }

    srv.sync_moved_window(tx, state, drag.surface, surface);
    srv.commit_desktop(tx, state);
    return;
  }

  let top = state.toplevels.live_slot(target);
  guard top;
  let limits = top.current_limits;
  var rect = drag.bounds;

  let sx = edge_sign(edges, xdg::TOPLEVEL_RESIZE_EDGE_LEFT, xdg::TOPLEVEL_RESIZE_EDGE_RIGHT);
  let sy = edge_sign(edges, xdg::TOPLEVEL_RESIZE_EDGE_TOP, xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM);
  rect.width = resize_axis(rect.width, dx, sx, limits.minimum.width, limits.maximum.width);
  rect.height = resize_axis(rect.height, dy, sy, limits.minimum.height, limits.maximum.height);

  if rect.width == top.resize.rect.width && rect.height == top.resize.rect.height { return; }

  top.resize.rect = rect;

  srv.configure_resize(tx, state, top);
}

// Ends the active interactive drag and sends the final non-resizing configure when resizing.
fn finish_drag(srv: server::Server&, tx: slice_pool<u8>&, state: State&) {
  let drag = state.seat.drag;
  state.seat.drag = Drag {};
  state.seat.buttons.clear();

  guard drag.edges != 0;

  let surface = state.surfaces.live_slot(drag.surface);
  guard surface;

  let target = surface.window.toplevel;
  let top = state.toplevels.live_slot(target);
  guard top;

  top.resize.active = false;
  srv.configure_resize(tx, state, top);
}
