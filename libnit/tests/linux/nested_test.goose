// Snapshot isolation and callback authority across delayed output acknowledgements.
namespace nested_test;

import slice_pool;

import goosetest;
import native.linux;
import native.wayland.wayland_client;
import src.backend.backend;
import src.backend.nested.adapter;
import src.geom.geom;
import src.platform.os;
import src.proto.wayland;
import src.reactor.event_loop;
import src.scene.latch;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.default_nested;
import tests.common.harness.harness;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;

fn latch_ready(srv: server::Server&, out: render::Renderer&, state: wayland::State&, frame: render::Frame&) -> bool {
  return match render::latch_frame(srv, out, state, frame) {
    Ready => true,
    _ => false,
  };
}

fn test_pending_target_tracks_reused_slot(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);

  let link_fd, worker_fd = os_fd::make_socketpair(t);
  defer platform::close_fd(link_fd);
  defer platform::close_fd(worker_fd);

  var link = nested::Output { control: link_fd, .. };
  var out = render::Renderer {};
  var rt = reactor::Loop {};
  rt.repaint.restricted = true;
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 800, 600);

  var first = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, first);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, first);
  wl_req::req_surface_damage(first.req, ids.wl_id, 0, 0, 1, 1);
  wl_req::req_surface_commit(first.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, first));
  t.assert_true(link.service(out, srv, tx, state, rt));
  t.assert_eq(nested::TargetState.Pending, link.target);
  let old = state.desktop.stack.first;
  t.assert_true(old.is_set());
  state.surfaces.items[old.slot].painted = 3;
  wayland::disconnect_client(srv, rx, tx, state, first.slot);
  t.assert_eq(0, state.shm_images.live);

  var next = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, next);
  let replacement = harness::map_toplevel(t, srv, rx, tx, state, next);
  let _ = next.commit_frame(replacement.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, next));
  t.assert_true(link.service(out, srv, tx, state, rt));

  var signal = default<u8[9]>();
  t.assert_eq(9, platform::socket_read(worker_fd, signal));
  let current = state.desktop.stack.first;
  t.assert_eq(old.slot, current.slot);
  t.assert_ne(old.gen, current.gen);
  t.assert_false(wayland::has_repaint_batches(srv, state, rt.repaint));
  t.assert_eq(0, wayland::deliver_repaint_batches(srv, tx, state, 10, rt.repaint));
  state.surfaces.items[current.slot].painted = 3;
  t.assert_eq(1, wayland::deliver_repaint_batches(srv, tx, state, 20, rt.repaint));
}

fn test_duplicate_target_response_is_rejected(t: goosetest::Test&) {
  var srv = server::Server {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var redraw = false;
  let fd, peer = os_fd::make_socketpair(t);
  defer platform::close_fd(fd);
  defer platform::close_fd(peer);
  var link = nested::Output { control: fd, .. };
  for i in 3 {
    if i == 1 { link.target = nested::TargetState.Pending; }
    t.assert_true(platform::socket_write(peer, [1 as u8]));
    t.assert_eq(i == 1, nested::receive_parent(srv, tx, state, link, redraw));
  }
}

fn test_oversize_scene_rejects_only_its_client(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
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
  let lower = state.desktop.stack.first;
  let lower_image = state.surfaces.items[lower.slot].image;

  let ids = harness::map_toplevel(t, srv, rx, tx, state, owner);
  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(fd);
  let pool = harness::stage_shm_pool(t, srv, owner, fd);
  let buffer = owner.alloc_id();
  owner.track(buffer, harness::TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(owner.req, pool, buffer, 0, 3, 2, 12, wl::SHM_FORMAT_XRGB8888);
  wl_req::req_surface_attach(owner.req, ids.wl_id, buffer, 0, 0);
  wl_req::req_surface_commit(owner.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, owner));

  var rt = reactor::Loop {};
  renderer.active = true;
  renderer.targets.push(render::Target {});
  // a rejected latch must preserve the previous paint history
  renderer.painted().push(scene::Snapshot { surface: lower, image: lower_image, .. });
  let ok = device.service_frame(renderer, srv, tx, state, rt) {
    serial => render::Acquisition { index: 0, .. }
  };
  t.assert_true(ok);
  t.assert_ne(0, rt.recheck_ns);
  t.assert_eq(0, renderer.serial);
  t.assert_false(renderer.submitted);
  t.assert_true(srv.clients[owner.slot].closing);
  t.assert_false(srv.clients[peer.slot].closing);
  t.assert_false(renderer.last.surface.is_set());
  t.assert_true(lower.same_handle(wayland::hit_test(srv, state, 0, 0).surface));
  t.assert_eq(1, state.shm_images.items[lower_image.slot].ref_count);
  t.assert_eq(0, renderer.pending().len);
  t.assert_eq(1, renderer.painted().len);
  t.assert_true(renderer.painted()[0].image.same_handle(lower_image));
  t.assert_eq(0, state.surfaces.items[lower.slot].painted);
  wayland::disconnect_client(srv, rx, tx, state, peer.slot);

  wayland::disconnect_client(srv, rx, tx, state, owner.slot);
  t.assert_eq(0, state.shm_images.live);
  t.assert_eq(0, state.shm.total_copy_bytes);
}

fn test_nested_backpressure_coalesce_unmap(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);

  let link_fd, worker_fd = os_fd::make_socketpair(t);
  defer platform::close_fd(link_fd);
  defer platform::close_fd(worker_fd);

  var link = nested::Output { control: link_fd, .. };
  var out = render::Renderer {};
  var rt = reactor::Loop {};
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 800, 600);

  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, s);
  let buf_id = s.released_buffers[0];

  // two commits arrive while the target is unavailable
  wl_req::req_surface_attach(s.req, ids.wl_id, buf_id, 0, 0);
  wl_req::req_surface_damage(s.req, ids.wl_id, 0, 0, 1, 1);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_true(link.service(out, srv, tx, state, rt));
  t.assert_eq(nested::TargetState.Pending, link.target);

  wl_req::req_surface_attach(s.req, ids.wl_id, buf_id, 0, 0);
  wl_req::req_surface_damage(s.req, ids.wl_id, 1, 1, 1, 1);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  t.assert_true(link.service(out, srv, tx, state, rt));
  var packet = default<u8[9]>();
  t.assert_eq(9, platform::socket_read(worker_fd, packet));
  t.assert_eq(1, packet[0]);
  var frame = render::Frame {};
  out.pipeline.max_width = 800;
  out.pipeline.max_height = 600;
  t.assert_true(srv.latch_ready(out, state, frame));
  t.assert_eq(4, frame.snapshot.commit);
  out.last = frame.snapshot;
  out.pending().clear();
  t.assert_true(state.release_shm_image(frame.snapshot.image));

  wl_req::req_surface_attach(s.req, ids.wl_id, 0, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(0, state.shm_images.live);

  t.assert_true(link.service(out, srv, tx, state, rt));
  var clear = render::Frame {};
  t.assert_true(srv.latch_ready(out, state, clear));
  t.assert_true(clear.is_clear);
  t.assert_false(clear.snapshot.image.is_set());
}

// A burst of motion and a scroll frame occupy just two packets while WSI is waiting.
fn test_parent_input_during_acquisition(t: goosetest::Test&) {
  var pair: i32[2] = [-1; 2];
  let flags = linux::SOCK_SEQPACKET | linux::SOCK_CLOEXEC | linux::SOCK_NONBLOCK;
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, pair[0]));
  defer platform::close_fd(pair[0]);
  defer platform::close_fd(pair[1]);

  var srv = server::Server {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var out = render::Renderer {};
  var link = nested::Output { control: pair[0], target: nested::TargetState.Pending, .. };
  var window = nested::Window { control: pair[1], .. };
  window.devices.version = 5;
  state.seat.enabled = true;
  wayland::set_capabilities(srv, tx, state, 1);
  state.seat.inside = true;

  for i in 4096 {
    t.assert_true(window.parent_input(parent::Event {
      kind: parent::MOTION,
      serial: i as u32,
      width: i as i32,
      height: -256
    }));
  }
  t.assert_true(window.flush_motion());
  t.assert_true(window.parent_input(parent::Event { kind: parent::SOURCE, serial: 1, .. }));
  t.assert_true(window.parent_input(parent::Event { kind: parent::AXIS, height: -128, .. }));
  t.assert_true(window.parent_input(parent::Event { kind: parent::FRAME, .. }));
  t.assert_true(platform::socket_write(pair[1], [1 as u8]));

  t.assert_true(nested::receive_parent(srv, tx, state, link, out.redraw));
  t.assert_eq(4095, state.seat.x);
  t.assert_eq(-256, state.seat.y);
  t.assert_eq(nested::TargetState.Pending, link.target);
  t.assert_true(nested::receive_parent(srv, tx, state, link, out.redraw));
  t.assert_eq(nested::TargetState.Pending, link.target);
  t.assert_true(nested::receive_parent(srv, tx, state, link, out.redraw));
  t.assert_eq(nested::TargetState.Arrived, link.target);
}

// A bad keymap must release both the original and the received descriptor.
fn test_reject_short_parent_keymap(t: goosetest::Test&) {
  var pair: i32[2] = [-1; 2];
  let flags = linux::SOCK_SEQPACKET | linux::SOCK_CLOEXEC | linux::SOCK_NONBLOCK;
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, pair[0]));
  defer platform::close_fd(pair[0]);
  defer platform::close_fd(pair[1]);

  var srv = server::Server {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var redraw = false;
  var link = nested::Output { control: pair[0], .. };
  var window = nested::Window { control: pair[1], .. };
  let before = os_fd::probe_lowest_fd(t);
  let fd = os_fd::make_memfd(t, 1);
  t.assert_true(window.parent_input(parent::Event {
    kind: parent::KEYMAP,
    serial: wl::KEYBOARD_KEYMAP_FORMAT_XKB_V1,
    width: fd,
    extra: 64
  }));
  t.assert_eq(-1, linux::get_fd_flags(fd));
  t.assert_true(nested::receive_parent(srv, tx, state, link, redraw));
  t.assert_eq(-1, state.seat.map_fd);
  t.assert_eq(0, state.seat.caps);
  t.assert_eq(before, os_fd::probe_lowest_fd(t));
}

// Verifies owner-initiated backend::close retires the active output so reopening publishes a new generation.
fn test_backend_close_retires_nested_output(t: goosetest::Test&) {
  var srv = server::Server {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var b = backend::Nested { open: true, .. };
  var renderer = render::Renderer {};

  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 800, 600);
  t.assert_eq(800, state.output.width);
  t.assert_true(b.close(renderer, srv, tx, state));
  t.assert_eq(0, state.output.width);

  // next output generation is accepted immediately without retaining stale dimensions
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT + 1, 1024, 768);
  t.assert_eq(1024, state.output.width);
  t.assert_eq(768, state.output.height);
}
