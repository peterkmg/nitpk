// Shared real-file and socketpair helpers for wl_shm v1 Linux integration tests.
namespace shm_util;

import binary;
import os;
import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.io.fd_queue;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.runtime.event_loop;
import src.runtime.scheduler;
import src.wire.client;
import src.wire.codec;
import src.wire.objects;
import src.wire.server;
import tests.common.harness;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.socket_peer;

// Probes the lowest currently unused kernel file descriptor number via a temporary pipe.
//
// **Parameters**
//
// - `t` — Test context for assertions.
//
// **Returns**
//
// Lowest free file descriptor number observed before closing the probe pipe.
fn probe_lowest_fd<C>(t: C&) -> i32 {
  var ends: i32[2] = [-1; 2];
  t.assert_eq(0, linux::pipe2(ends[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
  let low = ends[0];
  linux::close_fd(ends[0]);
  linux::close_fd(ends[1]);
  return low;
}

// Appends unsigned decimal digits of `val` into `out`.
//
// **Parameters**
//
// - `out` — Destination byte buffer.
// - `val` — Unsigned integer value to format.
fn append_u64(out: u8[>..]&, val: u64) {
  if val == 0 {
    out.push('0');
    return;
  }

  var digits: u8[24] = [0; 24];
  var count: i64 = 0;
  var rem = val;
  while rem > 0 {
    digits[count] = ('0' + (rem % 10)) as! u8;
    rem /= 10;
    count += 1;
  }

  for i in count {
    out.push(digits[count - 1 - i]);
  }
}

// Creates a real unlinked regular file in `/tmp` sized to `size` bytes, plus an optional write-only handle.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `size` — Initial file size in bytes (`>= 0`).
// - `open_wronly` — When `true`, also opens a separate `O_WRONLY` descriptor before unlinking.
//
// **Returns**
//
// `(rw_fd, wronly_fd)` where `wronly_fd` is `-1` when `open_wronly` is `false`.
fn make_backing_file(t: goosetest::Test&, size: i64, open_wronly: bool) -> i32, i32 {
  let stamp = clock_ns() as u64;
  var path: u8[>..] = [];
  var rw_fd: i32 = -1;

  for attempt in 64 {
    path.clear();
    path.append("/tmp/nitpk-shm-");
    append_u64(path, stamp);
    path.push('-');
    append_u64(path, attempt as u64);
    path.push(0);

    let flags = linux::O_RDWR | linux::O_CREAT | linux::O_EXCL | linux::O_CLOEXEC;
    rw_fd = linux::open_with_mode(path[0], flags, 0x180);
    if rw_fd >= 0 { break; }
  }

  t.assert_true(rw_fd >= 0);

  var wo_fd: i32 = -1;
  if open_wronly {
    wo_fd = linux::open_with_mode(path[0], linux::O_WRONLY | linux::O_CLOEXEC, 0);
    t.assert_true(wo_fd >= 0);
  }

  t.assert_eq(0, linux::unlink(path[0]));
  if size > 0 {
    t.assert_eq(0, linux::ftruncate(rw_fd, size));
  }

  return rw_fd, wo_fd;
}

// Initializes an epoll-backed `wire::Server` with the requested client FD policy.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Server to initialize.
// - `allow_fds` — Whether incoming `SCM_RIGHTS` descriptors are permitted.
fn init_server(t: goosetest::Test&, srv: wire::Server&, allow_fds: bool) {
  srv.epfd = linux::epoll_create();
  t.assert_true(srv.epfd >= 0);
  srv.running = true;
  srv.allow_client_fds = allow_fds;
}

// Runs one `runtime::step` and continues only while buffered input or deferred flushes remain pending.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
fn pump(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
) {
  var rt = runtime::Loop {};
  var events: linux::PollEvent[32] = [linux::PollEvent {
    tag: 0,
    events: 0
  }; 32];

  for i in 8 {
    t.assert_true(runtime::step(srv, rx, tx, state, rt, events) {
      wire_srv,
      wire_rx,
      wire_tx,
      proto_state,
      slot => core::drain_requests(wire_srv, wire_rx, wire_tx, proto_state, slot)
    });
    if srv.flush_mask == 0 && srv.buffered_mask == 0 {
      break;
    }
    t.assert_true(i < 7);
  }
}

// Sends `wl_display.get_registry`, binds `wl_shm` v1, and appends a trailing `wl_display.sync`.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `p` — Socket peer whose `registry_id` and `shm_id` are recorded.
// - `version` — Requested `wl_shm` bind version.
//
// **Returns**
//
// `(shm_id, sync_cb_id)`.
fn send_bind_shm(t: goosetest::Test&, p: socket_peer::Peer&, version: u32) -> u32, u32 {
  let reg = socket_peer::alloc_id(p);
  let shm = socket_peer::alloc_id(p);
  let sync_cb = socket_peer::alloc_id(p);
  p.registry_id = reg;
  p.shm_id = shm;

  var req: u8[>..] = [];
  t.assert_true(wl_req::req_display_get_registry(req, wire::DISPLAY_ID, reg));
  t.assert_true(wl_req::req_registry_bind(req, reg, wire::GLOBAL_SHM, wl::SHM_INTERFACE, version, shm));
  t.assert_true(wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_cb));
  t.assert_true(linux::socket_write(p.peer_fd, req));

  return shm, sync_cb;
}

// Sends `wl_shm.create_pool` with a duplicated descriptor over `SCM_RIGHTS` on `p.peer_fd`.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `p` — Live socket peer with `p.shm_id` bound.
// - `backing_fd` — Open descriptor to duplicate and transmit via `SCM_RIGHTS`.
// - `size` — Declared pool size argument.
//
// **Returns**
//
// Allocated `wl_shm_pool` object ID.
fn send_create_pool(t: goosetest::Test&, p: socket_peer::Peer&, backing_fd: i32, size: i32) -> u32 {
  let pool_id = socket_peer::alloc_id(p);
  let dup_fd = linux::dup_fd_cloexec(backing_fd, 0);
  t.assert_true(dup_fd >= 0);

  var req: u8[>..] = [];
  var out_fds = io::FdQueue {};
  defer io::close_fd_queue(out_fds);

  t.assert_true(wl_req::req_shm_create_pool(req, out_fds, p.shm_id, pool_id, dup_fd, size));
  let fds = out_fds.fds[out_fds.head..out_fds.fds.len];
  t.assert_eq(req.len, linux::send_msg(p.peer_fd, req, fds));

  return pool_id;
}

// Attaches a socket peer, binds `wl_shm` v1, pumps the server, and drains initial events.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Running wire server accepting client descriptors.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
// - `p` — Unattached socket peer initialized and bound to `wl_shm` v1.
//
// **Returns**
//
// Bound `wl_shm` wire object ID.
fn attach_and_bind_shm(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  p: socket_peer::Peer&,
) -> u32 {
  t.assert_true(socket_peer::attach(srv, p));
  let shm_id, _ = send_bind_shm(t, p, 1);
  pump(t, srv, rx, tx, state);
  let _ = socket_peer::drain(p);
  socket_peer::clear_events(p);
  return shm_id;
}

// Binds compositor and shell, creates the buffer, and requests the initial configure.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `peer` — Socket client with the SHM global already bound.
// - `fd` — Borrowed backing file.
// - `format` — Wire format of the 4×4 buffer.
//
// **Returns**
//
// Surface and buffer IDs for the responding commit.
fn send_initial_commit(t: goosetest::Test&, peer: socket_peer::Peer&, fd: i32, format: u32) -> u32, u32 {
  let pool = send_create_pool(t, peer, fd, 64);
  let buffer = socket_peer::alloc_id(peer);
  let compositor = socket_peer::alloc_id(peer);
  let wm = socket_peer::alloc_id(peer);
  let surface = socket_peer::alloc_id(peer);
  peer.xdg_id = socket_peer::alloc_id(peer);
  let top = socket_peer::alloc_id(peer);
  let registry = peer.registry_id;

  var req: u8[>..] = [];
  wl_req::req_shm_pool_create_buffer(req, pool, buffer, 0, 4, 4, 16, format);
  wl_req::req_shm_pool_destroy(req, pool);
  wl_req::req_registry_bind(req, registry, wire::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 1, compositor);
  wl_req::req_registry_bind(req, registry, wire::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 1, wm);
  wl_req::req_compositor_create_surface(req, compositor, surface);
  xdg_req::req_wm_base_get_xdg_surface(req, wm, peer.xdg_id, surface);
  xdg_req::req_surface_get_toplevel(req, peer.xdg_id, top);
  wl_req::req_surface_commit(req, surface);

  t.assert_true(linux::socket_write(peer.peer_fd, req));

  return surface, buffer;
}

// Disconnects all active clients on `srv` and closes the server cleanly.
//
// **Parameters**
//
// - `srv` — Wire server to tear down.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
fn teardown_server(srv: wire::Server&, rx: slice_pool<u8>&, tx: slice_pool<u8>&, state: core::State&) {
  for &client, i in srv.clients {
    if client.active {
      core::disconnect_client(srv, rx, tx, state, i as i32);
    }
  }

  wire::close_server(srv);
}

// Stages a v1 SHM binding and a real backing FD in the in-process wire harness.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Server receiving the duplicated descriptor.
// - `s` — Open client session.
// - `fd` — Borrowed backing file with at least 64 bytes.
//
// **Returns**
//
// Newly allocated pool object ID.
fn stage_pool(t: goosetest::Test&, srv: wire::Server&, s: harness::Session&, fd: i32) -> u32 {
  let shm = harness::alloc_id(s);
  let pool = harness::alloc_id(s);
  harness::track(s, shm, harness::TrackKind.Shm);
  t.assert_true(wl_req::req_registry_bind(s.req, s.registry, wire::GLOBAL_SHM, wl::SHM_INTERFACE, 1, shm));
  let owned = linux::dup_fd_cloexec(fd, 0);
  t.assert_true(wl_req::req_shm_create_pool(s.req, srv.clients[s.slot].recv_fds, shm, pool, owned, 64));
  return pool;
}

// Stages a 2×2 buffer and tracks release events, including reuse of a destroyed ID.
//
// **Parameters**
//
// - `s` — Client staging the request.
// - `pool` — SHM pool with at least 64 bytes.
// - `format` — XRGB8888 or premultiplied ARGB8888.
// - `reuse` — Retired ID to reuse or zero for a fresh ID.
//
// **Returns**
//
// Buffer object ID.
fn stage_buffer(s: harness::Session&, pool: u32, format: u32, reuse: u32 = 0) -> u32 {
  let id = if reuse == 0 { harness::alloc_id(s) } else { reuse };
  harness::track(s, id, harness::TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(s.req, pool, id, 0, 2, 2, 8, format);
  return id;
}

// Maps a toplevel through the initial configure and a real SHM commit.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Server accepting SHM requests.
// - `rx` — Receive byte pool.
// - `tx` — Transmit byte pool.
// - `state` — Protocol state borrowing private pixel storage.
// - `s` — Open client session.
//
// **Returns**
//
// Mapped surface and role IDs.
fn map_toplevel(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: harness::Session&,
) -> harness::SurfaceIds {
  let fd, _ = make_backing_file(t, 64, false);
  defer linux::close_fd(fd);
  let pool = stage_pool(t, srv, s, fd);
  let buffer = stage_buffer(s, pool, wl::SHM_FORMAT_XRGB8888);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);
  wl_req::req_surface_attach(s.req, ids.wl_id, buffer, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  let role, ok = core::resolve_object(srv, state, s.slot, ids.role_id, core::ObjectKind.XdgToplevel);
  t.assert_true(ok);
  t.assert_true(core::is_toplevel_mapped(state, role));
  return ids;
}
