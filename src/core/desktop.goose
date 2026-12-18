// Committed toplevels, in paint order. Only the dispatch thread changes this list.
namespace core;

struct Window {
  toplevel: Handle = Handle {},
  above: Handle = Handle {},
  below: Handle = Handle {},
  anchor_x: i64 = 0,
  anchor_y: i64 = 0,
  geometry: geom::Rect = geom::Rect {},
  visual: geom::Rect = geom::Rect {},
  member: bool = false,
}

struct Desktop {
  bottom: Handle = Handle {},
  top: Handle = Handle {},
  revision: u64 = 0,
  focus: Handle = Handle {},
}

enum Action {
  Move,
  Raise,
  Focus,
  Close,
}

struct Command {
  revision: u64,
  target: Handle,
  action: Action,
  x: i32 = 0,
  y: i32 = 0,
}

struct Hit {
  revision: u64,
  target: Handle = Handle {},
  surface: Handle = Handle {},
  x: i32 = 0,
  y: i32 = 0,
  grip: bool = false,
}

// Tests committed surface-local input, independently of opacity and window geometry.
//
// **Parameters**
//
// - `srv` supplies live connection state.
// - `state` owns the bottom-to-top stack and committed regions.
// - `x` is the horizontal desktop coordinate.
// - `y` is the vertical desktop coordinate.
//
// **Returns**
//
// The current revision and topmost accepting window with local coordinates,
// or the same revision and an unset target over the background.
fn hit_test(srv: wire::Server&, state: State&, x: i32, y: i32) -> Hit {
  var next = state.desktop.top;
  while is_set(next) {
    let handle = next;
    let surface = live_slot(state.surfaces, handle);
    guard surface else { break; }
    let win .= surface.window;
    next = win.below;
    if !surface.visible || srv.clients[surface.client_slot].closing { continue; }

    let dx = (x as i64) - win.visual.x;
    let dy = (y as i64) - win.visual.y;
    if dx < 0 || dy < 0 || dx >= win.visual.width || dy >= win.visual.height { continue; }

    let regions .= surface.current;
    if !regions.default_input && !geom::region_contains(regions.input, dx as i32, dy as i32) { continue; }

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
  return Hit {
    revision: state.desktop.revision,
    ..
  };
}

// Surface links keep removal constant-time even if both xdg objects retired first.
fn unlink_window(state: State&, win: const Window&) {
  let above = live_slot(state.surfaces, win.above);
  let below = live_slot(state.surfaces, win.below);
  if above { above.window.below = win.below; } else { state.desktop.top = win.below; }
  if below { below.window.above = win.above; } else { state.desktop.bottom = win.above; }
}

fn stack_on_top(state: State&, handle: Handle, win: Window&) {
  let previous = live_slot(state.surfaces, state.desktop.top);
  if previous { previous.window.above = handle; } else { state.desktop.bottom = handle; }
  win.below = state.desktop.top;
  win.above = Handle {};
  state.desktop.top = handle;
  state.desktop.focus = win.toplevel;
}

// Publish only after the commit has acquired its image and callback batch.
fn publish_window(state: State&, handle: Handle, top: Handle, geometry: geom::Rect) {
  let surface = live_slot(state.surfaces, handle);
  guard surface;
  let image = live_slot(state.shm_images, surface.image);
  guard image;
  let size = geom::logical_size(surface.mapping, geom::Size {
    width: image.width,
    height: image.height
  });

  let win .= surface.window;
  if !is_set(win.toplevel) {
    // preserve the initial surface origin until policy places the window geometry
    win.toplevel = top;
    win.anchor_x = geometry.x;
    win.anchor_y = geometry.y;
    stack_on_top(state, handle, win);
  }

  win.geometry = geometry;
  win.visual = geom::rect(
    geom::clamp_i32(win.anchor_x - geometry.x + surface.offset_x),
    geom::clamp_i32(win.anchor_y - geometry.y + surface.offset_y),
    size.width, size.height,
  );
  state.desktop.revision += 1;
}

// A disconnect may already have released either xdg object.
fn forget_window(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, handle: Handle, notify: bool) {
  let surface = live_slot(state.surfaces, handle);
  guard surface && is_set(surface.window.toplevel);

  let win = surface.window;
  if same_handle(state.seat.drag.surface, handle) {
    state.seat.drag = Drag {};
    state.seat.buttons.clear();
  }
  if notify && win.member { send_crossing(srv, tx, state, handle, false); }
  unlink_window(state, win);
  surface.window = Window {};
  if same_handle(state.desktop.focus, win.toplevel) {
    let next = live_slot(state.surfaces, state.desktop.top);
    state.desktop.focus = if next { next.window.toplevel } else { Handle {} };
  }
  state.desktop.revision += 1;
  if notify { sync_focus(srv, tx, state); }
}

// Applies one trusted internal action to a mapped toplevel at the observed revision.
//
// **Parameters**
//
// - `srv` owns the live connection.
// - `tx` holds output membership and close events.
// - `state` owns the desktop transaction.
// - `cmd` names the expected revision, toplevel and action. Move places the window geometry.
//
// **Returns**
//
// True for an accepted command. Stale and unavailable targets leave the desktop unchanged.
// Close requests a client response and leaves the window mapped until unmap.
fn apply_command(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, cmd: Command) -> bool {
  guard cmd.revision == state.desktop.revision else { return false; }
  let top = live_slot(state.toplevels, cmd.target);
  guard top && !srv.clients[top.client_slot].closing && !srv.clients[top.client_slot].peer_hup else { return false; }

  let shell = live_slot(state.xdg_surfaces, top.xdg_surface);
  guard shell else { return false; }
  let handle = shell.surface;
  let surface = live_slot(state.surfaces, handle);
  guard surface && surface.visible && same_handle(surface.window.toplevel, cmd.target) else { return false; }
  let win .= surface.window;

  match cmd.action {
    Move => {
      let x = (cmd.x as i64) - win.geometry.x;
      let y = (cmd.y as i64) - win.geometry.y;
      guard x == geom::clamp_i32(x) && y == geom::clamp_i32(y) else { return false; }
      win.anchor_x = (cmd.x as i64) - surface.offset_x;
      win.anchor_y = (cmd.y as i64) - surface.offset_y;
      win.visual.x = x as i32;
      win.visual.y = y as i32;
      update_membership(srv, tx, state, handle, win);
      follow_popups(srv, tx, state, handle);
    },
    Raise => {
      raise_group(state, handle, win);
    },
    Focus => { state.desktop.focus = cmd.target; },
    Close => {
      xdg::send_toplevel_close(srv.out_buf, top.object_id);
      wire::queue_events(srv, tx, top.client_slot);
      return !srv.clients[top.client_slot].closing;
    },
  }
  state.desktop.revision += 1;
  sync_focus(srv, tx, state);
  return true;
}
