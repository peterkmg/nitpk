// Outbound Wayland event decoding helpers for the in-process goosetest harness.
namespace harness;

// Decodes one emitted `wl_display` event into `session`.
//
// **Parameters**
//
// - `session` — Synthetic client session updated with error or `delete_id` state.
// - `op` — Event opcode on `wl_display`.
// - `reader` — Payload reader positioned at the event arguments.
//
// **Returns**
//
// `true` if decoded cleanly, `false` if malformed or unexpected.
fn decode_display_event(session: Session&, op: u16, reader: binary::Reader&) -> bool {
  match op {
    wl::DISPLAY_EVT_ERROR => {
      let target_id, ok0 = reader.read_u32le();
      let code, ok1 = reader.read_u32le();
      let _, ok2 = wire::read_string(reader);

      // if error event payload is malformed, fail decode
      guard ok0 && ok1 && ok2 && wire::expect_empty(reader) else { return false; }

      session.has_error = true;
      session.error_id = target_id;
      session.error_code = code;
      return true;
    },
    wl::DISPLAY_EVT_DELETE_ID => {
      let id, ok = reader.read_u32le();

      // if delete_id payload is malformed, fail decode
      guard ok && wire::expect_empty(reader) else { return false; }

      session.deleted_ids.push(id);
      return true;
    },
    _ => { false },
  }
}

// Decodes one emitted `wl_registry` event into `session`.
//
// **Parameters**
//
// - `session` — Synthetic client session updated with advertised global entries.
// - `op` — Event opcode on `wl_registry`.
// - `reader` — Payload reader positioned at the event arguments.
//
// **Returns**
//
// `true` if decoded cleanly, `false` if malformed or unexpected.
fn decode_registry_event(session: Session&, op: u16, reader: binary::Reader&) -> bool {
  if op == wl::REGISTRY_EVT_GLOBAL_REMOVE {
    let name, ok = reader.read_u32le();
    guard ok && wire::expect_empty(reader) else { return false; }

    session.removed_globals.push(name);
    return true;
  }

  // if registry event is neither global nor global_remove, reject
  guard op == wl::REGISTRY_EVT_GLOBAL else { return false; }

  let name, ok0 = reader.read_u32le();
  let iface, ok1 = wire::read_string(reader);
  let version, ok2 = reader.read_u32le();

  // if global payload is malformed, fail decode
  guard ok0 && ok1 && ok2 && wire::expect_empty(reader) else { return false; }

  session.globals.push(GlobalEvent {
    name: name,
    version: version,
    is_compositor: iface == wl::COMPOSITOR_INTERFACE,
    is_wm_base: iface == xdg::WM_BASE_INTERFACE,
    is_fixes: iface == wl::FIXES_INTERFACE,
    is_subcompositor: iface == wl::SUBCOMPOSITOR_INTERFACE,
    is_data_device_manager: iface == wl::DATA_DEVICE_MANAGER_INTERFACE,
    is_viewporter: iface == view::VIEWPORTER_INTERFACE,
    is_fractional: iface == frac::FRACTIONAL_SCALE_MANAGER_V1_INTERFACE,
  });

  return true;
}

// Decodes one emitted `xdg_toplevel` event into `session`.
//
// **Parameters**
//
// - `session` — Synthetic client session updated with configure or close events.
// - `role_id` — Target `xdg_toplevel` object ID.
// - `op` — Event opcode on `xdg_toplevel`.
// - `reader` — Payload reader positioned at the event arguments.
//
// **Returns**
//
// `true` if decoded cleanly, `false` if malformed or unexpected.
fn decode_toplevel_event(session: Session&, role_id: u32, op: u16, reader: binary::Reader&) -> bool {
  if op == xdg::TOPLEVEL_EVT_CLOSE {
    // if close event carries unexpected trailing bytes, fail decode
    guard wire::expect_empty(reader) else { return false; }

    session.toplevel_closes.push(role_id);
    return true;
  }

  // if opcode is neither configure nor close, fail decode
  guard op == xdg::TOPLEVEL_EVT_CONFIGURE else { return false; }

  let width, ok0 = reader.read_i32le();
  let height, ok1 = reader.read_i32le();
  let states, ok2 = wire::read_array(reader);

  // if configure payload is malformed or states array is not 4-byte aligned, fail decode
  guard ok0 && ok1 && ok2 && (states.len & 3) == 0 && wire::expect_empty(reader) else { return false; }

  var maximized = false;
  var fullscreen = false;
  var resizing = false;
  for i in (states.len / 4) {
    let st = binary::u32le(states, i * 4);
    if st == xdg::TOPLEVEL_STATE_MAXIMIZED {
      maximized = true;
    } else if st == xdg::TOPLEVEL_STATE_FULLSCREEN {
      fullscreen = true;
    } else if st == xdg::TOPLEVEL_STATE_RESIZING {
      resizing = true;
    }
  }

  session.toplevel_configures.push(ToplevelConfigureEvent {
    role_id,
    width,
    height,
    maximized,
    fullscreen,
    resizing,
  });

  return true;
}

// Decodes one emitted `xdg_popup` event into `session`.
//
// **Parameters**
//
// - `session` — Synthetic client session updated with configure or popup_done events.
// - `role_id` — Target `xdg_popup` object ID.
// - `op` — Event opcode on `xdg_popup`.
// - `reader` — Payload reader positioned at the event arguments.
//
// **Returns**
//
// `true` if decoded cleanly, `false` if malformed or unexpected.
fn decode_popup_event(session: Session&, role_id: u32, op: u16, reader: binary::Reader&) -> bool {
  if op == xdg::POPUP_EVT_POPUP_DONE {
    // if popup_done carries unexpected trailing bytes, fail decode
    guard wire::expect_empty(reader) else { return false; }

    session.popup_dones.push(role_id);
    return true;
  }

  // if opcode is neither configure nor popup_done, fail decode
  guard op == xdg::POPUP_EVT_CONFIGURE else { return false; }

  let x, ok0 = reader.read_i32le();
  let y, ok1 = reader.read_i32le();
  let width, ok2 = reader.read_i32le();
  let height, ok3 = reader.read_i32le();

  // if popup configure payload is malformed, fail decode
  guard ok0 && ok1 && ok2 && ok3 && wire::expect_empty(reader) else { return false; }

  session.popup_configures.push(PopupConfigureEvent {
    role_id,
    x,
    y,
    width,
    height,
  });

  return true;
}

// Decodes one emitted `wl_seat` event (`capabilities` or `name`).
fn decode_seat_event(op: u16, reader: binary::Reader&) -> bool {
  if op == wl::SEAT_EVT_CAPABILITIES {
    let _, ok = reader.read_u32le();
    return ok && wire::expect_empty(reader);
  }
  if op == wl::SEAT_EVT_NAME {
    let _, ok = wire::read_string(reader);
    return ok && wire::expect_empty(reader);
  }
  return false;
}

// Decodes one framed server event from `hdr` and `payload` into `session`.
//
// **Parameters**
//
// - `session` — Synthetic client session updated with the decoded event.
// - `hdr` — Decoded 8-byte Wayland wire header.
// - `payload` — Payload bytes following `hdr`.
//
// **Returns**
//
// `true` if the event matched a known object and decoded cleanly, `false` otherwise.
fn decode_event(session: Session&, hdr: wire::Header, payload: const u8[:]) -> bool {
  var reader = binary::reader(payload);

  if hdr.object_id == wire::DISPLAY_ID {
    return session.decode_display_event(hdr.opcode, reader);
  }

  if hdr.object_id == session.registry {
    return session.decode_registry_event(hdr.opcode, reader);
  }

  if hdr.object_id == session.wm_base {
    let serial, ok = reader.read_u32le();

    // if wm_base event is not a valid ping, fail decode
    guard hdr.opcode == xdg::WM_BASE_EVT_PING && ok && wire::expect_empty(reader) else { return false; }

    session.ping_serials.push(serial);
    return true;
  }

  let kind, tracked = session.lookup_track(hdr.object_id);

  // if event targets an untracked object id, fail decode
  guard tracked else { return false; }

  match kind {
    Registry => { session.decode_registry_event(hdr.opcode, reader) },
    Shm => {
      let _, ok = reader.read_u32le();
      return hdr.opcode == wl::SHM_EVT_FORMAT && ok && wire::expect_empty(reader);
    },
    FractionalScale => {
      let scale, ok = reader.read_u32le();
      guard hdr.opcode == frac::FRACTIONAL_SCALE_V1_EVT_PREFERRED_SCALE && ok && wire::expect_empty(reader) else {
        return false;
      }
      session.scales.push(scale);
      return true;
    },
    Decoration => { session.decode_decoration_event(hdr.opcode, reader) },
    Buffer => {
      guard hdr.opcode == wl::BUFFER_EVT_RELEASE && wire::expect_empty(reader) else { return false; }
      session.released_buffers.push(hdr.object_id);
      return true;
    },
    Callback => { session.decode_callback_event(hdr, reader) },
    XdgSurface => {
      let serial, ok = reader.read_u32le();

      // if xdg_surface event is not a valid configure frame, fail decode
      guard hdr.opcode == xdg::SURFACE_EVT_CONFIGURE && ok && wire::expect_empty(reader) else { return false; }

      session.xdg_configures.push(XdgConfigureEvent {
        xdg_id: hdr.object_id,
        serial: serial,
      });
      return true;
    },
    Toplevel => { session.decode_toplevel_event(hdr.object_id, hdr.opcode, reader) },
    Seat => { decode_seat_event(hdr.opcode, reader) },
    Pointer => { session.decode_pointer_event(hdr, payload) },
    DataSource, DataDevice, DataOffer => { session.decode_clipboard_event(kind, hdr, reader) },
    Popup => { session.decode_popup_event(hdr.object_id, hdr.opcode, reader) },
  }
}

// Consumes all buffered outbound frames from `tx` for `session` and decodes them into `session`'s event arrays.
//
// **Parameters**
//
// - `srv` — Wire server owning the client's transmit span.
// - `tx` — Shared transmit byte pool.
// - `session` — Synthetic client session receiving decoded events.
//
// **Returns**
//
// `true` if every buffered outbound frame was complete and valid, `false` otherwise.
fn drain_outbound(srv: server::Server&, tx: slice_pool<u8>&, session: Session&) -> bool {
  let client .= srv.clients[session.slot];
  while client.send.pending_bytes() > 0 {
    let view = tx.items[client.send.off + client.send.head..client.send.off + client.send.tail];
    match wire::peek_msg(view) {
      Complete frame => {
        let msg_len = frame.header.size as i64;
        let ok = session.decode_event(frame.header, view[wire::HEADER_BYTES..msg_len]);
        client.send.consume_span(msg_len);

        // if an emitted server event was malformed or unexpected, report failure
        guard ok else { return false; }
      },
      Incomplete,
      Malformed => {
        return false;
      },
    }
  }

  return true;
}

// Decode the v1 pointer stream used by interactive shell tests.
fn decode_pointer_event(session: Session&, hdr: wire::Header, payload: const u8[:]) -> bool {
  match hdr.opcode {
    wl::POINTER_EVT_ENTER => { return payload.len == 16; },
    wl::POINTER_EVT_LEAVE => { return payload.len == 8; },
    wl::POINTER_EVT_MOTION => { return payload.len == 12; },
    wl::POINTER_EVT_BUTTON => {
      guard payload.len == 16 else { return false; }
      if binary::u32le(payload, 12) == 1 { session.press_serial = binary::u32le(payload, 0); }
      return true;
    },
    _ => { return false; },
  }
}

// Capture the decoration mode independently of the terminating xdg configure.
fn decode_decoration_event(session: Session&, opcode: u16, reader: binary::Reader&) -> bool {
  let mode, ok = reader.read_u32le();
  guard opcode == decor::TOPLEVEL_DECORATION_V1_EVT_CONFIGURE && ok && wire::expect_empty(reader) else {
    return false;
  }

  session.decoration_modes.push(mode);
  return true;
}

// Record the callback timestamp before the object is retired.
fn decode_callback_event(session: Session&, hdr: wire::Header, reader: binary::Reader&) -> bool {
  let data, ok = reader.read_u32le();
  guard hdr.opcode == wl::CALLBACK_EVT_DONE && ok && wire::expect_empty(reader) else { return false; }

  session.done_callbacks.push(hdr.object_id);
  session.done_timestamps.push(data);
  return true;
}
