// The opt-in Vulkan producer supplies the same opaque red image as the SHM fixture.
namespace dmabuf_test;

import os;
import slice_pool;

import goosetest;
import native.vulkan;
import src.backend.offscreen;
import src.platform.os;
import src.proto.dmabuf;
import src.proto.wayland;
import src.reactor.event_loop;
import src.render.renderer;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.dmabuf_client;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.vulkan.stack_test;

namespace vk = vulkan;

const BYTES: i32 = 640 * 360 * 4;

fn receive_image(t: goosetest::Test&, path: const u8[:]) -> i32 {
  let socket = platform::unix_connect(path);
  defer platform::close_fd(socket);
  var marker: u8[1] = [0];
  var fds: i32[1] = [-1];
  var count: i32 = 0;
  t.assert_eq(1, platform::socket_recv_msg(socket, marker, fds, count));
  t.assert_eq(1, count);
  t.assert_eq('R', marker[0]);
  return fds[0];
}

fn red_shm(t: goosetest::Test&, srv: server::Server&, s: harness::Session&) -> u32 {
  let fd, _ = os_fd::make_backing_file(t, BYTES, false);
  defer platform::close_fd(fd);
  var bytes: u8[>..] = [];
  bytes.resize(BYTES, 0);
  for i in BYTES / 4 {
    bytes[4 * i + 2] = 255;
    bytes[4 * i + 3] = 255;
  }
  t.assert_true(platform::pwrite_all(fd, bytes, 0));

  let pool = harness::stage_shm_pool(t, srv, s, fd, BYTES);
  let id = s.alloc_id();
  s.track(id, harness::TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(s.req, pool, id, 0, 640, 360, 2560, wl::SHM_FORMAT_ARGB8888);
  return id;
}

fn imported_buffer(
  t: goosetest::Test&,
  display: stack_test::Display&,
  s: harness::Session&,
  params: u32,
) -> u32 {
  let device = display.device;
  let out = display.out;
  let srv = display.srv;
  let tx = display.tx;
  let state = display.state;
  guard device && out && srv && tx && state else { return 0; }

  let id = s.alloc_id();
  s.track(id, harness::TrackKind.Buffer);
  let obj = srv.lookup_object(s.slot, params);
  guard obj else { return 0; }
  let call = wayland::Call {
    client_slot: s.slot,
    obj_id: params,
    opcode: dma::BUFFER_PARAMS_V1_REQ_CREATE_IMMED,
    version: 4,
    handle: wayland::object_handle(obj.obj),
  };
  let req = dma::BufferParamsV1Create { width: 640, height: 360, format: wayland::DRM_ARGB8888, flags: 0 };
  wayland::create_dma_buffer(srv, tx, state, call, req, id);
  t.assert_true(srv.clients[s.slot].paused);
  device.service_imports(out, srv, state);
  t.assert_false(srv.clients[s.slot].paused);
  t.assert_eq(1, state.dma_imports);
  wayland::create_dma_buffer(srv, tx, state, call, req, id);
  return id;
}

// Keep the GPU pin live while the client destroys the original wl_buffer.
fn submit_pinned(t: goosetest::Test&, display: stack_test::Display&) {
  let srv = display.srv;
  let device = display.device;
  let out = display.out;
  let state = display.state;
  guard srv && device && out && state;

  var frame = render::Frame { idx: 2, .. };
  let latched = match render::latch_frame(srv, out, state, frame) {
    Ready => true,
    _ => false,
  };
  t.assert_true(latched && device.prepare_frame(out, state, frame));
  t.assert_true(device.submit_frame(out, state, frame, -1));
  t.assert_true(out.submitted);
}

fn stage_params(t: goosetest::Test&, srv: server::Server&, s: harness::Session&, fd: i32) -> u32 {
  let manager = s.alloc_id();
  let params = s.alloc_id();
  wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_DMABUF, dma::DMABUF_V1_INTERFACE, 4, manager);
  dma_req::req_dmabuf_v1_create_params(s.req, manager, params);
  let fds .= srv.clients[s.slot].recv_fds;
  t.assert_true(dma_req::req_buffer_params_v1_add(s.req, fds, params, fd, 0, 0, 2560, 0, 0));
  return params;
}

fn retire_pinned(t: goosetest::Test&, display: stack_test::Display&) {
  let srv = display.srv;
  let tx = display.tx;
  let device = display.device;
  let out = display.out;
  let state = display.state;
  guard srv && tx && device && out && state;

  t.assert_eq(1, state.dma_storage.live);
  t.assert_eq(0, state.dma_finished.len);
  var rt = reactor::Loop {};
  t.assert_eq(vk::SUCCESS, vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER));
  t.assert_true(device.retire_frame(out, -1, state, rt));
  device.collect_imports(out, srv, tx, state);
  t.assert_eq(0, state.dma_storage.live);
  t.assert_eq(0, state.dma_bytes);
}

fn test_dmabuf_pixels(t: goosetest::Test&) {
  var path: u8[>..] = [];
  if !env("NITPK_TEST_DMABUF", path) { return; }
  let fd = receive_image(t, path);
  guard fd >= 0;

  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));

  var device = render::Device {};
  t.assert_true(device.open_render_device(false));
  defer device.close_device();
  var out = render::Renderer {};
  t.assert_true(backend::open_offscreen(device, out, state, 640, 360));
  defer device.close_renderer(out, -1, state);
  t.assert_ne(0, state.dma_device);

  var display = stack_test::Display {};
  display.device .= device;
  display.out .= out;
  display.srv .= srv;
  display.tx .= tx;
  display.state .= state;
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);
  let shm = red_shm(t, srv, s);
  wl_req::req_surface_attach(s.req, ids.wl_id, shm, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  var expected: u8[>..] = [];
  expected.resize(BYTES, 0);
  stack_test::compare_redraw(t, display, expected, BYTES);
  t.assert_eq(255, expected[0]);
  t.assert_eq(0, expected[2]);

  let params = stage_params(t, srv, s, fd);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let id = imported_buffer(t, display, s, params);
  t.assert_ne(0, id);
  wl_req::req_surface_attach(s.req, ids.wl_id, id, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  var actual: u8[>..] = [];
  actual.resize(BYTES, 0);
  stack_test::compare_redraw(t, display, actual, 0);
  t.assert_true(actual[..] == expected[..]);

  submit_pinned(t, display);
  wl_req::req_buffer_destroy(s.req, id);
  wl_req::req_surface_attach(s.req, ids.wl_id, shm, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  retire_pinned(t, display);
  stack_test::compare_redraw(t, display, actual, BYTES);
  t.assert_true(actual[..] == expected[..]);
}
