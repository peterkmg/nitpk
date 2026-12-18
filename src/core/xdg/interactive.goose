// Pointer-driven shell operations borrow one live press from the logical seat.
namespace core;

import src.log.log;

struct Drag {
  surface: Handle = Handle {},
  x: i32 = 0,
  y: i32 = 0,
  bounds: geom::Rect = geom::Rect {},
  edges: u32 = 0,
}

struct Resize {
  rect: geom::Rect = geom::Rect {},
  edges: u32 = 0,
  active: bool = false,
}

fn owns_seat(srv: wire::Server&, slot: i32, id: u32) -> bool {
  let obj = wire::lookup_object(srv, slot, id);
  guard obj else { return false; }
  return match obj.obj {
    Seat => true,
    _ => false,
  };
}

fn owns_press(srv: wire::Server&, seat: Seat&, slot: i32, serial: u32) -> bool {
  let owner = seat.pointer.client;
  return serial != 0 && serial == seat.grab_serial && seat.buttons.len > 0 &&
    owner.slot == slot && owner.gen == srv.clients[slot].gen;
}

// Trace only the owned metadata. Client control characters must not escape the log line.
fn trace_drag(top: XdgToplevel&, edges: u32) {
  guard log::enabled(log::Level.Trace);
  var title: u8[..256] = [];
  var app: u8[..256] = [];
  for ch in top.title { title.push(if ch < 32 || ch == 127 { 63 } else { ch }); }
  for ch in top.app_id { app.push(if ch < 32 || ch == 127 { 63 } else { ch }); }
  log::trace("xdg", "interactive grab") {
    it.uint("edges", edges).str("app_id", app).str("title", title);
  };
}

fn start_drag(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call,
  req: xdg::ToplevelResize) {
    let edges = req.edges;
    let seat .= state.seat;
    guard !is_set(seat.popup) && owns_seat(srv, call.client_slot, req.seat) &&
      owns_press(srv, seat, call.client_slot, req.serial);
    let root_h = subsurface_root(state, seat.pointer.surface);
    let surface = live_slot(state.surfaces, root_h);
    guard surface && surface.role == SurfaceRole.XdgToplevel && same_handle(surface.window.toplevel, call.handle);
    let top = live_slot(state.toplevels, call.handle);
    guard top && !top.requested_fullscreen && !top.requested_maximized;

    let win .= surface.window;
    let bounds = geom::rect(geom::clamp_i32(win.anchor_x + surface.offset_x),
      geom::clamp_i32(win.anchor_y + surface.offset_y), win.geometry.width, win.geometry.height);
    trace_drag(top, edges);
    seat.drag = Drag {
      surface: root_h,
      x: seat.x,
      y: seat.y,
      bounds: bounds,
      edges: edges
    };
    send_pointer(srv, tx, state, PointerEvent.Leave {
      serial: allocate_serial(state)
    });
    seat.pointer = Focus {};
    seat.cursor = Handle {};
    seat.grab_serial = 0;

    if edges != 0 {
      top.resize = Resize {
        rect: bounds,
        edges: edges,
        active: true
      };
      emit_toplevel_configure(srv, tx, state, call.client_slot, top.xdg_surface, call.handle);
    }
  }

fn resize_dimension(value: i64, lower: i32, upper: i32) -> i32 {
  let limit = if upper > 0 { upper } else { 2147483647 };
  return min(limit, max(max(lower, 1), geom::clamp_i32(value)));
}

fn drag_motion(srv: wire::Server&, tx: slice_pool<u8>&, state: State&) {
  let drag = state.seat.drag;
  let surface = live_slot(state.surfaces, drag.surface);
  guard surface;
  let target = surface.window.toplevel;
  let top = live_slot(state.toplevels, target);
  guard top;

  let dx = ((state.seat.x as i64) - drag.x) / 256;
  let dy = ((state.seat.y as i64) - drag.y) / 256;
  let edges = drag.edges;
  if edges == 0 {
    let _ = apply_command(srv, tx, state, Command {
      action: Action.Move,
      target: target,
      revision: state.desktop.revision,
      x: geom::clamp_i32(drag.bounds.x + dx),
      y: geom::clamp_i32(drag.bounds.y + dy)
    });
    return;
  }

  let limits = top.current_limits;
  var rect = drag.bounds;
  if (edges & (xdg::TOPLEVEL_RESIZE_EDGE_LEFT | xdg::TOPLEVEL_RESIZE_EDGE_RIGHT)) != 0 {
    let delta = if (edges & xdg::TOPLEVEL_RESIZE_EDGE_LEFT) != 0 { -dx } else { dx };
    rect.width = resize_dimension(rect.width + delta, limits.minimum.width, limits.maximum.width);
  }
  if (edges & (xdg::TOPLEVEL_RESIZE_EDGE_TOP | xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM)) != 0 {
    let delta = if (edges & xdg::TOPLEVEL_RESIZE_EDGE_TOP) != 0 { -dy } else { dy };
    rect.height = resize_dimension(rect.height + delta, limits.minimum.height, limits.maximum.height);
  }
  if rect.width == top.resize.rect.width && rect.height == top.resize.rect.height { return; }
  top.resize.rect = rect;
  emit_toplevel_configure(srv, tx, state, top.client_slot, top.xdg_surface, target);
}

fn finish_drag(srv: wire::Server&, tx: slice_pool<u8>&, state: State&) {
  let drag = state.seat.drag;
  state.seat.drag = Drag {};
  state.seat.buttons.clear();
  guard drag.edges != 0;
  let surface = live_slot(state.surfaces, drag.surface);
  guard surface;
  let target = surface.window.toplevel;
  let top = live_slot(state.toplevels, target);
  guard top;
  top.resize.active = false;
  emit_toplevel_configure(srv, tx, state, top.client_slot, top.xdg_surface, target);
}
