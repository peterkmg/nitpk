// Output reports, registry lifecycle and byte-exact crossing order across delayed frames.
namespace output_test;

import slice_pool;

import goosetest;
import native.linux;
import src.backend.nested.adapter;
import src.backend.nested.output;
import src.io.span;
import src.platform.os;
import src.proto.wayland;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.default_nested;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Compare the complete event stream, including the absence of unexpected duplicates.
fn exchange(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  s: harness::Session&,
  expected: u8[>..]&,
) -> bool {
  let client .= srv.clients[s.slot];
  if s.req.len > 0 {
    guard io::append_bytes(rx, client.recv, s.req, server::RECV_BUF_CAP, server::RECV_BUF_CAP) else { return false; }
    s.req.clear();
    if wayland::drain_requests(srv, rx, tx, state, s.slot) { return false; }
  }

  let pending .= client.send;
  guard expected.len == pending.pending_bytes() else { return false; }
  if expected.len > 0 {
    guard expected[..] == tx.items[pending.off + pending.head..pending.off + pending.tail] else { return false; }
    pending.consume_span(expected.len);
  }
  expected.clear();
  return true;
}

// Stage the expected immutable metadata and current mode batch.
fn description(out: u8[>..]&, id: u32, version: u32, width: i32, height: i32, name: const u8[:] = "WL-1") {
  wl::send_output_geometry(out, id, 0, 0, 0, 0, 0, "Wayland", "Nested", 0);
  wl::send_output_mode(out, id, 1, width, height, 0);
  if version >= 2 {
    wl::send_output_scale(out, id, 1);
    if version >= 4 && name.len > 0 {
      wl::send_output_name(out, id, name);
      wl::send_output_description(out, id, "Wayland Nested");
    }
    wl::send_output_done(out, id);
  }
}

fn test_surface_preferences(t: goosetest::Test&) {
  for i in 6 {
    var srv = server::Server {};
    srv.allow_client_fds = true;
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = wayland::State {};
    state.pixels .= pixels;
    var s = harness::Session {};
    s.compositor_version = (i + 1) as u32;
    harness::open_session(t, srv, rx, tx, state, s);
    defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

    let ids = harness::map_toplevel(t, srv, rx, tx, state, s);
    let name = wayland::FIRST_OUTPUT;
    var events: u8[>..] = [];
    wayland::report_output(srv, tx, state, name, 8, 8);
    wl::send_registry_global(events, s.registry, name, "wl_output", wl::OUTPUT_VERSION);
    if i == 5 {
      wl::send_surface_preferred_buffer_scale(events, ids.wl_id, 1);
      wl::send_surface_preferred_buffer_transform(events, ids.wl_id, 0);
    }
    t.assert_true(srv.exchange(rx, tx, state, s, events));

    let outputs = [s.alloc_id(), s.alloc_id()];
    for id in outputs {
      wl_req::req_registry_bind(s.req, s.registry, name, "wl_output", 2, id);
      description(events, id, 2, 8, 8);
      wl::send_surface_enter(events, ids.wl_id, id);
    }
    t.assert_true(srv.exchange(rx, tx, state, s, events));

    wayland::report_output(srv, tx, state, name, 9, 8);
    wayland::report_output(srv, tx, state, name, 9, 8);
    for id in outputs { description(events, id, 2, 9, 8); }
    if i == 5 {
      wl::send_surface_preferred_buffer_scale(events, ids.wl_id, 1);
      wl::send_surface_preferred_buffer_transform(events, ids.wl_id, 0);
    }
    t.assert_true(srv.exchange(rx, tx, state, s, events));
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_output_membership(t: goosetest::Test&) {
  for i in 4 {
    let version = (i + 1) as u32;
    var srv = server::Server {};
    srv.allow_client_fds = true;
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = wayland::State {};
    state.pixels .= pixels;
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

    var events: u8[>..] = [];
    let name = wayland::FIRST_OUTPUT;
    wayland::report_output(srv, tx, state, name, 4, 3);
    wl::send_registry_global(events, s.registry, name, "wl_output", 4);
    t.assert_true(srv.exchange(rx, tx, state, s, events));

    let ids = harness::map_toplevel(t, srv, rx, tx, state, s);
    let surface = ids.wl_id;
    let buffer = s.released_buffers[0];
    let id = s.alloc_id();
    wl_req::req_registry_bind(s.req, s.registry, name, "wl_output", version, id);
    description(events, id, version, 4, 3);
    wl::send_surface_enter(events, surface, id);
    t.assert_true(srv.exchange(rx, tx, state, s, events));

    // right edge is exclusive, and a state-only commit cannot repeat the leave
    wl_req::req_surface_attach(s.req, surface, buffer, 4, 0);
    wl_req::req_surface_commit(s.req, surface);
    wl_req::req_surface_commit(s.req, surface);
    wl::send_surface_leave(events, surface, id);
    wl::send_buffer_release(events, buffer);
    t.assert_true(srv.exchange(rx, tx, state, s, events));

    wayland::report_output(srv, tx, state, name, 5, 3);
    wayland::report_output(srv, tx, state, name, 5, 3);
    description(events, id, version, 5, 3, "");
    wl::send_surface_enter(events, surface, id);
    t.assert_true(srv.exchange(rx, tx, state, s, events));

    wl_req::req_surface_attach(s.req, surface, 0, 0, 0);
    wl_req::req_surface_commit(s.req, surface);
    wl::send_surface_leave(events, surface, id);
    t.assert_true(srv.exchange(rx, tx, state, s, events));
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_output_generation_and_resource_retirement(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  let name = wayland::FIRST_OUTPUT;
  wayland::report_output(srv, tx, state, name, 8, 6);
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let ids = harness::map_toplevel(t, srv, rx, tx, state, s);
  var events: u8[>..] = [];
  let old = s.alloc_id();
  let removed = s.alloc_id();
  for id in [old, removed] {
    wl_req::req_registry_bind(s.req, s.registry, name, "wl_output", 4, id);
    description(events, id, 4, 8, 6);
    wl::send_surface_enter(events, ids.wl_id, id);
  }
  t.assert_true(srv.exchange(rx, tx, state, s, events));

  // release one binding, keep the other live through resize and removal
  wl_req::req_output_release(s.req, removed);
  wl::send_display_delete_id(events, wire::DISPLAY_ID, removed);
  t.assert_true(srv.exchange(rx, tx, state, s, events));
  wayland::report_output(srv, tx, state, name, 9, 6);
  description(events, old, 4, 9, 6, "");
  t.assert_true(srv.exchange(rx, tx, state, s, events));

  wayland::report_output(srv, tx, state, name, 0, 0);
  wl::send_surface_leave(events, ids.wl_id, old);
  wl::send_registry_global_remove(events, s.registry, name);
  t.assert_true(srv.exchange(rx, tx, state, s, events));

  wayland::report_output(srv, tx, state, name, 9, 7);
  wayland::report_output(srv, tx, state, name + 1, 0, 4);
  wayland::report_output(srv, tx, state, name + 1, 0x80000000, 4);
  wayland::report_output(srv, tx, state, name + 1, 12, 8);
  wayland::report_output(srv, tx, state, name, 0, 0);
  wayland::report_output(srv, tx, state, name, 1, 1);
  wl::send_registry_global(events, s.registry, name + 1, "wl_output", 4);
  wl_req::req_registry_bind(s.req, s.registry, name + 1, "wl_output", 4, removed);
  description(events, removed, 4, 12, 8, "WL-2");
  wl::send_surface_enter(events, ids.wl_id, removed);
  t.assert_true(srv.exchange(rx, tx, state, s, events));

  wayland::report_output(srv, tx, state, name + 1, 13, 9);
  description(events, removed, 4, 13, 9, "");
  wl_req::req_output_release(s.req, old);
  wl::send_display_delete_id(events, wire::DISPLAY_ID, old);
  t.assert_true(srv.exchange(rx, tx, state, s, events));

  // while tombstoned on s.registry, a late bind creates an inert output; after ack_global_remove it is rejected
  let inert = s.alloc_id();
  let fixes = s.alloc_id();
  wl_req::req_registry_bind(s.req, s.registry, name, "wl_output", 1, inert);
  wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_FIXES, wl::FIXES_INTERFACE, 2, fixes);
  wl_req::req_fixes_ack_global_remove(s.req, fixes, s.registry, name);
  t.assert_true(srv.exchange(rx, tx, state, s, events));
  t.assert_eq(0, state.removed_globals.live);

  wl_req::req_registry_bind(s.req, s.registry, name, "wl_output", 1, s.alloc_id());
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, s.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
}

fn test_resize_during_busy_frame(t: goosetest::Test&) {
  var srv = server::Server {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var pair: i32[2] = [-1; 2];
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, linux::SOCK_SEQPACKET, 0, pair[0]));
  defer platform::close_fd(pair[0]);
  defer platform::close_fd(pair[1]);

  var link = nested::Output { control: pair[0], target: nested::TargetState.Pending, .. };
  var redraw = false;
  t.assert_true(nested::send_extent(pair[1], wayland::FIRST_OUTPUT, 800, 600));
  t.assert_true(nested::send_extent(pair[1], wayland::FIRST_OUTPUT, 700, 500));
  t.assert_true(platform::socket_write(pair[1], [1 as u8]));
  t.assert_true(nested::receive_parent(srv, tx, state, link, redraw));
  t.assert_eq(800, state.output.width);
  t.assert_true(nested::receive_parent(srv, tx, state, link, redraw));
  t.assert_eq(700, state.output.width);
  t.assert_eq(500, state.output.height);
  t.assert_eq(nested::TargetState.Pending, link.target);
  t.assert_true(redraw);
  t.assert_true(nested::receive_parent(srv, tx, state, link, redraw));
  t.assert_eq(nested::TargetState.Arrived, link.target);
  t.assert_true(nested::send_extent(pair[1], wayland::FIRST_OUTPUT, 0, 0));
  t.assert_true(nested::receive_parent(srv, tx, state, link, redraw));
  t.assert_eq(0, state.output.width);
  t.assert_eq(nested::TargetState.Arrived, link.target);
  t.assert_false(redraw);
}

fn test_output_membership_for_both_clients(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 800, 600);

  var first = harness::Session {};
  var second = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, first);
  defer wayland::disconnect_client(srv, rx, tx, state, first.slot);
  harness::open_session(t, srv, rx, tx, state, second);
  defer wayland::disconnect_client(srv, rx, tx, state, second.slot);

  let a = harness::map_toplevel(t, srv, rx, tx, state, first);
  let b = harness::map_toplevel(t, srv, rx, tx, state, second);
  let one = first.alloc_id();
  let two = second.alloc_id();
  var events: u8[>..] = [];
  wl_req::req_registry_bind(first.req, first.registry, wayland::FIRST_OUTPUT, "wl_output", 1, one);
  description(events, one, 1, 800, 600);
  wl::send_surface_enter(events, a.wl_id, one);
  t.assert_true(srv.exchange(rx, tx, state, first, events));

  wl_req::req_registry_bind(second.req, second.registry, wayland::FIRST_OUTPUT, "wl_output", 2, two);
  description(events, two, 2, 800, 600);
  wl::send_surface_enter(events, b.wl_id, two);
  t.assert_true(srv.exchange(rx, tx, state, second, events));

  let focused = state.desktop.focus;
  t.assert_true(wayland::move_window(srv, tx, state, focused, 800, 0));
  wl::send_surface_leave(events, b.wl_id, two);
  t.assert_true(srv.exchange(rx, tx, state, second, events));
  t.assert_true(wayland::move_window(srv, tx, state, focused, 0, 0));
  wl::send_surface_enter(events, b.wl_id, two);
  t.assert_true(srv.exchange(rx, tx, state, second, events));

  xdg_req::req_toplevel_destroy(first.req, a.role_id);
  wl::send_surface_leave(events, a.wl_id, one);
  wl::send_display_delete_id(events, wire::DISPLAY_ID, a.role_id);
  t.assert_true(srv.exchange(rx, tx, state, first, events));
  t.assert_true(srv.exchange(rx, tx, state, second, events));

  wayland::disconnect_client(srv, rx, tx, state, second.slot);
  t.assert_false(state.desktop.stack.first.is_set());
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 0, 0);
  wl::send_registry_global_remove(events, first.registry, wayland::FIRST_OUTPUT);
  t.assert_true(srv.exchange(rx, tx, state, first, events));
}
