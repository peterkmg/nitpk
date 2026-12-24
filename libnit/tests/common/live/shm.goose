// Shared live-socket wl_shm pool, buffer, and toplevel handshake helpers for `live::Peer`.
namespace live;

import src.platform.os;

// Layout parameters for creating a `wl_buffer` from a `wl_shm_pool`.
struct ShmBufferSpec {
  offset: i32 = 0,
  width: i32 = 4,
  height: i32 = 4,
  stride: i32 = 16,
  format: u32 = wl::SHM_FORMAT_XRGB8888,
}

// Sends `wl_display.get_registry`, binds `wl_shm`, and appends a trailing `wl_display.sync`.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `peer` — Socket peer whose `registry_id` and `shm_id` are recorded.
// - `version` — Requested `wl_shm` bind version.
//
// **Returns**
//
// `(shm_id, sync_cb_id)`.
fn send_bind_shm<C>(t: C&, peer: Peer&, version: u32) -> u32, u32 {
  let reg = peer.alloc_id();
  let shm = peer.alloc_id();
  let sync_cb = peer.alloc_id();
  peer.registry_id = reg;
  peer.shm_id = shm;

  var req: u8[>..] = [];
  t.assert_true(wl_req::req_display_get_registry(req, wire::DISPLAY_ID, reg));
  t.assert_true(wl_req::req_registry_bind(req, reg, wayland::GLOBAL_SHM, wl::SHM_INTERFACE, version, shm));
  t.assert_true(wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_cb));
  t.assert_true(platform::socket_write(peer.peer_fd, req));

  return shm, sync_cb;
}

// Sends `wl_shm.create_pool` with a duplicated descriptor over `SCM_RIGHTS` on `peer.peer_fd`.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `peer` — Live socket peer with `peer.shm_id` bound.
// - `backing_fd` — Open descriptor to duplicate and transmit via `SCM_RIGHTS`.
// - `size` — Declared pool size argument.
//
// **Returns**
//
// Allocated `wl_shm_pool` object ID.
fn send_create_pool<C>(t: C&, peer: Peer&, backing_fd: i32, size: i32) -> u32 {
  let pool_id = peer.alloc_id();
  let dup_fd = linux::dup_fd_cloexec(backing_fd, 0);
  t.assert_true(dup_fd >= 0);

  var req: u8[>..] = [];
  var out_fds = io::FdQueue {};
  defer out_fds.close_fd_queue();

  t.assert_true(wl_req::req_shm_create_pool(req, out_fds, peer.shm_id, pool_id, dup_fd, size));
  let fds = out_fds.fds[out_fds.head..out_fds.fds.len];
  t.assert_eq(req.len, platform::send_msg(peer.peer_fd, req, fds));

  return pool_id;
}

// Sends `wl_shm_pool.create_buffer` on `peer.peer_fd` using `spec` and returns the allocated buffer ID.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `peer` — Live socket peer.
// - `pool_id` — Parent `wl_shm_pool` wire object ID.
// - `spec` — Buffer offset, dimensions, stride, and format.
//
// **Returns**
//
// Allocated `wl_buffer` object ID.
fn send_create_buffer<C>(t: C&, peer: Peer&, pool_id: u32, spec: ShmBufferSpec) -> u32 {
  let buf_id = peer.alloc_id();
  var req: u8[>..] = [];
  t.assert_true(
    wl_req::req_shm_pool_create_buffer(
      req,
      pool_id,
      buf_id,
      spec.offset,
      spec.width,
      spec.height,
      spec.stride,
      spec.format,
    ),
  );
  t.assert_true(platform::socket_write(peer.peer_fd, req));
  return buf_id;
}

// Resolves `buf_id` on `peer.slot` and runs `wayland::copy_shm_buffer` with the client's live generation.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `state` — Core protocol state.
// - `peer` — Live socket peer owning `buf_id`.
// - `buf_id` — Wire object ID of the `wl_buffer`.
//
// **Returns**
//
// `(image_handle, copy_status)` returned by `wayland::copy_shm_buffer`.
fn copy_buffer<C>(
  t: C&,
  srv: server::Server&,
  state: wayland::State&,
  peer: Peer&,
  buf_id: u32,
) -> ds::Handle, wayland::ShmCopyStatus {
  let buf_h, ok = wayland::resolve_object(srv, state, peer.slot, buf_id, wayland::ObjectKind.Buffer);
  t.assert_true(ok);
  return state.copy_shm_buffer(buf_h, srv.clients[peer.slot].gen);
}

// Attaches a socket peer, binds `wl_shm`, pumps the server, and drains initial events.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Running wire server accepting client descriptors.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
// - `peer` — Unattached socket peer initialized and bound to `wl_shm`.
//
// **Returns**
//
// Bound `wl_shm` wire object ID.
fn attach_and_bind_shm<C>(
  t: C&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  peer: Peer&,
) -> u32 {
  t.assert_true(srv.attach(peer));
  let shm_id, _ = send_bind_shm(t, peer, wl::SHM_VERSION);
  pump(t, srv, rx, tx, state);
  let _ = peer.drain();
  peer.clear_events();
  return shm_id;
}

// Binds compositor and shell, creates a 4×4 buffer, and requests the initial configure.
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
fn send_initial_commit<C>(t: C&, peer: Peer&, fd: i32, format: u32) -> u32, u32 {
  let pool = send_create_pool(t, peer, fd, 64);
  let buffer = peer.alloc_id();
  let compositor = peer.alloc_id();
  let wm = peer.alloc_id();
  let surface = peer.alloc_id();
  peer.xdg_id = peer.alloc_id();
  let top = peer.alloc_id();
  let registry = peer.registry_id;

  var req: u8[>..] = [];
  wl_req::req_shm_pool_create_buffer(req, pool, buffer, 0, 4, 4, 16, format);
  wl_req::req_shm_pool_destroy(req, pool);
  wl_req::req_registry_bind(req, registry, wayland::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 1, compositor);
  wl_req::req_registry_bind(req, registry, wayland::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 1, wm);
  wl_req::req_compositor_create_surface(req, compositor, surface);
  xdg_req::req_wm_base_get_xdg_surface(req, wm, peer.xdg_id, surface);
  xdg_req::req_surface_get_toplevel(req, peer.xdg_id, top);
  wl_req::req_surface_commit(req, surface);

  t.assert_true(platform::socket_write(peer.peer_fd, req));

  return surface, buffer;
}
