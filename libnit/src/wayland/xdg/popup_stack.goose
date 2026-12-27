// Each toplevel owns a popup stack in creation order, including unmapped roles.
namespace wayland;

// Validates and activates an explicit `xdg_popup.grab` on the topmost popup of a toplevel stack.
fn grab_popup(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: xdg::PopupGrab) {
  let popup = state.popups.live_slot(call.handle);
  guard popup && !popup.dismissed;

  let shell = state.xdg_surfaces.live_slot(popup.xdg_surface);
  guard shell;

  let surface = state.surfaces.live_slot(shell.surface);
  guard surface;

  guard !surface.image.is_set() && !popup.grabbed else {
    post_error(srv, tx, call, xdg::POPUP_ERROR_INVALID_GRAB, "late or repeated popup grab");
    return;
  }

  let parent = state.xdg_surfaces.live_slot(popup.parent);
  guard parent;

  let ancestor = state.popups.live_slot(parent.popup);
  if ancestor && !ancestor.grabbed {
    srv.post_error(
      tx,
      call.client_slot,
      state.wm_error_target(popup.xdg_surface, call.obj_id),
      xdg::WM_BASE_ERROR_INVALID_POPUP_PARENT,
      "parent popup has no explicit grab"
    );

    return;
  }

  let seat .= state.seat;
  let top = state.toplevels.live_slot(popup.root);
  let nested = if ancestor { parent.popup.same_handle(seat.popup) } else { !seat.popup.is_set() };
  let valid_stack = top && top.last_popup.same_handle(call.handle) && nested && !seat.drag.surface.is_set();
  guard valid_stack && srv.owns_input_serial(state, call.client_slot, req.seat, req.serial, popup.root) else {
    srv.dismiss_through(tx, state, call.handle, true);
    return;
  }

  popup.grabbed = true;
  seat.popup = call.handle;

  srv.sync_focus(tx, state);
}

// Unmaps one dismissed popup surface, releases its committed image, and retires its frame callbacks.
// Leaves pending attachment intact so a paused SHM copy still releases its buffer when resumed.
fn dismiss_popup_surface(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  xdg_surface: ds::Handle,
  client_slot: i32,
) {
  let shell = state.xdg_surfaces.live_slot(xdg_surface);
  guard shell;

  let surf_h = shell.surface;
  let _ = srv.unlink_mapped_window(tx, state, surf_h, true);

  let surface = state.surfaces.live_slot(surf_h);
  guard surface;

  // a replacement commit may still be paused on a private SHM copy
  state.release_content(surface.image);
  surface.image = ds::Handle {};
  srv.retire_surface_callbacks(tx, state, surf_h, client_slot, true);
}

// Pops popups from `root` in reverse creation order until `stop_at` (or all popups if `stop_at` is empty).
// Keeps the role objects inert until the client destroys them.
fn dismiss_popup_stack(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  root: ds::Handle,
  stop_at: ds::Handle,
  notify_stop: bool,
) -> bool {
  let top = state.toplevels.live_slot(root);
  guard top && top.last_popup.is_set() else { return false; }

  loop {
    let current = top.last_popup;
    let popup = state.popups.live_slot(current);
    guard popup else { break; }

    top.last_popup = popup.previous;
    popup.dismissed = true;

    if state.seat.popup.same_handle(current) {
      let parent = state.xdg_surfaces.live_slot(popup.parent);
      state.seat.popup = if parent { parent.popup } else { ds::Handle {} };
      state.seat.grab_serial = 0;
      state.seat.key_serial = 0;
    }

    let final = current.same_handle(stop_at);
    if (!final || notify_stop) && !srv.clients[popup.client_slot].closing {
      xdg::send_popup_popup_done(srv.out_buf, popup.object_id);
      srv.queue_events(tx, popup.client_slot);
    }

    srv.dismiss_popup_surface(tx, state, popup.xdg_surface, popup.client_slot);

    if final { break; }
  }

  return true;
}

// Pops in reverse creation order through `handle`, even when a parent goes away before its children.
fn dismiss_through(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  handle: ds::Handle,
  notify: bool,
  refocus: bool = true,
) {
  let last = state.popups.live_slot(handle);
  guard last && !last.dismissed;

  if srv.dismiss_popup_stack(tx, state, last.root, handle, notify) && refocus {
    srv.sync_focus(tx, state);
  }
}

// Dismisses every live popup owned by toplevel `root` in reverse creation order.
fn dismiss_popups(srv: server::Server&, tx: slice_pool<u8>&, state: State&, root: ds::Handle, refocus: bool = false) {
  if srv.dismiss_popup_stack(tx, state, root, ds::Handle {}, true) && refocus {
    srv.sync_focus(tx, state);
  }
}

// Dismisses the popup tree owning the active seat grab, if any.
fn dismiss_grab(srv: server::Server&, tx: slice_pool<u8>&, state: State&) {
  let popup = state.popups.live_slot(state.seat.popup);
  if popup { srv.dismiss_popups(tx, state, popup.root, true); }
}

// The topmost mapped grabbing popup takes precedence over desktop keyboard focus.
fn popup_focus(state: State&) -> ds::Handle {
  var next = state.seat.popup;
  while next.is_set() {
    let popup = state.popups.live_slot(next);
    guard popup else { break; }

    let shell = state.xdg_surfaces.live_slot(popup.xdg_surface);
    guard shell else { break; }

    let surface = state.surfaces.live_slot(shell.surface);
    if surface
      && surface.window.toplevel.is_set()
      && state.is_surface_visible(shell.surface, surface) {
        return shell.surface;
    }

    let parent = state.xdg_surfaces.live_slot(popup.parent);
    guard parent else { break; }

    next = parent.popup;
  }

  return ds::Handle {};
}

// Siblings may commit their first buffers in a different order than their role creation.
fn popup_predecessor(state: State&, previous: ds::Handle, parent: ds::Handle) -> ds::Handle {
  var next = previous;
  while next.is_set() {
    let popup = state.popups.live_slot(next);
    guard popup else { break; }

    let shell = state.xdg_surfaces.live_slot(popup.xdg_surface);
    if shell {
      let surface = state.surfaces.live_slot(shell.surface);
      if surface && surface.window.toplevel.is_set() { return shell.surface; }
    }

    next = popup.previous;
  }

  return parent;
}

// Inserts a newly mapped popup above its predecessor in the desktop stack and updates popup positions.
fn publish_popup(srv: server::Server&, tx: slice_pool<u8>&, state: State&, handle: ds::Handle, geometry: geom::Rect) {
  let popup = state.popups.live_slot(handle);
  guard popup && !popup.dismissed;

  let shell = state.xdg_surfaces.live_slot(popup.xdg_surface);
  guard shell;

  let parent = state.xdg_surfaces.live_slot(popup.parent);
  guard parent;

  let surface = state.surfaces.live_slot(shell.surface);
  guard surface;

  let win .= surface.window;
  if !win.toplevel.is_set() {
    let below_h = state.popup_predecessor(popup.previous, parent.surface);
    guard state.surfaces.is_live(below_h);

    win.toplevel = popup.root;
    state.desktop.stack.list_insert_after(state.surfaces, shell.surface, surface, below_h);
  }

  let _ = state.publish_window(shell.surface, popup.root, geometry);
  srv.follow_popups(tx, state, parent.surface);
}

// A dismissed popup cannot remap. A paused commit still owns its completed copy
// until the client's dispatch turn resumes, even if the pointer dismissed it first.
fn discard_dismissed(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call) -> bool {
  let surface = state.surfaces.live_slot(call.handle);
  guard surface else { return false; }

  let shell = state.xdg_surfaces.live_slot(surface.xdg_surface);
  guard shell else { return false; }

  let popup = state.popups.live_slot(shell.popup);
  guard popup && popup.dismissed else { return false; }

  let slot = call.client_slot;
  srv.discard_ready_shm_copy(state, slot);
  state.cancel_dma_wait(slot);

  if surface.attachment.kind == AttachmentKind.Replace {
    let buffer = state.buffers.live_slot(surface.attachment.buffer);
    if buffer && buffer.imported.is_set() {
      state.queue_idle(buffer.imported);
    } else {
      srv.send_shm_buffer_release(tx, state, surface.attachment.buffer);
    }
  }

  state.clear_surface_content(call.handle);
  srv.retire_surface_callbacks(tx, state, call.handle, slot, true);

  return true;
}
