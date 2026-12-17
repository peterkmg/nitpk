// Core Wayland event decoders and dispatch loop for live-socket probe clients.
namespace probe_client;

import binary;
import os;
import std;

// Handles an incoming `wl_display` event (`error` or `delete_id`).
//
// **Parameters**
//
// - `c` — Live probe client.
// - `op` — Event opcode.
// - `r` — Reader over the event payload.
//
// **Returns**
//
// `true` for a valid delete_id, `false` for a protocol error or invalid event.
fn display_event(c: Client&, op: u16, r: binary::Reader&) -> bool {
  match op {
    wl::DISPLAY_EVT_DELETE_ID => {
      let _, ok = binary::read_u32le(r);
      return ok && wire::expect_empty(r);
    },
    wl::DISPLAY_EVT_ERROR => {
      let id, id_ok = binary::read_u32le(r);
      let code, code_ok = binary::read_u32le(r);
      let _, msg_ok = wire::read_string(r);
      if id_ok && code_ok && msg_ok && wire::expect_empty(r) {
        c.has_error = true;
        c.error_id = id;
        c.error_code = code;
      }
      return false;
    },
    _ => false,
  }
}

// Handles an incoming `wl_registry` event and binds `wl_compositor` and `xdg_wm_base` at v1.
//
// **Parameters**
//
// - `c` — Live probe client.
// - `op` — Event opcode.
// - `r` — Reader over the event payload.
//
// **Returns**
//
// `true` for a recognized, well-formed event, `false` otherwise.
fn registry_event(c: Client&, op: u16, r: binary::Reader&) -> bool {
  let global, global_ok = binary::read_u32le(r);

  // if global ID is truncated, fail decode
  guard global_ok else { return false; }

  if op == wl::REGISTRY_EVT_GLOBAL_REMOVE {
    if global == c.shm_global { c.shm_global = 0; }
    if global == c.presentation_global { c.presentation_global = 0; }
    let index = position(c.output_globals, global);
    if index >= 0 { swap_remove(c.output_globals, index); }
    return wire::expect_empty(r);
  }

  // if opcode is neither global nor global_remove, fail decode
  guard op == wl::REGISTRY_EVT_GLOBAL else { return false; }

  let name, name_ok = wire::read_string(r);
  let version, version_ok = binary::read_u32le(r);

  // if global payload is malformed or version is 0, fail decode
  guard name_ok && version_ok && version > 0 && wire::expect_empty(r) else { return false; }

  if name == wl::COMPOSITOR_INTERFACE && c.compositor == 0 {
    c.compositor = allocate_id(c);
    wl_req::req_registry_bind(c.tx, c.registry, global, name, 1, c.compositor);
    c.compositor_global = global;
    c.compositor_version = version;
  } else if name == xdg::WM_BASE_INTERFACE && c.shell == 0 {
    c.shell = allocate_id(c);
    wl_req::req_registry_bind(c.tx, c.registry, global, name, 1, c.shell);
    c.shell_version = version;
  } else if name == wl::SHM_INTERFACE {
    c.shm_global = global;
    c.shm_version = version;
  } else if name == wp::PRESENTATION_INTERFACE {
    c.presentation_global = global;
  } else if name == wl::OUTPUT_INTERFACE {
    c.output_globals.push(global);
  }

  return true;
}

// Dispatches one decoded Wayland event payload to the matching object handler on `c`.
//
// **Parameters**
//
// - `c` — Live probe client.
// - `id` — Target object ID.
// - `op` — Event opcode.
// - `r` — Reader over the event payload bytes.
//
// **Returns**
//
// `true` if the event was recognized and handled, `false` on error or malformed payload.
fn dispatch_event(c: Client&, id: u32, op: u16, r: binary::Reader&) -> bool {
  if id == wire::DISPLAY_ID {
    return display_event(c, op, r);
  }
  if id == c.registry {
    return registry_event(c, op, r);
  }
  if id == c.sync_id {
    let _, ok = binary::read_u32le(r);
    c.sync_done = op == wl::CALLBACK_EVT_DONE && ok && wire::expect_empty(r);
    return c.sync_done;
  }

  for tracked in c.tracked_callbacks {
    if id == tracked {
      let time_ms, ok = binary::read_u32le(r);

      // if tracked frame callback event is malformed, fail dispatch
      guard op == wl::CALLBACK_EVT_DONE && ok && wire::expect_empty(r) else { return false; }

      c.frame_done_ids.push(id);
      c.frame_done_times.push(time_ms);
      return true;
    }
  }

  return shell_event(c, id, op, r);
}

// Receives one event, respecting an optional absolute deadline even for fragmented messages.
//
// **Parameters**
//
// - `c` — Connected client.
// - `frame` — Reusable payload storage.
// - `epfd` — Readable socket registration, or -1 for blocking dispatch.
// - `deadline` — Monotonic deadline in nanoseconds when polling.
//
// **Returns**
//
// Event header and true on success.
// Empty header and false on timeout, transport failure or malformed framing.
fn receive(c: Client&, frame: u8[>..]&, epfd: i32 = -1, deadline: i64 = 0) -> wire::Header, bool {
  let empty = wire::Header {
    object_id: 0,
    size: 0,
    opcode: 0
  };
  guard flush_once(c) == FlushStatus.Flushed else { return empty, false; }

  loop {
    match wire::peek_msg(c.rx[c.rx_head..]) {
      Incomplete => {
        if epfd >= 0 {
          let left = deadline - clock_ns();
          guard left > 0 else { return empty, false; }

          var events: linux::PollEvent[1] = [linux::PollEvent {
            tag: 0,
            events: 0
          }];
          let ready = linux::epoll_wait(epfd, events, ((left + 999_999) / 1_000_000) as i32);
          guard ready >= 0 else { return empty, false; }
          if ready == 0 { continue; }
        }
        guard read_chunk(c) == RecvStatus.Read else { return empty, false; }
      },
      Malformed => { return empty, false; },
      Complete message => {
        let end = c.rx_head + message.header.size;
        frame.clear();
        frame.append(c.rx[c.rx_head + wire::HEADER_BYTES..end]);
        c.rx_head = end;
        return message.header, true;
      },
    }
  }
}

// Flushes queued requests and FDs, reads until one complete Wayland event frame is buffered,
// and dispatches it.
//
// **Parameters**
//
// - `c` — Live probe client.
//
// **Returns**
//
// `true` if the event was handled, `false` on transport or protocol failure.
fn dispatch(c: Client&) -> bool {
  var frame: u8[>..] = [];
  let header, ok = receive(c, frame);
  guard ok else { return false; }

  var r = binary::reader(frame);
  return dispatch_event(c, header.object_id, header.opcode, r);
}

// Performs a `wl_display.sync` roundtrip and returns `true` when the callback completes cleanly.
//
// **Parameters**
//
// - `c` — Live probe client.
//
// **Returns**
//
// `true` on sync completion, `false` if dispatch fails.
fn roundtrip(c: Client&) -> bool {
  c.sync_id = allocate_id(c);
  c.sync_done = false;
  wl_req::req_display_sync(c.tx, wire::DISPLAY_ID, c.sync_id);
  while !c.sync_done {
    // if connection closes or errors before sync completes, fail roundtrip
    guard dispatch(c) else { return false; }
  }

  return true;
}
