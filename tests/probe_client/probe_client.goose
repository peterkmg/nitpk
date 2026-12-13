// Minimal live-socket Wayland client shared by cross-compositor and transport probes.
namespace probe_client;

import codec from "../../src/wire";
import linux from "../../native";
import proto from "../../src/proto";
import test_proto from "../common/proto";

import binary;
import os;
import std;

import .shell;

// Live Unix-socket Wayland client state for cross-compositor and transport probes.
root struct Client {
  fd: i32 = -1,
  next_id: u32 = 2,
  registry: u32 = 0,
  compositor: u32 = 0,
  compositor_version: u32 = 0,
  shell: u32 = 0,
  shell_version: u32 = 0,
  sync_id: u32 = 0,
  sync_done: bool = false,
  tracked_callbacks: u32[>..] = [],
  frame_done_ids: u32[>..] = [],
  frame_done_times: u32[>..] = [],
  has_error: bool = false,
  error_id: u32 = 0,
  error_code: u32 = 0,
  surfaces: Surface[>..] = [],
  tx: u8[>..] = [],
  payload: u8[>..] = [],
}

// Tracked xdg-toplevel surface state for live probe handshakes.
struct Surface {
  wl_id: u32,
  xdg_id: u32,
  role_id: u32 = 0,
  configure_count: i32 = 0,
  serial: u32 = 0,
  closed: bool = false,
}

// Connects to the target Wayland display socket from `WAYLAND_SOCKET` or `WAYLAND_DISPLAY`.
//
// **Returns**
//
// Inherited or newly connected display descriptor.
// `-1` on invalid settings or connection failure.
fn display_socket() -> i32 {
  var inherited: u8[>..] = [];
  if env("WAYLAND_SOCKET", inherited) {
    let fd, ok = parse_uint(inherited, 10);

    // if WAYLAND_SOCKET is malformed or exceeds i32 range, fail connection
    guard ok && fd <= 2147483647 else { return -1; }

    return fd as i32;
  }

  var name: u8[>..] = [];
  if !env("WAYLAND_DISPLAY", name) || name.len == 0 {
    name.append("wayland-0");
  }

  if name[0] == '/' {
    return linux::unix_connect(name);
  }

  var path: u8[>..] = [];

  // if XDG_RUNTIME_DIR is unset for a relative display name, fail connection
  guard env("XDG_RUNTIME_DIR", path) && path.len > 0 else { return -1; }

  path.push('/');
  path.append(name);
  return linux::unix_connect(path);
}

// Connects to the Wayland display and binds `wl_compositor` v1 and `xdg_wm_base` v1.
//
// **Parameters**
//
// - `c` — Client to initialize.
//
// **Returns**
//
// `true` once both globals are bound, `false` on setup failure.
fn connect(c: Client&) -> bool {
  c.fd = display_socket();

  // if socket connection failed, return false
  guard c.fd >= 0 else { return false; }

  c.registry = allocate_id(c);
  wl_req::req_display_get_registry(c.tx, wire::DISPLAY_ID, c.registry);

  // if roundtrip fails or required globals were not advertised, close socket and fail
  guard roundtrip(c) && c.compositor != 0 && c.shell != 0 else {
    disconnect(c);
    return false;
  }

  return true;
}

// Closes the client socket descriptor and marks the client disconnected.
//
// **Parameters**
//
// - `c` — Live probe client.
fn disconnect(c: Client&) {
  linux::close_fd(c.fd);
  c.fd = -1;
}

// Allocates the next client-side Wayland object ID.
//
// **Parameters**
//
// - `c` — Live probe client.
//
// **Returns**
//
// Next unused client object ID.
fn allocate_id(c: Client&) -> u32 {
  let id = c.next_id;
  c.next_id += 1;
  return id;
}

// Reads exactly `out.len` bytes from `fd`, returning `false` on EOF or error.
//
// **Parameters**
//
// - `fd` — Connected socket.
// - `out` — Destination to fill.
//
// **Returns**
//
// `true` for a full buffer, `false` on EOF or error.
fn read_exact(fd: i32, out: u8[:]) -> bool {
  var off: i64 = 0;
  while off < out.len {
    let n = linux::socket_read(fd, out[off..]);

    // if socket hit EOF or read error before filling out, fail
    guard n > 0 else { return false; }

    off += n;
  }

  return true;
}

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
    c.compositor_version = version;
  } else if name == xdg::WM_BASE_INTERFACE && c.shell == 0 {
    c.shell = allocate_id(c);
    wl_req::req_registry_bind(c.tx, c.registry, global, name, 1, c.shell);
    c.shell_version = version;
  }

  return true;
}

// Flushes queued requests, reads one Wayland event frame, and dispatches it.
//
// **Parameters**
//
// - `c` — Live probe client.
//
// **Returns**
//
// `true` if the event was handled, `false` on transport or protocol failure.
fn dispatch(c: Client&) -> bool {
  if c.tx.len > 0 {
    // if flushing queued requests fails, abort dispatch
    guard linux::socket_write(c.fd, c.tx) else { return false; }

    c.tx.clear();
  }

  var head: u8[8] = [0; 8];

  // if socket closes before reading frame header, fail dispatch
  guard read_exact(c.fd, head) else { return false; }

  let id = binary::u32le(head, 0);
  let word = binary::u32le(head, 4);
  let size = (word >> 16) as i64;
  let op = word as! u16;

  // if header length is undersized or not 4-byte aligned, fail dispatch
  guard size >= wire::HEADER_BYTES && (size & 3) == 0 else { return false; }

  c.payload.resize(size - wire::HEADER_BYTES, 0);

  // if socket closes before reading frame payload, fail dispatch
  guard read_exact(c.fd, c.payload) else { return false; }

  var r = binary::reader(c.payload);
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
