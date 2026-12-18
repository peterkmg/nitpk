// Each toplevel owns a popup stack in creation order, including unmapped roles.
namespace core;

fn grab_popup(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: xdg::PopupGrab) {
  let popup = live_slot(state.popups, call.handle);
  guard popup && !popup.dismissed;
  let shell = live_slot(state.xdg_surfaces, popup.xdg_surface);
  guard shell;
  let surface = live_slot(state.surfaces, shell.surface);
  guard surface;
  guard !is_set(surface.image) && !popup.grabbed else {
    post_error(srv, tx, call, xdg::POPUP_ERROR_INVALID_GRAB, "late or repeated popup grab");
    return;
  }

  let parent = live_slot(state.xdg_surfaces, popup.parent);
  guard parent;
  let ancestor = live_slot(state.popups, parent.popup);
  if ancestor && !ancestor.grabbed {
    wire::post_error(srv, tx, call.client_slot, wm_error_target(state, popup.xdg_surface, call.obj_id),
      xdg::WM_BASE_ERROR_INVALID_POPUP_PARENT, "parent popup has no explicit grab");
    return;
  }

  let seat .= state.seat;
  let slot = call.client_slot;
  let key = req.serial != 0 && req.serial == seat.key_serial &&
    seat.keyboard.client.slot == slot && seat.keyboard.client.gen == srv.clients[slot].gen;
  let press = owns_press(srv, seat, slot, req.serial);
  let origin = live_slot(state.surfaces, if key { seat.keyboard.surface } else { seat.pointer.surface });
  let top = live_slot(state.toplevels, popup.root);
  let nested = if ancestor { same_handle(parent.popup, seat.popup) } else { !is_set(seat.popup) };
  guard top && same_handle(top.last_popup, call.handle) && nested && !is_set(seat.drag.surface) &&
    owns_seat(srv, slot, req.seat) &&
    (key || press) && origin && same_handle(origin.window.toplevel, popup.root) else {
      dismiss_through(srv, tx, state, call.handle, true);
      return;
  }
  popup.grabbed = true;
  seat.popup = call.handle;
  sync_focus(srv, tx, state);
}

// Pop in reverse creation order, even when the parent goes away before its children.
// Keep the role objects inert until the client destroys them.
fn dismiss_through(
  srv: wire::Server&, tx: slice_pool<u8>&, state: State&, handle: Handle, notify: bool, refocus: bool = true,
) {
  let last = live_slot(state.popups, handle);
  guard last && !last.dismissed;
  let top = live_slot(state.toplevels, last.root);
  guard top;
  loop {
    let current = top.last_popup;
    let popup = live_slot(state.popups, current);
    guard popup else { break; }
    top.last_popup = popup.previous;
    popup.dismissed = true;
    if same_handle(state.seat.popup, current) {
      let parent = live_slot(state.xdg_surfaces, popup.parent);
      state.seat.popup = if parent { parent.popup } else { Handle {} };
      state.seat.grab_serial = 0;
      state.seat.key_serial = 0;
    }
    let final = same_handle(current, handle);
    if (!final || notify) && !srv.clients[popup.client_slot].closing {
      xdg::send_popup_popup_done(srv.out_buf, popup.object_id);
      wire::queue_events(srv, tx, popup.client_slot);
    }
    let shell = live_slot(state.xdg_surfaces, popup.xdg_surface);
    if shell {
      let surface = live_slot(state.surfaces, shell.surface);
      if surface && is_set(surface.window.toplevel) {
        if surface.window.member { send_crossing(srv, tx, state, shell.surface, false); }
        let _ = unmap_subtree_children(srv, tx, state, shell.surface, true, 0);
        unlink_window(state, surface.window);
        surface.window = Window {};
        state.desktop.revision += 1;
      }
      if surface {
        // a replacement commit may still be paused on a private SHM copy
        release_shm_image(state, surface.image);
        surface.image = Handle {};
        retire_surface_callbacks(srv, tx, state, shell.surface, popup.client_slot, true);
      }
    }
    if final { break; }
  }
  if refocus { sync_focus(srv, tx, state); }
}

fn dismiss_popups(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, root: Handle, refocus: bool = false) {
  let top = live_slot(state.toplevels, root);
  guard top && is_set(top.last_popup);
  var first = top.last_popup;
  loop {
    let popup = live_slot(state.popups, first);
    guard popup && is_set(popup.previous) else { break; }
    first = popup.previous;
  }
  dismiss_through(srv, tx, state, first, true, refocus);
}

fn dismiss_grab(srv: wire::Server&, tx: slice_pool<u8>&, state: State&) {
  let popup = live_slot(state.popups, state.seat.popup);
  if popup { dismiss_popups(srv, tx, state, popup.root, true); }
}

// The topmost mapped grabbing popup takes precedence over desktop keyboard focus.
fn popup_focus(state: State&) -> Handle {
  var next = state.seat.popup;
  while is_set(next) {
    let popup = live_slot(state.popups, next);
    guard popup else { break; }
    let shell = live_slot(state.xdg_surfaces, popup.xdg_surface);
    guard shell else { break; }
    let surface = live_slot(state.surfaces, shell.surface);
    if surface && is_set(surface.window.toplevel) { return shell.surface; }
    let parent = live_slot(state.xdg_surfaces, popup.parent);
    guard parent else { break; }
    next = parent.popup;
  }
  return Handle {};
}

// Popup layers form a contiguous group above the root in the desktop list.
fn group_end(state: State&, first: Handle, root: Handle) -> Handle {
  var last = first;
  loop {
    let current = live_slot(state.surfaces, last);
    guard current else { break; }
    let next = live_slot(state.surfaces, current.window.above);
    guard next && same_handle(next.window.toplevel, root) else { break; }
    last = current.window.above;
  }
  return last;
}

fn raise_group(state: State&, first: Handle, win: Window&) {
  let last = group_end(state, first, win.toplevel);
  let end = live_slot(state.surfaces, last);
  guard end;
  state.desktop.focus = win.toplevel;
  if !is_set(end.window.above) { return; }
  let group = Window {
    below: win.below,
    above: end.window.above,
    ..
  };
  unlink_window(state, group);
  let previous = live_slot(state.surfaces, state.desktop.top);
  guard previous;
  previous.window.above = first;
  win.below = state.desktop.top;
  end.window.above = Handle {};
  state.desktop.top = last;
}

// Siblings may commit their first buffers in a different order than their role creation.
fn popup_predecessor(state: State&, previous: Handle, parent: Handle) -> Handle {
  var next = previous;
  while is_set(next) {
    let popup = live_slot(state.popups, next);
    guard popup else { break; }
    let shell = live_slot(state.xdg_surfaces, popup.xdg_surface);
    if shell {
      let surface = live_slot(state.surfaces, shell.surface);
      if surface && is_set(surface.window.toplevel) { return shell.surface; }
    }
    next = popup.previous;
  }
  return parent;
}

fn publish_popup(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, handle: Handle, geometry: geom::Rect) {
  let popup = live_slot(state.popups, handle);
  guard popup && !popup.dismissed;
  let shell = live_slot(state.xdg_surfaces, popup.xdg_surface);
  guard shell;
  let parent = live_slot(state.xdg_surfaces, popup.parent);
  guard parent;
  let surface = live_slot(state.surfaces, shell.surface);
  guard surface;
  let win .= surface.window;
  if !is_set(win.toplevel) {
    let last = popup_predecessor(state, popup.previous, parent.surface);
    let below = live_slot(state.surfaces, last);
    guard below;
    let above = live_slot(state.surfaces, below.window.above);
    win.toplevel = popup.root;
    win.above = below.window.above;
    win.below = last;
    below.window.above = shell.surface;
    if above { above.window.below = shell.surface; } else { state.desktop.top = shell.surface; }
  }
  publish_window(state, shell.surface, popup.root, geometry);
  follow_popups(srv, tx, state, parent.surface);
}

// A dismissed popup cannot remap. A paused commit still owns its completed copy
// until the client's dispatch turn resumes, even if the pointer dismissed it first.
fn discard_dismissed(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) -> bool {
  let surface = live_slot(state.surfaces, call.handle);
  guard surface else { return false; }
  let shell = live_slot(state.xdg_surfaces, surface.xdg_surface);
  guard shell else { return false; }
  let popup = live_slot(state.popups, shell.popup);
  guard popup && popup.dismissed else { return false; }

  let slot = call.client_slot;
  let ready = state.shm_workers.ready[slot];
  if ready.done && ready.gen == srv.clients[slot].gen {
    state.shm_workers.ready[slot] = ShmReadyCopy {};
    release_shm_image(state, ready.image);
  }
  if surface.attachment.kind == AttachmentKind.Replace {
    send_shm_buffer_release(srv, tx, state, surface.attachment.buffer);
  }
  clear_surface_content(state, call.handle);
  retire_surface_callbacks(srv, tx, state, call.handle, slot, true);
  return true;
}
