// Xdg popup coordinates are relative to the committed parent window geometry.
namespace core;

// Anchor and gravity share the same nine compass directions.
fn mirror(direction: u32) -> u32 {
  return match direction {
    xdg::POSITIONER_ANCHOR_TOP => xdg::POSITIONER_ANCHOR_BOTTOM,
    xdg::POSITIONER_ANCHOR_BOTTOM => xdg::POSITIONER_ANCHOR_TOP,
    xdg::POSITIONER_ANCHOR_LEFT => xdg::POSITIONER_ANCHOR_RIGHT,
    xdg::POSITIONER_ANCHOR_RIGHT => xdg::POSITIONER_ANCHOR_LEFT,
    xdg::POSITIONER_ANCHOR_TOP_LEFT => xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT,
    xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT => xdg::POSITIONER_ANCHOR_TOP_LEFT,
    xdg::POSITIONER_ANCHOR_BOTTOM_LEFT => xdg::POSITIONER_ANCHOR_TOP_RIGHT,
    xdg::POSITIONER_ANCHOR_TOP_RIGHT => xdg::POSITIONER_ANCHOR_BOTTOM_LEFT,
    _ => xdg::POSITIONER_ANCHOR_NONE,
  };
}

struct Axis {
  parent: i32,
  origin: i64,
  extent: i32,
}

// Work in parent-relative coordinates and apply flip, slide and resize in that order.
fn constrain_axis(pos: i32, flipped: i32, size: i32, axis: Axis, flags: u32) -> i32, i32 {
  var offset = pos as i64;
  var length = size as i64;
  let low = -axis.origin;
  let high = low + axis.extent;
  if axis.extent > 0 && (offset < low || offset + length > high) {
    if (flags & xdg::POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_X) != 0 &&
      flipped >= low && flipped + length <= high { offset = flipped; }
    if (flags & xdg::POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X) != 0 {
      offset = max(low, min(offset, high - length));
    }
    if (flags & xdg::POSITIONER_CONSTRAINT_ADJUSTMENT_RESIZE_X) != 0 {
      let end = min(high, offset + length);
      offset = max(low, min(offset, high - 1));
      length = max(1, end - offset);
    }
  }
  return geom::clamp_i32(max(-length, min(offset, axis.parent))), length as i32;
}

fn popup_bounds(state: State&, popup: XdgPopup&) -> geom::Rect {
  let rules .= popup.rules;
  let x, y = popup_position(rules);
  let raw = geom::rect(x, y, rules.width, rules.height);
  let parent = live_slot(state.xdg_surfaces, popup.parent);
  guard parent else { return raw; }
  let surface = live_slot(state.surfaces, parent.surface);
  guard surface && is_set(surface.window.toplevel) else { return raw; }

  var flipped = popup.rules;
  flipped.anchor = mirror(rules.anchor);
  flipped.gravity = mirror(rules.gravity);
  let fx, fy = popup_position(flipped);
  let win .= surface.window;
  let flags = rules.constraint_adjustment;
  let left, width = constrain_axis(x, fx, rules.width, Axis {
    parent: win.geometry.width,
    origin: win.anchor_x + surface.offset_x,
    extent: state.output.width
  }, flags);
  let top, height = constrain_axis(y, fy, rules.height, Axis {
    parent: win.geometry.height,
    origin: win.anchor_y + surface.offset_y,
    extent: state.output.height
  }, flags >> 1);
  return geom::rect(left, top, width, height);
}

// Parents always precede their children. A single walk also moves nested descendants.
fn follow_popups(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, handle: Handle) {
  let first = live_slot(state.surfaces, handle);
  guard first;
  var next = first.window.above;
  while is_set(next) {
    let current = live_slot(state.surfaces, next);
    guard current && same_handle(current.window.toplevel, first.window.toplevel) else { break; }
    let shell = live_slot(state.xdg_surfaces, current.xdg_surface);
    guard shell else { break; }
    let popup = live_slot(state.popups, shell.popup);
    guard popup else { break; }
    let parent = live_slot(state.xdg_surfaces, popup.parent);
    guard parent else { break; }
    let surface = live_slot(state.surfaces, parent.surface);
    guard surface else { break; }
    let win .= current.window;
    win.anchor_x = surface.window.anchor_x + surface.offset_x + popup.rect.x;
    win.anchor_y = surface.window.anchor_y + surface.offset_y + popup.rect.y;
    win.visual.x = geom::clamp_i32(win.anchor_x - win.geometry.x + current.offset_x);
    win.visual.y = geom::clamp_i32(win.anchor_y - win.geometry.y + current.offset_y);
    update_membership(srv, tx, state, next, win);
    sync_tree_geometry(srv, tx, state, next, 0);
    next = win.above;
  }
}
