// Vulkan regression tests for pipe4 peer isolation, stack transitions, collapse, and band faults.
namespace pipe_upload_stack_test;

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
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.vulkan;

const STACK_W: i32 = 1280;
const STACK_H: i32 = 720;

// Pairs Vulkan offscreen output state with its runtime scheduler.
struct StackLoop {
  device: render::Device&? = null,
  out: render::Renderer&? = null,
  rt: reactor::Loop&? = null,
}

// Holds one test client's handles for a 720p ARGB8888 buffer over a backing fd.
struct StackClient {
  peer: live::Peer&? = null,
  client_slot: i32 = -1,
  surface: u32 = 0,
  fd: i32 = -1,
  argb: u32 = 0,
}

fn make_frame_buf() -> u8[>..] {
  var buf: u8[>..] = [];
  buf.resize((STACK_W as i64) * STACK_H * 4, 0);
  return buf;
}

fn pump_stack<C>(
  t: C&,
  ctx: StackLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = ctx.device;
  let out = ctx.out;
  let rt = ctx.rt;
  guard device && out && rt else { return; }

  if out.ready && !out.submitted && (out.redraw || out.revision != state.desktop.revision) {
    t.assert_true(backend::service_offscreen(device, out, srv, tx, state, rt));
    if out.ready && !out.submitted && srv.flush_mask == 0 && srv.buffered_mask == 0 { return; }
  }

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

fn bind_map_surface<C>(t: C&, peer: live::Peer&) -> u32 {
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

fn alloc_argb_client<C>(t: C&, peer: live::Peer&, surf: u32, c: StackClient&) {
  c.peer .= peer;
  c.client_slot = peer.slot;
  c.surface = surf;
  let bytes = (STACK_W as i64) * STACK_H * 4;
  c.fd = os_fd::make_memfd(t, bytes);
  let pool = live::send_create_pool(t, peer, c.fd, bytes as i32);
  c.argb = live::send_create_buffer(t, peer, pool, live::ShmBufferSpec {
    width: STACK_W,
    height: STACK_H,
    stride: STACK_W * 4,
    format: wl::SHM_FORMAT_ARGB8888,
    ..
  });
}

fn close_stack_client(c: StackClient&) {
  let peer = c.peer;
  if peer { peer.close_fd(); }
  if c.fd >= 0 {
    platform::close_fd(c.fd);
    c.fd = -1;
  }
}

// Updates `is_shmem` on all active SHM backings owned by `client_slot` to force fallback or direct.
fn set_client_shmem(state: wayland::State&, client_slot: i32, is_shmem: bool) {
  for &b in state.shm_backings.items {
    if b.active && b.client_slot == client_slot { b.is_shmem = is_shmem; }
  }
}

// Reports whether any active SHM backing owned by `client_slot` has established its lazy mmap.
fn client_has_lazy_map(state: const wayland::State&, client_slot: i32) -> bool {
  for b in state.shm_backings.items {
    if b.active && b.client_slot == client_slot && b.map_addr != 0 { return true; }
  }
  return false;
}

// Detaches the surface's buffer and requests a fresh xdg configure while keeping the backing mapped.
fn unmap_surface<C>(t: C&, c: StackClient&) {
  let peer = c.peer;
  guard peer else { return; }
  var req: u8[>..] = [];
  wl_req::req_surface_attach(req, c.surface, 0, 0, 0);
  wl_req::req_surface_commit(req, c.surface);
  wl_req::req_surface_commit(req, c.surface);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
}

fn write_solid_commit<C>(
  t: C&,
  c: StackClient&,
  src: u8[:],
  bgra: u8[4],
  dmg: geom::Rect = geom::Rect {},
  ack: bool = false,
) {
  let peer = c.peer;
  guard peer else { return; }
  let total = (STACK_W as i64) * STACK_H;
  for i in total {
    let off = i * 4;
    src[off] = bgra[0];
    src[off + 1] = bgra[1];
    src[off + 2] = bgra[2];
    src[off + 3] = bgra[3];
  }
  t.assert_true(platform::pwrite_all(c.fd, src, 0));

  var req: u8[>..] = [];
  if ack { xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial); }
  wl_req::req_surface_attach(req, c.surface, c.argb, 0, 0);
  if dmg.width > 0 && dmg.height > 0 {
    wl_req::req_surface_damage(req, c.surface, dmg.x, dmg.y, dmg.width, dmg.height);
  } else {
    wl_req::req_surface_damage(req, c.surface, 0, 0, STACK_W, STACK_H);
  }
  wl_req::req_surface_commit(req, c.surface);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
}

fn assert_pixel_near<C>(t: C&, rb: const u8[:], is_bgra: bool, pt: i64[2], rgba: u8[4], tol: i32) {
  let off = (pt[1] * STACK_W + pt[0]) * 4;
  let pr = if is_bgra { rb[off + 2] } else { rb[off] };
  let pb = if is_bgra { rb[off] } else { rb[off + 2] };
  let dr = (pr as i32) - (rgba[0] as i32);
  let dg = (rb[off + 1] as i32) - (rgba[1] as i32);
  let db = (pb as i32) - (rgba[2] as i32);
  let da = (rb[off + 3] as i32) - (rgba[3] as i32);
  t.assert_true(dr >= - tol && dr <= tol && dg >= - tol && dg <= tol);
  t.assert_true(db >= - tol && db <= tol && da >= - tol && da <= tol);
}

fn assert_four_bands<C>(t: C&, ctx: StackLoop&, rb: u8[:], rgba: u8[4], tol: i32 = 0) {
  let device = ctx.device;
  let out = ctx.out;
  guard device && out else { return; }
  let is_bgra = device.dma != 0;
  let existing = vk_harness::Control.Existing;
  let _ = vk_harness::draw_and_read(t, device, out.targets[(out.serial - 1) % 3], existing, rb);
  let rows: i64[4] = [10, 200, 400, 600];
  for r in rows { assert_pixel_near(t, rb, is_bgra, [640, r], rgba, tol); }
}

// H1: peer B with an already-established lazy mmap commits same-sized ARGB then disconnects before
// latch; pipe.surface must prevent B from overwriting A's retained texture.
fn verify_peer_isolation<C>(
  t: C&,
  ctx: StackLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = ctx.device;
  guard device else { return; }
  let is_bgra = device.dma != 0;
  var src = make_frame_buf();
  var rb = make_frame_buf();

  // Warm B twice so B's backing establishes lazy MAP_SHARED, then unmap B keeping pool/buffer live.
  var pb = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pb);
  let sb = bind_map_surface(t, pb);
  pump_stack(t, ctx, srv, rx, tx, state);
  let _ = pb.drain();
  var b = StackClient {};
  alloc_argb_client(t, pb, sb, b);
  for i in 2 {
    write_solid_commit(t, b, src, [10, 20, 120, 255], geom::Rect {}, i == 0);
    pump_stack(t, ctx, srv, rx, tx, state);
    let _ = pb.drain();
  }
  t.assert_true(state.client_has_lazy_map(pb.slot));
  unmap_surface(t, b);
  pump_stack(t, ctx, srv, rx, tx, state);
  let _ = pb.drain();

  // Map and warm A so pipe4 arms with pipe.surface == A.
  var pa = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pa);
  let sa = bind_map_surface(t, pa);
  pump_stack(t, ctx, srv, rx, tx, state);
  let _ = pa.drain();
  var a = StackClient {};
  alloc_argb_client(t, pa, sa, a);
  defer close_stack_client(a);
  for i in 3 {
    write_solid_commit(t, a, src, [80, 60, 40, 255], geom::Rect {}, i == 0);
    pump_stack(t, ctx, srv, rx, tx, state);
    let _ = pa.drain();
  }
  if is_bgra { t.assert_true(state.direct_slots.pipe.enabled); }

  // B re-commits its already-mapped 720p ARGB buffer, then disconnects before latch.
  let copies_before = state.direct_slots.direct_copies;
  write_solid_commit(t, b, src, [10, 20, 120, 255], geom::Rect {}, true);
  live::pump(t, srv, rx, tx, state);
  let _ = pb.drain();
  t.assert_false(pb.has_error);
  t.assert_eq(copies_before + 1, state.direct_slots.direct_copies);
  t.assert_false(state.direct_slots.pipe.active);
  close_stack_client(b);
  live::pump(t, srv, rx, tx, state);
  pump_stack(t, ctx, srv, rx, tx, state);
  assert_four_bands(t, ctx, rb, [40, 60, 80, 255]);
}

fn assert_replay_active<C>(t: C&, out: const render::Renderer&) {
  let gfx = out.targets[0].gfx_hits + out.targets[1].gfx_hits + out.targets[2].gfx_hits;
  t.assert_true(out.pipe_hits >= 2 && gfx >= 2);
  t.assert_true(out.targets[0].gfx_recorded[0] || out.targets[0].gfx_recorded[1]);
}

// H2a + collapse-to-C: active DMA on A reaches prepare_frame on stack [A, translucent C],
// verifies blended pixels from both A and C, then collapses to C and runs pipe4 + replay on C.
fn verify_surviving_stack_and_collapse<C>(
  t: C&,
  ctx: StackLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = ctx.device;
  let out = ctx.out;
  guard device && out else { return; }
  let is_bgra = device.dma != 0;
  var src = make_frame_buf();
  var rb = make_frame_buf();

  var pa = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pa);
  let sa = bind_map_surface(t, pa);
  pump_stack(t, ctx, srv, rx, tx, state);
  let _ = pa.drain();
  var a = StackClient {};
  alloc_argb_client(t, pa, sa, a);
  for i in 10 {
    write_solid_commit(t, a, src, [80, 60, 40, 255], geom::Rect {}, i == 0);
    pump_stack(t, ctx, srv, rx, tx, state);
    let _ = pa.drain();
  }
  if is_bgra { assert_replay_active(t, out); }

  var pc = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pc);
  let sc = bind_map_surface(t, pc);
  pump_stack(t, ctx, srv, rx, tx, state);
  let _ = pc.drain();
  var c = StackClient {};
  alloc_argb_client(t, pc, sc, c);
  defer close_stack_client(c);
  live::pump(t, srv, rx, tx, state);

  // Force deterministic non-direct fallback on C so A's pipe.active reaches prepare_frame.
  state.set_client_shmem(pc.slot, false);
  write_solid_commit(t, a, src, [90, 70, 50, 255]);
  live::pump(t, srv, rx, tx, state);
  if is_bgra { t.assert_true(state.direct_slots.pipe.active); }
  write_solid_commit(t, c, src, [10, 110, 20, 128], geom::Rect {}, true);
  live::pump(t, srv, rx, tx, state);
  if is_bgra { t.assert_true(state.direct_slots.pipe.active); }

  pump_stack(t, ctx, srv, rx, tx, state);
  t.assert_false(state.direct_slots.pipe.active);
  t.assert_eq(2, out.painted().len);
  // translucent C (20,110,10,128) over surviving A (50,70,90,255) -> (45,145,55,255)
  assert_four_bands(t, ctx, rb, [45, 145, 55, 255], 1);

  // Collapse onto different same-sized surface C (destroying A's texture) and exercise pipe4 + replay.
  state.set_client_shmem(pc.slot, true);
  close_stack_client(a);
  pump_stack(t, ctx, srv, rx, tx, state);
  let hits0 = out.pipe_hits;
  let gfx0 = out.targets[0].gfx_hits + out.targets[1].gfx_hits + out.targets[2].gfx_hits;
  for i in 6 {
    let bval = (30 + i * 10) as u8;
    let col: u8[4] = [bval, 80, 60, 255];
    let exp: u8[4] = [60, 80, bval, 255];
    write_solid_commit(t, c, src, col);
    pump_stack(t, ctx, srv, rx, tx, state);
    let _ = pc.drain();
    assert_four_bands(t, ctx, rb, exp);
  }
  if is_bgra {
    t.assert_true(out.pipe_hits > hits0);
    let gfx1 = out.targets[0].gfx_hits + out.targets[1].gfx_hits + out.targets[2].gfx_hits;
    t.assert_true(gfx1 > gfx0);
  }
}

// H2b: single surface A activates pipe4, then disconnects while non-direct [C, D] form a stack;
// pipe.active must reach prepare_frame and drain before prune_stale_layers destroys A's texture.
fn verify_removed_surface_stack<C>(
  t: C&,
  ctx: StackLoop&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let device = ctx.device;
  let out = ctx.out;
  guard device && out else { return; }
  let is_bgra = device.dma != 0;
  var src = make_frame_buf();
  var rb = make_frame_buf();

  var pa = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pa);
  let sa = bind_map_surface(t, pa);
  pump_stack(t, ctx, srv, rx, tx, state);
  let _ = pa.drain();
  var a = StackClient {};
  alloc_argb_client(t, pa, sa, a);
  for i in 3 {
    write_solid_commit(t, a, src, [80, 60, 40, 255], geom::Rect {}, i == 0);
    pump_stack(t, ctx, srv, rx, tx, state);
    let _ = pa.drain();
  }

  var pc = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pc);
  let sc = bind_map_surface(t, pc);
  var pd = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, pd);
  let sd = bind_map_surface(t, pd);
  pump_stack(t, ctx, srv, rx, tx, state);
  let _ = pc.drain();
  let _ = pd.drain();
  var c = StackClient {};
  alloc_argb_client(t, pc, sc, c);
  defer close_stack_client(c);
  var d = StackClient {};
  alloc_argb_client(t, pd, sd, d);
  defer close_stack_client(d);
  live::pump(t, srv, rx, tx, state);
  state.set_client_shmem(pc.slot, false);
  state.set_client_shmem(pd.slot, false);

  write_solid_commit(t, a, src, [95, 75, 55, 255]);
  live::pump(t, srv, rx, tx, state);
  if is_bgra { t.assert_true(state.direct_slots.pipe.active); }
  close_stack_client(a);
  write_solid_commit(t, c, src, [30, 40, 50, 255], geom::Rect {}, true);
  live::pump(t, srv, rx, tx, state);
  write_solid_commit(t, d, src, [70, 80, 90, 255], geom::Rect {}, true);
  live::pump(t, srv, rx, tx, state);
  if is_bgra { t.assert_true(state.direct_slots.pipe.active); }

  pump_stack(t, ctx, srv, rx, tx, state);
  t.assert_false(state.direct_slots.pipe.active);
  t.assert_eq(2, out.painted().len);
  assert_four_bands(t, ctx, rb, [90, 80, 70, 255]);
}

fn run_stack_case(t: goosetest::Test&, which: i32) {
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
  t.assert_true(backend::open_offscreen(device, out, state, STACK_W as u32, STACK_H as u32));
  defer device.close_renderer(out, srv.epfd, state);

  var rt = reactor::Loop {};
  rt.repaint.restricted = true;
  var ctx = StackLoop {};
  ctx.device .= device;
  ctx.out .= out;
  ctx.rt .= rt;

  match which {
    0 => verify_peer_isolation(t, ctx, srv, rx, tx, state),
    1 => verify_surviving_stack_and_collapse(t, ctx, srv, rx, tx, state),
    _ => verify_removed_surface_stack(t, ctx, srv, rx, tx, state),
  }
}

fn test_pipe4_peer_isolation(t: goosetest::Test&) {
  run_stack_case(t, 0);
}

fn test_pipe4_surviving_stack_and_collapse(t: goosetest::Test&) {
  run_stack_case(t, 1);
}

fn test_pipe4_removed_surface_stack(t: goosetest::Test&) {
  run_stack_case(t, 2);
}
