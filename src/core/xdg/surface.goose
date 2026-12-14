// Lifecycle, configure tracking, role validation, and dispatch for xdg_surface.
namespace core;

// Reports whether `xdg_surface` has a toplevel or popup handle set.
//
// **Parameters**
//
// - `xdg_surface` — `xdg_surface` entity to inspect.
//
// **Returns**
//
// `true` if `xdg_surface.toplevel` or `xdg_surface.popup` is set.
// `false` if roleless.
fn has_xdg_role(xdg_surface: XdgSurface&) -> bool {
  is_set(xdg_surface.toplevel) || is_set(xdg_surface.popup)
}

// Validates that `call.handle` is a live roleless `xdg_surface` whose `wl_surface` permits `desired`.
// Posts `already_constructed` or `wm_base.role` on conflict so callers can proceed directly to role creation.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `xdg_surface`, `surface`, and `wm_base` pools.
// - `call` — Request metadata targeting the `xdg_surface` receiving a role.
// - `desired` — Role kind (`XdgToplevel` or `XdgPopup`) being constructed.
//
// **Returns**
//
// Underlying `wl_surface` handle and `true` if role construction may proceed, or `(Handle {}, false)` on error.
fn validate_new_role(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  desired: SurfaceRole,
) -> Handle, bool {
  // if xdg_surface handle is stale, abort without posting an error
  guard is_live(state.xdg_surfaces, call.handle) else { return Handle {}, false; }

  let xdg_surface .= state.xdg_surfaces[call.handle.slot];

  // if xdg_surface already has a toplevel or popup role, post already_constructed error
  guard !has_xdg_role(xdg_surface) else {
    post_error(srv, tx, call, xdg::SURFACE_ERROR_ALREADY_CONSTRUCTED, "xdg_surface already has a role");
    return Handle {}, false;
  }

  let surface_handle = xdg_surface.surface;
  if is_live(state.surfaces, surface_handle) {
    let existing = state.surfaces[surface_handle.slot].role;

    // if wl_surface was previously assigned a different permanent role, post wm_base.role error
    guard existing == SurfaceRole.None || existing == desired else {
      let err_id = wm_error_target(state, call.handle, call.obj_id);
      wire::post_error(
        srv,
        tx,
        call.client_slot,
        err_id,
        xdg::WM_BASE_ERROR_ROLE,
        "wl_surface already has a different role",
      );
      return Handle {}, false;
    }
  }

  return surface_handle, true;
}

// Creates an `xdg_surface` bound to an existing `wl_surface` and links it to its parent `xdg_wm_base`.
// Rejects invalid surfaces, duplicate xdg objects and pending or committed buffers.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `wm_base`, `surface`, and `xdg_surface` pools.
// - `call` — Request metadata targeting the parent `xdg_wm_base`.
// - `req` — Decoded `xdg_wm_base.get_xdg_surface` request carrying `id` and `surface`.
fn create_xdg_surface(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: xdg::WmBaseGetXdgSurface,
) {
  // if wm_base handle is stale, do nothing
  guard is_live(state.wm_bases, call.handle);

  let surface_handle, surf_ok = resolve_object(srv, state, call.client_slot, req.surface, ObjectKind.Surface);

  // if req.surface is unbound, wrong type, or defunct, post wm_base.role error
  guard surf_ok else {
    post_error(srv, tx, call, xdg::WM_BASE_ERROR_ROLE, "invalid wl_surface");
    return;
  }

  // if wl_surface already owns an xdg_surface, post wm_base.role error
  guard !is_set(state.surfaces[surface_handle.slot].xdg_surface) else {
    post_error(srv, tx, call, xdg::WM_BASE_ERROR_ROLE, "wl_surface already has an xdg_surface");
    return;
  }

  let surface .= state.surfaces[surface_handle.slot];
  guard !is_set(surface.image) && !is_live(state.shm_buffers, surface.attachment.buffer) else {
    post_error(srv, tx, call, xdg::WM_BASE_ERROR_INVALID_SURFACE_STATE, "surface already has a buffer");
    return;
  }

  let handle = next_handle(state.xdg_surfaces, state.free_xdg_surfaces);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    req.id,
    wire::Object.XdgSurface { slot: handle.slot, gen: handle.gen },
    call.version,
  );

  // reuse the configure array in place instead of clearing 64 event records
  if state.free_xdg_surfaces.len > 0 {
    let _ = state.free_xdg_surfaces.pop();
  } else {
    state.xdg_surfaces.push(XdgSurface {});
  }

  let xdg_surface .= state.xdg_surfaces[handle.slot];
  xdg_surface.active = true;
  xdg_surface.gen = handle.gen;
  xdg_surface.client_slot = call.client_slot;
  xdg_surface.object_id = req.id;
  xdg_surface.wm_base = call.handle;
  xdg_surface.surface = surface_handle;
  xdg_surface.toplevel = Handle {};
  xdg_surface.popup = Handle {};
  reset_role_state(xdg_surface);
  state.live_xdg_surfaces += 1;

  state.surfaces[surface_handle.slot].xdg_surface = handle;
  state.wm_bases[call.handle.slot].live_surfaces += 1;
}

// Destroys an `xdg_surface` after verifying its toplevel or popup role object was already destroyed,
// unlinks it from `wl_surface` and `xdg_wm_base`, and removes its wire object entry.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `xdg_surface`, `surface`, and `wm_base` pools.
// - `call` — Request metadata targeting the `xdg_surface` to destroy.
fn destroy_xdg_surface(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  // if xdg_surface handle is stale, do nothing
  guard is_live(state.xdg_surfaces, call.handle);

  let surface_handle = state.xdg_surfaces[call.handle.slot].surface;
  let wm_handle = state.xdg_surfaces[call.handle.slot].wm_base;

  // if a toplevel or popup role object is still attached, post defunct_role_object error
  guard !has_xdg_role(state.xdg_surfaces[call.handle.slot]) else {
    post_error(srv, tx, call, xdg::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT, "xdg_surface destroyed before its role object");
    return;
  }

  if is_live(state.surfaces, surface_handle)
    && same_handle(state.surfaces[surface_handle.slot].xdg_surface, call.handle)
  {
    state.surfaces[surface_handle.slot].xdg_surface = Handle {};
  }

  if is_live(state.wm_bases, wm_handle) && state.wm_bases[wm_handle.slot].live_surfaces > 0 {
    state.wm_bases[wm_handle.slot].live_surfaces -= 1;
  }

  release_slot(state.xdg_surfaces, state.free_xdg_surfaces, state.live_xdg_surfaces, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
}

// Stages the visible window geometry rectangle on a role-assigned `xdg_surface`.
// Posts `not_constructed` if no role exists or `invalid_size` if width or height is `<= 0`.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `xdg_surface` pool.
// - `call` — Request metadata targeting the `xdg_surface`.
// - `req` — Decoded `xdg_surface.set_window_geometry` request carrying `x`, `y`, `width`, `height`.
fn stage_window_geometry(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: xdg::SurfaceSetWindowGeometry,
) {
  // if xdg_surface handle is stale, do nothing
  guard is_live(state.xdg_surfaces, call.handle);

  let xdg_surface .= state.xdg_surfaces[call.handle.slot];

  // if no toplevel or popup role has been constructed yet, post not_constructed error
  guard has_xdg_role(xdg_surface) else {
    post_error(srv, tx, call, xdg::SURFACE_ERROR_NOT_CONSTRUCTED, "xdg_surface has no role constructed");
    return;
  }

  // if geometry width or height is <= 0, post invalid_size error
  guard req.width > 0 && req.height > 0 else {
    post_error(srv, tx, call, xdg::SURFACE_ERROR_INVALID_SIZE, "window geometry width and height must be positive");
    return;
  }

  xdg_surface.geometry_changed = true;
  xdg_surface.pending_geometry = geom::rect(req.x, req.y, req.width, req.height);
}

// Decodes and executes `xdg_surface` requests (`destroy`, `get_toplevel`, `get_popup`, geometry, `ack_configure`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_surface` object and entity handle.
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_xdg_surface(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::SURFACE_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, report bad args
      guard xdg::decode_surface_destroy(reader) else { return DispatchResult.BadArgs; }

      destroy_xdg_surface(srv, tx, state, call);
    },
    xdg::SURFACE_REQ_GET_TOPLEVEL => {
      let req, ok = xdg::decode_surface_get_toplevel(reader);

      // if get_toplevel payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      create_toplevel(srv, tx, state, call, req.id);
    },
    xdg::SURFACE_REQ_GET_POPUP => {
      let req, ok = xdg::decode_surface_get_popup(reader);

      // if get_popup payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      create_popup(srv, tx, state, call, req);
    },
    xdg::SURFACE_REQ_SET_WINDOW_GEOMETRY => {
      let req, ok = xdg::decode_surface_set_window_geometry(reader);

      // if set_window_geometry payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      stage_window_geometry(srv, tx, state, call, req);
    },
    xdg::SURFACE_REQ_ACK_CONFIGURE => {
      let req, ok = xdg::decode_surface_ack_configure(reader);

      // if ack_configure payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      if ack_configure(srv, tx, state, call, req.serial) {
        emit_role_configure(srv, tx, state, call.client_slot, call.handle);
      }
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
