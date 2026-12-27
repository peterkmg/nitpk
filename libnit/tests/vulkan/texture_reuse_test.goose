// Exercise retired texture reuse with complete uploads and a changing source.
namespace texture_reuse_test;

import slice_pool;

import goosetest;
import src.backend.offscreen;
import src.platform.os;
import src.proto.wayland;
import src.render.renderer;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.vulkan.stack_test;

fn test_retired_texture_pixels(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));

  var device = render::Device {};
  t.assert_true(device.open_render_device(false));
  defer device.close_device();
  var out = render::Renderer {};
  t.assert_true(backend::open_offscreen(device, out, state, 64, 64));
  defer device.close_renderer(out, -1, state);

  var display = stack_test::Display {};
  display.device .= device;
  display.out .= out;
  display.srv .= srv;
  display.tx .= tx;
  display.state .= state;

  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let fd, _ = os_fd::make_backing_file(t, 16384, false);
  defer platform::close_fd(fd);
  let pool = harness::stage_shm_pool(t, srv, s, fd, 16384);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);

  var actual: u8[>..] = [];
  actual.resize(16384, 0);
  var first: u64 = 0;
  let sizes: i32[6] = [64, 48, 32, 16, 64, 24];
  for side, i in sizes {
    let buffer = s.alloc_id();
    s.track(buffer, harness::TrackKind.Buffer);
    let red = (i + 15) as u8;
    var rgba: u8[4] = [0, 0, red, 255];
    t.assert_true(platform::pwrite_all(fd, rgba, 0));
    wl_req::req_shm_pool_create_buffer(s.req, pool, buffer, 0, side, side, side * 4, wl::SHM_FORMAT_XRGB8888);
    wl_req::req_surface_attach(s.req, ids.wl_id, buffer, 0, 0);
    wl_req::req_surface_commit(s.req, ids.wl_id);
    t.assert_true(harness::sync(srv, rx, tx, state, s));

    stack_test::compare_redraw(t, display, actual, side * side * 4);
    t.assert_eq(red, actual[0]);
    t.assert_eq(min(i, 3), out.spares.count);
    if i == 0 { first = out.texture.image; }
    if i == 4 { t.assert_eq(first, out.texture.image); }
  }
  t.assert_eq(32, out.spares.slots[0].width);
}
