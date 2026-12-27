// Committed toplevels, in paint order. Only the dispatch thread changes this list.
namespace wayland;

import .desktop_ops;

struct Window {
  toplevel: ds::Handle = ds::Handle {},
  // paint-stack neighbors (`prev` = below, `next` = above)
  link: ds::HandleLink = ds::HandleLink {},
  anchor_x: i64 = 0,
  anchor_y: i64 = 0,
  geometry: geom::Rect = geom::Rect {},
  visual: geom::Rect = geom::Rect {},
  member: bool = false,
  caption: Caption = Caption {},
  frame: DecorationSnapshot = DecorationSnapshot {},
}

struct Desktop {
  // bottom-to-top paint stack (`first` = bottom, `last` = top)
  stack: ds::HandleList = ds::HandleList {},
  revision: u64 = 0,
  focus: ds::Handle = ds::Handle {},
}

struct Hit {
  revision: u64,
  target: ds::Handle = ds::Handle {},
  surface: ds::Handle = ds::Handle {},
  x: i32 = 0,
  y: i32 = 0,
  grip: bool = false,
  frame: bool = false,
  edges: u32 = 0,
}

// Lifecycle and client-request events emitted by protocol state machines so the compositor owns policy.
enum WindowEvent {
  Mapped { toplevel: ds::Handle, surface: ds::Handle, geometry: geom::Rect },
  Unmapped { toplevel: ds::Handle, surface: ds::Handle, was_focused: bool },
  MoveRequest { toplevel: ds::Handle, surface: ds::Handle },
  ResizeRequest { toplevel: ds::Handle, surface: ds::Handle, edges: u32 },
  MaximizeRequest { toplevel: ds::Handle, want: bool },
  FullscreenRequest { toplevel: ds::Handle, want: bool, output: u32 },
  MinimizeRequest { toplevel: ds::Handle },
  WindowMenuRequest { toplevel: ds::Handle, surface: ds::Handle, x: i32, y: i32 },
  TitleChanged { toplevel: ds::Handle },
  AppIdChanged { toplevel: ds::Handle },
}

// Summary of one unmapped root toplevel collected during client teardown.
struct UnmapRecord {
  toplevel: ds::Handle = ds::Handle {},
  surface: ds::Handle = ds::Handle {},
  was_focused: bool = false,
}

// Exposes a mapped surface's desktop paint-stack link to `HandleList` operations.
inline fn ds::node_link(surface: wayland::Surface&, lane: i64) -> HandleLink& {
  let _ = lane;
  return surface.window.link;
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
fn hit_test(srv: server::Server&, state: State&, x: i32, y: i32) -> Hit {
  let point = HitPoint { x, y };

  var next = state.desktop.stack.last;
  while next.is_set() {
    let handle = next;
    let surface = state.surfaces.live_slot(handle);
    guard surface else { break; }

    next = surface.window.link.prev;

    let hit = srv.hit_test_tree(state, handle, surface, point, 0);
    if hit.surface.is_set() || hit.frame { return hit; }
  }

  return Hit { revision: state.desktop.revision, .. };
}

// Returns the topmost visible mapped root toplevel handle, skipping popups and hidden roots.
fn top_toplevel(state: State&) -> ds::Handle {
  var next = state.desktop.stack.last;
  while next.is_set() {
    let surface = state.surfaces.live_slot(next);
    guard surface else { break; }
    if surface.role == SurfaceRole.XdgToplevel && surface.visible { return surface.window.toplevel; }
    next = surface.window.link.prev;
  }
  return ds::Handle {};
}

// Walks mapped root toplevels from top to bottom without allocating, invoking `Visit(toplevel)`.
fn visit_toplevels_top_down<Visit>(state: State&) {
  var next = state.desktop.stack.last;
  while next.is_set() {
    let surface = state.surfaces.live_slot(next);
    guard surface else { break; }

    let below = surface.window.link.prev;
    if surface.role == SurfaceRole.XdgToplevel {
      Visit(surface.window.toplevel);
    }

    next = below;
  }
}

// Publishes committed window geometry and links a newly mapped window onto the stack.
// Returns `true` when this commit transitions the surface from unmapped to mapped.
fn publish_window(state: State&, handle: ds::Handle, top: ds::Handle, geometry: geom::Rect) -> bool {
  let surface = state.surfaces.live_slot(handle);
  guard surface else { return false; }

  let image = state.shm_images.live_slot(surface.image);
  guard image else { return false; }

  let size = surface.mapping.logical_size(geom::Size { width: image.width, height: image.height });

  let win .= surface.window;

  let initial_map = !win.toplevel.is_set();
  if initial_map {
    // default to preserving the initial surface origin; compositor may reposition on Mapped
    win.toplevel = top;
    win.anchor_x = geometry.x;
    win.anchor_y = geometry.y;
    state.desktop.stack.list_push_back(state.surfaces, handle, surface);
  }

  win.geometry = geometry;
  win.visual = geom::Rect {
    x: geom::clamp_i32(win.anchor_x - geometry.x + surface.offset_x),
    y: geom::clamp_i32(win.anchor_y - geometry.y + surface.offset_y),
    width: size.width,
    height: size.height,
  };

  state.desktop.revision += 1;

  return initial_map;
}

// Unlinks a mapped surface from the desktop stack and clears drag/focus references without deciding fallback focus.
fn unlink_mapped_window(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  handle: ds::Handle,
  notify: bool,
) -> UnmapRecord {
  let surface = state.surfaces.live_slot(handle);
  guard surface && surface.window.toplevel.is_set() else { return UnmapRecord {}; }

  let is_root = surface.role == SurfaceRole.XdgToplevel;
  let win = surface.window;

  if state.seat.drag.surface.same_handle(handle) {
    state.seat.drag = Drag {};
    state.seat.buttons.clear();
  }

  if notify && win.member {
    srv.send_crossing(tx, state, handle, false);
  }

  let _ = srv.unmap_subtree_children(tx, state, handle, notify, 0);
  state.desktop.stack.list_unlink(state.surfaces, handle, surface);
  state.release_caption(surface.window);
  surface.window = Window {};
  state.desktop.revision += 1;

  if !is_root { return UnmapRecord {}; }

  let was_focused = state.desktop.focus.same_handle(win.toplevel);
  if was_focused {
    state.desktop.focus = ds::Handle {};
  }

  return UnmapRecord {
    toplevel: win.toplevel,
    surface: handle,
    was_focused: was_focused,
  };
}

// Emits `WindowEvent.Unmapped` for a non-empty `UnmapRecord`.
inline fn emit_unmapped<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  rec: UnmapRecord,
) {
  if !rec.toplevel.is_set() { return; }

  OnWindow(srv, tx, state, WindowEvent.Unmapped {
    toplevel: rec.toplevel,
    surface: rec.surface,
    was_focused: rec.was_focused,
  });
}

// Delivers `WindowEvent.Unmapped` for a previously unlinked window and reconciles seat focus.
fn notify_unmapped<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  rec: UnmapRecord,
  notify: bool,
) {
  srv.emit_unmapped(tx, state, rec, OnWindow);

  if notify {
    srv.sync_focus(tx, state);
  }
}
