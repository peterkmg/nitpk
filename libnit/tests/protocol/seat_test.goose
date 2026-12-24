// Two independent client namespaces reuse the same IDs and exercise real wire requests.
namespace seat_test;

import slice_pool;

import goosetest;
import native.linux;
import native.xkbcommon.xkbcommon;
import src.io.span;
import src.platform.os;
import src.proto.wayland;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

struct Binding {
  seat: u32,
  ptr: u32,
  kb: u32,
}

fn request(srv: server::Server&, tx: slice_pool<u8>&, state: wayland::State&, s: harness::Session&) {
  var offset: i64 = 0;
  while offset < s.req.len {
    match wire::peek_msg(s.req[offset..]) {
      Complete frame => {
        let end = offset + frame.header.size;
        wayland::dispatch_request(srv, tx, state, s.slot, frame.header, s.req[offset + 8..end]);
        offset = end;
      },
      _ => { break; },
    }
  }
  s.req.clear();
}

fn expect(t: goosetest::Test&, tx: slice_pool<u8>&, client: server::Client&, id: u32, op: u16) {
  let span .= client.send;
  let bytes = tx.items[span.off + span.head..span.off + span.tail];
  match wire::peek_msg(bytes) {
    Complete frame => {
      t.assert_eq(id, frame.header.object_id);
      t.assert_eq(op, frame.header.opcode);
      span.consume_span(frame.header.size);
    },
    _ => { t.assert_true(false) },
  }
}

fn bind_devices(
  t: goosetest::Test&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  s: harness::Session&,
  version: u32
) -> Binding {
  let seat = s.alloc_id();
  let ptr = s.alloc_id();
  let kb = s.alloc_id();
  wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_SEAT, wl::SEAT_INTERFACE, version, seat);
  wl_req::req_seat_get_pointer(s.req, seat, ptr);
  wl_req::req_seat_get_keyboard(s.req, seat, kb);
  srv.request(tx, state, s);
  let client .= srv.clients[s.slot];
  if version >= 2 { expect(t, tx, client, seat, wl::SEAT_EVT_NAME); }
  expect(t, tx, client, seat, wl::SEAT_EVT_CAPABILITIES);
  expect(t, tx, client, kb, wl::KEYBOARD_EVT_KEYMAP);
  if version >= 4 { expect(t, tx, client, kb, wl::KEYBOARD_EVT_REPEAT_INFO); }
  let fd, ok = client.send_fds.pop_fd();
  t.assert_true(ok);
  defer platform::close_fd(fd);
  t.assert_true(fd != state.seat.map_fd);
  t.assert_true((linux::get_fd_seals(fd) & linux::F_SEAL_WRITE) != 0);
  var prefix = default<u8[10]>();
  t.assert_eq(10, platform::pread_once(fd, prefix, 0));
  t.assert_true(prefix == "xkb_keymap");
  return Binding { seat: seat, ptr: ptr, kb: kb };
}

fn setup(t: goosetest::Test&, srv: server::Server&, tx: slice_pool<u8>&, state: wayland::State&) {
  var map: u8[>..] = [];
  map.append("xkb_keymap { xkb_keycodes { minimum = 8; maximum = 255; <TAB> = 23; };");
  map.append(" xkb_types {}; xkb_compatibility {}; xkb_symbols { key <TAB> { [ Tab ] }; }; };\0");
  let fd = os_fd::make_memfd(t, map.len);
  defer platform::close_fd(fd);
  t.assert_true(platform::pwrite_all(fd, map, 0));
  t.assert_true(state.seat.install_keymap(fd, map.len as u32));
  t.assert_false(state.seat.install_keymap(fd, map.len as u32 + 1));
  state.seat.enabled = true;
  wayland::set_capabilities(srv, tx, state, 3);
  srv.allow_client_fds = true;
}

fn test_seat_versions_and_removal(t: goosetest::Test&) {
  let before = os_fd::probe_lowest_fd(t);
  for n in 5 {
    var srv = server::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var state = wayland::State {};
    defer state.seat.close_keyboard();
    setup(t, srv, tx, state);
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    let version = n as u32 + 1;
    let ids = bind_devices(t, srv, tx, state, s, version);
    let fd = state.seat.map_fd;
    wayland::set_capabilities(srv, tx, state, 0);
    t.assert_eq(-1, linux::get_fd_flags(fd));
    expect(t, tx, srv.clients[s.slot], ids.seat, wl::SEAT_EVT_CAPABILITIES);
    if version >= 3 {
      wl_req::req_pointer_release(s.req, ids.ptr);
      wl_req::req_keyboard_release(s.req, ids.kb);
    }
    if version == 5 { wl_req::req_seat_release(s.req, ids.seat); }
    srv.request(tx, state, s);
    t.assert_false(srv.clients[s.slot].closing);
    if version >= 3 {
      expect(t, tx, srv.clients[s.slot], 1, wl::DISPLAY_EVT_DELETE_ID);
      expect(t, tx, srv.clients[s.slot], 1, wl::DISPLAY_EVT_DELETE_ID);
    }
    if version == 5 { expect(t, tx, srv.clients[s.slot], 1, wl::DISPLAY_EVT_DELETE_ID); }
    t.assert_eq(0, srv.clients[s.slot].send.pending_bytes());
    harness::close_session(t, srv, rx, tx, state, s);
  }
  t.assert_eq(before, os_fd::probe_lowest_fd(t));
}

fn test_click_cycle_and_grab(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  defer state.seat.close_keyboard();
  defer live::teardown_server(srv, rx, tx, state);
  setup(t, srv, tx, state);
  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, a);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let lower = state.desktop.stack.first;
  let upper = state.desktop.stack.last;
  t.assert_true(wayland::move_window(srv, tx, state, state.desktop.focus, 1, 0));
  let ids = bind_devices(t, srv, tx, state, a, 5);
  let other = bind_devices(t, srv, tx, state, b, 5);
  state.seat.active = true;
  wayland::sync_focus(srv, tx, state);
  wayland::pointer_motion(srv, tx, state, wayland::Motion { x: 128, y: 0, time: 1, enter: true });
  expect(t, tx, srv.clients[b.slot], other.kb, wl::KEYBOARD_EVT_ENTER);
  expect(t, tx, srv.clients[b.slot], other.kb, wl::KEYBOARD_EVT_MODIFIERS);
  expect(t, tx, srv.clients[a.slot], ids.ptr, wl::POINTER_EVT_ENTER);
  expect(t, tx, srv.clients[a.slot], ids.ptr, wl::POINTER_EVT_FRAME);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(lower.same_handle(state.desktop.stack.last));
  t.assert_true(lower.same_handle(state.seat.keyboard.surface));
  expect(t, tx, srv.clients[b.slot], other.kb, wl::KEYBOARD_EVT_LEAVE);
  expect(t, tx, srv.clients[a.slot], ids.kb, wl::KEYBOARD_EVT_ENTER);
  expect(t, tx, srv.clients[a.slot], ids.kb, wl::KEYBOARD_EVT_MODIFIERS);
  expect(t, tx, srv.clients[a.slot], ids.ptr, wl::POINTER_EVT_BUTTON);
  expect(t, tx, srv.clients[a.slot], ids.ptr, wl::POINTER_EVT_FRAME);

  wayland::pointer_motion(srv, tx, state, wayland::Motion { x: 640, y: 0, time: 3, enter: false });
  t.assert_true(lower.same_handle(state.seat.pointer.surface));
  wayland::pointer_button(srv, tx, state, 4, 272, 0);
  t.assert_eq(0, state.seat.grab_serial);
  t.assert_true(upper.same_handle(state.seat.pointer.surface));
  expect(t, tx, srv.clients[a.slot], ids.ptr, wl::POINTER_EVT_MOTION);
  expect(t, tx, srv.clients[a.slot], ids.ptr, wl::POINTER_EVT_FRAME);
  expect(t, tx, srv.clients[a.slot], ids.ptr, wl::POINTER_EVT_BUTTON);
  expect(t, tx, srv.clients[a.slot], ids.ptr, wl::POINTER_EVT_FRAME);
  expect(t, tx, srv.clients[a.slot], ids.ptr, wl::POINTER_EVT_LEAVE);
  expect(t, tx, srv.clients[a.slot], ids.ptr, wl::POINTER_EVT_FRAME);
  expect(t, tx, srv.clients[b.slot], other.ptr, wl::POINTER_EVT_ENTER);
  expect(t, tx, srv.clients[b.slot], other.ptr, wl::POINTER_EVT_FRAME);
  check_cycle(t, srv, tx, state, ids, other);
}

fn check_cycle(
  t: goosetest::Test&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  ids: Binding,
  other: Binding,
) {
  let lower = state.desktop.stack.last;
  let upper = state.desktop.stack.first;
  let first = state.seat.keyboard.client.slot;
  let second = state.seat.pointer.client.slot;
  state.seat.apply_modifiers(xkb::Modifiers { depressed: 64 });

  // Simulate compositor shortcut interception: press is consumed without delivery, so its release is suppressed too.
  t.assert_true(state.seat_begin_key(1));
  t.assert_eq(xkb::TAB, state.seat_keysym(15));
  t.assert_true(state.seat_mod_active(xkb::LOGO));
  let upper_surf = state.surfaces.live_slot(upper);
  t.assert_true(upper_surf != null);
  if upper_surf {
    t.assert_true(wayland::set_focus(srv, tx, state, upper_surf.window.toplevel));
  }
  wayland::keyboard_key(srv, tx, state, 6, 15, 0);
  t.assert_true(upper.same_handle(state.seat.keyboard.surface));
  t.assert_true(lower.same_handle(state.desktop.stack.last));
  expect(t, tx, srv.clients[first], ids.kb, wl::KEYBOARD_EVT_LEAVE);
  expect(t, tx, srv.clients[second], other.kb, wl::KEYBOARD_EVT_ENTER);
  expect(t, tx, srv.clients[second], other.kb, wl::KEYBOARD_EVT_MODIFIERS);
  t.assert_eq(0, srv.clients[second].send.pending_bytes());
}

fn test_cancel_focus_and_ignore_stale_serial(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  defer state.seat.close_keyboard();
  defer live::teardown_server(srv, rx, tx, state);
  setup(t, srv, tx, state);
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, s);
  let ids = bind_devices(t, srv, tx, state, s, 5);
  state.seat.active = true;
  wayland::sync_focus(srv, tx, state);
  let enter = wayland::Motion { x: 0, y: 0, time: 1, enter: true };
  wayland::pointer_motion(srv, tx, state, enter);
  let serial = state.seat.pointer.serial;
  let cursor = s.alloc_id();
  wl_req::req_compositor_create_surface(s.req, s.compositor, cursor);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  wl_req::req_pointer_set_cursor(s.req, ids.ptr, state.seat.grab_serial, cursor, 0, 0);
  srv.request(tx, state, s);
  t.assert_false(state.seat.cursor.is_set());
  wl_req::req_pointer_set_cursor(s.req, ids.ptr, serial, cursor, 0, 0);
  srv.request(tx, state, s);
  t.assert_true(state.seat.cursor.is_set());
  wayland::keyboard_key(srv, tx, state, 3, 30, 1);
  wayland::keyboard_leave(srv, tx, state);
  t.assert_eq(0, state.seat.keys.len);
  t.assert_eq(0, state.seat.buttons.len);
  t.assert_eq(0, state.seat.grab_serial);
  t.assert_false(state.seat.keyboard.surface.is_set());
  wayland::pointer_motion(srv, tx, state, enter);
  wl_req::req_pointer_set_cursor(s.req, ids.ptr, serial, cursor, 0, 0);
  srv.request(tx, state, s);
  t.assert_false(state.seat.cursor.is_set());
  wayland::pointer_button(srv, tx, state, 4, 272, 1);
  wayland::set_capabilities(srv, tx, state, 2);
  t.assert_eq(0, state.seat.buttons.len);
  t.assert_false(state.seat.pointer.surface.is_set());
  wayland::set_capabilities(srv, tx, state, 3);
  let pending = srv.clients[s.slot].send.pending_bytes();
  wayland::pointer_motion(srv, tx, state, enter);
  wayland::pointer_button(srv, tx, state, 5, 272, 0);
  t.assert_eq(pending, srv.clients[s.slot].send.pending_bytes());
}

fn test_destroy_grab_target_and_stall_peer(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  defer state.seat.close_keyboard();
  defer live::teardown_server(srv, rx, tx, state);
  setup(t, srv, tx, state);
  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, a);
  let surface = harness::map_toplevel(t, srv, rx, tx, state, b);
  let ids = bind_devices(t, srv, tx, state, a, 5);
  let other = bind_devices(t, srv, tx, state, b, 5);
  state.seat.active = true;
  wayland::sync_focus(srv, tx, state);
  wayland::pointer_motion(srv, tx, state, wayland::Motion { x: 0, y: 0, time: 1, enter: true });
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  let old = state.seat.pointer.serial;
  xdg_req::req_toplevel_destroy(b.req, surface.role_id);
  xdg_req::req_surface_destroy(b.req, surface.xdg_id);
  wl_req::req_surface_destroy(b.req, surface.wl_id);
  srv.request(tx, state, b);
  t.assert_false(srv.clients[b.slot].closing);
  t.assert_eq(0, state.seat.grab_serial);
  t.assert_eq(a.slot, state.seat.pointer.client.slot);
  t.assert_eq(a.slot, state.seat.keyboard.client.slot);
  let pending = srv.clients[a.slot].send.pending_bytes();
  wayland::pointer_button(srv, tx, state, 3, 272, 0);
  t.assert_eq(pending, srv.clients[a.slot].send.pending_bytes());
  wl_req::req_pointer_set_cursor(b.req, other.ptr, state.seat.pointer.serial, 999, 0, 0);
  srv.request(tx, state, b);
  wl_req::req_pointer_set_cursor(a.req, ids.ptr, old, 999, 0, 0);
  srv.request(tx, state, a);
  t.assert_false(srv.clients[a.slot].closing);
  t.assert_false(srv.clients[b.slot].closing);

  // leave the focused client's events undrained until it exceeds its bounded queue
  for i in 3000 {
    wayland::pointer_motion(srv, tx, state, wayland::Motion { x: 1, y: 1, time: i as u32, enter: false });
    if srv.clients[a.slot].closing { break; }
  }
  t.assert_true(srv.clients[a.slot].closing);
  let cb = b.alloc_id();
  wl_req::req_display_sync(b.req, 1, cb);
  let before = srv.clients[b.slot].send.pending_bytes();
  srv.request(tx, state, b);
  t.assert_true(srv.clients[b.slot].send.pending_bytes() > before);
  t.assert_false(srv.clients[b.slot].closing);
}

fn test_axis_frame_and_keyboard_version_gates(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  defer state.seat.close_keyboard();
  defer live::teardown_server(srv, rx, tx, state);
  setup(t, srv, tx, state);
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, s);
  let old = bind_devices(t, srv, tx, state, s, 1);
  let current = bind_devices(t, srv, tx, state, s, 5);
  wayland::pointer_motion(srv, tx, state, wayland::Motion { x: 0, y: 0, time: 1, enter: true });
  let client .= srv.clients[s.slot];
  expect(t, tx, client, old.ptr, wl::POINTER_EVT_ENTER);
  expect(t, tx, client, current.ptr, wl::POINTER_EVT_ENTER);
  expect(t, tx, client, current.ptr, wl::POINTER_EVT_FRAME);

  wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Motion { time: 2 });
  expect(t, tx, client, old.ptr, wl::POINTER_EVT_MOTION);
  expect(t, tx, client, current.ptr, wl::POINTER_EVT_MOTION);
  expect(t, tx, client, current.ptr, wl::POINTER_EVT_FRAME);

  wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Source { source: 0 });
  wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Discrete { axis: 0, steps: -1 });
  wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Axis { time: 2, axis: 0, value: -256 });
  wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Stop { time: 3, axis: 0 });
  wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Frame);
  expect(t, tx, client, current.ptr, wl::POINTER_EVT_AXIS_SOURCE);
  expect(t, tx, client, current.ptr, wl::POINTER_EVT_AXIS_DISCRETE);
  expect(t, tx, client, old.ptr, wl::POINTER_EVT_AXIS);
  expect(t, tx, client, current.ptr, wl::POINTER_EVT_AXIS);
  expect(t, tx, client, current.ptr, wl::POINTER_EVT_AXIS_STOP);
  expect(t, tx, client, current.ptr, wl::POINTER_EVT_FRAME);
  state.seat.active = true;
  wayland::sync_focus(srv, tx, state);
  expect(t, tx, client, old.kb, wl::KEYBOARD_EVT_ENTER);
  expect(t, tx, client, old.kb, wl::KEYBOARD_EVT_MODIFIERS);
  expect(t, tx, client, current.kb, wl::KEYBOARD_EVT_ENTER);
  expect(t, tx, client, current.kb, wl::KEYBOARD_EVT_MODIFIERS);
  wayland::keyboard_key(srv, tx, state, 4, 30, 1);
  wayland::keyboard_key(srv, tx, state, 5, 30, 0);
  for _ in 2 {
    expect(t, tx, client, old.kb, wl::KEYBOARD_EVT_KEY);
    expect(t, tx, client, current.kb, wl::KEYBOARD_EVT_KEY);
  }
  t.assert_eq(0, client.send.pending_bytes());
}

fn test_focused_device_order_and_reuse(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  defer state.seat.close_keyboard();
  defer live::teardown_server(srv, rx, tx, state);
  setup(t, srv, tx, state);
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, s);
  let gap = s.alloc_id();
  t.assert_true(srv.bind_object(tx, s.slot, gap, server::Object.Callback, 1));
  let first = bind_devices(t, srv, tx, state, s, 5);
  let client .= srv.clients[s.slot];
  wayland::pointer_motion(srv, tx, state, wayland::Motion { x: 0, y: 0, time: 1, enter: true });
  expect(t, tx, client, first.ptr, wl::POINTER_EVT_ENTER);
  expect(t, tx, client, first.ptr, wl::POINTER_EVT_FRAME);

  let second = s.alloc_id();
  wl_req::req_seat_get_pointer(s.req, first.seat, second);
  srv.request(tx, state, s);
  expect(t, tx, client, second, wl::POINTER_EVT_ENTER);
  expect(t, tx, client, second, wl::POINTER_EVT_FRAME);
  wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Frame);
  expect(t, tx, client, first.ptr, wl::POINTER_EVT_FRAME);
  expect(t, tx, client, second, wl::POINTER_EVT_FRAME);

  // destroying an unrelated object swaps the last pointer ahead of the first
  srv.destroy_object(tx, s.slot, gap, false);
  wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Frame);
  expect(t, tx, client, second, wl::POINTER_EVT_FRAME);
  expect(t, tx, client, first.ptr, wl::POINTER_EVT_FRAME);

  wl_req::req_pointer_release(s.req, second);
  srv.request(tx, state, s);
  expect(t, tx, client, 1, wl::DISPLAY_EVT_DELETE_ID);
  t.assert_true(srv.bind_object(tx, s.slot, second, server::Object.Callback, 1));
  wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Frame);
  expect(t, tx, client, first.ptr, wl::POINTER_EVT_FRAME);
  t.assert_eq(0, client.send.pending_bytes());

  // hotplug changes the generation even when the client's bindings stay unchanged
  wayland::set_capabilities(srv, tx, state, wl::SEAT_CAPABILITY_KEYBOARD);
  expect(t, tx, client, first.ptr, wl::POINTER_EVT_LEAVE);
  expect(t, tx, client, first.ptr, wl::POINTER_EVT_FRAME);
  expect(t, tx, client, first.seat, wl::SEAT_EVT_CAPABILITIES);
  wayland::set_capabilities(srv, tx, state, wl::SEAT_CAPABILITY_POINTER | wl::SEAT_CAPABILITY_KEYBOARD);
  expect(t, tx, client, first.seat, wl::SEAT_EVT_CAPABILITIES);
  wayland::pointer_motion(srv, tx, state, wayland::Motion { x: 0, y: 0, time: 2, enter: true });
  t.assert_true(state.seat.pointer.surface.is_set());
  t.assert_eq(0, client.send.pending_bytes());
}
