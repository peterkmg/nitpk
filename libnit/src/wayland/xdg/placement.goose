// Xdg popup coordinates are relative to the committed parent window geometry.
namespace wayland;

struct Axis {
  parent: i32,
  origin: i64,
  extent: i32,
}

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

// Work in parent-relative coordinates and apply flip, slide and resize in that order.
fn constrain_axis(pos: i32, flipped: i32, size: i32, axis: Axis, flags: u32) -> i32, i32 {
  var offset = pos as i64;
  var length = size as i64;

  let low = -axis.origin;
  let high = low + axis.extent;

  if axis.extent > 0 && (offset < low || offset + length > high) {
    if (flags & xdg::POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_X) != 0
      && flipped >= low
      && flipped + length <= high {
        offset = flipped;
    }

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

  let x, y = rules.popup_position();
  let raw = geom::Rect { x: x, y: y, width: rules.width, height: rules.height };
  let parent = state.xdg_surfaces.live_slot(popup.parent);
  guard parent else { return raw; }

  let surface = state.surfaces.live_slot(parent.surface);
  guard surface && surface.window.toplevel.is_set() else { return raw; }

  var flipped = popup.rules;
  flipped.anchor = mirror(rules.anchor);
  flipped.gravity = mirror(rules.gravity);

  let fx, fy = flipped.popup_position();
  let win .= surface.window;
  let flags = rules.constraint_adjustment;

  let left, width = constrain_axis(x, fx, rules.width, Axis {
    parent: win.geometry.width,
    origin: win.anchor_x + surface.offset_x,
    extent: state.output.logical_extent().width
  }, flags);

  let top, height = constrain_axis(y, fy, rules.height, Axis {
    parent: win.geometry.height,
    origin: win.anchor_y + surface.offset_y,
    extent: state.output.logical_extent().height
  }, flags >> 1);

  return geom::Rect { x: left, y: top, width: width, height: height };
}

// Parents always precede their children. A single walk also moves nested descendants.
fn follow_popups(srv: server::Server&, tx: slice_pool<u8>&, state: State&, handle: ds::Handle) {
  let first = state.surfaces.live_slot(handle);
  guard first;

  var next = first.window.link.next;
  while next.is_set() {
    let current = state.surfaces.live_slot(next);
    guard current && current.window.toplevel.same_handle(first.window.toplevel) else { break; }

    let shell = state.xdg_surfaces.live_slot(current.xdg_surface);
    guard shell else { break; }

    let popup = state.popups.live_slot(shell.popup);
    guard popup else { break; }

    let parent = state.xdg_surfaces.live_slot(popup.parent);
    guard parent else { break; }

    let surface = state.surfaces.live_slot(parent.surface);
    guard surface else { break; }

    let win .= current.window;
    win.anchor_x = surface.window.anchor_x + surface.offset_x + popup.rect.x;
    win.anchor_y = surface.window.anchor_y + surface.offset_y + popup.rect.y;
    win.visual.x = geom::clamp_i32(win.anchor_x - win.geometry.x + current.offset_x);
    win.visual.y = geom::clamp_i32(win.anchor_y - win.geometry.y + current.offset_y);

    srv.update_membership(tx, state, next, win);
    srv.sync_tree_geometry(tx, state, next, 0);

    next = win.link.next;
  }
}
