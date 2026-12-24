// Lifecycle, configure emission, and request dispatch for xdg_popup.
namespace wayland;

// Core xdg_popup entity storing parent surface linkage and computed popup geometry.
struct XdgPopup {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  xdg_surface: ds::Handle = ds::Handle {},
  parent: ds::Handle = ds::Handle {},
  root: ds::Handle = ds::Handle {},
  previous: ds::Handle = ds::Handle {},
  rules: XdgPositioner = XdgPositioner {},
  dismissed: bool = false,
  grabbed: bool = false,
  rect: geom::Rect = geom::Rect {},
}

// Validates and resolves the `xdg_positioner` object referenced by `xdg_surface.get_popup`,
// posting `wm_base.invalid_positioner` if missing, wrong type, defunct, or incomplete.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the positioner pool.
// - `call` — Request metadata targeting the popup's `xdg_surface`.
// - `wm_err_id` — Target `xdg_wm_base` object ID for protocol errors.
// - `pos_obj_id` — Client object ID of the `xdg_positioner` to validate.
//
// **Returns**
//
// The complete positioner, or `null` after posting an error.
fn resolve_popup_positioner(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  wm_err_id: u32,
  pos_obj_id: u32,
) -> XdgPositioner? {
  let positioner_handle, pos_ok = srv.resolve_object(state, call.client_slot, pos_obj_id, ObjectKind.XdgPositioner);
  let positioner = state.positioners.live_slot(positioner_handle);

  // if positioner is missing, wrong type, defunct, or incomplete, post invalid_positioner error
  guard pos_ok && positioner && positioner.is_positioner_complete() else {
    srv.post_error(
      tx,
      call.client_slot,
      wm_err_id,
      xdg::WM_BASE_ERROR_INVALID_POSITIONER,
      "invalid or incomplete xdg_positioner",
    );

    return null;
  }

  return positioner;
}

// Validates and resolves the parent `xdg_surface` referenced by `xdg_surface.get_popup`,
// posting `wm_base.invalid_popup_parent` if null, unknown, wrong type, defunct, or self-parented.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `xdg_surface` pool.
// - `call` — Request metadata targeting the popup's own `xdg_surface` (rejected as self-parent).
// - `wm_err_id` — Target `xdg_wm_base` object ID for protocol errors.
// - `parent_obj_id` — Client object ID of the parent `xdg_surface`.
//
// **Returns**
//
// Validated parent handle and `true`, or `(Handle {}, false)` after posting an error.
fn resolve_popup_parent(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  wm_err_id: u32,
  parent_obj_id: u32,
) -> ds::Handle, bool {
  guard parent_obj_id != 0 else {
    srv.post_error(
      tx,
      call.client_slot,
      wm_err_id,
      xdg::WM_BASE_ERROR_INVALID_POPUP_PARENT,
      "popup requires a valid parent xdg_surface",
    );

    return ds::Handle {}, false;
  }

  let parent_handle, parent_ok = srv.resolve_object(state, call.client_slot, parent_obj_id, ObjectKind.XdgSurface);
  guard parent_ok && !parent_handle.same_handle(call.handle) else {
    srv.post_error(
      tx,
      call.client_slot,
      wm_err_id,
      xdg::WM_BASE_ERROR_INVALID_POPUP_PARENT,
      "invalid popup parent",
    );

    return ds::Handle {}, false;
  }

  return parent_handle, true;
}

fn popup_root(state: State&, parent_handle: ds::Handle, rules: XdgPositioner&) -> ds::Handle, bool, bool {
  let parent = state.xdg_surfaces.live_slot(parent_handle);
  guard parent else { return ds::Handle {}, false, false; }

  let size = parent.current_geometry;
  let anchor = rules.anchor_rect;

  if size.width > 0
    && (anchor.x < 0
      || anchor.y < 0
      || (anchor.x as i64) + anchor.width > size.width
      || (anchor.y as i64) + anchor.height > size.height) {
        return ds::Handle {}, false, false;
  }

  let ancestor = state.popups.live_slot(parent.popup);
  if ancestor { return ancestor.root, ancestor.dismissed, true; }

  return parent.toplevel, false, true;
}

// Constructs an `xdg_popup` role object on `call.handle` after validating role exclusivity,
// positioner completeness, and parent `xdg_surface`, snapshotting the positioner rules.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `xdg_surface`, `surface`, `positioner`, and `popup` pools.
// - `call` — Request metadata targeting the popup's `xdg_surface`.
// - `req` — Decoded `xdg_surface.get_popup` request carrying `id`, `parent`, and `positioner`.
fn create_popup(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: xdg::SurfaceGetPopup) {
  let surface_handle, role_ok = srv.validate_new_role(tx, state, call, SurfaceRole.XdgPopup);
  guard role_ok;

  let wm_err_id = state.wm_error_target(call.handle, call.obj_id);
  let positioner = srv.resolve_popup_positioner(tx, state, call, wm_err_id, req.positioner);
  guard positioner;

  let parent_handle, parent_ok = srv.resolve_popup_parent(tx, state, call, wm_err_id, req.parent);
  guard parent_ok;

  let root, dismissed, valid = state.popup_root(parent_handle, positioner);
  guard valid else {
    srv.post_error(
      tx,
      call.client_slot,
      wm_err_id,
      xdg::WM_BASE_ERROR_INVALID_POSITIONER,
      "anchor rectangle outside parent geometry"
    );
    return;
  }

  let top = state.toplevels.live_slot(root);
  guard top else {
    srv.post_error(
      tx,
      call.client_slot,
      wm_err_id,
      xdg::WM_BASE_ERROR_INVALID_POPUP_PARENT,
      "popup parent has no live toplevel"
    );
    return;
  }

  let handle = state.popups.next_handle();
  guard srv.bind_object(tx, call.client_slot, req.id, server::Object.XdgPopup {
    slot: handle.slot, gen: handle.gen
  }, call.version);

  state.popups.commit_slot(XdgPopup {
    active: true,
    gen: handle.gen,
    client_slot: call.client_slot,
    object_id: req.id,
    xdg_surface: call.handle,
    parent: parent_handle,
    root: root,
    previous: top.last_popup,
    rules: positioner,
    ..
  });

  let xdg_surface = state.xdg_surfaces.live_slot(call.handle);
  if xdg_surface { xdg_surface.popup = handle; }
  let surface = state.surfaces.live_slot(surface_handle);
  if surface { surface.role = SurfaceRole.XdgPopup; }

  top.last_popup = handle;
  if dismissed { srv.dismiss_through(tx, state, handle, true); }

  log::debug("wayland", "created popup") {
    it.int("client", call.client_slot)
      .uint("object", req.id)
      .int("parent", parent_handle.slot);
  };
}

// Emits `xdg_popup.configure` followed by `xdg_surface.configure`, or defers emission
// when the surface's 64-entry unacked configure serial queue is full.
//
// **Parameters**
//
// - `srv` — Wire server owning the staging buffer.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning serial counter, `xdg_surface`, and `popup` pools.
// - `client_slot` — Owning client slot index.
// - `shell` owns the configure queue.
// - `initial` is the live role attached to that surface.
fn emit_popup_configure(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  shell: XdgSurface&,
  initial: XdgPopup&,
) {
  guard !initial.dismissed;

  initial.rect = state.popup_bounds(initial);

  let rect = initial.rect;
  let popup_id = initial.object_id;
  let serial, ok = state.begin_configure(shell, XdgConfigure { rect: rect, .. });
  guard ok;

  xdg::send_popup_configure(srv.out_buf, popup_id, rect.x, rect.y, rect.width, rect.height);

  srv.finish_configure(tx, client_slot, shell.object_id, serial);
}

// Destroys an `xdg_popup` after verifying no child popup still references its `xdg_surface`,
// resets its `xdg_surface` configure state, and removes its wire object entry.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `popup` and `xdg_surface` pools.
// - `call` — Request metadata targeting the `xdg_popup` to destroy.
fn destroy_popup(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  let popup = state.popups.live_slot(call.handle);
  guard popup;

  let xdg_handle = popup.xdg_surface;

  let top = state.toplevels.live_slot(popup.root);
  if !popup.dismissed && top {
    guard top.last_popup.same_handle(call.handle) else {
      srv.post_error(
        tx,
        call.client_slot,
        state.wm_error_target(xdg_handle, call.obj_id),
        xdg::WM_BASE_ERROR_NOT_THE_TOPMOST_POPUP,
        "destroy the topmost popup first"
      );

      return;
    }

    srv.dismiss_through(tx, state, call.handle, false);
  }

  let xdg_surface = state.xdg_surfaces.live_slot(xdg_handle);
  if xdg_surface && xdg_surface.popup.same_handle(call.handle) {
    let surface_handle = xdg_surface.surface;
    xdg_surface.popup = ds::Handle {};
    xdg_surface.reset_role_state();
    state.clear_surface_content(surface_handle);
  }

  state.popups.release_slot(call.handle);
  srv.destroy_object(tx, call.client_slot, call.obj_id, true);

  log::debug("wayland", "destroyed popup") {
    it.int("client", call.client_slot)
      .uint("object", call.obj_id);
  };
}

// Decodes and executes `xdg_popup` requests (`destroy` and `grab`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_popup` object and entity handle.
// - `reader` — Payload reader positioned at the request arguments.
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_popup(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::POPUP_REQ_DESTROY => {
      guard xdg::decode_popup_destroy(reader) else { return DispatchResult.BadArgs; }

      srv.destroy_popup(tx, state, call);
    },
    xdg::POPUP_REQ_GRAB => {
      let req, ok = xdg::decode_popup_grab(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.grab_popup(tx, state, call, req);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
