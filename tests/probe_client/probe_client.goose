// Minimal live-socket Wayland client shared by cross-compositor and transport probes.
namespace probe_client;

import binary;
import os;
import std;

import .shell;

// Outcome of attempting to flush staged client bytes and `SCM_RIGHTS` descriptors.
enum FlushStatus {
  Flushed,
  WouldBlock,
  Err,
}

// Outcome of one receive call into a probe client's byte and FD buffers.
enum RecvStatus {
  Read,
  WouldBlock,
  BufferFull,
  Eof,
  Err,
}

const CLIENT_RECV_CAP: i64 = 65536;

// Live Unix-socket Wayland client state for cross-compositor and transport probes.
root struct Client {
  fd: i32 = -1,
  next_id: u32 = 2,
  registry: u32 = 0,
  compositor: u32 = 0,
  compositor_version: u32 = 0,
  shell: u32 = 0,
  shell_version: u32 = 0,
  shm_global: u32 = 0,
  presentation_global: u32 = 0,
  output_globals: u32[>..] = [],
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
  tx_fds: io::FdQueue = io::FdQueue {},
  rx: u8[>..] = [],
  rx_head: i64 = 0,
  rx_fds: io::FdQueue = io::FdQueue {},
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

// Closes the client socket and any queued descriptors, resetting buffered transport state.
//
// **Parameters**
//
// - `c` — Live probe client.
fn disconnect(c: Client&) {
  linux::close_fd(c.fd);
  c.fd = -1;
  io::close_fd_queue(c.tx_fds);
  io::close_fd_queue(c.rx_fds);
  c.tx.clear();
  c.rx.clear();
  c.rx_head = 0;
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

// Flushes queued request bytes and `SCM_RIGHTS` descriptors, handling short writes cleanly.
// Closes `c.tx_fds` once the first byte carrying them is accepted by the kernel.
//
// **Parameters**
//
// - `c` — Live probe client whose outbound bytes and descriptors are flushed.
//
// **Returns**
//
// `FlushStatus.Flushed` when all staged bytes and descriptors have been sent.
// `FlushStatus.WouldBlock` on `EAGAIN` with unsent bytes (and unsent FDs if 0 bytes went out) preserved.
// `FlushStatus.Err` on fatal socket error or descriptors queued without payload bytes.
fn flush_once(c: Client&) -> FlushStatus {
  if c.tx.len == 0 {
    // AF_UNIX SOCK_STREAM cannot deliver SCM_RIGHTS without at least one payload byte
    guard io::fd_count(c.tx_fds) == 0 else {
      io::close_fd_queue(c.tx_fds);
      return FlushStatus.Err;
    }

    return FlushStatus.Flushed;
  }

  var off: i64 = 0;
  while off < c.tx.len {
    let fds = c.tx_fds.fds[c.tx_fds.head..c.tx_fds.fds.len];
    let n = linux::socket_send_msg(c.fd, c.tx[off..], fds);
    if n == -1 {
      if off > 0 {
        let remain = c.tx.len - off;
        c.tx[..remain].move_from(c.tx[off..]);
        c.tx.resize(remain, 0);
      }

      return FlushStatus.WouldBlock;
    }

    // if socket send failed fatally, preserve remaining bytes and report error
    guard n > 0 else {
      if off > 0 {
        let remain = c.tx.len - off;
        c.tx[..remain].move_from(c.tx[off..]);
        c.tx.resize(remain, 0);
      }

      return FlushStatus.Err;
    }

    if fds.len > 0 {
      io::close_fd_queue(c.tx_fds);
    }

    off += n;
  }

  c.tx.clear();
  return FlushStatus.Flushed;
}

// Reads one chunk of event bytes and any `SCM_RIGHTS` descriptors into `c.rx` and `c.rx_fds`.
// Closes all received descriptors on EOF, truncation, overflow, or fatal socket error.
//
// **Parameters**
//
// - `c` — Live probe client to read into.
//
// **Returns**
//
// `RecvStatus` describing whether bytes arrived, would block, hit buffer limit, EOF, or error.
fn read_chunk(c: Client&) -> RecvStatus {
  if c.rx_head > 0 {
    let remain = c.rx.len - c.rx_head;
    if remain > 0 {
      c.rx[..remain].move_from(c.rx[c.rx_head..]);
    }
    c.rx.resize(remain, 0);
    c.rx_head = 0;
  }

  let space = CLIENT_RECV_CAP - c.rx.len;
  guard space > 0 else { return RecvStatus.BufferFull; }

  var chunk: u8[4096] = [0; 4096];
  let want = min(space, chunk.len);
  var fds: i32[32] = [-1; 32];
  var nfds: i32 = 0;
  let n = linux::socket_recv_msg(c.fd, chunk[..want], fds, nfds);
  if n == -1 { return RecvStatus.WouldBlock; }
  if n == 0 {
    io::close_fds(fds[..nfds]);
    return RecvStatus.Eof;
  }

  guard n > 0 else {
    io::close_fds(fds[..nfds]);
    return RecvStatus.Err;
  }

  guard nfds <= 0 || io::fd_count(c.rx_fds) + nfds <= io::FD_QUEUE_CAP else {
    io::close_fds(fds[..nfds]);
    return RecvStatus.Err;
  }

  c.rx.append(chunk[..n]);
  for i in nfds as i64 {
    guard io::push_fd(c.rx_fds, fds[i]) else {
      io::close_fds(fds[i + 1..nfds]);
      return RecvStatus.Err;
    }
  }

  return RecvStatus.Read;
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
    c.compositor_version = version;
  } else if name == xdg::WM_BASE_INTERFACE && c.shell == 0 {
    c.shell = allocate_id(c);
    wl_req::req_registry_bind(c.tx, c.registry, global, name, 1, c.shell);
    c.shell_version = version;
  } else if name == wl::SHM_INTERFACE {
    c.shm_global = global;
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
