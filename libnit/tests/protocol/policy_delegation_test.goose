// Regression tests for toolkit policy delegation, unbounded teardown, and input packet bounds.
namespace policy_delegation_test;

import binary;
import slice_pool;

import goosetest;
import native.wayland.wayland_client;
import src.backend.nested.input;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.server.lifecycle;
import src.wayland.desktop;
import src.wayland.dispatch;
import src.wayland.seat.seat;
import src.wayland.state;
import src.wayland.xdg.toplevel;
import tests.common.default_nested;
import tests.common.harness.harness;
import tests.common.harness.interactive;
import tests.common.live.peer;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Verifies that disconnecting a client with >64 mapped toplevels notifies every root and restores focus.
fn test_disconnect_more_than_64_toplevels(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  state.enable_seat("test-seat");
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  var b = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, a);
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  state.seat.active = true;

  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let fallback = state.desktop.stack.last;

  // share one wl_shm_pool and one buffer across 66 root toplevels so client object count stays well under 1024
  let buf = harness::sized_buffer(t, srv, a, 2, 2);
  let count: i64 = 66;
  for _ in count {
    let ids = a.create_toplevel();
    wl_req::req_surface_commit(a.req, ids.wl_id);
    t.assert_true(harness::flush(srv, rx, tx, state, a));
    let serial = a.xdg_configures[a.xdg_configures.len - 1].serial;
    xdg_req::req_surface_ack_configure(a.req, ids.xdg_id, serial);
    wl_req::req_surface_attach(a.req, ids.wl_id, buf, 0, 0);
    wl_req::req_surface_commit(a.req, ids.wl_id);
    t.assert_true(harness::flush(srv, rx, tx, state, a));
  }
  t.assert_eq(count + 1, state.toplevels.live);

  var unmapped_count: i64 = 0;
  var focused_unmaps: i64 = 0;

  fn on_window(s: server::Server&, out_tx: slice_pool<u8>&, st: wayland::State&, ev: wayland::WindowEvent) {
    match ev {
      Unmapped u => {
        unmapped_count += 1;
        if u.was_focused {
          focused_unmaps += 1;
          st.desktop.focus = st.top_toplevel();
        }
      },
      _ => {},
    }
  }

  wayland::disconnect_client(srv, rx, tx, state, a.slot, on_window);
  t.assert_eq(count, unmapped_count);
  t.assert_eq(1, focused_unmaps);
  t.assert_eq(1, state.toplevels.live);
  t.assert_true(fallback.same_handle(state.desktop.stack.last));
  t.assert_true(fallback.same_handle(state.seat.keyboard.surface));
}

// Verifies that tearing down a client's popup before its focused root still reports `was_focused == true`.
fn test_popup_before_root_teardown_focus(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  var b = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  state.seat.active = true;

  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let fallback = state.desktop.stack.last;
  let root = harness::map_toplevel(t, srv, rx, tx, state, a);
  harness::motion(srv, tx, state, 0, 0);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));

  let item = harness::menu(t, srv, a, root.xdg_id, seat);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, item));

  // force the popup's wl_surface ahead of the root's wl_surface in owned_ids
  var root_idx: i64 = -1;
  var popup_idx: i64 = -1;
  let ids .= srv.clients[a.slot].owned_ids;
  for id, i in ids {
    if id == root.wl_id { root_idx = i; }
    if id == item.ids.wl_id { popup_idx = i; }
  }
  t.assert_true(root_idx >= 0 && popup_idx > root_idx);
  let tmp = ids[root_idx];
  ids[root_idx] = ids[popup_idx];
  ids[popup_idx] = tmp;

  var saw_root_focused = false;

  fn on_window(s: server::Server&, out_tx: slice_pool<u8>&, st: wayland::State&, ev: wayland::WindowEvent) {
    match ev {
      Unmapped u => {
        if u.was_focused {
          saw_root_focused = true;
          st.desktop.focus = st.top_toplevel();
        }
      },
      _ => {},
    }
  }

  wayland::disconnect_client(srv, rx, tx, state, a.slot, on_window);
  t.assert_true(saw_root_focused);
  t.assert_true(fallback.same_handle(state.desktop.stack.last));
  t.assert_true(fallback.same_handle(state.seat.keyboard.surface));
}

// Verifies `raise_window` restacks without altering keyboard focus and batches cleanly with `set_focus`.
fn test_raise_vs_raise_and_focus(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  var b = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, a);
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  state.seat.active = true;

  let _ = harness::map_toplevel(t, srv, rx, tx, state, a);
  let surf_a = state.desktop.stack.last;
  let top_a = state.surfaces.items[surf_a.slot].window.toplevel;
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let surf_b = state.desktop.stack.last;
  let top_b = state.surfaces.items[surf_b.slot].window.toplevel;

  t.assert_true(surf_b.same_handle(state.desktop.stack.last));
  t.assert_true(top_b.same_handle(state.desktop.focus));

  // raise_window brings A to top without changing focus from B
  t.assert_true(wayland::raise_window(srv, tx, state, top_a));
  t.assert_true(surf_a.same_handle(state.desktop.stack.last));
  t.assert_true(top_b.same_handle(state.desktop.focus));
  t.assert_true(surf_b.same_handle(state.seat.keyboard.surface));

  // batched raise_window + set_focus + commit_desktop performs one revision bump
  let before_rev = state.desktop.revision;
  t.assert_true(wayland::raise_window(srv, tx, state, top_a, false));
  t.assert_true(wayland::set_focus(srv, tx, state, top_a, false));
  wayland::commit_desktop(srv, tx, state);
  t.assert_eq(before_rev + 1, state.desktop.revision);
  t.assert_true(surf_a.same_handle(state.desktop.stack.last));
  t.assert_true(top_a.same_handle(state.desktop.focus));
  t.assert_true(surf_a.same_handle(state.seat.keyboard.surface));
}

// Resolves the live `XdgToplevel` handle bound to `role_id` on `slot`.
fn resolve_toplevel(srv: server::Server&, slot: i32, role_id: u32) -> ds::Handle {
  let entry = srv.lookup_object(slot, role_id);
  guard entry else { return ds::Handle {}; }
  return match entry.obj {
    XdgToplevel x => ds::Handle { slot: x.slot, gen: x.gen },
    _ => ds::Handle {},
  };
}

// Verifies `configure_toplevel_size` before initial commit preserves the requested size on first configure.
fn test_deferred_configure_size_pre_commit(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, a);
  let ids = a.create_toplevel();
  t.assert_true(harness::flush(srv, rx, tx, state, a));

  let top_h = srv.resolve_toplevel(a.slot, ids.role_id);
  t.assert_true(top_h.is_set());

  // configure_toplevel_size before initial commit stores requested size without emitting early
  t.assert_true(wayland::configure_toplevel_size(srv, tx, state, top_h, 400, 300));
  t.assert_eq(0, a.toplevel_configures.len);

  wl_req::req_surface_commit(a.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_eq(1, a.toplevel_configures.len);
  t.assert_eq(400, a.toplevel_configures[0].width);
  t.assert_eq(300, a.toplevel_configures[0].height);
}

// Verifies that declined client requests still emit protocol configures and preserve compositor size.
fn test_declined_client_requests_emit_configures(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, a);
  let top_h = srv.resolve_toplevel(a.slot, ids.role_id);
  t.assert_true(wayland::configure_toplevel_size(srv, tx, state, top_h, 400, 300));
  t.assert_true(harness::drain_outbound(srv, tx, a));

  harness::motion(srv, tx, state, 0, 0);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  let press_serial = a.press_serial;
  t.assert_true(press_serial != 0);
  a.clear_events();

  var moves: i32 = 0;
  var resizes: i32 = 0;
  var maxes: i32 = 0;
  var fulls: i32 = 0;

  fn decline_all(s: server::Server&, out_tx: slice_pool<u8>&, st: wayland::State&, ev: wayland::WindowEvent) {
    match ev {
      MoveRequest _ => { moves += 1; },
      ResizeRequest _ => { resizes += 1; },
      MaximizeRequest _ => { maxes += 1; },
      FullscreenRequest _ => { fulls += 1; },
      _ => {},
    }
  }

  xdg_req::req_toplevel_move(a.req, ids.role_id, seat, press_serial);
  xdg_req::req_toplevel_resize(a.req, ids.role_id, seat, press_serial, xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT);
  xdg_req::req_toplevel_set_maximized(a.req, ids.role_id);
  xdg_req::req_toplevel_set_fullscreen(a.req, ids.role_id, 0);

  t.assert_true(io::append_bytes(rx, srv.clients[a.slot].recv, a.req, server::RECV_BUF_CAP, server::RECV_BUF_CAP));
  a.req.clear();
  t.assert_false(wayland::drain_requests(srv, rx, tx, state, a.slot, 0, decline_all));
  t.assert_true(harness::drain_outbound(srv, tx, a));

  t.assert_eq(1, moves);
  t.assert_eq(1, resizes);
  t.assert_eq(1, maxes);
  t.assert_eq(1, fulls);
  t.assert_false(state.seat.drag.surface.is_set());

  // declined maximize/fullscreen still emit configures with false flags and preserved 400x300 size
  t.assert_eq(2, a.toplevel_configures.len);
  for cfg in a.toplevel_configures {
    t.assert_false(cfg.maximized);
    t.assert_false(cfg.fullscreen);
    t.assert_eq(400, cfg.width);
    t.assert_eq(300, cfg.height);
  }
}

// Verifies `nested::receive_input` bounds-checks KEYBOARD_ENTER key arrays (0, 128, 129, malformed).
fn test_keyboard_enter_keys_validation(t: goosetest::Test&) {
  var srv = server::Server {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  state.enable_seat("nested");
  state.seat.map_fd = 0;
  defer {
    state.seat.map_fd = -1;
  }

  // 0 keys: accepted
  var p0: u8[>..] = [];
  binary::write_u32le(p0, parent::KEYBOARD_ENTER);
  binary::write_u32le(p0, 0);
  binary::write_u32le(p0, 0);
  binary::write_u32le(p0, 0);
  binary::write_u32le(p0, 0);
  t.assert_true(nested::receive_input(srv, tx, state, p0, -1));
  t.assert_eq(0, state.seat.keys.len);

  // 128 keys (512 bytes): accepted
  var p128: u8[>..] = [];
  binary::write_u32le(p128, parent::KEYBOARD_ENTER);
  binary::write_u32le(p128, 0);
  binary::write_u32le(p128, 0);
  binary::write_u32le(p128, 0);
  binary::write_u32le(p128, 512);
  for i in 128 { binary::write_u32le(p128, (i + 1) as u32); }
  t.assert_true(nested::receive_input(srv, tx, state, p128, -1));
  t.assert_eq(128, state.seat.keys.len);

  // 129 keys (516 bytes): rejected
  var p129: u8[>..] = [];
  binary::write_u32le(p129, parent::KEYBOARD_ENTER);
  binary::write_u32le(p129, 0);
  binary::write_u32le(p129, 0);
  binary::write_u32le(p129, 0);
  binary::write_u32le(p129, 516);
  for i in 129 { binary::write_u32le(p129, (i + 1) as u32); }
  t.assert_false(nested::receive_input(srv, tx, state, p129, -1));

  // malformed non-multiple-of-4 extra (6 bytes): rejected
  var p_bad: u8[>..] = [];
  binary::write_u32le(p_bad, parent::KEYBOARD_ENTER);
  binary::write_u32le(p_bad, 0);
  binary::write_u32le(p_bad, 0);
  binary::write_u32le(p_bad, 0);
  binary::write_u32le(p_bad, 6);
  for _ in 6 { p_bad.push(0); }
  t.assert_false(nested::receive_input(srv, tx, state, p_bad, -1));

  // mismatched packet length (extra claims 8, payload has 4): rejected
  var p_short: u8[>..] = [];
  binary::write_u32le(p_short, parent::KEYBOARD_ENTER);
  binary::write_u32le(p_short, 0);
  binary::write_u32le(p_short, 0);
  binary::write_u32le(p_short, 0);
  binary::write_u32le(p_short, 8);
  binary::write_u32le(p_short, 1);
  t.assert_false(nested::receive_input(srv, tx, state, p_short, -1));
}

// Verifies reentrant disconnect_client inside an Unmapped callback preserves outer scratch slice.
fn test_reentrant_disconnect_in_unmap(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  var b = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, a);
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);

  let _ = harness::map_toplevel(t, srv, rx, tx, state, a);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, a);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, a);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  t.assert_eq(5, state.toplevels.live);

  var total_unmaps: i32 = 0;
  var did_nested = false;

  fn inner_on_window(s: server::Server&, out_tx: slice_pool<u8>&, st: wayland::State&, ev: wayland::WindowEvent) {
    match ev {
      Unmapped _ => { total_unmaps += 1; },
      _ => {},
    }
  }

  fn on_window(s: server::Server&, out_tx: slice_pool<u8>&, st: wayland::State&, ev: wayland::WindowEvent) {
    match ev {
      Unmapped _ => {
        total_unmaps += 1;
        if !did_nested {
          did_nested = true;
          wayland::disconnect_client(s, rx, out_tx, st, b.slot, inner_on_window);
        }
      },
      _ => {},
    }
  }

  wayland::disconnect_client(srv, rx, tx, state, a.slot, on_window);
  t.assert_eq(5, total_unmaps);
  t.assert_eq(0, state.toplevels.live);
  t.assert_eq(0, state.unmapped_scratch.len);
}

// Verifies one-time enable_shm guard and UTF-8-boundary / NUL-free metadata truncation.
fn test_enable_shm_guard_and_utf8_metadata(t: goosetest::Test&) {
  var srv = server::Server {};
  var pixels1 = slice_pool<u8> {};
  var pixels2 = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels1));
  t.assert_false(wayland::enable_shm(srv, state, pixels2));

  // 31 ASCII 'a' + 2-byte UTF-8 'é' (0xC3 0xA9) truncated to 32 bytes must drop the split char
  var make: u8[33] = ['a'; 33];
  make[31] = 0xC3;
  make[32] = 0xA9;
  var model: u8[8] = ['o', 'k', 0, 'b', 'a', 'd', '!', '!'];
  state.set_output_metadata(make, model);
  t.assert_eq(31, state.output.make.len);
  t.assert_eq(2, state.output.model.len);

  var seat_name: u8[65] = ['s'; 65];
  seat_name[63] = 0xC3;
  seat_name[64] = 0xA9;
  state.enable_seat(seat_name);
  t.assert_eq(63, state.seat.name.len);
}
