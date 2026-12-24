// Vulkan regression tests for pipe4 lifecycle, format switch, drain fault, and submit fault paths.
namespace pipe_upload_fault_test;

import slice_pool;

import goosetest;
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
import src.render.submit;
import src.render.target_set;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.vulkan;

namespace vk = vulkan;

const FAULT_W: i32 = 1280;
const FAULT_H: i32 = 720;

// Pairs Vulkan offscreen output state with its runtime scheduler.
struct FaultLoop {
  device: render::Device&? = null,
  out: render::Renderer&? = null,
  rt: reactor::Loop&? = null,
}

// Holds one test client with 720p ARGB8888 and XRGB8888 buffers over one backing memfd.
struct FaultClient {
  peer: live::Peer&? = null,
  surface: u32 = 0,
  fd: i32 = -1,
  argb: u32 = 0,
  xrgb: u32 = 0,
}

fn make_buf() -> u8[>..] {
  var buf: u8[>..] = [];
  buf.resize((FAULT_W as i64) * FAULT_H * 4, 0);
  return buf;
}

fn pump_fault<C>(
  t: C&,
  ctx: FaultLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = ctx.device;
  let out = ctx.out;
  let rt = ctx.rt;
  guard device && out && rt else { return; }

  for i in 32 {
    let ok = reactor::step(srv, rx, tx, state, rt, wayland::drain_requests) {
      s,
      st,
      loop_rt => backend::service_offscreen(device, out, s, tx, st, loop_rt)
    };
    t.assert_true(ok);
    if out.ready && !out.submitted && srv.flush_mask == 0 && srv.buffered_mask == 0 { return; }
    t.assert_true(i < 31);
  }
}

fn bind_map_fault_client<C>(t: C&, peer: live::Peer&) -> u32 {
  let comp = peer.alloc_id();
  let wm = peer.alloc_id();
  let surf = peer.alloc_id();
  let xdg_surf = peer.alloc_id();
  let top = peer.alloc_id();
  peer.xdg_id = xdg_surf;

  var req: u8[>..] = [];
  wl_req::req_registry_bind(req, peer.registry_id, wayland::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 4, comp);
  wl_req::req_registry_bind(req, peer.registry_id, wayland::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 1, wm);
  wl_req::req_compositor_create_surface(req, comp, surf);
  xdg_req::req_wm_base_get_xdg_surface(req, wm, xdg_surf, surf);
  xdg_req::req_surface_get_toplevel(req, xdg_surf, top);
  wl_req::req_surface_commit(req, surf);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
  return surf;
}

fn alloc_fault_bufs<C>(t: C&, peer: live::Peer&, surf: u32, c: FaultClient&) {
  c.peer .= peer;
  c.surface = surf;
  let bytes = (FAULT_W as i64) * FAULT_H * 4;
  c.fd = os_fd::make_memfd(t, bytes);
  let pool = live::send_create_pool(t, peer, c.fd, bytes as i32);
  c.argb = live::send_create_buffer(t, peer, pool, live::ShmBufferSpec {
    width: FAULT_W,
    height: FAULT_H,
    stride: FAULT_W * 4,
    format: wl::SHM_FORMAT_ARGB8888,
    ..
  });
  c.xrgb = live::send_create_buffer(t, peer, pool, live::ShmBufferSpec {
    width: FAULT_W,
    height: FAULT_H,
    stride: FAULT_W * 4,
    format: wl::SHM_FORMAT_XRGB8888,
    ..
  });
}

fn close_fault_client(c: FaultClient&) {
  let peer = c.peer;
  if peer { peer.close_fd(); }
  if c.fd >= 0 {
    platform::close_fd(c.fd);
    c.fd = -1;
  }
}

fn fill_solid_buf(src: u8[:], bgra: u8[4]) {
  for i in (FAULT_W as i64) * FAULT_H {
    let off = i * 4;
    src[off] = bgra[0];
    src[off + 1] = bgra[1];
    src[off + 2] = bgra[2];
    src[off + 3] = bgra[3];
  }
}

fn commit_solid<C>(
  t: C&,
  c: FaultClient&,
  buf: u32,
  src: u8[:],
  bgra: u8[4],
  ack: bool = false,
) {
  let peer = c.peer;
  guard peer else { return; }
  fill_solid_buf(src, bgra);
  t.assert_true(platform::pwrite_all(c.fd, src, 0));

  var req: u8[>..] = [];
  if ack { xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial); }
  wl_req::req_surface_attach(req, c.surface, buf, 0, 0);
  wl_req::req_surface_damage(req, c.surface, 0, 0, FAULT_W, FAULT_H);
  wl_req::req_surface_commit(req, c.surface);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
}

fn assert_fault_bands<C>(t: C&, ctx: FaultLoop&, rb: u8[:], rgba: u8[4]) {
  let device = ctx.device;
  let out = ctx.out;
  guard device && out else { return; }
  let is_bgra = device.dma != 0;
  let existing = vk_harness::Control.Existing;
  let _ = vk_harness::draw_and_read(t, device, out.targets[(out.serial - 1) % 3], existing, rb);
  let rows: i64[4] = [10, 200, 400, 600];
  for r in rows {
    let off = (r * FAULT_W + 640) * 4;
    let pr = if is_bgra { rb[off + 2] } else { rb[off] };
    let pb = if is_bgra { rb[off] } else { rb[off + 2] };
    t.assert_eq(rgba[0], pr);
    t.assert_eq(rgba[1], rb[off + 1]);
    t.assert_eq(rgba[2], pb);
    t.assert_eq(rgba[3], rb[off + 3]);
  }
}

// H3 + format switch: active pipeline during ARGB->XRGB switch and during failed DMA drain.
fn verify_format_and_drain_fault<C>(
  t: C&,
  ctx: FaultLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = ctx.device;
  let out = ctx.out;
  guard device && out else { return; }
  let is_bgra = device.dma != 0;
  var src = make_buf();
  var rb = make_buf();

  var pa = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pa);
  let sa = bind_map_fault_client(t, pa);
  pump_fault(t, ctx, srv, rx, tx, state);
  let _ = pa.drain();
  var a = FaultClient {};
  alloc_fault_bufs(t, pa, sa, a);
  defer close_fault_client(a);

  for i in 3 {
    commit_solid(t, a, a.argb, src, [30, 40, 50, 255], i == 0);
    pump_fault(t, ctx, srv, rx, tx, state);
    let _ = pa.drain();
  }

  // Format switch ARGB -> XRGB while pipe is active drains cleanly.
  commit_solid(t, a, a.argb, src, [11, 22, 33, 255]);
  live::pump(t, srv, rx, tx, state);
  if is_bgra { t.assert_true(state.direct_slots.pipe.active); }
  commit_solid(t, a, a.xrgb, src, [77, 88, 99, 7]);
  pump_fault(t, ctx, srv, rx, tx, state);
  t.assert_false(state.direct_slots.pipe.active);
  assert_fault_bands(t, ctx, rb, [99, 88, 77, 255]);

  if !is_bgra { return; }

  for i in 3 {
    commit_solid(t, a, a.argb, src, [30, 40, 50, 255]);
    pump_fault(t, ctx, srv, rx, tx, state);
    let _ = pa.drain();
  }

  // H3: drain failure preserves active ownership, sets drain_failed, and disables direct slots.
  commit_solid(t, a, a.argb, src, [12, 34, 56, 255]);
  live::pump(t, srv, rx, tx, state);
  t.assert_true(state.direct_slots.pipe.active);
  let saved_wait = state.direct_slots.pipe.wait_fn;
  state.direct_slots.pipe.wait_fn = 0;
  commit_solid(t, a, a.argb, src, [21, 43, 65, 255]);
  live::pump(t, srv, rx, tx, state);
  t.assert_true(state.direct_slots.pipe.drain_failed && state.direct_slots.pipe.active);
  t.assert_false(state.direct_slots.enabled);

  // Renderer disarm propagates error while draining the real DMA queue cleanly.
  state.direct_slots.pipe.wait_fn = saved_wait;
  t.assert_false(device.disarm_pipe_upload(out, state));
  t.assert_false(state.direct_slots.pipe.active);
}

// L2: failed paired graphics submit after real pipe4 bands drains once and does not bump pipe_hits.
fn verify_overlap_submit_fault<C>(
  t: C&,
  ctx: FaultLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = ctx.device;
  let out = ctx.out;
  guard device && out && device.dma != 0 else { return; }
  var src = make_buf();

  var pa = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pa);
  let sa = bind_map_fault_client(t, pa);
  pump_fault(t, ctx, srv, rx, tx, state);
  let _ = pa.drain();
  var a = FaultClient {};
  alloc_fault_bufs(t, pa, sa, a);
  defer close_fault_client(a);

  for i in 3 {
    commit_solid(t, a, a.argb, src, [30, 40, 50, 255], i == 0);
    pump_fault(t, ctx, srv, rx, tx, state);
    let _ = pa.drain();
  }

  commit_solid(t, a, a.argb, src, [31, 41, 51, 255]);
  live::pump(t, srv, rx, tx, state);
  t.assert_true(state.direct_slots.pipe.active);
  let slot = state.direct_slots.pipe.slot_idx;
  let hits0 = out.pipe_hits;
  var f = render::Frame {
    src_buf: out.direct[slot].buffer,
    direct_slot: slot,
    pipe_hit: true,
    img_format: wayland::ShmFormat.Argb8888,
    idx: 0,
    full_bytes: (FAULT_W as i64) * FAULT_H * 4,
    covers_target: true,
    ..
  };
  f.snapshot.bounds = geom::Rect { width: FAULT_W, height: FAULT_H };
  var outcome = render::SubmitOutcome {};
  let ok = device.submit_overlap(out, f, false, outcome) {
    q,
    desc => if q == device.dma { vk::submit_ex(q, desc) } else { -1 as i32 }
  };
  t.assert_false(ok);
  out.finish_pipe_submit(state, f, ok);
  t.assert_eq(hits0, out.pipe_hits);
  t.assert_false(state.direct_slots.pipe.active);
}

// Case 6: active pipeline during target resize and during renderer shutdown drains cleanly.
fn verify_active_resize_and_close<C>(
  t: C&,
  ctx: FaultLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = ctx.device;
  let out = ctx.out;
  guard device && out else { return; }
  let is_bgra = device.dma != 0;
  var src = make_buf();

  var pa = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pa);
  let sa = bind_map_fault_client(t, pa);
  pump_fault(t, ctx, srv, rx, tx, state);
  let _ = pa.drain();
  var a = FaultClient {};
  alloc_fault_bufs(t, pa, sa, a);
  defer close_fault_client(a);

  for i in 3 {
    commit_solid(t, a, a.argb, src, [40, 50, 60, 255], i == 0);
    pump_fault(t, ctx, srv, rx, tx, state);
    let _ = pa.drain();
  }
  commit_solid(t, a, a.argb, src, [61, 71, 81, 255]);
  live::pump(t, srv, rx, tx, state);
  if is_bgra { t.assert_true(state.direct_slots.pipe.active); }
  t.assert_true(device.configure_targets(out, state, render::TargetSet {
    generation: out.out_gen + 1,
    count: 3,
    width: 640,
    height: 360,
    format: out.format,
  }));
  t.assert_false(state.direct_slots.pipe.active);

  device.close_renderer(out, srv.epfd, state);
  t.assert_true(backend::open_offscreen(device, out, state, FAULT_W as u32, FAULT_H as u32));
  for i in 3 {
    commit_solid(t, a, a.argb, src, [45, 55, 65, 255]);
    pump_fault(t, ctx, srv, rx, tx, state);
    let _ = pa.drain();
  }
  commit_solid(t, a, a.argb, src, [71, 81, 91, 255]);
  live::pump(t, srv, rx, tx, state);
  if is_bgra { t.assert_true(state.direct_slots.pipe.active); }
  device.close_renderer(out, srv.epfd, state);
  t.assert_false(state.direct_slots.pipe.active);
}

fn assert_fault_pixel<C>(t: C&, rb: const u8[:], is_bgra: bool, pt: i64[2], rgba: u8[4]) {
  let off = (pt[1] * FAULT_W + pt[0]) * 4;
  let pr = if is_bgra { rb[off + 2] } else { rb[off] };
  let pb = if is_bgra { rb[off] } else { rb[off + 2] };
  t.assert_eq(rgba[0], pr);
  t.assert_eq(rgba[1], rb[off + 1]);
  t.assert_eq(rgba[2], pb);
  t.assert_eq(rgba[3], rb[off + 3]);
}

fn send_partial_64<C>(t: C&, peer: live::Peer&, a: FaultClient&, src: u8[:]) {
  fill_solid_buf(src, [111, 122, 133, 255]);
  t.assert_true(platform::pwrite_all(a.fd, src, 0));
  var preq: u8[>..] = [];
  wl_req::req_surface_attach(preq, a.surface, a.argb, 0, 0);
  wl_req::req_surface_damage(preq, a.surface, 100, 100, 64, 64);
  wl_req::req_surface_commit(preq, a.surface);
  t.assert_true(platform::socket_write(peer.peer_fd, preq));
}

// M1 + M4: stacked-first init -> collapse -> aborted pipe + partial damage; bands 0..2 faults.
fn verify_collapse_and_band_faults<C>(
  t: C&,
  ctx: FaultLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = ctx.device;
  let out = ctx.out;
  guard device && out else { return; }
  t.assert_ne(0, out.epoch);
  let is_bgra = device.dma != 0;
  var src = make_buf();
  var rb = make_buf();

  var pa = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pa);
  let sa = bind_map_fault_client(t, pa);
  var pb = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pb);
  let sb = bind_map_fault_client(t, pb);
  pump_fault(t, ctx, srv, rx, tx, state);
  let _ = pa.drain();
  let _ = pb.drain();
  var a = FaultClient {};
  alloc_fault_bufs(t, pa, sa, a);
  defer close_fault_client(a);
  var b = FaultClient {};
  alloc_fault_bufs(t, pb, sb, b);

  commit_solid(t, a, a.argb, src, [25, 35, 45, 255], true);
  commit_solid(t, b, b.argb, src, [55, 65, 75, 255], true);
  pump_fault(t, ctx, srv, rx, tx, state);
  close_fault_client(b);
  pump_fault(t, ctx, srv, rx, tx, state);

  for i in 3 {
    commit_solid(t, a, a.argb, src, [40, 50, 60, 255]);
    pump_fault(t, ctx, srv, rx, tx, state);
    let _ = pa.drain();
  }

  state.direct_slots.pipe.aborted = true;
  send_partial_64(t, pa, a, src);
  pump_fault(t, ctx, srv, rx, tx, state);
  let existing = vk_harness::Control.Existing;
  let _ = vk_harness::draw_and_read(t, device, out.targets[(out.serial - 1) % 3], existing, rb);
  assert_fault_pixel(t, rb, is_bgra, [120, 120], [133, 122, 111, 255]);
  assert_fault_pixel(t, rb, is_bgra, [640, 10], [60, 50, 40, 255]);

  if !is_bgra { return; }
  for fail_band in 3 {
    t.assert_true(state.direct_slots.pipe.enabled);
    state.direct_slots.pipe.cmds[fail_band] = 0;
    state.direct_slots.pipe.cmds[wayland::PIPE_MAX_BANDS + fail_band] = 0;
    let r = (30 + fail_band * 20) as u8;
    let r2 = (r + 5) as u8;
    let c1: u8[4] = [40, 50, r, 255];
    let e1: u8[4] = [r, 50, 40, 255];
    let c2: u8[4] = [60, 70, r2, 255];
    let e2: u8[4] = [r2, 70, 60, 255];
    commit_solid(t, a, a.argb, src, c1);
    pump_fault(t, ctx, srv, rx, tx, state);
    t.assert_false(state.direct_slots.pipe.active);
    assert_fault_bands(t, ctx, rb, e1);
    let hits0 = out.pipe_hits;
    commit_solid(t, a, a.argb, src, c2);
    pump_fault(t, ctx, srv, rx, tx, state);
    t.assert_eq(hits0 + 1, out.pipe_hits);
    assert_fault_bands(t, ctx, rb, e2);
  }
}

fn run_fault_case(t: goosetest::Test&, which: i32) {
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
  t.assert_true(backend::open_offscreen(device, out, state, FAULT_W as u32, FAULT_H as u32));
  defer device.close_renderer(out, srv.epfd, state);

  var rt = reactor::Loop {};
  rt.repaint.restricted = true;
  var ctx = FaultLoop {};
  ctx.device .= device;
  ctx.out .= out;
  ctx.rt .= rt;

  match which {
    0 => verify_format_and_drain_fault(t, ctx, srv, rx, tx, state),
    1 => verify_overlap_submit_fault(t, ctx, srv, rx, tx, state),
    2 => verify_active_resize_and_close(t, ctx, srv, rx, tx, state),
    _ => verify_collapse_and_band_faults(t, ctx, srv, rx, tx, state),
  }
}

fn test_pipe4_format_and_drain_fault(t: goosetest::Test&) {
  run_fault_case(t, 0);
}

fn test_pipe4_overlap_submit_fault(t: goosetest::Test&) {
  run_fault_case(t, 1);
}

fn test_pipe4_active_resize_and_close(t: goosetest::Test&) {
  run_fault_case(t, 2);
}

fn test_pipe4_collapse_and_band_faults(t: goosetest::Test&) {
  run_fault_case(t, 3);
}
