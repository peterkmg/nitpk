// Regression tests for nested commit atomicity, deep chains, intermediate teardown, xdg bounds, drag, and focus.
namespace subsurface_edge_test;

import binary;
import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.io.span;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.codec;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.harness.interactive;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Binds `wl_subcompositor` v1 and returns its client object ID.
fn bind_subc(s: harness::Session&) -> u32 {
  let id = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_SUBCOMPOSITOR, wl::SUBCOMPOSITOR_INTERFACE, 1, id);
  return id;
}

// Runs `Grand.commit(G1) -> Child.commit(C1) -> Grand.commit(G2) -> Root.commit()` and verifies G1 (not G2) publishes.
fn verify_atomic_nested<C>(t: C&, grand_desync: bool) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let root = harness::map_toplevel(t, srv, rx, tx, state, s);
  let subc = bind_subc(s);
  let b1 = harness::sized_buffer(t, srv, s, 8, 8);
  let b2 = harness::sized_buffer(t, srv, s, 16, 16);

  let child = harness::create_surface(s);
  let sub_c = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subc, sub_c, child, root.wl_id);
  let grand = harness::create_surface(s);
  let sub_g = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subc, sub_g, grand, child);
  if grand_desync { wl_req::req_subsurface_set_desync(s.req, sub_g); }

  // G1 (8x8) -> C1 -> G2 (16x16) -> Root commit: G1 must publish while G2 + cb_g2 stay cached
  wl_req::req_surface_attach(s.req, grand, b1, 0, 0);
  let cb_g1 = harness::commit_frame(s, grand);
  wl_req::req_surface_attach(s.req, child, b1, 0, 0);
  let cb_c1 = harness::commit_frame(s, child);
  wl_req::req_surface_attach(s.req, grand, b2, 0, 0);
  let cb_g2 = harness::commit_frame(s, grand);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let grand_h = harness::resolve_surface(t, srv, state, s.slot, grand);
  t.assert_eq(1, state.surfaces[grand_h.slot].commit_seq);
  t.assert_eq(8, state.surfaces[grand_h.slot].window.visual.width);
  t.assert_eq(1, state.live_cached_commits);
  t.assert_eq(2, core::deliver_repaint_batches(srv, tx, state, 10));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(harness::has_done_callback(s, cb_c1));
  t.assert_true(harness::has_done_callback(s, cb_g1));
  t.assert_false(harness::has_done_callback(s, cb_g2));

  // next Child + Root commit applies G2 (16x16) and delivers cb_g2
  wl_req::req_surface_commit(s.req, child);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(2, state.surfaces[grand_h.slot].commit_seq);
  t.assert_eq(16, state.surfaces[grand_h.slot].window.visual.width);
  t.assert_eq(0, state.live_cached_commits);
  t.assert_eq(1, core::deliver_repaint_batches(srv, tx, state, 20));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(harness::has_done_callback(s, cb_g2));
  harness::close_session(t, srv, rx, tx, state, s);
}

// Verifies atomic nested commit boundaries for both explicit and inherited synchronization.
fn test_atomic_nested_commit_boundaries(t: goosetest::Test&) {
  verify_atomic_nested(t, false);
  verify_atomic_nested(t, true);
}

// Verifies a 32-deep desync chain under a sync child flushes in linear time on set_desync.
fn test_desync_chain_linear_flush(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let root = harness::map_toplevel(t, srv, rx, tx, state, s);
  let subc = bind_subc(s);
  let buf = harness::sized_buffer(t, srv, s, 4, 4);

  var surfs: u32[>..] = [root.wl_id];
  var first_sub: u32 = 0;
  for i in 32 {
    let cur = harness::create_surface(s);
    let sub = harness::alloc_id(s);
    wl_req::req_subcompositor_get_subsurface(s.req, subc, sub, cur, surfs[i]);
    if i == 0 { first_sub = sub; } else { wl_req::req_subsurface_set_desync(s.req, sub); }
    surfs.push(cur);
  }

  // commit bottom-up to map all 33 surfaces first, then stage leaf commit while first_sub is sync
  var idx = 32;
  while idx >= 0 {
    if idx > 0 { wl_req::req_surface_attach(s.req, surfs[idx], buf, 0, 0); }
    wl_req::req_surface_commit(s.req, surfs[idx]);
    idx -= 1;
  }
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let leaf = surfs[32];
  let leaf_h = harness::resolve_surface(t, srv, state, s.slot, leaf);
  t.assert_eq(1, state.surfaces[leaf_h.slot].commit_seq);

  wl_req::req_surface_attach(s.req, leaf, buf, 0, 0);
  let cb_leaf = harness::commit_frame(s, leaf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(1, state.surfaces[leaf_h.slot].commit_seq);

  // flipping first_sub to desync must traverse the 32-deep chain linearly and flush leaf immediately
  wl_req::req_subsurface_set_desync(s.req, first_sub);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(2, state.surfaces[leaf_h.slot].commit_seq);
  t.assert_eq(0, state.live_cached_commits);
  t.assert_eq(1, core::deliver_repaint_batches(srv, tx, state, 10));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(harness::has_done_callback(s, cb_leaf));
  harness::close_session(t, srv, rx, tx, state, s);
}

// Verifies accepted depths 32, 33, and 64 publish and unmap cleanly, while depth 65 is rejected.
fn test_max_depth_64_and_65_reject(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  core::report_output(srv, tx, state, core::FIRST_OUTPUT, 200, 200);
  let root = harness::map_toplevel(t, srv, rx, tx, state, s);
  let subc = bind_subc(s);
  let buf = harness::sized_buffer(t, srv, s, 4, 4);

  var surfs: u32[>..] = [root.wl_id];
  for i in 64 {
    let cur = harness::create_surface(s);
    let sub = harness::alloc_id(s);
    wl_req::req_subcompositor_get_subsurface(s.req, subc, sub, cur, surfs[i]);
    surfs.push(cur);
  }
  var idx = 64;
  while idx >= 0 {
    if idx > 0 { wl_req::req_surface_attach(s.req, surfs[idx], buf, 0, 0); }
    wl_req::req_surface_commit(s.req, surfs[idx]);
    idx -= 1;
  }
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  var order: core::Handle[>..] = [];
  core::collect_paint_order(srv, state, order);
  t.assert_eq(65, order.len);
  let h32 = harness::resolve_surface(t, srv, state, s.slot, surfs[32]);
  let h33 = harness::resolve_surface(t, srv, state, s.slot, surfs[33]);
  let h64 = harness::resolve_surface(t, srv, state, s.slot, surfs[64]);
  t.assert_eq(1, state.surfaces[h32.slot].commit_seq);
  t.assert_eq(1, state.surfaces[h33.slot].commit_seq);
  t.assert_eq(1, state.surfaces[h64.slot].commit_seq);
  t.assert_true(state.surfaces[h64.slot].window.member);

  // unmap root -> depth 64 descendant unmaps cleanly and loses output membership
  wl_req::req_surface_attach(s.req, root.wl_id, 0, 0, 0);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  core::collect_paint_order(srv, state, order);
  t.assert_eq(0, order.len);
  t.assert_false(core::is_set(state.surfaces[h64.slot].window.toplevel));
  t.assert_false(state.surfaces[h64.slot].window.member);

  // depth 65 must be rejected
  let s65 = harness::create_surface(s);
  let sub65 = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subc, sub65, s65, surfs[64]);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_true(s.has_error);
  t.assert_eq(wl::DISPLAY_ERROR_NO_MEMORY, s.error_code);
}

// Verifies destroying an intermediate synchronized role flushes surviving desync children.
fn test_destroy_intermediate_sync_flushes(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let root = harness::map_toplevel(t, srv, rx, tx, state, s);
  let subc = bind_subc(s);
  let b1 = harness::sized_buffer(t, srv, s, 8, 8);
  let b2 = harness::sized_buffer(t, srv, s, 16, 16);

  let child = harness::create_surface(s);
  let sub_c = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subc, sub_c, child, root.wl_id);
  let grand = harness::create_surface(s);
  let sub_g = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subc, sub_g, grand, child);
  wl_req::req_subsurface_set_desync(s.req, sub_g);

  // stage G1 (8x8) on grand while child is sync -> cached
  wl_req::req_surface_attach(s.req, grand, b1, 0, 0);
  wl_req::req_surface_commit(s.req, grand);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let grand_h = harness::resolve_surface(t, srv, state, s.slot, grand);
  t.assert_eq(0, state.surfaces[grand_h.slot].commit_seq);
  t.assert_eq(1, state.live_cached_commits);

  // destroying sub_c makes grand effectively desync -> G1 flushes immediately and leaves 0 cached commits
  wl_req::req_subsurface_destroy(s.req, sub_c);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(1, state.surfaces[grand_h.slot].commit_seq);
  t.assert_eq(0, state.live_cached_commits);
  let img_after = state.surfaces[grand_h.slot].image;
  t.assert_true(core::is_live(state.shm_images, img_after));

  // subsequent state-only commit on grand stays consistent with the flushed image (no stale resurrection)
  wl_req::req_surface_commit(s.req, grand);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(2, state.surfaces[grand_h.slot].commit_seq);
  t.assert_true(core::same_handle(img_after, state.surfaces[grand_h.slot].image));

  // replacing with b2 works immediately since grand is effectively desync
  wl_req::req_surface_attach(s.req, grand, b2, 0, 0);
  wl_req::req_surface_commit(s.req, grand);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(3, state.surfaces[grand_h.slot].commit_seq);
  harness::close_session(t, srv, rx, tx, state, s);
}

// Verifies xdg window geometry validates against combined subsurface bounds and updates default bounds.
fn test_xdg_geometry_extending_subsurface(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let subc = bind_subc(s);
  let b_root = harness::sized_buffer(t, srv, s, 100, 100);
  let b_sub = harness::sized_buffer(t, srv, s, 40, 40);
  let root, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  let child = harness::create_surface(s);
  let sub_c = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subc, sub_c, child, root.wl_id);
  wl_req::req_subsurface_set_position(s.req, sub_c, -20, -10);
  wl_req::req_surface_attach(s.req, child, b_sub, 0, 0);
  wl_req::req_surface_commit(s.req, child);
  xdg_req::req_surface_ack_configure(s.req, root.xdg_id, serial);
  wl_req::req_surface_attach(s.req, root.wl_id, b_root, 0, 0);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  // default geometry covers combined bounds (-20, -10, 120, 110) while root visual stays at (0, 0)
  let root_h = harness::resolve_surface(t, srv, state, s.slot, root.wl_id);
  t.assert_eq(-20, state.surfaces[root_h.slot].window.geometry.x);
  t.assert_eq(-10, state.surfaces[root_h.slot].window.geometry.y);
  t.assert_eq(120, state.surfaces[root_h.slot].window.geometry.width);
  t.assert_eq(110, state.surfaces[root_h.slot].window.geometry.height);
  t.assert_eq(0, state.surfaces[root_h.slot].window.visual.x);

  // explicit geometry strictly inside the extending subsurface is valid (must not raise invalid_size)
  xdg_req::req_surface_set_window_geometry(s.req, root.xdg_id, -20, -10, 15, 15);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  t.assert_eq(-20, state.surfaces[root_h.slot].window.geometry.x);
  t.assert_eq(15, state.surfaces[root_h.slot].window.geometry.width);

  // destroying sub_c leaves explicit geometry intact; setting geometry outside tree raises invalid_size
  wl_req::req_subsurface_destroy(s.req, sub_c);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(15, state.surfaces[root_h.slot].window.geometry.width);

  xdg_req::req_surface_set_window_geometry(s.req, root.xdg_id, 500, 500, 10, 10);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_true(s.has_error);
  t.assert_eq(xdg::SURFACE_ERROR_INVALID_SIZE, s.error_code);
}

// Verifies interactive move and resize start cleanly from a press delivered to a subsurface decoration.
fn test_subsurface_interactive_move_resize(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  let seat_id = harness::bind_pointer(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);
  core::set_capabilities(srv, tx, state, wl::SEAT_CAPABILITY_POINTER | wl::SEAT_CAPABILITY_KEYBOARD);
  state.seat.active = true;

  let subc = bind_subc(s);
  let b_root = harness::sized_buffer(t, srv, s, 100, 100);
  let b_bar = harness::sized_buffer(t, srv, s, 100, 20);
  let root, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  let bar = harness::create_surface(s);
  let sub_b = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subc, sub_b, bar, root.wl_id);
  wl_req::req_surface_attach(s.req, bar, b_bar, 0, 0);
  wl_req::req_surface_commit(s.req, bar);
  xdg_req::req_surface_ack_configure(s.req, root.xdg_id, serial);
  wl_req::req_surface_attach(s.req, root.wl_id, b_root, 0, 0);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let root_h = harness::resolve_surface(t, srv, state, s.slot, root.wl_id);
  let bar_h = harness::resolve_surface(t, srv, state, s.slot, bar);

  // press on subsurface titlebar -> start interactive move -> drag moves root and bar together
  harness::motion(srv, tx, state, 20, 10);
  t.assert_true(core::same_handle(bar_h, state.seat.pointer.surface));
  core::pointer_button(srv, tx, state, 1, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(s.press_serial != 0);

  xdg_req::req_toplevel_move(s.req, root.role_id, seat_id, s.press_serial);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_true(core::same_handle(root_h, state.seat.drag.surface));

  harness::motion(srv, tx, state, 60, 40);
  t.assert_eq(40, state.surfaces[root_h.slot].window.visual.x);
  t.assert_eq(30, state.surfaces[root_h.slot].window.visual.y);
  t.assert_eq(40, state.surfaces[bar_h.slot].window.visual.x);
  t.assert_eq(30, state.surfaces[bar_h.slot].window.visual.y);
  core::pointer_button(srv, tx, state, 2, 272, 0);

  // second press on moved subsurface -> interactive resize emits resizing configure
  harness::clear_events(s);
  s.press_serial = 0;
  harness::motion(srv, tx, state, 60, 40);
  core::pointer_button(srv, tx, state, 3, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, s));
  xdg_req::req_toplevel_resize(s.req, root.role_id, seat_id, s.press_serial, xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_true(s.toplevel_configures.len > 0 && s.toplevel_configures[0].resizing);
  harness::close_session(t, srv, rx, tx, state, s);
}

// Verifies mapping root + covering subsurface beneath a stationary pointer emits only one enter (on child).
fn test_deferred_focus_no_spurious_root_enter(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);
  core::set_capabilities(srv, tx, state, wl::SEAT_CAPABILITY_POINTER);
  state.seat.active = true;
  harness::motion(srv, tx, state, 15, 15);

  let subc = bind_subc(s);
  let buf = harness::sized_buffer(t, srv, s, 40, 40);
  let root, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  let child = harness::create_surface(s);
  let sub_c = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subc, sub_c, child, root.wl_id);
  wl_req::req_surface_attach(s.req, child, buf, 0, 0);
  wl_req::req_surface_commit(s.req, child);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  // inspect raw outbound frames produced by mapping root + child in one commit
  xdg_req::req_surface_ack_configure(s.req, root.xdg_id, serial);
  wl_req::req_surface_attach(s.req, root.wl_id, buf, 0, 0);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(io::append_bytes(rx, srv.clients[s.slot].recv, s.req, wire::RECV_BUF_CAP, wire::RECV_BUF_CAP));
  s.req.clear();
  t.assert_false(core::drain_requests(srv, rx, tx, state, s.slot));

  var enters: u32[>..] = [];
  var leaves: i64 = 0;
  let pending .= srv.clients[s.slot].send;
  while io::pending_bytes(pending) > 0 {
    let view = tx.items[pending.off + pending.head..pending.off + pending.tail];
    match wire::peek_msg(view) {
      Complete frame => {
        let msg_len = frame.header.size as i64;
        if frame.header.opcode == wl::POINTER_EVT_ENTER && msg_len == 24 {
          enters.push(binary::u32le(view[wire::HEADER_BYTES..msg_len], 4));
        } else if frame.header.opcode == wl::POINTER_EVT_LEAVE && msg_len == 16 {
          leaves += 1;
        }
        io::consume_span(pending, msg_len);
      },
      _ => { break; },
    }
  }
  t.assert_eq(0, leaves);
  t.assert_eq(1, enters.len);
  t.assert_eq(child, enters[0]);
}
