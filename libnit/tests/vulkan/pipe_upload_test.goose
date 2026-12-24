// End-to-end Vulkan tests for pipelined 4-band ARGB uploads, two-queue replay, and rollback safety.
namespace pipe_upload_test;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan;
import src.backend.offscreen;
import src.geom.geom;
import src.platform.os;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.reactor.event_loop;
import src.reactor.scheduler;
import src.render.device;
import src.render.renderer;
import src.render.resources;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.vulkan;

const TEST_W: i32 = 1280;
const TEST_H: i32 = 720;

// Pairs Vulkan offscreen output state with its runtime scheduler for concise test helpers.
struct PipeLoop {
  device: render::Device&? = null,
  out: render::Renderer&? = null,
  rt: reactor::Loop&? = null,
}

// Drives the standalone event loop until the submitted GPU frame has retired.
fn pump_frame<C>(
  t: C&,
  loop_ctx: PipeLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = loop_ctx.device;
  let out = loop_ctx.out;
  let rt = loop_ctx.rt;
  guard device && out && rt else {
    t.assert_true(false);
    return;
  }

  for i in 32 {
    let ok = reactor::step(srv, rx, tx, state, rt, wayland::drain_requests) {
      s,
      st,
      loop_rt => backend::service_offscreen(device, out, s, tx, st, loop_rt)
    };
    t.assert_true(ok);
    if out.ready && !out.submitted && srv.flush_mask == 0 && srv.buffered_mask == 0 {
      return;
    }
    t.assert_true(i < 31);
  }
}

// Sends compositor/xdg_wm_base binds and an initial empty toplevel commit on `peer`.
fn map_toplevel<C>(t: C&, peer: live::Peer&) -> u32 {
  let compositor = peer.alloc_id();
  let wm = peer.alloc_id();
  let surface = peer.alloc_id();
  let xdg_surf = peer.alloc_id();
  let top = peer.alloc_id();
  peer.xdg_id = xdg_surf;

  var req: u8[>..] = [];
  wl_req::req_registry_bind(req, peer.registry_id, wayland::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 4, compositor);
  wl_req::req_registry_bind(req, peer.registry_id, wayland::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 1, wm);
  wl_req::req_compositor_create_surface(req, compositor, surface);
  xdg_req::req_wm_base_get_xdg_surface(req, wm, xdg_surf, surface);
  xdg_req::req_surface_get_toplevel(req, xdg_surf, top);
  wl_req::req_surface_commit(req, surface);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
  return surface;
}

// Sends attach, full 720p damage, and commit for `buffer` on `surface`.
fn commit_full_720p<C>(
  t: C&,
  peer: live::Peer&,
  surface: u32,
  buffer: u32,
  ack_configure: bool,
) {
  var req: u8[>..] = [];
  if ack_configure {
    xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial);
  }
  wl_req::req_surface_attach(req, surface, buffer, 0, 0);
  wl_req::req_surface_damage(req, surface, 0, 0, TEST_W, TEST_H);
  wl_req::req_surface_commit(req, surface);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
}

// Fills one horizontal band `[y0, y1)` of a tightly packed 4-byte pixel buffer with BGRA `pixel`.
fn fill_band(buf: u8[:], width: i32, y0: i32, y1: i32, pixel: u8[4]) {
  let stride = (width as i64) * 4;
  for y in (y1 - y0) as i64 {
    let row_off = (y0 + y) * stride;
    for x in width as i64 {
      let off = row_off + x * 4;
      buf[off] = pixel[0];
      buf[off + 1] = pixel[1];
      buf[off + 2] = pixel[2];
      buf[off + 3] = pixel[3];
    }
  }
}

// Fills all 4 vertical bands of a 720p premultiplied ARGB8888 buffer with distinct per-band green values.
fn fill_four_bands(buf: u8[:], r: u8, b: u8, a: u8) {
  let bh = TEST_H / 4;
  for band in 4 {
    let g = (20 + band * 30) as u8;
    fill_band(buf, TEST_W, (band as i32) * bh, ((band + 1) as i32) * bh, [b, g, r, a]);
  }
}

// Verifies one 4-byte pixel in `pixels` matches expected `(r, g, b, a)` within `tol` per channel.
fn assert_rgba_near<C>(t: C&, pixels: const u8[:], off: i64, is_bgra: bool, rgba: u8[4], tol: i32) {
  let pr = if is_bgra { pixels[off + 2] } else { pixels[off] };
  let pg = pixels[off + 1];
  let pb = if is_bgra { pixels[off] } else { pixels[off + 2] };
  let pa = pixels[off + 3];

  let dr = (pr as i32) - (rgba[0] as i32);
  let dg = (pg as i32) - (rgba[1] as i32);
  let db = (pb as i32) - (rgba[2] as i32);
  let da = (pa as i32) - (rgba[3] as i32);
  t.assert_true(dr >= - tol && dr <= tol);
  t.assert_true(dg >= - tol && dg <= tol);
  t.assert_true(db >= - tol && db <= tol);
  t.assert_true(da >= - tol && da <= tol);
}

// Verifies all 4 vertical band centers of `rb` against `(exp_r, band_g, exp_b, 255)` within `tol`.
fn assert_four_bands<C>(t: C&, rb: const u8[:], is_bgra: bool, exp_r: u8, exp_b: u8, tol: i32) {
  let sample_rows: i64[4] = [10, 200, 400, 600];
  for band in 4 {
    let g = (20 + band * 30) as u8;
    let off = (sample_rows[band] * (TEST_W as i64) + 640) * 4;
    assert_rgba_near(t, rb, off, is_bgra, [exp_r, g, exp_b, 255], tol);
  }
}

// Runs 15 translucent 720p ARGB frames with a mid-stream clear-color change and checks all 4 bands.
fn verify_720p_alpha_frames<C>(
  t: C&,
  loop_ctx: PipeLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = loop_ctx.device;
  let out = loop_ctx.out;
  guard device && out else {
    t.assert_true(false);
    return;
  }

  var peer = live::Peer {};
  defer peer.close_fd();
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  let surface = map_toplevel(t, peer);
  pump_frame(t, loop_ctx, srv, rx, tx, state);
  let _ = peer.drain();
  t.assert_ne(0, peer.configure_serial);

  let bytes = (TEST_W as i64) * (TEST_H as i64) * 4;
  let fd = os_fd::make_memfd(t, bytes);
  defer platform::close_fd(fd);
  let pool = live::send_create_pool(t, peer, fd, bytes as i32);
  let argb = live::send_create_buffer(t, peer, pool, live::ShmBufferSpec {
    width: TEST_W,
    height: TEST_H,
    stride: TEST_W * 4,
    format: wl::SHM_FORMAT_ARGB8888,
    ..
  });

  var src: u8[>..] = [];
  src.resize(bytes, 0);
  var rb: u8[>..] = [];
  rb.resize(bytes, 0);
  let is_bgra = device.dma != 0;
  let existing = vk_harness::Control.Existing;

  for frame in 15 {
    if frame == 9 {
      out.clear_color = [1.0, 0.0, 0.0, 1.0];
    }

    let b = ((frame * 13 + 7) & 0x7f) as u8;
    fill_four_bands(src, 40, b, 128);
    t.assert_true(platform::pwrite_all(fd, src, 0));

    commit_full_720p(t, peer, surface, argb, frame == 0);
    pump_frame(t, loop_ctx, srv, rx, tx, state);
    let _ = peer.drain();
    t.assert_false(peer.has_error);

    let tidx = (out.serial - 1) % 3;
    let _ = vk_harness::draw_and_read(t, device, out.targets[tidx], existing, rb);

    // premultiplied src (40, g, b, 128) over black (0,0,0,255) or red (255,0,0,255)
    let exp_r: u8 = if frame >= 9 { 167 } else { 40 };
    assert_four_bands(t, rb, is_bgra, exp_r, b, 1);
  }

  if is_bgra {
    t.assert_true(out.pipe_hits >= 10);
    for i in 3 {
      t.assert_true(out.targets[i].gfx_hits >= 2);
    }
  }

  peer.close_fd();
  pump_frame(t, loop_ctx, srv, rx, tx, state);
}

// Allocates a double-buffered 720p ARGB8888 pool on `peer` and returns `(buf1, buf2)`.
fn make_double_720p_argb<C>(t: C&, peer: live::Peer&, fd: i32) -> u32, u32 {
  let bytes = (TEST_W as i64) * (TEST_H as i64) * 4;
  let pool = live::send_create_pool(t, peer, fd, (bytes * 2) as i32);
  let buf1 = live::send_create_buffer(t, peer, pool, live::ShmBufferSpec {
    offset: 0,
    width: TEST_W,
    height: TEST_H,
    stride: TEST_W * 4,
    format: wl::SHM_FORMAT_ARGB8888,
  });
  let buf2 = live::send_create_buffer(t, peer, pool, live::ShmBufferSpec {
    offset: bytes as i32,
    width: TEST_W,
    height: TEST_H,
    stride: TEST_W * 4,
    format: wl::SHM_FORMAT_ARGB8888,
  });
  return buf1, buf2;
}

// Holds client-side handles for 720p SHM frame helpers.
struct TestSurface {
  surface: u32 = 0,
  fd: i32 = -1,
  buf1: u32 = 0,
  buf2: u32 = 0,
}

// Writes 4-band pixels at `off` in `fd`, commits `buf`, and prepares for pumping.
fn write_and_commit<C>(
  t: C&,
  peer: live::Peer&,
  ts: const TestSurface&,
  buf: u32,
  src: u8[:],
  rgb: u8[3],
) {
  let off: i64 = if buf == ts.buf2 { (TEST_W as i64) * (TEST_H as i64) * 4 } else { 0 };
  fill_four_bands(src, rgb[0], rgb[1], rgb[2]);
  t.assert_true(platform::pwrite_all(ts.fd, src, off));
  commit_full_720p(t, peer, ts.surface, buf, false);
}

// Exercises coalesced double-commit drain, pipe_hit -> !pipe_hit DMA replay, and SHM truncation.
fn verify_coalesced_and_truncation<C>(
  t: C&,
  loop_ctx: PipeLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = loop_ctx.device;
  let out = loop_ctx.out;
  guard device && out else {
    t.assert_true(false);
    return;
  }

  var peer = live::Peer {};
  defer peer.close_fd();
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  let surface = map_toplevel(t, peer);
  pump_frame(t, loop_ctx, srv, rx, tx, state);
  let _ = peer.drain();

  let bytes = (TEST_W as i64) * (TEST_H as i64) * 4;
  let fd = os_fd::make_memfd(t, bytes * 2);
  defer platform::close_fd(fd);
  let buf1, buf2 = make_double_720p_argb(t, peer, fd);
  let ts = TestSurface { surface: surface, fd: fd, buf1: buf1, buf2: buf2 };

  var src: u8[>..] = [];
  src.resize(bytes, 0);
  var rb: u8[>..] = [];
  rb.resize(bytes, 0);
  let is_bgra = device.dma != 0;

  for frame in 4 {
    fill_four_bands(src, 30, (10 + frame * 5) as u8, 255);
    t.assert_true(platform::pwrite_all(fd, src, 0));
    commit_full_720p(t, peer, surface, buf1, frame == 0);
    pump_frame(t, loop_ctx, srv, rx, tx, state);
    let _ = peer.drain();
    t.assert_false(peer.has_error);
  }
  if is_bgra { t.assert_true(out.pipe_hits >= 1 && state.direct_slots.pipe.enabled); }

  // Commit #1 activates pipe4 before GPU latch; coalesced commit #2 drains it and uses !pipe_hit replay.
  write_and_commit(t, peer, ts, buf1, src, [15, 25, 255]);
  live::pump(t, srv, rx, tx, state);
  if is_bgra { t.assert_true(state.direct_slots.pipe.active); }

  write_and_commit(t, peer, ts, buf2, src, [90, 70, 255]);
  pump_frame(t, loop_ctx, srv, rx, tx, state);
  let _ = peer.drain();
  t.assert_false(peer.has_error || state.direct_slots.pipe.active);

  let existing = vk_harness::Control.Existing;
  let tidx = (out.serial - 1) % 3;
  let _ = vk_harness::draw_and_read(t, device, out.targets[tidx], existing, rb);
  assert_four_bands(t, rb, is_bgra, 90, 70, 0);

  // Next frame re-arms and hits pipe4 again, then SHM truncation rolls back cleanly.
  let hits_before = out.pipe_hits;
  write_and_commit(t, peer, ts, buf1, src, [55, 65, 255]);
  pump_frame(t, loop_ctx, srv, rx, tx, state);
  let _ = peer.drain();
  t.assert_false(peer.has_error);
  if is_bgra { t.assert_eq(hits_before + 1, out.pipe_hits); }

  t.assert_eq(0, linux::ftruncate(fd, 1024));
  commit_full_720p(t, peer, surface, buf1, false);
  pump_frame(t, loop_ctx, srv, rx, tx, state);
  let _ = peer.drain();
  t.assert_true(peer.has_error && !state.direct_slots.pipe.active);
  peer.close_fd();
}

fn fail_wait_fence(dev: vulkan::Device, fence: vulkan::Fence, timeout: u64) -> i32 {
  let _ = dev;
  let _ = fence;
  let _ = timeout;
  return -1;
}

fn fail_wait_idle(q: vulkan::Queue) -> i32 {
  let _ = q;
  return -1;
}

// Exercises persistent renderer-side DMA and fence wait errors during close_renderer_with.
fn verify_close_wait_faults<C>(
  t: C&,
  loop_ctx: PipeLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = loop_ctx.device;
  let out = loop_ctx.out;
  let rt = loop_ctx.rt;
  guard device && out && rt else { return; }
  if device.dma == 0 { return; }

  var peer = live::Peer {};
  defer peer.close_fd();
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  let surface = map_toplevel(t, peer);
  pump_frame(t, loop_ctx, srv, rx, tx, state);
  let _ = peer.drain();

  let bytes = (TEST_W as i64) * (TEST_H as i64) * 4;
  let fd = os_fd::make_memfd(t, bytes * 2);
  defer platform::close_fd(fd);
  let buf1, _ = make_double_720p_argb(t, peer, fd);
  var src: u8[>..] = [];
  src.resize(bytes, 0);

  for frame in 3 {
    fill_four_bands(src, 30, (10 + frame * 5) as u8, 255);
    t.assert_true(platform::pwrite_all(fd, src, 0));
    commit_full_720p(t, peer, surface, buf1, frame == 0);
    pump_frame(t, loop_ctx, srv, rx, tx, state);
    let _ = peer.drain();
  }

  // Persistent DMA queue_wait_idle error must preserve handles and return false.
  commit_full_720p(t, peer, surface, buf1, false);
  live::pump(t, srv, rx, tx, state);
  t.assert_true(state.direct_slots.pipe.active);
  let dma_closed = device.close_renderer_with(out, srv.epfd, state, vulkan::wait_fence, fail_wait_idle);
  t.assert_false(dma_closed);
  t.assert_true(out.active && out.pipe_pool != 0 && out.texture.image != 0 && out.dma_unretired);
  t.assert_true(state.direct_slots.pipe.active && !state.direct_slots.enabled);
  t.assert_true(device.close_renderer_checked(out, srv.epfd, state));
  t.assert_false(out.active || out.dma_unretired || out.pipe_pool != 0);

  // Reopen, leave a submitted frame in flight, and inject a render-fence wait error.
  t.assert_true(backend::open_offscreen(device, out, state, TEST_W as u32, TEST_H as u32));
  commit_full_720p(t, peer, surface, buf1, false);
  live::pump(t, srv, rx, tx, state);
  t.assert_true(backend::service_offscreen(device, out, srv, tx, state, rt));
  if out.submitted {
    let fence_closed = device.close_renderer_with(out, srv.epfd, state, fail_wait_fence, vulkan::queue_wait_idle);
    t.assert_false(fence_closed);
    t.assert_true(out.active && out.submitted && out.pipe_pool != 0 && out.gfx_replay_pool != 0);
    t.assert_true(device.close_renderer_checked(out, srv.epfd, state));
    t.assert_false(out.active || out.submitted || out.pipe_pool != 0);
  }
}

fn run_pipe_case(t: goosetest::Test&, which: i32) {
  var device = render::Device {};
  t.assert_true(device.open_render_device(true));
  defer device.close_device();

  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  var out = render::Renderer {};
  t.assert_true(backend::open_offscreen(device, out, state, TEST_W as u32, TEST_H as u32));
  defer device.close_renderer(out, srv.epfd, state);

  var rt = reactor::Loop {};
  rt.repaint.restricted = true;
  var loop_ctx = PipeLoop {};
  loop_ctx.device .= device;
  loop_ctx.out .= out;
  loop_ctx.rt .= rt;

  match which {
    0 => {
      verify_720p_alpha_frames(t, loop_ctx, srv, rx, tx, state);
      t.assert_eq(0, state.shm.live_fds);
      t.assert_eq(0, state.shm.total_copy_bytes);
    },
    1 => {
      verify_coalesced_and_truncation(t, loop_ctx, srv, rx, tx, state);
      t.assert_eq(0, state.shm.live_fds);
      t.assert_eq(0, state.shm.total_copy_bytes);
    },
    _ => { verify_close_wait_faults(t, loop_ctx, srv, rx, tx, state); },
  }
}

fn test_pipe4_720p_alpha_readback(t: goosetest::Test&) {
  run_pipe_case(t, 0);
}

fn test_pipe4_coalesced_transition_and_truncation(t: goosetest::Test&) {
  run_pipe_case(t, 1);
}

fn test_pipe4_close_wait_fault_preservation(t: goosetest::Test&) {
  run_pipe_case(t, 2);
}
