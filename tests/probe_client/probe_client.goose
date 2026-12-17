// Minimal live-socket Wayland client shared by cross-compositor and transport probes.
namespace probe_client;

import os;
import std;

import .events;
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
  compositor_global: u32 = 0,
  compositor_version: u32 = 0,
  shell: u32 = 0,
  shell_version: u32 = 0,
  shm_global: u32 = 0,
  shm_version: u32 = 0,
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
