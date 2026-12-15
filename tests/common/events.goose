// Outbound Wayland event decoding helpers for the in-process goosetest harness.
namespace harness;

// Decodes one emitted `wl_display` event into `s`.
//
// **Parameters**
//
// - `s` — Synthetic client session updated with error or `delete_id` state.
// - `op` — Event opcode on `wl_display`.
// - `r` — Payload reader positioned at the event arguments.
//
// **Returns**
//
// `true` if decoded cleanly, `false` if malformed or unexpected.
fn decode_display_event(s: Session&, op: u16, r: binary::Reader&) -> bool {
  match op {
    wl::DISPLAY_EVT_ERROR => {
      let target_id, ok0 = binary::read_u32le(r);
      let code, ok1 = binary::read_u32le(r);
      let _, ok2 = wire::read_string(r);

      // if error event payload is malformed, fail decode
      guard ok0 && ok1 && ok2 && wire::expect_empty(r) else { return false; }

      s.has_error = true;
      s.error_id = target_id;
      s.error_code = code;
      return true;
    },
    wl::DISPLAY_EVT_DELETE_ID => {
      let id, ok = binary::read_u32le(r);

      // if delete_id payload is malformed, fail decode
      guard ok && wire::expect_empty(r) else { return false; }

      s.deleted_ids.push(id);
      return true;
    },
    _ => false,
  }
}

// Decodes one emitted `wl_registry` event into `s`.
//
// **Parameters**
//
// - `s` — Synthetic client session updated with advertised global entries.
// - `op` — Event opcode on `wl_registry`.
// - `r` — Payload reader positioned at the event arguments.
//
// **Returns**
//
// `true` if decoded cleanly, `false` if malformed or unexpected.
fn decode_registry_event(s: Session&, op: u16, r: binary::Reader&) -> bool {
  // if registry event is not global, reject
  guard op == wl::REGISTRY_EVT_GLOBAL else { return false; }

  let name, ok0 = binary::read_u32le(r);
  let iface, ok1 = wire::read_string(r);
  let version, ok2 = binary::read_u32le(r);

  // if global payload is malformed, fail decode
  guard ok0 && ok1 && ok2 && wire::expect_empty(r) else { return false; }

  s.globals.push(GlobalEvent {
    name: name,
    version: version,
    is_compositor: iface == wl::COMPOSITOR_INTERFACE,
    is_wm_base: iface == xdg::WM_BASE_INTERFACE,
  });

  return true;
}

// Decodes one emitted `xdg_toplevel` event into `s`.
//
// **Parameters**
//
// - `s` — Synthetic client session updated with configure or close events.
// - `role_id` — Target `xdg_toplevel` object ID.
// - `op` — Event opcode on `xdg_toplevel`.
// - `r` — Payload reader positioned at the event arguments.
//
// **Returns**
//
// `true` if decoded cleanly, `false` if malformed or unexpected.
fn decode_toplevel_event(s: Session&, role_id: u32, op: u16, r: binary::Reader&) -> bool {
  if op == xdg::TOPLEVEL_EVT_CLOSE {
    // if close event carries unexpected trailing bytes, fail decode
    guard wire::expect_empty(r) else { return false; }

    s.toplevel_closes.push(role_id);
    return true;
  }

  // if opcode is neither configure nor close, fail decode
  guard op == xdg::TOPLEVEL_EVT_CONFIGURE else { return false; }

  let width, ok0 = binary::read_i32le(r);
  let height, ok1 = binary::read_i32le(r);
  let states, ok2 = wire::read_array(r);

  // if configure payload is malformed or states array is not 4-byte aligned, fail decode
  guard ok0 && ok1 && ok2 && (states.len & 3) == 0 && wire::expect_empty(r) else { return false; }

  var maximized = false;
  var fullscreen = false;
  for i in(states.len / 4) {
    let st = binary::u32le(states, i * 4);
    if st == xdg::TOPLEVEL_STATE_MAXIMIZED {
      maximized = true;
    } else if st == xdg::TOPLEVEL_STATE_FULLSCREEN {
      fullscreen = true;
    }
  }

  s.toplevel_configures.push(ToplevelConfigureEvent {
    role_id,
    width,
    height,
    maximized,
    fullscreen,
  });

  return true;
}

// Decodes one emitted `xdg_popup` event into `s`.
//
// **Parameters**
//
// - `s` — Synthetic client session updated with configure or popup_done events.
// - `role_id` — Target `xdg_popup` object ID.
// - `op` — Event opcode on `xdg_popup`.
// - `r` — Payload reader positioned at the event arguments.
//
// **Returns**
//
// `true` if decoded cleanly, `false` if malformed or unexpected.
fn decode_popup_event(s: Session&, role_id: u32, op: u16, r: binary::Reader&) -> bool {
  if op == xdg::POPUP_EVT_POPUP_DONE {
    // if popup_done carries unexpected trailing bytes, fail decode
    guard wire::expect_empty(r) else { return false; }

    s.popup_dones.push(role_id);
    return true;
  }

  // if opcode is neither configure nor popup_done, fail decode
  guard op == xdg::POPUP_EVT_CONFIGURE else { return false; }

  let x, ok0 = binary::read_i32le(r);
  let y, ok1 = binary::read_i32le(r);
  let width, ok2 = binary::read_i32le(r);
  let height, ok3 = binary::read_i32le(r);

  // if popup configure payload is malformed, fail decode
  guard ok0 && ok1 && ok2 && ok3 && wire::expect_empty(r) else { return false; }

  s.popup_configures.push(PopupConfigureEvent {
    role_id,
    x,
    y,
    width,
    height,
  });

  return true;
}

// Decodes one framed server event from `hdr` and `payload` into `s`.
//
// **Parameters**
//
// - `s` — Synthetic client session updated with the decoded event.
// - `hdr` — Decoded 8-byte Wayland wire header.
// - `payload` — Payload bytes following `hdr`.
//
// **Returns**
//
// `true` if the event matched a known object and decoded cleanly, `false` otherwise.
fn decode_event(s: Session&, hdr: wire::Header, payload: const u8[:]) -> bool {
  var r = binary::reader(payload);

  if hdr.object_id == wire::DISPLAY_ID {
    return decode_display_event(s, hdr.opcode, r);
  }

  if hdr.object_id == s.registry {
    return decode_registry_event(s, hdr.opcode, r);
  }

  if hdr.object_id == s.wm_base {
    let serial, ok = binary::read_u32le(r);

    // if wm_base event is not a valid ping, fail decode
    guard hdr.opcode == xdg::WM_BASE_EVT_PING && ok && wire::expect_empty(r) else { return false; }

    s.ping_serials.push(serial);
    return true;
  }

  let kind, tracked = lookup_track(s, hdr.object_id);

  // if event targets an untracked object id, fail decode
  guard tracked else { return false; }

  match kind {
    Shm => {
      let _, ok = binary::read_u32le(r);
      return hdr.opcode == wl::SHM_EVT_FORMAT && ok && wire::expect_empty(r);
    },
    Buffer => {
      guard hdr.opcode == wl::BUFFER_EVT_RELEASE && wire::expect_empty(r) else { return false; }
      s.released_buffers.push(hdr.object_id);
      return true;
    },
    Callback => {
      let data, ok = binary::read_u32le(r);

      // if callback event is not a valid done frame, fail decode
      guard hdr.opcode == wl::CALLBACK_EVT_DONE && ok && wire::expect_empty(r) else { return false; }

      s.done_callbacks.push(hdr.object_id);
      s.done_timestamps.push(data);
      return true;
    },
    XdgSurface => {
      let serial, ok = binary::read_u32le(r);

      // if xdg_surface event is not a valid configure frame, fail decode
      guard hdr.opcode == xdg::SURFACE_EVT_CONFIGURE && ok && wire::expect_empty(r) else { return false; }

      s.xdg_configures.push(XdgConfigureEvent {
        xdg_id: hdr.object_id,
        serial: serial,
      });
      return true;
    },
    Toplevel => decode_toplevel_event(s, hdr.object_id, hdr.opcode, r),
    Popup => decode_popup_event(s, hdr.object_id, hdr.opcode, r),
  }
}

// Consumes all buffered outbound frames from `tx` for `s` and decodes them into `s`'s event arrays.
//
// **Parameters**
//
// - `srv` — Wire server owning the client's transmit span.
// - `tx` — Shared transmit byte pool.
// - `s` — Synthetic client session receiving decoded events.
//
// **Returns**
//
// `true` if every buffered outbound frame was complete and valid, `false` otherwise.
fn drain_outbound(srv: wire::Server&, tx: slice_pool<u8>&, s: Session&) -> bool {
  let c .= srv.clients[s.slot];
  while io::pending_bytes(c.send) > 0 {
    let view = tx.items[c.send.off + c.send.head..c.send.off + c.send.tail];
    match wire::peek_msg(view) {
      Complete frame => {
        let msg_len = frame.header.size as i64;
        let ok = decode_event(s, frame.header, view[wire::HEADER_BYTES..msg_len]);
        io::consume_span(c.send, msg_len);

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
