// Shared nonblocking Unix socketpair peer helpers for live epoll integration tests.
namespace live;

import binary;
import slice_pool;

import .server;
import .shm;
import native.linux;
import src.io.fd_queue;
import src.platform.os;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.reactor.event_loop;
import src.reactor.scheduler;
import src.server.client;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import src.wire.codec;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Live Unix socketpair peer attached to an in-process server::Server and epoll instance.
root struct Peer {
  slot: i32 = -1,
  peer_fd: i32 = -1,
  next_id: u32 = 2,
  rx_buf: u8[>..] = [],
  done_ids: u32[>..] = [],
  done_times: u32[>..] = [],
  deleted_ids: u32[>..] = [],
  global_names: u32[>..] = [],
  removed_globals: u32[>..] = [],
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

// Allocates the next dense client-side Wayland object ID for `peer`.
//
// **Parameters**
//
// - `peer` — Live socket peer.
//
// **Returns**
//
// Fresh object ID (`>= 2`).
fn alloc_id(peer: Peer&) -> u32 {
  let id = peer.next_id;
  peer.next_id += 1;
  return id;
}

// Creates a nonblocking `AF_UNIX` socketpair and registers the server end in `srv` and `srv.epfd`.
//
// **Parameters**
//
// - `srv` — Wire server owning `epfd` and client slots.
// - `peer` — Socket peer initialized with the client slot and peer descriptor.
//
// **Returns**
//
// `true` on success.
// `false` for an attached peer, a full server or a socketpair or epoll failure.
fn attach(srv: server::Server&, peer: Peer&) -> bool {
  guard srv.live_clients < server::MAX_CLIENTS && peer.peer_fd < 0 else { return false; }

  var socks: i32[2] = [-1; 2];
  let flags = linux::SOCK_STREAM | linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC;
  guard linux::socketpair(linux::AF_UNIX, flags, 0, socks[0]) == 0 else { return false; }

  let server_fd = socks[0];
  let peer_fd = socks[1];

  var slot: i32 = -1;
  var gen: u32 = 1;
  if srv.free_clients.len > 0 {
    slot = srv.free_clients.pop() as i32;
    gen = server::next_client_gen(srv.clients[slot].gen);
    srv.clients[slot].activate_client(gen, server_fd);
  } else {
    slot = srv.clients.len as i32;
    srv.clients.push(server::Client { active: true, gen: 1, fd: server_fd, .. });
  }

  let tag = server::client_tag(slot, gen);
  guard platform::poll_add(srv.epfd, server_fd, linux::EPOLLIN, tag) else {
    platform::close_fd(server_fd);
    platform::close_fd(peer_fd);
    srv.clients[slot].deactivate_client();
    srv.free_clients.push(slot);

    return false;
  }

  srv.live_clients += 1;
  srv.clients[slot].owned_ids.push(wire::DISPLAY_ID);
  srv.clients[slot].live_objects = 1;
  srv.objects.insert(
    server::object_key(slot, wire::DISPLAY_ID),
    server::ObjectEntry {
      obj: server::Object.Display,
      version: 1,
      owned_idx: 0,
    },
  );

  peer.slot = slot;
  peer.peer_fd = peer_fd;
  peer.next_id = 2;
  peer.registry_id = 0;
  peer.shm_id = 0;
  peer.xdg_id = 0;

  peer.rx_buf.clear();
  peer.clear_events();

  return true;
}

// Closes the client-side descriptor of `peer` if open.
//
// **Parameters**
//
// - `peer` — Live socket peer to close.
fn close_fd(peer: Peer&) {
  if peer.peer_fd >= 0 {
    platform::close_fd(peer.peer_fd);
    peer.peer_fd = -1;
  }
}

// Reads all currently available nonblocking bytes from `peer.peer_fd` and parses Wayland events.
//
// **Parameters**
//
// - `peer` — Live socket peer whose incoming frames are drained and decoded.
//
// **Returns**
//
// Number of bytes read from the kernel socket buffer.
fn drain(peer: Peer&) -> i64 {
  var total: i64 = 0;
  var chunk = default<u8[4096]>();

  loop {
    let n = platform::socket_read(peer.peer_fd, chunk);
    if n <= 0 { break; }
    peer.rx_buf.append(chunk[..n]);
    total += n;
  }

  var off: i64 = 0;
  while peer.rx_buf.len - off >= wire::HEADER_BYTES {
    let id = binary::u32le(peer.rx_buf, off);
    let word = binary::u32le(peer.rx_buf, off + 4);
    let size = (word >> 16) as i64;
    let op = word as! u16;

    if size < wire::HEADER_BYTES || peer.rx_buf.len - off < size { break; }

    if id == wire::DISPLAY_ID {
      if op == wl::DISPLAY_EVT_DELETE_ID && size == 12 {
        peer.deleted_ids.push(binary::u32le(peer.rx_buf, off + 8));
      } else if op == wl::DISPLAY_EVT_ERROR && size >= 16 {
        peer.has_error = true;
        peer.error_id = binary::u32le(peer.rx_buf, off + 8);
        peer.error_code = binary::u32le(peer.rx_buf, off + 12);
      }
    } else if peer.registry_id != 0 && id == peer.registry_id && op == wl::REGISTRY_EVT_GLOBAL && size >= 12 {
      peer.global_names.push(binary::u32le(peer.rx_buf, off + 8));
    } else if peer.registry_id != 0 && id == peer.registry_id && op == wl::REGISTRY_EVT_GLOBAL_REMOVE && size == 12 {
      peer.removed_globals.push(binary::u32le(peer.rx_buf, off + 8));
    } else if peer.shm_id != 0 && id == peer.shm_id && op == wl::SHM_EVT_FORMAT && size == 12 {
      peer.shm_formats.push(binary::u32le(peer.rx_buf, off + 8));
    } else if peer.xdg_id != 0 && id == peer.xdg_id && op == xdg::SURFACE_EVT_CONFIGURE && size == 12 {
      peer.configure_serial = binary::u32le(peer.rx_buf, off + 8);
    } else if op == wl::BUFFER_EVT_RELEASE && size == 8 {
      peer.released_buffers.push(id);
    } else if op == wl::CALLBACK_EVT_DONE && size == 12 {
      peer.done_ids.push(id);
      peer.done_times.push(binary::u32le(peer.rx_buf, off + 8));
    }

    off += size;
  }

  if off > 0 {
    let remaining = peer.rx_buf.len - off;
    if remaining > 0 {
      peer.rx_buf[..remaining].move_from(peer.rx_buf[off..]);
    }

    peer.rx_buf.resize(remaining, 0);
  }

  return total;
}

// Clears decoded event logs on `peer` without dropping unread partial wire bytes.
//
// **Parameters**
//
// - `peer` — Live socket peer whose decoded event vectors are cleared.
fn clear_events(peer: Peer&) {
  peer.done_ids.clear();
  peer.done_times.clear();
  peer.deleted_ids.clear();
  peer.global_names.clear();
  peer.removed_globals.clear();
  peer.shm_formats.clear();
  peer.released_buffers.clear();
  peer.configure_serial = 0;
  peer.has_error = false;
  peer.error_id = 0;
  peer.error_code = 0;
}

// Writes `wl_registry`, `wl_compositor` v1, `create_surface`, and `wl_display.sync` onto `peer.peer_fd`.
//
// **Parameters**
//
// - `peer` — Live socket peer.
//
// **Returns**
//
// Created `wl_surface` ID, trailing `wl_display.sync` ID, and write success flag.
fn send_bind_surface(peer: Peer&) -> u32, u32, bool {
  let reg = peer.alloc_id();
  let comp = peer.alloc_id();
  let surf = peer.alloc_id();
  let sync_cb = peer.alloc_id();

  var req: u8[>..] = [];
  wl_req::req_display_get_registry(req, wire::DISPLAY_ID, reg);
  wl_req::req_registry_bind(req, reg, wayland::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 1, comp);
  wl_req::req_compositor_create_surface(req, comp, surf);
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_cb);

  return surf, sync_cb, platform::socket_write(peer.peer_fd, req);
}

// Writes a `wl_display.sync` request onto `peer.peer_fd`.
//
// **Parameters**
//
// - `peer` — Live socket peer.
//
// **Returns**
//
// Allocated callback ID and write success flag.
fn send_sync(peer: Peer&) -> u32, bool {
  let scb = peer.alloc_id();
  var req: u8[>..] = [];

  wl_req::req_display_sync(req, wire::DISPLAY_ID, scb);

  return scb, platform::socket_write(peer.peer_fd, req);
}

// Writes a burst of 64 `wl_display.sync` requests onto `peer.peer_fd`.
//
// **Parameters**
//
// - `peer` — Live socket peer.
//
// **Returns**
//
// `true` if the full burst was written to the socket.
fn send_sync_burst(peer: Peer&) -> bool {
  var batch: u8[>..] = [];
  for _ in 64 {
    wl_req::req_display_sync(batch, wire::DISPLAY_ID, peer.alloc_id());
  }

  return platform::socket_write(peer.peer_fd, batch);
}

// Writes two frame callbacks, a commit, and a trailing `wl_display.sync` onto `peer.peer_fd`.
//
// **Parameters**
//
// - `peer` — Live socket peer.
// - `surf` — Target `wl_surface` object ID.
//
// **Returns**
//
// First frame callback ID, second frame callback ID, and sync callback ID (`0` on write failure).
fn send_two_frames_and_sync(peer: Peer&, surf: u32) -> u32, u32, u32 {
  let cb1 = peer.alloc_id();
  let cb2 = peer.alloc_id();
  let sync1 = peer.alloc_id();

  var req: u8[>..] = [];
  wl_req::req_surface_frame(req, surf, cb1);
  wl_req::req_surface_frame(req, surf, cb2);
  wl_req::req_surface_commit(req, surf);
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync1);

  if !platform::socket_write(peer.peer_fd, req) {
    return 0, 0, 0;
  }

  return cb1, cb2, sync1;
}

// Writes `wl_surface.frame(cb)` followed by `wl_surface.commit()` onto `peer.peer_fd`.
//
// **Parameters**
//
// - `peer` — Live socket peer.
// - `surf` — Target `wl_surface` object ID.
//
// **Returns**
//
// Allocated `wl_callback` ID and write success flag.
fn send_frame_commit(peer: Peer&, surf: u32) -> u32, bool {
  let cb = peer.alloc_id();
  var req: u8[>..] = [];

  wl_req::req_surface_frame(req, surf, cb);
  wl_req::req_surface_commit(req, surf);

  return cb, platform::socket_write(peer.peer_fd, req);
}
