// Lifecycle, configure tracking, role validation, and dispatch for xdg_surface.
namespace core;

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
fn check_xdg_role_slot(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  desired: SurfaceRole,
) -> Handle, bool {
  // if xdg_surface handle is stale, abort without posting an error
  guard has_slot(state.xdg_surfaces, call.handle) else { return Handle {}, false; }

  let xs .= state.xdg_surfaces[call.handle.slot];

  // if xdg_surface already has a toplevel or popup role, post already_constructed error
  guard !is_valid(xs.toplevel) && !is_valid(xs.popup) else {
    post_error(srv, tx, call, xdg::SURFACE_ERROR_ALREADY_CONSTRUCTED, "xdg_surface already has a role");
    return Handle {}, false;
  }

  let surf_h = xs.surface;
  if has_slot(state.surfaces, surf_h) {
    let existing = state.surfaces[surf_h.slot].role;
    let conflict = match desired {
      XdgToplevel => match existing {
        XdgPopup => true,
        _ => false,
      },
      XdgPopup => match existing {
        XdgToplevel => true,
        _ => false,
      },
      None => false,
    };

    // if wl_surface was previously assigned a different permanent role, post wm_base.role error
    guard !conflict else {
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

  return surf_h, true;
}

// Creates an `xdg_surface` bound to an existing `wl_surface` and links it to its parent `xdg_wm_base`.
// Posts `wm_base.role` if `req.surface` is missing, wrong type, defunct, or already has an `xdg_surface`.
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
  guard has_slot(state.wm_bases, call.handle);

  let entry = wire::lookup_object(srv, call.client_slot, req.surface);

  // if req.surface is unbound, post wm_base.role error
  guard entry else {
    post_error(srv, tx, call, xdg::WM_BASE_ERROR_ROLE, "unknown wl_surface");
    return;
  }

  var surf_h = Handle {};
  match entry.obj {
    Surface s => {
      surf_h = make_handle(s.slot, s.gen);
    },
    _ => {
      post_error(srv, tx, call, xdg::WM_BASE_ERROR_ROLE, "object is not a wl_surface");
      return;
    },
  }

  // if underlying wl_surface entity is defunct, post wm_base.role error
  guard has_slot(state.surfaces, surf_h) else {
    post_error(srv, tx, call, xdg::WM_BASE_ERROR_ROLE, "defunct wl_surface");
    return;
  }

  // if wl_surface already owns an xdg_surface, post wm_base.role error
  guard !is_valid(state.surfaces[surf_h.slot].xdg_surface) else {
    post_error(srv, tx, call, xdg::WM_BASE_ERROR_ROLE, "wl_surface already has an xdg_surface");
    return;
  }

  let h = peek_next_handle(state.xdg_surfaces, state.free_xdg_surfaces);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    req.id,
    wire::Object.XdgSurface { slot: h.slot, gen: h.gen },
    call.version,
  );

  commit_slot(
    state.xdg_surfaces,
    state.free_xdg_surfaces,
    state.live_xdg_surfaces,
    XdgSurface {
      active: true,
      gen: h.gen,
      client_slot: call.client_slot,
      object_id: req.id,
      wm_base: call.handle,
      surface: surf_h,
      ..
    },
  );

  state.surfaces[surf_h.slot].xdg_surface = h;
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
  guard has_slot(state.xdg_surfaces, call.handle);

  let surf_h = state.xdg_surfaces[call.handle.slot].surface;
  let wm_h = state.xdg_surfaces[call.handle.slot].wm_base;

  // if a toplevel or popup role object is still attached, post defunct_role_object error
  guard !is_valid(state.xdg_surfaces[call.handle.slot].toplevel)
    && !is_valid(state.xdg_surfaces[call.handle.slot].popup) else {
      post_error(srv, tx, call, xdg::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT, "xdg_surface destroyed before its role object");
      return;
  }

  if has_slot(state.surfaces, surf_h) && same_handle(state.surfaces[surf_h.slot].xdg_surface, call.handle) {
    state.surfaces[surf_h.slot].xdg_surface = Handle {};
  }

  if has_slot(state.wm_bases, wm_h) && state.wm_bases[wm_h.slot].live_surfaces > 0 {
    state.wm_bases[wm_h.slot].live_surfaces -= 1;
  }

  release_handle_slot(state.xdg_surfaces, state.free_xdg_surfaces, state.live_xdg_surfaces, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
}

// Records the visible window geometry rectangle on a role-assigned `xdg_surface`.
// Posts `not_constructed` if no role exists or `invalid_size` if width or height is `<= 0`.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `xdg_surface` pool.
// - `call` — Request metadata targeting the `xdg_surface`.
// - `req` — Decoded `xdg_surface.set_window_geometry` request carrying `x`, `y`, `width`, `height`.
fn set_window_geometry(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: xdg::SurfaceSetWindowGeometry,
) {
  // if xdg_surface handle is stale, do nothing
  guard has_slot(state.xdg_surfaces, call.handle);

  let xs .= state.xdg_surfaces[call.handle.slot];

  // if no toplevel or popup role has been constructed yet, post not_constructed error
  guard is_valid(xs.toplevel) || is_valid(xs.popup) else {
    post_error(srv, tx, call, xdg::SURFACE_ERROR_NOT_CONSTRUCTED, "xdg_surface has no role constructed");
    return;
  }

  // if geometry width or height is <= 0, post invalid_size error
  guard req.width > 0 && req.height > 0 else {
    post_error(srv, tx, call, xdg::SURFACE_ERROR_INVALID_SIZE, "window geometry width and height must be positive");
    return;
  }

  xs.geometry = Rect {
    x: req.x,
    y: req.y,
    width: req.width,
    height: req.height
  };

  xs.has_geometry = true;
}

// Clears initial-commit and pending configure serial state when a role object is detached.
//
// **Parameters**
//
// - `xs` — `xdg_surface` whose configure tracking fields are reset.
fn reset_xdg_configure_state(xs: XdgSurface&) {
  xs.initial_commit_done = false;
  xs.configure_deferred = false;
  xs.pending_serials.clear();
  xs.pending_head = 0;
  xs.acked_serial = 0;
  xs.has_acked = false;
}

// Appends an unacked configure serial to `xs`'s bounded FIFO (capacity 64), lazily compacting
// consumed front slots when the backing array fills.
//
// **Parameters**
//
// - `xs` — Target `xdg_surface` receiving the new configure serial.
// - `serial` — Non-zero configure serial to track until acknowledged.
//
// **Returns**
//
// `true` if recorded, `false` if 64 unacked serials are already pending.
fn record_configure_serial(xs: XdgSurface&, serial: u32) -> bool {
  // compact consumed front slots lazily only when the backing array hits capacity 64
  if xs.pending_head > 0 && xs.pending_serials.len == 64 {
    let remain = xs.pending_serials.len - xs.pending_head;
    for i in remain {
      xs.pending_serials[i] = xs.pending_serials[xs.pending_head + i];
    }

    xs.pending_serials.resize(remain, 0);
    xs.pending_head = 0;
  }

  // if 64 unacked serials are still pending after compaction, fail so caller defers configure
  guard xs.pending_serials.len < 64 else { return false; }

  xs.pending_serials.push(serial);
  return true;
}

// Reserves a configure serial on `xdg_h`, or sets `configure_deferred` when the serial queue is full.
//
// **Parameters**
//
// - `state` — Core state owning the serial counter and `xdg_surface` pool.
// - `xdg_h` — Validated handle to the target `xdg_surface`.
//
// **Returns**
//
// Allocated serial and `true` if emission should proceed, or `(0, false)` if deferred.
fn begin_configure(state: State&, xdg_h: Handle) -> u32, bool {
  let serial = next_serial(state);

  // if unacked serial queue is full, mark configure_deferred to retry on next ack_configure
  guard record_configure_serial(state.xdg_surfaces[xdg_h.slot], serial) else {
    state.xdg_surfaces[xdg_h.slot].configure_deferred = true;
    return 0, false;
  }

  state.xdg_surfaces[xdg_h.slot].configure_deferred = false;
  return serial, true;
}

// Appends the terminating `xdg_surface.configure` event and queues the staged configure batch.
//
// **Parameters**
//
// - `srv` — Wire server owning the staging buffer and client table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `xdg_surface` pool.
// - `client_slot` — Owning client slot index.
// - `xdg_h` — Validated handle to the configured `xdg_surface`.
// - `serial` — Configure serial reserved by `begin_configure`.
fn finish_configure(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  xdg_h: Handle,
  serial: u32,
) {
  let xdg_id = state.xdg_surfaces[xdg_h.slot].object_id;
  xdg::send_surface_configure(srv.out_buf, xdg_id, serial);
  wire::queue_events(srv, tx, client_slot);
}

// Acknowledges an outstanding configure serial (and implicitly retires all older pending serials).
// Posts `invalid_serial` if `serial` does not match an unacked configure for this surface.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `xdg_surface` pool.
// - `call` — Request metadata targeting the `xdg_surface`.
// - `serial` — Configure serial acknowledged by the client.
//
// **Returns**
//
// `true` if a previously deferred configure should now be emitted, `false` otherwise.
fn ack_configure(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, serial: u32) -> bool {
  // if xdg_surface handle is stale, return false
  guard has_slot(state.xdg_surfaces, call.handle) else { return false; }

  let xs .= state.xdg_surfaces[call.handle.slot];
  let pending = xs.pending_serials[xs.pending_head..xs.pending_serials.len];
  let rel = position(pending, serial);

  // if serial is not in this surface's unacked queue, post invalid_serial error and return false
  guard rel >= 0 else {
    post_error(
      srv,
      tx,
      call,
      xdg::SURFACE_ERROR_INVALID_SERIAL,
      "ack_configure serial does not match an unacked configure for this surface",
    );

    return false;
  }

  // acking a newer serial supersedes and retires all older pending serials per xdg-shell spec
  xs.pending_head = xs.pending_head + rel + 1;
  if xs.pending_head == xs.pending_serials.len {
    xs.pending_serials.clear();
    xs.pending_head = 0;
  }

  xs.acked_serial = serial;
  xs.has_acked = true;
  if xs.configure_deferred {
    xs.configure_deferred = false;
    return true;
  }

  return false;
}

// Emits a configure sequence for whichever role (toplevel or popup) is currently attached to `xdg_h`.
//
// **Parameters**
//
// - `srv` — Wire server owning the staging buffer.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `xdg_surface`, `toplevel`, and `popup` pools.
// - `client_slot` — Owning client slot index.
// - `xdg_h` — Handle to the `xdg_surface` to configure.
//
// **Returns**
//
// `true` if an active toplevel or popup role was found and configured, `false` if roleless or stale.
fn emit_role_configure(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  xdg_h: Handle,
) -> bool {
  // if xdg_surface handle is stale, return false
  guard has_slot(state.xdg_surfaces, xdg_h) else {
    return false;
  }

  let top_h = state.xdg_surfaces[xdg_h.slot].toplevel;
  if has_slot(state.toplevels, top_h) {
    emit_toplevel_configure(srv, tx, state, client_slot, xdg_h, top_h);
    return true;
  }

  let pop_h = state.xdg_surfaces[xdg_h.slot].popup;
  if has_slot(state.popups, pop_h) {
    emit_popup_configure(srv, tx, state, client_slot, xdg_h, pop_h);
    return true;
  }

  return false;
}

// Decodes and executes `xdg_surface` requests (`destroy`, `get_toplevel`, `get_popup`, geometry, `ack_configure`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_surface` object and entity handle.
// - `r` — Payload reader positioned at the request arguments.
fn dispatch_xdg_surface(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, r: binary::Reader&) {
  match call.opcode {
    xdg::SURFACE_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, post invalid_method error
      guard xdg::decode_surface_destroy(r) else {
        bad_args(srv, tx, call);
        return;
      }

      destroy_xdg_surface(srv, tx, state, call);
    },
    xdg::SURFACE_REQ_GET_TOPLEVEL => {
      let req, ok = xdg::decode_surface_get_toplevel(r);

      // if get_toplevel payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      create_toplevel(srv, tx, state, call, req.id);
    },
    xdg::SURFACE_REQ_GET_POPUP => {
      let req, ok = xdg::decode_surface_get_popup(r);

      // if get_popup payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      create_popup(srv, tx, state, call, req);
    },
    xdg::SURFACE_REQ_SET_WINDOW_GEOMETRY => {
      let req, ok = xdg::decode_surface_set_window_geometry(r);

      // if set_window_geometry payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      set_window_geometry(srv, tx, state, call, req);
    },
    xdg::SURFACE_REQ_ACK_CONFIGURE => {
      let req, ok = xdg::decode_surface_ack_configure(r);

      // if ack_configure payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      if ack_configure(srv, tx, state, call, req.serial) {
        emit_role_configure(srv, tx, state, call.client_slot, call.handle);
      }
    },
    _ => bad_opcode(srv, tx, call),
  }
}
