// Exercise mapping through the epoll loop, SCM_RIGHTS and a real peer disconnect.
namespace shm_mapping_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.wire.server;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.shm;
import tests.common.socket_peer;

fn test_repeated_mapped_disconnect(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  shm_util::init_server(t, srv, true);
  defer shm_util::teardown_server(srv, rx, tx, state);

  let fd, _ = shm_util::make_backing_file(t, 64, false);
  defer linux::close_fd(fd);

  let fd_base = shm_util::probe_lowest_fd(t);
  var peer = socket_peer::Peer {};
  defer socket_peer::close_fd(peer);

  var req: u8[>..] = [];
  for turn in 32 {
    let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, peer);
    let format = if turn % 2 == 0 { wl::SHM_FORMAT_XRGB8888 } else { wl::SHM_FORMAT_ARGB8888 };
    let surface, buffer = shm_util::send_initial_commit(t, peer, fd, format);
    shm_util::pump(t, srv, rx, tx, state);
    let _ = socket_peer::drain(peer);
    t.assert_false(peer.has_error);
    t.assert_ne(0, peer.configure_serial);
    t.assert_eq(0, state.live_shm_images);

    var source: u8[64] = [turn as u8; 64];
    t.assert_true(linux::pwrite_all(fd, source, 0));

    req.clear();
    xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial);
    wl_req::req_surface_attach(req, surface, buffer, 0, 0);
    wl_req::req_surface_commit(req, surface);
    t.assert_true(linux::socket_write(peer.peer_fd, req));

    shm_util::pump(t, srv, rx, tx, state);
    let _ = socket_peer::drain(peer);

    t.assert_false(peer.has_error);
    t.assert_eq(1, peer.released_buffers.len);
    t.assert_eq(buffer, peer.released_buffers[0]);
    t.assert_eq(1, state.live_shm_images);
    t.assert_eq(1, state.shm.live_fds);
    t.assert_eq(64, state.shm.total_copy_bytes);
    t.assert_eq(64, state.shm.total_backing_bytes);

    var overwrite: u8[64] = [0xFF; 64];
    t.assert_true(linux::pwrite_all(fd, overwrite, 0));
    t.assert_true(core::view_shm_image(state, state.surfaces[0].image).bytes == source);

    socket_peer::close_fd(peer);
    shm_util::pump(t, srv, rx, tx, state);
    t.assert_eq(0, srv.live_clients);
    t.assert_eq(0, wire::object_count(srv));
    t.assert_eq(0, core::object_count(state));
    t.assert_eq(0, state.shm.live_fds);
    t.assert_eq(0, state.shm.total_copy_bytes);
    t.assert_eq(0, state.shm.total_backing_bytes);
    t.assert_eq(fd_base, shm_util::probe_lowest_fd(t));
  }

  t.assert_eq(2048, state.shm.total_copied_bytes);
  t.assert_eq(1, state.shm_images.len);
}
