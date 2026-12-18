// In-process protocol tests for wl_subcompositor v1 binding, role conflicts, cycles, and synchronized trees.
namespace subsurface_test;

import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.objects;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.harness.interactive;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Binds `wl_subcompositor` v1 on an open session and returns its client wire ID.
fn bind_subcompositor<C>(
  t: C&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: harness::Session&,
) -> u32 {
  let subcomp = harness::alloc_id(s);
  wl_req::req_registry_bind(
    s.req,
    s.registry,
    core::GLOBAL_SUBCOMPOSITOR,
    wl::SUBCOMPOSITOR_INTERFACE,
    1,
    subcomp,
  );
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  return subcomp;
}

// Creates a `wl_surface` + `wl_subsurface` attached to `parent_id` and returns `(surf_id, sub_id)`.
fn make_subsurface(s: harness::Session&, subcomp: u32, parent_id: u32) -> u32, u32 {
  let surf = harness::create_surface(s);
  let sub = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subcomp, sub, surf, parent_id);
  return surf, sub;
}

// Helper asserting `DISPLAY_ERROR_INVALID_OBJECT` on invalid `wl_subcompositor` registry bind.
fn assert_subcomp_bind_error(t: goosetest::Test&, iface: const u8[:], version: u32) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let id = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_SUBCOMPOSITOR, iface, version, id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, s.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
}

fn test_subcompositor_bind_and_destroy(t: goosetest::Test&) {
  assert_subcomp_bind_error(t, wl::SUBCOMPOSITOR_INTERFACE, 0);
  assert_subcomp_bind_error(t, wl::SUBCOMPOSITOR_INTERFACE, 2);
  assert_subcomp_bind_error(t, wl::COMPOSITOR_INTERFACE, 1);

  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let subcomp = bind_subcompositor(t, srv, rx, tx, state, s);
  let parent = harness::create_surface(s);
  let child, sub = make_subsurface(s, subcomp, parent);
  wl_req::req_subcompositor_destroy(s.req, subcomp);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  t.assert_eq(1, state.live_subsurfaces);

  wl_req::req_subsurface_set_position(s.req, sub, 12, -4);
  wl_req::req_subsurface_destroy(s.req, sub);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  t.assert_eq(0, state.live_subsurfaces);

  let subcomp2 = bind_subcompositor(t, srv, rx, tx, state, s);
  let sub2 = harness::alloc_id(s);
  wl_req::req_subcompositor_get_subsurface(s.req, subcomp2, sub2, child, parent);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  t.assert_eq(1, state.live_subsurfaces);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_subsurface_role_conflicts(t: goosetest::Test&) {
  for mode in 4 {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var state = core::State {};
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    defer core::disconnect_client(srv, rx, tx, state, s.slot);

    let subcomp = bind_subcompositor(t, srv, rx, tx, state, s);
    let parent = harness::create_surface(s);
    if mode == 0 {
      let child, _ = make_subsurface(s, subcomp, parent);
      let dup = harness::alloc_id(s);
      wl_req::req_subcompositor_get_subsurface(s.req, subcomp, dup, child, parent);
      t.assert_true(harness::flush(srv, rx, tx, state, s));
      harness::assert_error(t, srv, s, subcomp, wl::SUBCOMPOSITOR_ERROR_BAD_SURFACE);
    } else if mode == 1 {
      let surf = harness::create_surface(s);
      let xdg_id = harness::alloc_id(s);
      xdg_req::req_wm_base_get_xdg_surface(s.req, s.wm_base, xdg_id, surf);
      let sub = harness::alloc_id(s);
      wl_req::req_subcompositor_get_subsurface(s.req, subcomp, sub, surf, parent);
      t.assert_true(harness::flush(srv, rx, tx, state, s));
      harness::assert_error(t, srv, s, subcomp, wl::SUBCOMPOSITOR_ERROR_BAD_SURFACE);
    } else {
      let child, sub = make_subsurface(s, subcomp, parent);
      if mode == 3 { wl_req::req_subsurface_destroy(s.req, sub); }
      let xdg_id = harness::alloc_id(s);
      xdg_req::req_wm_base_get_xdg_surface(s.req, s.wm_base, xdg_id, child);
      t.assert_true(harness::flush(srv, rx, tx, state, s));
      harness::assert_error(t, srv, s, s.wm_base, xdg::WM_BASE_ERROR_ROLE);
    }
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_subsurface_cycles_and_bad_siblings(t: goosetest::Test&) {
  for mode in 6 {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var state = core::State {};
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    defer core::disconnect_client(srv, rx, tx, state, s.slot);

    let subcomp = bind_subcompositor(t, srv, rx, tx, state, s);
    let a = harness::create_surface(s);
    if mode == 0 {
      let sub = harness::alloc_id(s);
      wl_req::req_subcompositor_get_subsurface(s.req, subcomp, sub, a, a);
      t.assert_true(harness::flush(srv, rx, tx, state, s));
      harness::assert_error(t, srv, s, subcomp, wl::SUBCOMPOSITOR_ERROR_BAD_PARENT);
    } else if mode == 1 {
      let b, _ = make_subsurface(s, subcomp, a);
      let cyc = harness::alloc_id(s);
      wl_req::req_subcompositor_get_subsurface(s.req, subcomp, cyc, a, b);
      t.assert_true(harness::flush(srv, rx, tx, state, s));
      harness::assert_error(t, srv, s, subcomp, wl::SUBCOMPOSITOR_ERROR_BAD_PARENT);
    } else if mode == 2 {
      let b, _ = make_subsurface(s, subcomp, a);
      let c, _ = make_subsurface(s, subcomp, b);
      let cyc = harness::alloc_id(s);
      wl_req::req_subcompositor_get_subsurface(s.req, subcomp, cyc, a, c);
      t.assert_true(harness::flush(srv, rx, tx, state, s));
      harness::assert_error(t, srv, s, subcomp, wl::SUBCOMPOSITOR_ERROR_BAD_PARENT);
    } else {
      let b, sub_b = make_subsurface(s, subcomp, a);
      let c, _ = make_subsurface(s, subcomp, b);
      let other = harness::create_surface(s);
      let bad_ref = if mode == 3 { b } else if mode == 4 { other } else { c };
      if mode == 3 {
        wl_req::req_subsurface_place_above(s.req, sub_b, bad_ref);
      } else {
        wl_req::req_subsurface_place_below(s.req, sub_b, bad_ref);
      }
      t.assert_true(harness::flush(srv, rx, tx, state, s));
      harness::assert_error(t, srv, s, sub_b, wl::SUBSURFACE_ERROR_BAD_SURFACE);
    }
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

// Wire IDs and handles for the two-level synchronized tree fixture.
struct TwoLevel {
  root_wl: u32 = 0,
  child: u32 = 0,
  sub_c: u32 = 0,
  grand: u32 = 0,
  sub_g: u32 = 0,
  buf_c: u32 = 0,
  buf_g: u32 = 0,
  cb_g1: u32 = 0,
  child_h: core::Handle = core::Handle {},
  grand_h: core::Handle = core::Handle {},
}

// Builds `Root -> Child(sync) -> Grand(desync inherited)` and stages Grand's first cached commit.
fn setup_two_level<C>(
  t: C&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: harness::Session&,
) -> TwoLevel {
  let root = harness::map_toplevel(t, srv, rx, tx, state, s);
  let subcomp = bind_subcompositor(t, srv, rx, tx, state, s);
  let buf_c = harness::sized_buffer(t, srv, s, 4, 4);
  let buf_g = harness::sized_buffer(t, srv, s, 4, 4);

  let child, sub_c = make_subsurface(s, subcomp, root.wl_id);
  let grand, sub_g = make_subsurface(s, subcomp, child);
  wl_req::req_subsurface_set_desync(s.req, sub_g);
  wl_req::req_subsurface_set_position(s.req, sub_c, 10, 20);
  wl_req::req_surface_attach(s.req, grand, buf_g, 0, 0);
  let cb_g1 = harness::commit_frame(s, grand);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  return TwoLevel {
    root_wl: root.wl_id,
    child: child,
    sub_c: sub_c,
    grand: grand,
    sub_g: sub_g,
    buf_c: buf_c,
    buf_g: buf_g,
    cb_g1: cb_g1,
    child_h: harness::resolve_surface(t, srv, state, s.slot, child),
    grand_h: harness::resolve_surface(t, srv, state, s.slot, grand),
  };
}

// Records a two-level sync commit trace (`Root -> Child(sync) -> Grand(desync inherited)`) while a peer advances.
fn test_two_level_sync_and_unrelated_tree(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;

  var s = harness::Session {};
  var peer = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  harness::open_session(t, srv, rx, tx, state, peer);
  defer core::disconnect_client(srv, rx, tx, state, peer.slot);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let tree = setup_two_level(t, srv, rx, tx, state, s);
  let peer_ids = harness::map_toplevel(t, srv, rx, tx, state, peer);
  t.assert_true(core::is_effectively_sync(state, tree.grand_h));
  t.assert_eq(0, state.surfaces[tree.grand_h.slot].commit_seq);
  t.assert_eq(3, state.live_shm_images);

  // unrelated peer advances while grand stays cached, and root commit alone leaves grand cached
  let cb_peer = harness::commit_frame(peer, peer_ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, peer));
  t.assert_eq(1, core::deliver_repaint_batches(srv, tx, state, 10));
  t.assert_true(harness::drain_outbound(srv, tx, peer));
  t.assert_true(harness::has_done_callback(peer, cb_peer));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(0, s.done_callbacks.len);

  wl_req::req_surface_commit(s.req, tree.root_wl);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(0, state.surfaces[tree.grand_h.slot].commit_seq);

  // child commits (15,25) + buffer, then mutates pending position to (99,99) without re-committing
  wl_req::req_subsurface_set_position(s.req, tree.sub_g, 15, 25);
  wl_req::req_surface_attach(s.req, tree.child, tree.buf_c, 0, 0);
  let cb_c1 = harness::commit_frame(s, tree.child);
  wl_req::req_subsurface_set_position(s.req, tree.sub_g, 99, 99);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(0, state.surfaces[tree.child_h.slot].commit_seq);
  t.assert_eq(4, state.live_shm_images);

  // root commits: both child and grand apply atomically at (10,20) and (25,45), not (99,99)
  wl_req::req_surface_commit(s.req, tree.root_wl);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(1, state.surfaces[tree.child_h.slot].commit_seq);
  t.assert_eq(1, state.surfaces[tree.grand_h.slot].commit_seq);
  t.assert_eq(10, state.surfaces[tree.child_h.slot].window.visual.x);
  t.assert_eq(20, state.surfaces[tree.child_h.slot].window.visual.y);
  t.assert_eq(25, state.surfaces[tree.grand_h.slot].window.visual.x);
  t.assert_eq(45, state.surfaces[tree.grand_h.slot].window.visual.y);
  t.assert_eq(2, core::deliver_repaint_batches(srv, tx, state, 20));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(harness::has_done_callback(s, cb_c1));
  t.assert_true(harness::has_done_callback(s, tree.cb_g1));
}

// Verifies child `set_desync` enables independent grandchild commits and flushes cached state immediately.
fn test_inherited_desync_and_flush_on_set_desync(t: goosetest::Test&) {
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

  let tree = setup_two_level(t, srv, rx, tx, state, s);
  wl_req::req_surface_attach(s.req, tree.child, tree.buf_c, 0, 0);
  wl_req::req_surface_commit(s.req, tree.child);
  wl_req::req_surface_commit(s.req, tree.root_wl);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(1, core::deliver_repaint_batches(srv, tx, state, 10));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  harness::clear_events(s);

  // child set_desync -> grand commits independently without a parent commit
  wl_req::req_subsurface_set_desync(s.req, tree.sub_c);
  wl_req::req_surface_attach(s.req, tree.grand, tree.buf_g, 0, 0);
  let cb_g2 = harness::commit_frame(s, tree.grand);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(core::is_effectively_sync(state, tree.grand_h));
  t.assert_eq(2, state.surfaces[tree.grand_h.slot].commit_seq);
  t.assert_eq(1, core::deliver_repaint_batches(srv, tx, state, 20));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(harness::has_done_callback(s, cb_g2));

  // child set_sync -> grand caches G3 -> child set_desync flushes G3 immediately
  wl_req::req_subsurface_set_sync(s.req, tree.sub_c);
  wl_req::req_surface_attach(s.req, tree.grand, tree.buf_g, 0, 0);
  let cb_g3 = harness::commit_frame(s, tree.grand);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(2, state.surfaces[tree.grand_h.slot].commit_seq);
  t.assert_eq(4, state.live_shm_images);

  wl_req::req_subsurface_set_desync(s.req, tree.sub_c);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(3, state.surfaces[tree.grand_h.slot].commit_seq);
  t.assert_eq(3, state.live_shm_images);
  t.assert_eq(1, core::deliver_repaint_batches(srv, tx, state, 30));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(harness::has_done_callback(s, cb_g3));
}

// Verifies cached image replacement, detach, re-attach, and FIFO callback survival before parent commit.
fn test_cached_replacements_content_and_callbacks(t: goosetest::Test&) {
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
  let subcomp = bind_subcompositor(t, srv, rx, tx, state, s);
  let buf = harness::sized_buffer(t, srv, s, 4, 4);

  let child, _ = make_subsurface(s, subcomp, root.wl_id);
  wl_req::req_surface_attach(s.req, child, buf, 0, 0);
  wl_req::req_surface_commit(s.req, child);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let child_h = harness::resolve_surface(t, srv, state, s.slot, child);
  let img0 = state.surfaces[child_h.slot].image;
  t.assert_eq(2, state.live_shm_images);

  // cached replace C1 + cb1, overwrite C2 + cb2 (releases C1), detach + cb3 (releases C2), re-attach C3 + cb4
  wl_req::req_surface_attach(s.req, child, buf, 0, 0);
  let cb1 = harness::commit_frame(s, child);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(3, state.live_shm_images);

  wl_req::req_surface_attach(s.req, child, buf, 0, 0);
  let cb2 = harness::commit_frame(s, child);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(3, state.live_shm_images);
  t.assert_true(core::same_handle(img0, state.surfaces[child_h.slot].image));

  wl_req::req_surface_attach(s.req, child, 0, 0, 0);
  let cb3 = harness::commit_frame(s, child);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(2, state.live_shm_images);

  wl_req::req_surface_attach(s.req, child, buf, 0, 0);
  let cb4 = harness::commit_frame(s, child);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(3, state.live_shm_images);
  t.assert_eq(0, core::deliver_repaint_batches(srv, tx, state, 10));

  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(2, state.live_shm_images);
  t.assert_false(core::is_live(state.shm_images, img0));
  t.assert_eq(2, state.surfaces[child_h.slot].commit_seq);

  let expected: u32[4] = [cb1, cb2, cb3, cb4];
  t.assert_eq(4, core::deliver_repaint_batches(srv, tx, state, 20));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(4, s.done_callbacks.len);
  for i in 4 { t.assert_eq(expected[i], s.done_callbacks[i]); }
  harness::close_session(t, srv, rx, tx, state, s);
}
