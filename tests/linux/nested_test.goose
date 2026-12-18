// Snapshot isolation and callback authority across delayed output acknowledgements.
namespace nested_test;

import slice_pool;

import goosetest;
import native.linux;
import native.wayland.wayland_client;
import src.core.dispatch;
import src.core.state;
import src.geom.geom;
import src.proto.wayland;
import src.render.backends.nested.adapter;
import src.runtime.event_loop;
import src.scene.latch;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;

fn test_pending_target_tracks_reused_slot(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);

  let link_fd, worker_fd = os_fd::make_socketpair(t);
  defer linux::close_fd(link_fd);
  defer linux::close_fd(worker_fd);

  var link = nested::Output {
    control: link_fd,
    ..
  };
  var out = render::Renderer {};
  var rt = runtime::Loop {};
  rt.repaint.restricted = true;
  core::report_output(srv, tx, state, core::FIRST_OUTPUT, 800, 600);

  var first = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, first);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, first);
  wl_req::req_surface_damage(first.req, ids.wl_id, 0, 0, 1, 1);
  wl_req::req_surface_commit(first.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, first));
  t.assert_true(nested::service(link, out, srv, tx, state, rt));
  t.assert_true(link.pending);
  let old = state.desktop.bottom;
  t.assert_true(core::is_set(old));
  state.surfaces[old.slot].painted = 3;
  core::disconnect_client(srv, rx, tx, state, first.slot);
  t.assert_eq(0, state.live_shm_images);

  var next = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, next);
  let replacement = harness::map_toplevel(t, srv, rx, tx, state, next);
  let _ = harness::commit_frame(next, replacement.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, next));
  t.assert_true(nested::service(link, out, srv, tx, state, rt));

  var signal: u8[9] = [0; 9];
  t.assert_eq(9, linux::socket_read(worker_fd, signal));
  let current = state.desktop.bottom;
  t.assert_eq(old.slot, current.slot);
  t.assert_ne(old.gen, current.gen);
  t.assert_false(core::has_repaint_batches(srv, state, rt.repaint));
  t.assert_eq(0, core::deliver_repaint_batches(srv, tx, state, 10, rt.repaint));
  state.surfaces[current.slot].painted = 3;
  t.assert_eq(1, core::deliver_repaint_batches(srv, tx, state, 20, rt.repaint));
}

fn test_duplicate_target_response_is_rejected(t: goosetest::Test&) {
  var srv = wire::Server {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var out = render::Renderer {};
  let fd, peer = os_fd::make_socketpair(t);
  defer linux::close_fd(fd);
  defer linux::close_fd(peer);
  var link = nested::Output {
    control: fd,
    ..
  };
  for i in 3 {
    if i == 1 { link.pending = true; }
    t.assert_true(linux::socket_write(peer, [1 as u8]));
    t.assert_eq(i == 1, nested::receive_parent(srv, tx, state, link, out));
  }
}

fn test_oversize_scene_rejects_only_its_client(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);

  var renderer = render::Renderer {};
  renderer.pipeline.max_width = 2;
  renderer.pipeline.max_height = 2;
  var device = render::Device {};

  var owner = harness::Session {};
  var peer = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, owner);
  harness::open_session(t, srv, rx, tx, state, peer);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, peer);
  let lower = state.desktop.bottom;
  let lower_image = state.surfaces[lower.slot].image;

  let ids = harness::map_toplevel(t, srv, rx, tx, state, owner);
  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer linux::close_fd(fd);
  let pool = harness::stage_shm_pool(t, srv, owner, fd);
  let buffer = harness::alloc_id(owner);
  harness::track(owner, buffer, harness::TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(owner.req, pool, buffer, 0, 3, 2, 12, wl::SHM_FORMAT_XRGB8888);
  wl_req::req_surface_attach(owner.req, ids.wl_id, buffer, 0, 0);
  wl_req::req_surface_commit(owner.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, owner));

  var rt = runtime::Loop {};
  renderer.active = true;
  renderer.targets.push(render::Target {});
  let ok = render::service_frame(device, renderer, srv, tx, state, rt) {
    serial => render::Acquisition { index: 0, .. }
  };
  t.assert_true(ok);
  t.assert_ne(0, rt.recheck_ns);
  t.assert_eq(0, renderer.serial);
  t.assert_false(renderer.submitted);
  t.assert_true(srv.clients[owner.slot].closing);
  t.assert_false(srv.clients[peer.slot].closing);
  t.assert_false(core::is_set(renderer.last.surface));
  t.assert_true(core::same_handle(lower, core::hit_test(srv, state, 0, 0).surface));
  t.assert_eq(1, state.shm_images[lower_image.slot].ref_count);
  t.assert_eq(0, renderer.pending.len);
  t.assert_eq(0, state.surfaces[lower.slot].painted);
  core::disconnect_client(srv, rx, tx, state, peer.slot);

  core::disconnect_client(srv, rx, tx, state, owner.slot);
  t.assert_eq(0, state.live_shm_images);
  t.assert_eq(0, state.shm.total_copy_bytes);
}

fn test_nested_backpressure_coalesce_unmap(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);

  let link_fd, worker_fd = os_fd::make_socketpair(t);
  defer linux::close_fd(link_fd);
  defer linux::close_fd(worker_fd);

  var link = nested::Output {
    control: link_fd,
    ..
  };
  var out = render::Renderer {};
  var rt = runtime::Loop {};
  core::report_output(srv, tx, state, core::FIRST_OUTPUT, 800, 600);

  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, s);
  let buf_id = s.released_buffers[0];

  // two commits arrive while the target is unavailable
  wl_req::req_surface_attach(s.req, ids.wl_id, buf_id, 0, 0);
  wl_req::req_surface_damage(s.req, ids.wl_id, 0, 0, 1, 1);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_true(nested::service(link, out, srv, tx, state, rt));
  t.assert_true(link.pending);

  wl_req::req_surface_attach(s.req, ids.wl_id, buf_id, 0, 0);
  wl_req::req_surface_damage(s.req, ids.wl_id, 1, 1, 1, 1);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  t.assert_true(nested::service(link, out, srv, tx, state, rt));
  var packet: u8[9] = [0; 9];
  t.assert_eq(9, linux::socket_read(worker_fd, packet));
  t.assert_eq(1, packet[0]);
  var frame = render::Frame {};
  out.pipeline.max_width = 800;
  out.pipeline.max_height = 600;
  t.assert_true(render::latch_frame(srv, tx, out, state, frame));
  t.assert_eq(4, frame.snapshot.commit);
  out.last = frame.snapshot;
  out.pending.clear();
  t.assert_true(core::release_shm_image(state, frame.snapshot.image));

  wl_req::req_surface_attach(s.req, ids.wl_id, 0, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(0, state.live_shm_images);

  t.assert_true(nested::service(link, out, srv, tx, state, rt));
  var clear = render::Frame {};
  t.assert_true(render::latch_frame(srv, tx, out, state, clear));
  t.assert_true(clear.is_clear);
  t.assert_false(core::is_set(clear.snapshot.image));
}

// A burst of motion and a scroll frame occupy just two packets while WSI is waiting.
fn test_parent_input_during_acquisition(t: goosetest::Test&) {
  var pair: i32[2] = [-1; 2];
  let flags = linux::SOCK_SEQPACKET | linux::SOCK_CLOEXEC | linux::SOCK_NONBLOCK;
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, pair[0]));
  defer linux::close_fd(pair[0]);
  defer linux::close_fd(pair[1]);

  var srv = wire::Server {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var out = render::Renderer {};
  var link = nested::Output {
    control: pair[0],
    pending: true,
    ..
  };
  var window = nested::Window {
    control: pair[1],
    ..
  };
  window.devices.version = 5;
  state.seat.enabled = true;
  core::set_capabilities(srv, tx, state, 1);
  state.seat.inside = true;

  for i in 4096 {
    t.assert_true(nested::parent_input(window, parent::Event {
      kind: parent::MOTION,
      serial: i as u32,
      width: i as i32,
      height: -256
    }));
  }
  t.assert_true(nested::flush_motion(window));
  t.assert_true(nested::parent_input(window, parent::Event {
    kind: parent::SOURCE,
    serial: 1,
    ..
  }));
  t.assert_true(nested::parent_input(window, parent::Event {
    kind: parent::AXIS,
    height: -128,
    ..
  }));
  t.assert_true(nested::parent_input(window, parent::Event {
    kind: parent::FRAME,
    ..
  }));
  t.assert_true(linux::socket_write(pair[1], [1 as u8]));

  t.assert_true(nested::receive_parent(srv, tx, state, link, out));
  t.assert_eq(4095, state.seat.x);
  t.assert_eq(-256, state.seat.y);
  t.assert_false(link.ready);
  t.assert_true(nested::receive_parent(srv, tx, state, link, out));
  t.assert_false(link.ready);
  t.assert_true(nested::receive_parent(srv, tx, state, link, out));
  t.assert_true(link.ready);
}

// A bad keymap must release both the original and the received descriptor.
fn test_reject_short_parent_keymap(t: goosetest::Test&) {
  var pair: i32[2] = [-1; 2];
  let flags = linux::SOCK_SEQPACKET | linux::SOCK_CLOEXEC | linux::SOCK_NONBLOCK;
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, pair[0]));
  defer linux::close_fd(pair[0]);
  defer linux::close_fd(pair[1]);

  var srv = wire::Server {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var out = render::Renderer {};
  var link = nested::Output {
    control: pair[0],
    ..
  };
  var window = nested::Window {
    control: pair[1],
    ..
  };
  let before = os_fd::probe_lowest_fd(t);
  let fd = os_fd::make_memfd(t, 1);
  t.assert_true(nested::parent_input(window, parent::Event {
    kind: parent::KEYMAP,
    serial: wl::KEYBOARD_KEYMAP_FORMAT_XKB_V1,
    width: fd,
    extra: 64
  }));
  t.assert_eq(-1, linux::get_fd_flags(fd));
  t.assert_true(nested::receive_parent(srv, tx, state, link, out));
  t.assert_eq(-1, state.seat.map_fd);
  t.assert_eq(0, state.seat.caps);
  t.assert_eq(before, os_fd::probe_lowest_fd(t));
}
