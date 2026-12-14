// Shared nonblocking Unix socketpair peer helpers for live epoll integration tests.
namespace socket_peer;

import binary;

import native.linux;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.client;
import src.wire.codec;
import src.wire.objects;
import src.wire.server;
import tests.common.proto.wayland_client;

// Live Unix socketpair peer attached to an in-process wire::Server and epoll instance.
root struct Peer {
  slot: i32 = -1,
  peer_fd: i32 = -1,
  next_id: u32 = 2,
  rx_buf: u8[>..] = [],
  done_ids: u32[>..] = [],
  done_times: u32[>..] = [],
  deleted_ids: u32[>..] = [],
  global_names: u32[>..] = [],
  shm_formats: u32[>..] = [],
  released_buffers: u32[>..] = [],
  registry_id: u32 = 0,
  shm_id: u32 = 0,
  xdg_id: u32 = 0,
  configure_serial: u32 = 0,
  has_error: bool = false,
  error_id: u32 = 0,
  error_code: u32 = 0,
}

// Allocates the next dense client-side Wayland object ID for `p`.
//
// **Parameters**
//
// - `p` — Live socket peer.
//
// **Returns**
//
// Fresh object ID (`>= 2`).
fn alloc_id(p: Peer&) -> u32 {
  let id = p.next_id;
  p.next_id += 1;
  return id;
}

// Creates a nonblocking `AF_UNIX` socketpair and registers the server end in `srv` and `srv.epfd`.
//
// **Parameters**
//
// - `srv` — Wire server owning `epfd` and client slots.
// - `p` — Socket peer initialized with the client slot and peer descriptor.
//
// **Returns**
//
// `true` on success.
// `false` for an attached peer, a full server or a socketpair or epoll failure.
fn attach(srv: wire::Server&, p: Peer&) -> bool {
  guard srv.live_clients < wire::MAX_CLIENTS && p.peer_fd < 0 else { return false; }
  var socks: i32[2] = [-1; 2];
  let flags = linux::SOCK_STREAM | linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC;
  guard linux::socketpair(linux::AF_UNIX, flags, 0, socks[0]) == 0 else { return false; }

  let server_fd = socks[0];
  let peer_fd = socks[1];

  var slot: i32 = -1;
  var gen: u32 = 1;
  if srv.free_clients.len > 0 {
    slot = srv.free_clients.pop() as i32;
    gen = wire::next_client_gen(srv.clients[slot].gen);
    wire::activate_client(srv.clients[slot], gen, server_fd);
  } else {
    slot = srv.clients.len as i32;
    srv.clients.push(wire::Client {
      active: true,
      gen: 1,
      fd: server_fd,
      ..
    });
  }

  let tag = wire::client_tag(slot, gen);
  guard linux::epoll_ctl(srv.epfd, linux::EPOLL_CTL_ADD, server_fd, linux::EPOLLIN, tag) else {
    linux::close_fd(server_fd);
    linux::close_fd(peer_fd);
    wire::deactivate_client(srv.clients[slot]);
    srv.free_clients.push(slot);

    return false;
  }

  srv.live_clients += 1;
  srv.clients[slot].owned_ids.push(wire::DISPLAY_ID);
  srv.clients[slot].live_objects = 1;
  srv.objects.insert(
    wire::object_key(slot, wire::DISPLAY_ID),
    wire::ObjectEntry {
      obj: wire::Object.Display,
      version: 1,
      owned_idx: 0,
    },
  );

  p.slot = slot;
  p.peer_fd = peer_fd;
  p.next_id = 2;
  p.registry_id = 0;
  p.shm_id = 0;
  p.xdg_id = 0;

  p.rx_buf.clear();
  clear_events(p);

  return true;
}

// Closes the client-side descriptor of `p` if open.
//
// **Parameters**
//
// - `p` — Live socket peer to close.
fn close_fd(p: Peer&) {
  if p.peer_fd >= 0 {
    linux::close_fd(p.peer_fd);
    p.peer_fd = -1;
  }
}

// Reads all currently available nonblocking bytes from `p.peer_fd` and parses Wayland events.
//
// **Parameters**
//
// - `p` — Live socket peer whose incoming frames are drained and decoded.
//
// **Returns**
//
// Number of bytes read from the kernel socket buffer.
fn drain(p: Peer&) -> i64 {
  var total: i64 = 0;
  var chunk: u8[4096] = [0; 4096];

  loop {
    let n = linux::socket_read(p.peer_fd, chunk);
    if n <= 0 { break; }
    p.rx_buf.append(chunk[..n]);
    total += n;
  }

  var off: i64 = 0;
  while p.rx_buf.len - off >= wire::HEADER_BYTES {
    let id = binary::u32le(p.rx_buf, off);
    let word = binary::u32le(p.rx_buf, off + 4);
    let size = (word >> 16) as i64;
    let op = word as! u16;

    if size < wire::HEADER_BYTES || p.rx_buf.len - off < size { break; }

    if id == wire::DISPLAY_ID {
      if op == wl::DISPLAY_EVT_DELETE_ID && size == 12 {
        p.deleted_ids.push(binary::u32le(p.rx_buf, off + 8));
      } else if op == wl::DISPLAY_EVT_ERROR && size >= 16 {
        p.has_error = true;
        p.error_id = binary::u32le(p.rx_buf, off + 8);
        p.error_code = binary::u32le(p.rx_buf, off + 12);
      }
    } else if p.registry_id != 0 && id == p.registry_id && op == wl::REGISTRY_EVT_GLOBAL && size >= 12 {
      p.global_names.push(binary::u32le(p.rx_buf, off + 8));
    } else if p.shm_id != 0 && id == p.shm_id && op == wl::SHM_EVT_FORMAT && size == 12 {
      p.shm_formats.push(binary::u32le(p.rx_buf, off + 8));
    } else if p.xdg_id != 0 && id == p.xdg_id && op == xdg::SURFACE_EVT_CONFIGURE && size == 12 {
      p.configure_serial = binary::u32le(p.rx_buf, off + 8);
    } else if op == wl::BUFFER_EVT_RELEASE && size == 8 {
      p.released_buffers.push(id);
    } else if op == wl::CALLBACK_EVT_DONE && size == 12 {
      p.done_ids.push(id);
      p.done_times.push(binary::u32le(p.rx_buf, off + 8));
    }

    off += size;
  }

  if off > 0 {
    let remaining = p.rx_buf.len - off;
    if remaining > 0 {
      p.rx_buf[..remaining].move_from(p.rx_buf[off..]);
    }

    p.rx_buf.resize(remaining, 0);
  }

  return total;
}

// Clears decoded event logs on `p` without dropping unread partial wire bytes.
//
// **Parameters**
//
// - `p` — Live socket peer whose decoded event vectors are cleared.
fn clear_events(p: Peer&) {
  p.done_ids.clear();
  p.done_times.clear();
  p.deleted_ids.clear();
  p.global_names.clear();
  p.shm_formats.clear();
  p.released_buffers.clear();
  p.configure_serial = 0;
  p.has_error = false;
  p.error_id = 0;
  p.error_code = 0;
}

// Writes `wl_registry`, `wl_compositor` v1, `create_surface`, and `wl_display.sync` onto `p.peer_fd`.
//
// **Parameters**
//
// - `p` — Live socket peer.
//
// **Returns**
//
// Created `wl_surface` ID, trailing `wl_display.sync` ID, and write success flag.
fn send_bind_surface(p: Peer&) -> u32, u32, bool {
  let reg = alloc_id(p);
  let comp = alloc_id(p);
  let surf = alloc_id(p);
  let sync_cb = alloc_id(p);

  var req: u8[>..] = [];
  wl_req::req_display_get_registry(req, wire::DISPLAY_ID, reg);
  wl_req::req_registry_bind(req, reg, core::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 1, comp);
  wl_req::req_compositor_create_surface(req, comp, surf);
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_cb);

  return surf, sync_cb, linux::socket_write(p.peer_fd, req);
}

// Writes a `wl_display.sync` request onto `p.peer_fd`.
//
// **Parameters**
//
// - `p` — Live socket peer.
//
// **Returns**
//
// Allocated callback ID and write success flag.
fn send_sync(p: Peer&) -> u32, bool {
  let scb = alloc_id(p);
  var req: u8[>..] = [];

  wl_req::req_display_sync(req, wire::DISPLAY_ID, scb);

  return scb, linux::socket_write(p.peer_fd, req);
}

// Writes a burst of 64 `wl_display.sync` requests onto `p.peer_fd`.
//
// **Parameters**
//
// - `p` — Live socket peer.
//
// **Returns**
//
// `true` if the full burst was written to the socket.
fn send_sync_burst(p: Peer&) -> bool {
  var batch: u8[>..] = [];
  for _ in 64 {
    wl_req::req_display_sync(batch, wire::DISPLAY_ID, alloc_id(p));
  }

  return linux::socket_write(p.peer_fd, batch);
}

// Writes two frame callbacks, a commit, and a trailing `wl_display.sync` onto `p.peer_fd`.
//
// **Parameters**
//
// - `p` — Live socket peer.
// - `surf` — Target `wl_surface` object ID.
//
// **Returns**
//
// First frame callback ID, second frame callback ID, and sync callback ID (`0` on write failure).
fn send_two_frames_and_sync(p: Peer&, surf: u32) -> u32, u32, u32 {
  let cb1 = alloc_id(p);
  let cb2 = alloc_id(p);
  let sync1 = alloc_id(p);

  var req: u8[>..] = [];
  wl_req::req_surface_frame(req, surf, cb1);
  wl_req::req_surface_frame(req, surf, cb2);
  wl_req::req_surface_commit(req, surf);
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync1);

  if !linux::socket_write(p.peer_fd, req) {
    return 0, 0, 0;
  }

  return cb1, cb2, sync1;
}

// Writes `wl_surface.frame(cb)` followed by `wl_surface.commit()` onto `p.peer_fd`.
//
// **Parameters**
//
// - `p` — Live socket peer.
// - `surf` — Target `wl_surface` object ID.
//
// **Returns**
//
// Allocated `wl_callback` ID and write success flag.
fn send_frame_commit(p: Peer&, surf: u32) -> u32, bool {
  let cb = alloc_id(p);
  var req: u8[>..] = [];

  wl_req::req_surface_frame(req, surf, cb);
  wl_req::req_surface_commit(req, surf);

  return cb, linux::socket_write(p.peer_fd, req);
}
