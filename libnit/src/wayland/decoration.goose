// A plain frame is the area between two rectangles. Paint and hit testing use the same edges.
namespace wayland;

import .caption;

struct FrameStyle {
  title: i32 = 0,
  border: i32 = 0,
  rgb: u32 = 0,
}

struct DecorationSnapshot {
  caption: u64 = 0,
  rgb: u32 = 0,
  outer: geom::Rect = geom::Rect {},
  inner: geom::Rect = geom::Rect {},
}

// Cache surface-local edges so moving a window does not rebuild its decoration.
fn refresh_frame(state: State&, win: Window&, decorated: bool) {
  let prev = win.frame;
  if !decorated {
    if prev.outer.width > 0 {
      state.release_caption(win);
      win.frame = DecorationSnapshot {};
      state.frame_rebuilds += 1;
    }
    return;
  }

  let inner = win.geometry;
  let border = state.frame_style.border;
  let title = state.frame_style.title;
  if prev.inner.x == inner.x
    && prev.inner.y == inner.y
    && prev.inner.width == inner.width
    && prev.inner.height == inner.height
    && prev.rgb == state.frame_style.rgb
    && prev.outer.width > 0
    && prev.inner.x - prev.outer.x == border
    && prev.inner.y - prev.outer.y == title {
      return;
  }

  let outer = geom::Rect {
    x: geom::clamp_i32((inner.x as i64) - border),
    y: geom::clamp_i32((inner.y as i64) - title),
    width: geom::clamp_i32((inner.width as i64) + border + border),
    height: geom::clamp_i32((inner.height as i64) + title + border),
  };
  win.frame = DecorationSnapshot { caption: prev.caption, outer: outer, inner: inner, rgb: state.frame_style.rgb };
  state.frame_rebuilds += 1;
}

// Publish a style change once for all mapped server-decorated windows.
//
// **Parameters**
//
// - `srv` — Server owning the focused client.
// - `tx` — Event storage for any resulting pointer crossing.
// - `state` — Committed window stack.
// - `style` — Logical title and border extents supplied by the shell.
fn set_frame_style(srv: server::Server&, tx: slice_pool<u8>&, state: State&, style: FrameStyle) {
  guard style.title > 0 && style.border >= 0;
  let old = state.frame_style;
  if old.title == style.title && old.border == style.border && old.rgb == style.rgb { return; }

  state.frame_style = style;
  let before = state.frame_rebuilds;
  var next = state.desktop.stack.first;
  while next.is_set() {
    let surface = state.surfaces.live_slot(next);
    guard surface else { break; }

    let win .= surface.window;
    next = win.link.next;
    if win.frame.outer.width > 0 { state.refresh_frame(win, true); }
  }

  if before != state.frame_rebuilds { srv.commit_desktop(tx, state); }
}

// Return a move (zero edges) or resize target only inside the painted ring.
fn frame_hit(frame: DecorationSnapshot, x: i64, y: i64) -> u32, bool {
  let outer = frame.outer;
  guard x >= outer.x
    && y >= outer.y
    && x < (outer.x as i64) + outer.width
    && y < (outer.y as i64) + outer.height else { return 0, false; }

  let inner = frame.inner;
  var edges: u32 = 0;
  if x < inner.x { edges |= xdg::TOPLEVEL_RESIZE_EDGE_LEFT; }
  if x >= (inner.x as i64) + inner.width { edges |= xdg::TOPLEVEL_RESIZE_EDGE_RIGHT; }
  if y >= (inner.y as i64) + inner.height { edges |= xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM; }

  if y < inner.y {
    if y - outer.y < min(inner.x - outer.x, (inner.y - outer.y) / 2) { edges |= xdg::TOPLEVEL_RESIZE_EDGE_TOP; }
    return edges, true;
  }
  return edges, edges != 0;
}
