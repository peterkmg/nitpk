// Live-socket xdg-shell helpers for cross-compositor and transport probes.
namespace probe_client;

import binary;

// Handles an incoming `xdg_toplevel` event (`configure` or `close`).
//
// **Parameters**
//
// - `s` — Surface receiving the event.
// - `op` — Event opcode.
// - `r` — Reader over the event payload.
//
// **Returns**
//
// `true` for a recognized, well-formed event, `false` otherwise.
fn toplevel_event(s: Surface&, op: u16, r: binary::Reader&) -> bool {
  if op == xdg::TOPLEVEL_EVT_CLOSE {
    s.closed = true;
    return wire::expect_empty(r);
  }

  // if opcode is neither configure nor close, reject unknown event
  guard op == xdg::TOPLEVEL_EVT_CONFIGURE else { return false; }

  let _, have_w = binary::read_i32le(r);
  let _, have_h = binary::read_i32le(r);
  let states, ok = wire::read_array(r);
  return have_w && have_h && ok && (states.len & 3) == 0 && wire::expect_empty(r);
}

// Dispatches `xdg_wm_base`, `xdg_surface`, and `xdg_toplevel` events received over a live socket.
//
// **Parameters**
//
// - `c` — Live probe client.
// - `id` — Target object ID.
// - `op` — Event opcode.
// - `r` — Reader over the event payload.
//
// **Returns**
//
// `true` for a recognized, well-formed event, `false` otherwise.
fn shell_event(c: Client&, id: u32, op: u16, r: binary::Reader&) -> bool {
  if id == c.shell {
    let serial, ok = binary::read_u32le(r);

    // if wm_base event is not a valid ping, fail dispatch
    guard op == xdg::WM_BASE_EVT_PING && ok && wire::expect_empty(r) else { return false; }

    xdg_req::req_wm_base_pong(c.tx, c.shell, serial);
    return true;
  }

  for &s in c.surfaces {
    if id == s.xdg_id {
      let serial, ok = binary::read_u32le(r);

      // if xdg_surface event is not a valid configure, fail dispatch
      guard op == xdg::SURFACE_EVT_CONFIGURE && ok && wire::expect_empty(r) else { return false; }

      s.serial = serial;
      s.configure_count += 1;
      return true;
    }

    if id == s.role_id {
      return toplevel_event(s, op, r);
    }
  }

  return false;
}

// Creates a `wl_surface`, `xdg_surface`, and `xdg_toplevel`, returning its slot in `c.surfaces`.
//
// **Parameters**
//
// - `c` — Live probe client.
//
// **Returns**
//
// Index of the new entry in `c.surfaces`.
fn create_toplevel(c: Client&) -> i32 {
  let wl_id = allocate_id(c);
  let xdg_id = allocate_id(c);
  let role_id = allocate_id(c);
  wl_req::req_compositor_create_surface(c.tx, c.compositor, wl_id);
  xdg_req::req_wm_base_get_xdg_surface(c.tx, c.shell, xdg_id, wl_id);
  xdg_req::req_surface_get_toplevel(c.tx, xdg_id, role_id);

  let slot = c.surfaces.len as i32;
  c.surfaces.push(Surface {
    wl_id: wl_id,
    xdg_id: xdg_id,
    role_id: role_id,
    ..
  });
  return slot;
}

// Commits the `wl_surface` at `slot`.
//
// **Parameters**
//
// - `c` — Live probe client.
// - `slot` — Index in `c.surfaces`.
fn commit(c: Client&, slot: i32) {
  wl_req::req_surface_commit(c.tx, c.surfaces[slot].wl_id);
}

// Dispatches events until `slot` receives at least one `xdg_surface.configure`, outputting its serial.
//
// **Parameters**
//
// - `c` — Live probe client.
// - `slot` — Index in `c.surfaces`.
// - `serial` — Receives the latest configure serial on success.
//
// **Returns**
//
// `true` once configured, `false` on dispatch failure or early close.
fn await_configure(c: Client&, slot: i32, serial: u32&) -> bool {
  while c.surfaces[slot].configure_count == 0 {
    // if connection or surface closed before configure arrived, fail wait
    guard dispatch(c) && !c.surfaces[slot].closed else { return false; }
  }

  serial = c.surfaces[slot].serial;
  return true;
}

// Acknowledges a received `xdg_surface.configure` serial.
//
// **Parameters**
//
// - `c` — Live probe client.
// - `slot` — Index in `c.surfaces`.
// - `serial` — Configure serial to acknowledge.
fn ack_configure(c: Client&, slot: i32, serial: u32) {
  xdg_req::req_surface_ack_configure(c.tx, c.surfaces[slot].xdg_id, serial);
}

// Destroys the `xdg_toplevel` role object at `slot`.
//
// **Parameters**
//
// - `c` — Live probe client.
// - `slot` — Index in `c.surfaces`.
fn destroy_role(c: Client&, slot: i32) {
  xdg_req::req_toplevel_destroy(c.tx, c.surfaces[slot].role_id);
  c.surfaces[slot].role_id = 0;
}

// Destroys the `xdg_surface` wrapper at `slot`.
//
// **Parameters**
//
// - `c` — Live probe client.
// - `slot` — Index in `c.surfaces`.
fn destroy_xdg_surface(c: Client&, slot: i32) {
  xdg_req::req_surface_destroy(c.tx, c.surfaces[slot].xdg_id);
}

// Destroys the `wl_surface` at `slot`.
//
// **Parameters**
//
// - `c` — Live probe client.
// - `slot` — Index in `c.surfaces`.
fn destroy_wl_surface(c: Client&, slot: i32) {
  wl_req::req_surface_destroy(c.tx, c.surfaces[slot].wl_id);
}

// Performs a roundtrip expecting the server to terminate the connection with `wl_display.error`.
//
// **Parameters**
//
// - `c` — Live probe client.
// - `expected_id` — Expected offending object ID.
// - `expected_code` — Expected protocol error code.
//
// **Returns**
//
// `true` if the roundtrip fails with the matching error, `false` otherwise.
fn expect_error(c: Client&, expected_id: u32, expected_code: u32) -> bool {
  !roundtrip(c) && c.has_error && c.error_code == expected_code && c.error_id == expected_id
}
