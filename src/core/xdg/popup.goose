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
  let pos_h, pos_ok = resolve_object(srv, state, call.client_slot, pos_obj_id, ObjectKind.XdgPositioner);

  // if positioner is missing, wrong type, defunct, or incomplete, post invalid_positioner error
  guard pos_ok && is_positioner_complete(state.positioners[pos_h.slot]) else {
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

  return pos_h, true;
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

  let parent_h, parent_ok = resolve_object(srv, state, call.client_slot, parent_obj_id, ObjectKind.XdgSurface);

  // if parent is missing, wrong type, defunct, or self-parented, post invalid_popup_parent
  guard parent_ok && !same_handle(parent_h, call.handle) else {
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

  return parent_h, true;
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
  let surf_h, role_ok = check_xdg_role_slot(srv, tx, state, call, SurfaceRole.XdgPopup);

  // if xdg_surface is stale, already has a role, or surface role conflicts, abort
  guard role_ok;

  let wm_err_id = wm_error_target(state, call.handle, call.obj_id);
  let pos_h, pos_ok = resolve_popup_positioner(srv, tx, state, call, wm_err_id, req.positioner);

  // if positioner validation failed, error was already posted so return
  guard pos_ok;

  let parent_h, parent_ok = resolve_popup_parent(srv, tx, state, call, wm_err_id, req.parent);

  // if parent validation failed, error was already posted so return
  guard parent_ok;

  let pos .= state.positioners[pos_h.slot];
  let pop_x, pop_y = compute_popup_pos(pos);
  let pop_rect = Rect {
    x: pop_x,
    y: pop_y,
    width: pos.width,
    height: pos.height
  };

  let h = peek_next_handle(state.popups, state.free_popups);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    req.id,
    wire::Object.XdgPopup { slot: h.slot, gen: h.gen },
    call.version,
  );

  commit_slot(
    state.popups,
    state.free_popups,
    state.live_popups,
    XdgPopup {
      active: true,
      gen: h.gen,
      client_slot: call.client_slot,
      object_id: req.id,
      xdg_surface: call.handle,
      parent: parent_h,
      rect: pop_rect,
    },
  );

  state.xdg_surfaces[call.handle.slot].popup = h;
  if has_slot(state.surfaces, surf_h) {
    state.surfaces[surf_h.slot].role = SurfaceRole.XdgPopup;
  }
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
// - `xdg_h` — Validated handle to the owning `xdg_surface`.
// - `pop_h` — Validated handle to the attached `xdg_popup`.
fn emit_popup_configure(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  xdg_h: Handle,
  pop_h: Handle,
) {
  let serial, ok = begin_configure(state, xdg_h);

  // if unacked serial queue is full, configure was marked deferred so return
  guard ok;

  let pop .= state.popups[pop_h.slot];
  xdg::send_popup_configure(srv.out_buf, pop.object_id, pop.rect.x, pop.rect.y, pop.rect.width, pop.rect.height);
  finish_configure(srv, tx, state, client_slot, xdg_h, serial);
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
  guard has_slot(state.popups, call.handle);

  let xdg_h = state.popups[call.handle.slot].xdg_surface;

  // enforce topmost-popup destruction order: no active child popup may reference this surface
  for other in state.popups {
    if other.active && same_handle(other.parent, xdg_h) {
      let wm_err_id = wm_error_target(state, xdg_h, call.obj_id);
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

  if has_slot(state.xdg_surfaces, xdg_h) && same_handle(state.xdg_surfaces[xdg_h.slot].popup, call.handle) {
    state.xdg_surfaces[xdg_h.slot].popup = Handle {};
    reset_xdg_configure_state(state.xdg_surfaces[xdg_h.slot]);
  }

  release_handle_slot(state.popups, state.free_popups, state.live_popups, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
}

// Decodes and executes `xdg_popup` requests (`destroy` and `grab`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_popup` object and entity handle.
// - `r` — Payload reader positioned at the request arguments.
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_popup(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  r: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::POPUP_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, report bad args
      guard xdg::decode_popup_destroy(r) else { return DispatchResult.BadArgs; }

      destroy_popup(srv, tx, state, call);
    },
    xdg::POPUP_REQ_GRAB => {
      let _, ok = xdg::decode_popup_grab(r);

      // if grab payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
