// Emitted, acknowledged and applied xdg role state.
namespace core;

// Role state as sent on the wire. Serial zero means there is no configure.
struct XdgConfigure {
  serial: u32 = 0,
  rect: geom::Rect = geom::Rect {},
  maximized: bool = false,
  fullscreen: bool = false,
}

// Clears geometry and configure history on unmap, role destruction or slot reuse.
//
// **Parameters**
//
// - `xdg_surface` — `xdg_surface` whose configure tracking fields are reset.
fn reset_role_state(xdg_surface: XdgSurface&) {
  xdg_surface.initial_commit_done = false;
  xdg_surface.configure_deferred = false;
  xdg_surface.pending_configures.clear();
  xdg_surface.configure_head = 0;
  xdg_surface.acked_configure = XdgConfigure {};
  xdg_surface.current_configure = XdgConfigure {};
  xdg_surface.geometry_changed = false;
  xdg_surface.pending_geometry = geom::Rect {};
  xdg_surface.current_geometry = geom::Rect {};
}

// Queues the role state with its serial in emission order, deferring when full.
//
// **Parameters**
//
// - `state` — Owner of the serial counter and xdg surface pool.
// - `xdg_handle` — Validated surface handle.
// - `configure` — State for the role event preceding this serial.
//
// **Returns**
//
// Nonzero serial and `true` when reserved.
// Zero and `false` when the next acknowledgment must retry emission.
fn begin_configure(state: State&, xdg_handle: Handle, configure: XdgConfigure) -> u32, bool {
  let serial = allocate_serial(state);
  let xdg_surface = live_slot(state.xdg_surfaces, xdg_handle);
  guard xdg_surface else { return 0, false; }

  // compact only at capacity, retaining the state that accompanied each serial
  if xdg_surface.configure_head > 0 && xdg_surface.pending_configures.len == MAX_PENDING_CONFIGURES {
    let remaining = xdg_surface.pending_configures.len - xdg_surface.configure_head;
    for i in remaining {
      xdg_surface.pending_configures[i] = xdg_surface.pending_configures[xdg_surface.configure_head + i];
    }

    xdg_surface.pending_configures.resize(remaining, XdgConfigure {});
    xdg_surface.configure_head = 0;
  }

  guard xdg_surface.pending_configures.len < MAX_PENDING_CONFIGURES else {
    xdg_surface.configure_deferred = true;
    log::warn("core", "configure queue full; deferring") {
      it.int("client", xdg_surface.client_slot).uint("object", xdg_surface.object_id);
    };
    return 0, false;
  }

  var event = configure;
  event.serial = serial;
  xdg_surface.pending_configures.push(event);
  xdg_surface.configure_deferred = false;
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
// - `xdg_handle` — Validated handle to the configured `xdg_surface`.
// - `serial` — Configure serial reserved by `begin_configure`.
fn finish_configure(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  xdg_handle: Handle,
  serial: u32,
) {
  let xdg_surface = live_slot(state.xdg_surfaces, xdg_handle);
  guard xdg_surface;

  let xdg_id = xdg_surface.object_id;
  xdg::send_surface_configure(srv.out_buf, xdg_id, serial);
  wire::queue_events(srv, tx, client_slot);

  log::trace("core", "sent xdg configure") {
    it.int("client", client_slot).uint("object", xdg_id).uint("serial", serial);
  };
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
  let xdg_surface = live_slot(state.xdg_surfaces, call.handle);
  guard xdg_surface else { return false; }

  let pending .= xdg_surface.pending_configures;
  var index = xdg_surface.configure_head;

  while index < pending.len && pending[index].serial != serial {
    index += 1;
  }

  // if serial is not in this surface's unacked queue, post invalid_serial error and return false
  guard index < pending.len else {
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
  xdg_surface.acked_configure = pending[index];
  xdg_surface.configure_head = index + 1;
  if xdg_surface.configure_head == xdg_surface.pending_configures.len {
    xdg_surface.pending_configures.clear();
    xdg_surface.configure_head = 0;
  }

  log::trace("core", "acked xdg configure") {
    it.int("client", call.client_slot).uint("object", call.obj_id).uint("serial", serial);
  };

  if xdg_surface.configure_deferred {
    xdg_surface.configure_deferred = false;
    return true;
  }

  return false;
}

// Emits a configure sequence for whichever role (toplevel or popup) is currently attached to `xdg_handle`.
//
// **Parameters**
//
// - `srv` — Wire server owning the staging buffer.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `xdg_surface`, `toplevel`, and `popup` pools.
// - `client_slot` — Owning client slot index.
// - `xdg_handle` — Handle to the `xdg_surface` to configure.
//
// **Returns**
//
// `true` if a live role emitted or deferred its configure.
// `false` for a roleless or stale surface.
fn emit_role_configure(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  xdg_handle: Handle,
) -> bool {
  // if xdg_surface handle is stale, return false
  let xdg_surface = live_slot(state.xdg_surfaces, xdg_handle);
  guard xdg_surface else { return false; }

  let toplevel_handle = xdg_surface.toplevel;
  if is_live(state.toplevels, toplevel_handle) {
    emit_toplevel_configure(srv, tx, state, client_slot, xdg_handle, toplevel_handle);
    return true;
  }

  let popup_handle = xdg_surface.popup;
  if is_live(state.popups, popup_handle) {
    emit_popup_configure(srv, tx, state, client_slot, xdg_handle, popup_handle);
    return true;
  }

  return false;
}
