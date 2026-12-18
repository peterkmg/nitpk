// Subsurface positioning, stacking, seat input, null parent buffer, and parent-loss lifetime tests.
namespace subsurface_lifetime_test;

import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.io.span;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.objects;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.harness.interactive;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Attaches a new `wl_subsurface` onto `parent_id` with non-zero attach offsets (ignored per spec).
fn add_subsurface(s: harness::Session&, subcomp: u32, parent_id: u32, buf: u32, x: i32, y: i32) -> u32, u32 {
  let surf = harness::create_surface(s);
  let sub = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subcomp, sub, surf, parent_id);
  wl_req::req_subsurface_set_position(s.req, sub, x, y);
  wl_req::req_surface_attach(s.req, surf, buf, 17, 23);
  wl_req::req_surface_commit(s.req, surf);
  return surf, sub;
}

// Asserts `order` equals `[h0, h1, h2]`.
fn assert_order3<C>(
  t: C&,
  srv: wire::Server&,
  state: core::State&,
  h0: core::Handle,
  h1: core::Handle,
  h2: core::Handle,
) {
  var order: core::Handle[>..] = [];
  core::collect_paint_order(srv, state, order);
  t.assert_eq(3, order.len);
  t.assert_true(core::same_handle(h0, order[0]));
  t.assert_true(core::same_handle(h1, order[1]));
  t.assert_true(core::same_handle(h2, order[2]));
}

// Handles and wire IDs for the stacking + seat focus test.
struct StackTree {
  root_wl: u32 = 0,
  a: u32 = 0,
  sub_a: u32 = 0,
  b: u32 = 0,
  root_h: core::Handle = core::Handle {},
  a_h: core::Handle = core::Handle {},
  b_h: core::Handle = core::Handle {},
  top_h: core::Handle = core::Handle {},
}

// Maps `root` at `(50, 50)` with two subsurfaces `a` and `b` stacked above it.
fn setup_stack_tree<C>(
  t: C&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: harness::Session&,
) -> StackTree {
  let _ = harness::bind_pointer(t, srv, rx, tx, state, s);
  core::set_capabilities(srv, tx, state, wl::SEAT_CAPABILITY_POINTER | wl::SEAT_CAPABILITY_KEYBOARD);
  state.seat.active = true;

  let subcomp = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_SUBCOMPOSITOR, wl::SUBCOMPOSITOR_INTERFACE, 1, subcomp);
  let buf_root = harness::sized_buffer(t, srv, s, 100, 100);
  let buf_sub = harness::sized_buffer(t, srv, s, 40, 40);

  let root, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, root.xdg_id, serial);
  wl_req::req_surface_attach(s.req, root.wl_id, buf_root, 0, 0);
  let a, sub_a = add_subsurface(s, subcomp, root.wl_id, buf_sub, 10, 10);
  let b, _ = add_subsurface(s, subcomp, root.wl_id, buf_sub, 20, 20);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let root_h = harness::resolve_surface(t, srv, state, s.slot, root.wl_id);
  let a_h = harness::resolve_surface(t, srv, state, s.slot, a);
  let b_h = harness::resolve_surface(t, srv, state, s.slot, b);
  let top_h = state.surfaces[root_h.slot].window.toplevel;
  t.assert_true(core::apply_command(srv, tx, state, core::Command {
    revision: state.desktop.revision,
    target: top_h,
    action: core::Action.Move,
    x: 50,
    y: 50,
  }));
  return StackTree {
    root_wl: root.wl_id,
    a: a,
    sub_a: sub_a,
    b: b,
    root_h: root_h,
    a_h: a_h,
    b_h: b_h,
    top_h: top_h,
  };
}

// Verifies position changes, above/below stacking, negative offsets, input pass-through, and seat focus.
fn test_position_stacking_and_seat_focus(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  let tr = setup_stack_tree(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);
  assert_order3(t, srv, state, tr.root_h, tr.a_h, tr.b_h);

  // stage negative position and place_below; must not apply before parent commit
  wl_req::req_subsurface_set_position(s.req, tr.sub_a, -10, -10);
  wl_req::req_subsurface_place_below(s.req, tr.sub_a, tr.root_wl);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(60, state.surfaces[tr.a_h.slot].window.visual.x);

  wl_req::req_surface_commit(s.req, tr.root_wl);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  assert_order3(t, srv, state, tr.a_h, tr.root_h, tr.b_h);

  let hit_a = core::hit_test(srv, state, 45, 45);
  t.assert_true(core::same_handle(tr.a_h, hit_a.surface));
  t.assert_true(core::same_handle(tr.top_h, hit_a.target));
  t.assert_eq(5, hit_a.x);
  t.assert_eq(5, hit_a.y);
  t.assert_true(core::same_handle(tr.root_h, core::hit_test(srv, state, 55, 55).surface));
  t.assert_true(core::same_handle(tr.b_h, core::hit_test(srv, state, 75, 75).surface));

  // pointer enters subsurface B, button press focuses root toplevel (never subsurface)
  harness::motion(srv, tx, state, 75, 75);
  core::pointer_button(srv, tx, state, 2, 272, 1);
  core::pointer_button(srv, tx, state, 3, 272, 0);
  t.assert_true(core::same_handle(tr.b_h, state.seat.pointer.surface));
  t.assert_true(core::same_handle(tr.root_h, state.seat.keyboard.surface));

  // place_above(A, B) + empty input region on A -> order [Root, B, A], hit passes through A to B
  let empty_reg = harness::alloc_id(s);
  wl_req::req_compositor_create_region(s.req, s.compositor, empty_reg);
  wl_req::req_surface_set_input_region(s.req, tr.a, empty_reg);
  wl_req::req_region_destroy(s.req, empty_reg);
  wl_req::req_surface_commit(s.req, tr.a);
  wl_req::req_subsurface_set_position(s.req, tr.sub_a, 20, 20);
  wl_req::req_subsurface_place_above(s.req, tr.sub_a, tr.b);
  wl_req::req_surface_commit(s.req, tr.root_wl);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  assert_order3(t, srv, state, tr.root_h, tr.b_h, tr.a_h);
  t.assert_true(core::same_handle(tr.b_h, core::hit_test(srv, state, 75, 75).surface));
  harness::close_session(t, srv, rx, tx, state, s);
}

// Verifies null parent buffer unmaps children + grandchildren, holds callbacks, and remaps cleanly.
fn test_null_parent_and_intermediate_unmap(t: goosetest::Test&) {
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
  let subcomp = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_SUBCOMPOSITOR, wl::SUBCOMPOSITOR_INTERFACE, 1, subcomp);
  let buf = harness::sized_buffer(t, srv, s, 8, 8);

  let child, _ = add_subsurface(s, subcomp, root.wl_id, buf, 2, 2);
  let grand, _ = add_subsurface(s, subcomp, child, buf, 2, 2);
  let cb_g = harness::commit_frame(s, grand);
  let cb_c = harness::commit_frame(s, child);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  var order: core::Handle[>..] = [];
  core::collect_paint_order(srv, state, order);
  t.assert_eq(3, order.len);

  // null parent buffer unmaps root, child, and grandchild; callbacks are held
  wl_req::req_surface_attach(s.req, root.wl_id, 0, 0, 0);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  core::collect_paint_order(srv, state, order);
  t.assert_eq(0, order.len);
  t.assert_eq(0, core::deliver_repaint_batches(srv, tx, state, 10));

  // remap root via fresh empty commit + configure ack + buffer
  harness::clear_events(s);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(1, s.xdg_configures.len);
  xdg_req::req_surface_ack_configure(s.req, root.xdg_id, s.xdg_configures[0].serial);
  wl_req::req_surface_attach(s.req, root.wl_id, buf, 0, 0);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  core::collect_paint_order(srv, state, order);
  t.assert_eq(3, order.len);
  t.assert_eq(2, core::deliver_repaint_batches(srv, tx, state, 20));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(harness::has_done_callback(s, cb_c));
  t.assert_true(harness::has_done_callback(s, cb_g));

  // intermediate null buffer on child unmaps child and grandchild while root remains mapped
  wl_req::req_surface_attach(s.req, child, 0, 0, 0);
  wl_req::req_surface_commit(s.req, child);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  core::collect_paint_order(srv, state, order);
  t.assert_eq(1, order.len);
  harness::close_session(t, srv, rx, tx, state, s);
}

// Verifies parent loss unmaps mapped grandchildren, discards cached state, and enforces role-first destroy.
fn test_parent_loss_and_child_destroy_order(t: goosetest::Test&) {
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
  let subcomp = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_SUBCOMPOSITOR, wl::SUBCOMPOSITOR_INTERFACE, 1, subcomp);
  let buf = harness::sized_buffer(t, srv, s, 8, 8);

  let child, sub_c = add_subsurface(s, subcomp, root.wl_id, buf, 4, 4);
  let grand, sub_g = add_subsurface(s, subcomp, child, buf, 4, 4);
  // commit child after adding grand so all three surfaces map on root commit
  wl_req::req_surface_commit(s.req, child);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  var order: core::Handle[>..] = [];
  core::collect_paint_order(srv, state, order);
  t.assert_eq(3, order.len);

  // stage a cached replacement + cached callback on child before parent destruction
  wl_req::req_surface_attach(s.req, child, buf, 0, 0);
  let cb_cached = harness::commit_frame(s, child);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(4, state.live_shm_images);

  // destroy parent toplevel, xdg_surface, and parent wl_surface while child and grand remain alive
  harness::clear_events(s);
  xdg_req::req_toplevel_destroy(s.req, root.role_id);
  xdg_req::req_surface_destroy(s.req, root.xdg_id);
  wl_req::req_surface_destroy(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);

  core::collect_paint_order(srv, state, order);
  t.assert_eq(0, order.len);
  t.assert_eq(2, state.live_shm_images);
  t.assert_eq(0, state.live_frame_batches);
  t.assert_eq(0, s.done_callbacks.len);
  var deleted_cached = false;
  for id in s.deleted_ids { if id == cb_cached { deleted_cached = true; } }
  t.assert_true(deleted_cached);

  // orphaned subsurface ignores requests; destroying wl_subsurface before wl_surface succeeds cleanly
  wl_req::req_subsurface_set_position(s.req, sub_c, 1, 2);
  wl_req::req_subsurface_set_desync(s.req, sub_c);
  wl_req::req_subsurface_place_above(s.req, sub_c, grand);
  wl_req::req_subsurface_destroy(s.req, sub_g);
  wl_req::req_surface_destroy(s.req, grand);
  wl_req::req_subsurface_destroy(s.req, sub_c);
  wl_req::req_surface_destroy(s.req, child);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  t.assert_eq(0, state.live_subsurfaces);
  t.assert_eq(0, state.live_shm_images);
  harness::close_session(t, srv, rx, tx, state, s);
}

// Verifies explicit wl_surface.destroy before wl_subsurface.destroy raises defunct_role_object.
fn test_defunct_subsurface_role_error(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let subcomp = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_SUBCOMPOSITOR, wl::SUBCOMPOSITOR_INTERFACE, 1, subcomp);
  let parent = harness::create_surface(s);
  let child = harness::create_surface(s);
  let sub = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subcomp, sub, child, parent);
  wl_req::req_surface_destroy(s.req, child);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_true(s.has_error);
  t.assert_eq(child, s.error_id);
  t.assert_eq(wl::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT, s.error_code);
}

// Verifies output enter/leave membership tracks subsurface mapping, motion outside output, late bind, and unmap.
fn test_subsurface_output_membership(t: goosetest::Test&) {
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
  let subcomp = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_SUBCOMPOSITOR, wl::SUBCOMPOSITOR_INTERFACE, 1, subcomp);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let root = harness::map_toplevel(t, srv, rx, tx, state, s);
  let buf = harness::sized_buffer(t, srv, s, 20, 20);
  let child, sub_c = add_subsurface(s, subcomp, root.wl_id, buf, 10, 10);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let child_h = harness::resolve_surface(t, srv, state, s.slot, child);
  t.assert_true(state.surfaces[child_h.slot].window.member);

  // moving subsurface outside the 200x200 output clears membership; moving back restores it
  wl_req::req_subsurface_set_position(s.req, sub_c, 300, 300);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(state.surfaces[child_h.slot].window.member);

  wl_req::req_subsurface_set_position(s.req, sub_c, 10, 10);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_true(state.surfaces[child_h.slot].window.member);

  // late wl_output bind replays enter for both root and child; null parent buffer clears membership
  let out_id = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, core::FIRST_OUTPUT, wl::OUTPUT_INTERFACE, 1, out_id);
  let client .= srv.clients[s.slot];
  t.assert_true(io::append_bytes(rx, client.recv, s.req, wire::RECV_BUF_CAP, wire::RECV_BUF_CAP));
  s.req.clear();
  t.assert_false(core::drain_requests(srv, rx, tx, state, s.slot));
  var expected: u8[>..] = [];
  wl::send_output_geometry(expected, out_id, 0, 0, 0, 0, 0, "Wayland", "Nested", 0);
  wl::send_output_mode(expected, out_id, 1, 200, 200, 0);
  wl::send_surface_enter(expected, root.wl_id, out_id);
  wl::send_surface_enter(expected, child, out_id);
  let pending .= srv.clients[s.slot].send;
  t.assert_eq(expected.len, io::pending_bytes(pending));
  t.assert_true(expected[..] == tx.items[pending.off + pending.head..pending.off + pending.tail]);
  io::consume_span(pending, expected.len);

  wl_req::req_surface_attach(s.req, root.wl_id, 0, 0, 0);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(io::append_bytes(rx, srv.clients[s.slot].recv, s.req, wire::RECV_BUF_CAP, wire::RECV_BUF_CAP));
  s.req.clear();
  t.assert_false(core::drain_requests(srv, rx, tx, state, s.slot));
  t.assert_false(state.surfaces[child_h.slot].window.member);
}
