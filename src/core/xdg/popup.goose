// Lifecycle, configure emission, and request dispatch for xdg_popup.
namespace core;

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
// Validated positioner handle and `true`, or `(Handle {}, false)` after posting an error.
fn resolve_popup_positioner(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  wm_err_id: u32,
  pos_obj_id: u32,
) -> Handle, bool {
  let positioner_handle, pos_ok = resolve_object(srv, state, call.client_slot, pos_obj_id, ObjectKind.XdgPositioner);
  let positioner = live_slot(state.positioners, positioner_handle);

  // if positioner is missing, wrong type, defunct, or incomplete, post invalid_positioner error
  guard pos_ok && positioner && is_positioner_complete(positioner) else {
    wire::post_error(
      srv,
      tx,
      call.client_slot,
      wm_err_id,
      xdg::WM_BASE_ERROR_INVALID_POSITIONER,
      "invalid or incomplete xdg_positioner",
    );

    return Handle {}, false;
  }

  return positioner_handle, true;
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  wm_err_id: u32,
  parent_obj_id: u32,
) -> Handle, bool {
  // if parent_obj_id is null (unsupported in v1), post invalid_popup_parent error
  guard parent_obj_id != 0 else {
    wire::post_error(
      srv,
      tx,
      call.client_slot,
      wm_err_id,
      xdg::WM_BASE_ERROR_INVALID_POPUP_PARENT,
      "popup requires a valid parent xdg_surface",
    );

    return Handle {}, false;
  }

  let parent_handle, parent_ok = resolve_object(srv, state, call.client_slot, parent_obj_id, ObjectKind.XdgSurface);

  // if parent is missing, wrong type, defunct, or self-parented, post invalid_popup_parent
  guard parent_ok && !same_handle(parent_handle, call.handle) else {
    wire::post_error(
      srv,
      tx,
      call.client_slot,
      wm_err_id,
      xdg::WM_BASE_ERROR_INVALID_POPUP_PARENT,
      "invalid popup parent",
    );

    return Handle {}, false;
  }

  return parent_handle, true;
}

// Constructs an `xdg_popup` role object on `call.handle` after validating role exclusivity,
// positioner completeness, and parent `xdg_surface`, snapshotting the initial popup rectangle.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `xdg_surface`, `surface`, `positioner`, and `popup` pools.
// - `call` — Request metadata targeting the popup's `xdg_surface`.
// - `req` — Decoded `xdg_surface.get_popup` request carrying `id`, `parent`, and `positioner`.
fn create_popup(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: xdg::SurfaceGetPopup) {
  let surface_handle, role_ok = validate_new_role(srv, tx, state, call, SurfaceRole.XdgPopup);

  // if xdg_surface is stale, already has a role, or surface role conflicts, abort
  guard role_ok;

  let wm_err_id = wm_error_target(state, call.handle, call.obj_id);
  let positioner_handle, pos_ok = resolve_popup_positioner(srv, tx, state, call, wm_err_id, req.positioner);

  // if positioner validation failed, error was already posted so return
  guard pos_ok;

  let parent_handle, parent_ok = resolve_popup_parent(srv, tx, state, call, wm_err_id, req.parent);

  // if parent validation failed, error was already posted so return
  guard parent_ok;

  let positioner = live_slot(state.positioners, positioner_handle);
  guard positioner;

  let popup_x, popup_y = popup_position(positioner);
  let popup_rect = geom::rect(popup_x, popup_y, positioner.width, positioner.height);

  let handle = next_handle(state.popups, state.free_popups);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    req.id,
    wire::Object.XdgPopup { slot: handle.slot, gen: handle.gen },
    call.version,
  );

  commit_slot(
    state.popups,
    state.free_popups,
    state.live_popups,
    XdgPopup {
      active: true,
      gen: handle.gen,
      client_slot: call.client_slot,
      object_id: req.id,
      xdg_surface: call.handle,
      parent: parent_handle,
      rect: popup_rect,
    },
  );

  let xdg_surface = live_slot(state.xdg_surfaces, call.handle);
  if xdg_surface {
    xdg_surface.popup = handle;
  }

  let surface = live_slot(state.surfaces, surface_handle);
  if surface {
    surface.role = SurfaceRole.XdgPopup;
  }

  log::debug("core", "created popup") {
    it.int("client", call.client_slot).uint("object", req.id).int("parent", parent_handle.slot);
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
// - `xdg_handle` — Validated handle to the owning `xdg_surface`.
// - `popup_handle` — Validated handle to the attached `xdg_popup`.
fn emit_popup_configure(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  xdg_handle: Handle,
  popup_handle: Handle,
) {
  let initial = live_slot(state.popups, popup_handle);
  guard initial;

  let rect = initial.rect;
  let popup_id = initial.object_id;
  let serial, ok = begin_configure(state, xdg_handle, XdgConfigure {
    rect: rect,
    ..
  });

  // if unacked serial queue is full, configure was marked deferred so return
  guard ok;

  xdg::send_popup_configure(srv.out_buf, popup_id, rect.x, rect.y, rect.width, rect.height);
  finish_configure(srv, tx, state, client_slot, xdg_handle, serial);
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
fn destroy_popup(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  // if popup handle is stale, do nothing
  let popup = live_slot(state.popups, call.handle);
  guard popup;

  let xdg_handle = popup.xdg_surface;

  // enforce topmost-popup destruction order: no active child popup may reference this surface
  for other in state.popups {
    if other.active && same_handle(other.parent, xdg_handle) {
      let wm_err_id = wm_error_target(state, xdg_handle, call.obj_id);
      wire::post_error(
        srv,
        tx,
        call.client_slot,
        wm_err_id,
        xdg::WM_BASE_ERROR_NOT_THE_TOPMOST_POPUP,
        "xdg_popup destroyed before its child popup",
      );
      return;
    }
  }

  let xdg_surface = live_slot(state.xdg_surfaces, xdg_handle);
  if xdg_surface && same_handle(xdg_surface.popup, call.handle) {
    let surface_handle = xdg_surface.surface;
    xdg_surface.popup = Handle {};
    reset_role_state(xdg_surface);
    clear_surface_content(state, surface_handle);
  }

  release_slot(state.popups, state.free_popups, state.live_popups, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);

  log::debug("core", "destroyed popup") {
    it.int("client", call.client_slot).uint("object", call.obj_id);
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::POPUP_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, report bad args
      guard xdg::decode_popup_destroy(reader) else { return DispatchResult.BadArgs; }

      destroy_popup(srv, tx, state, call);
    },
    xdg::POPUP_REQ_GRAB => {
      let _, ok = xdg::decode_popup_grab(reader);

      // if grab payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
