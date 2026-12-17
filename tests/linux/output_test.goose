// Output reports, registry lifecycle and byte-exact crossing order across delayed frames.
namespace output_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.io.span;
import src.proto.wayland;
import src.render.backends.nested.adapter;
import src.render.backends.nested.output;
import src.wire.objects;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Compare the complete event stream, including the absence of unexpected duplicates.
fn exchange(
  srv: wire::Server&, rx: slice_pool<u8>&, tx: slice_pool<u8>&, state: core::State&, s: harness::Session&,
  expected: u8[>..]&,
) -> bool {
  let client .= srv.clients[s.slot];
  if s.req.len > 0 {
    guard io::append_bytes(rx, client.recv, s.req, wire::RECV_BUF_CAP, wire::RECV_BUF_CAP) else { return false; }
    s.req.clear();
    if core::drain_requests(srv, rx, tx, state, s.slot) { return false; }
  }

  let pending .= client.send;
  guard expected.len == io::pending_bytes(pending) else { return false; }
  if expected.len > 0 {
    guard expected[..] == tx.items[pending.off + pending.head..pending.off + pending.tail] else { return false; }
    io::consume_span(pending, expected.len);
  }
  expected.clear();
  return true;
}

// Stage the expected immutable metadata and current mode batch.
fn description(out: u8[>..]&, id: u32, version: u32, width: i32, height: i32) {
  wl::send_output_geometry(out, id, 0, 0, 0, 0, 0, "Wayland", "Nested", 0);
  wl::send_output_mode(out, id, 1, width, height, 0);
  if version >= 2 {
    wl::send_output_scale(out, id, 1);
    wl::send_output_done(out, id);
  }
}

fn test_output_membership(t: goosetest::Test&) {
  for i in 2 {
    let version = (i + 1) as u32;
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

    var events: u8[>..] = [];
    let name = core::FIRST_OUTPUT;
    core::report_output(srv, tx, state, name, 4, 3);
    wl::send_registry_global(events, s.registry, name, "wl_output", 2);
    t.assert_true(exchange(srv, rx, tx, state, s, events));

    let ids = harness::map_toplevel(t, srv, rx, tx, state, s);
    let surface = ids.wl_id;
    let buffer = s.released_buffers[0];
    let id = harness::alloc_id(s);
    wl_req::req_registry_bind(s.req, s.registry, name, "wl_output", version, id);
    description(events, id, version, 4, 3);
    wl::send_surface_enter(events, surface, id);
    t.assert_true(exchange(srv, rx, tx, state, s, events));

    // right edge is exclusive, and a state-only commit cannot repeat the leave
    wl_req::req_surface_attach(s.req, surface, buffer, 4, 0);
    wl_req::req_surface_commit(s.req, surface);
    wl_req::req_surface_commit(s.req, surface);
    wl::send_surface_leave(events, surface, id);
    wl::send_buffer_release(events, buffer);
    t.assert_true(exchange(srv, rx, tx, state, s, events));

    core::report_output(srv, tx, state, name, 5, 3);
    core::report_output(srv, tx, state, name, 5, 3);
    description(events, id, version, 5, 3);
    wl::send_surface_enter(events, surface, id);
    t.assert_true(exchange(srv, rx, tx, state, s, events));

    wl_req::req_surface_attach(s.req, surface, 0, 0, 0);
    wl_req::req_surface_commit(s.req, surface);
    wl::send_surface_leave(events, surface, id);
    t.assert_true(exchange(srv, rx, tx, state, s, events));
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_output_generation_and_resource_retirement(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  let name = core::FIRST_OUTPUT;
  core::report_output(srv, tx, state, name, 8, 6);
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let ids = harness::map_toplevel(t, srv, rx, tx, state, s);
  var events: u8[>..] = [];
  let old = harness::alloc_id(s);
  let removed = harness::alloc_id(s);
  for id in[old, removed] {
    wl_req::req_registry_bind(s.req, s.registry, name, "wl_output", 2, id);
    description(events, id, 2, 8, 6);
    wl::send_surface_enter(events, ids.wl_id, id);
  }
  t.assert_true(exchange(srv, rx, tx, state, s, events));

  // v1/v2 have no release request. Retire a server resource directly and reuse its ID.
  wire::destroy_object(srv, tx, s.slot, removed, true);
  wl::send_display_delete_id(events, wire::DISPLAY_ID, removed);
  core::report_output(srv, tx, state, name, 0, 0);
  wl::send_surface_leave(events, ids.wl_id, old);
  wl::send_registry_global_remove(events, s.registry, name);
  t.assert_true(exchange(srv, rx, tx, state, s, events));

  core::report_output(srv, tx, state, name, 9, 7);
  core::report_output(srv, tx, state, name + 1, 0, 4);
  core::report_output(srv, tx, state, name + 1, 0x80000000, 4);
  core::report_output(srv, tx, state, name + 1, 12, 8);
  core::report_output(srv, tx, state, name, 0, 0);
  core::report_output(srv, tx, state, name, 1, 1);
  wl::send_registry_global(events, s.registry, name + 1, "wl_output", 2);
  wl_req::req_registry_bind(s.req, s.registry, name + 1, "wl_output", 1, removed);
  description(events, removed, 1, 12, 8);
  wl::send_surface_enter(events, ids.wl_id, removed);
  t.assert_true(exchange(srv, rx, tx, state, s, events));

  core::report_output(srv, tx, state, name + 1, 13, 9);
  description(events, removed, 1, 13, 9);
  t.assert_true(exchange(srv, rx, tx, state, s, events));

  // while tombstoned on s.registry, a late bind creates an inert output; after ack_global_remove it is rejected
  let inert = harness::alloc_id(s);
  let fixes = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, name, "wl_output", 1, inert);
  wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_FIXES, wl::FIXES_INTERFACE, 2, fixes);
  wl_req::req_fixes_ack_global_remove(s.req, fixes, s.registry, name);
  t.assert_true(exchange(srv, rx, tx, state, s, events));
  t.assert_eq(0, state.live_removed_globals);

  wl_req::req_registry_bind(s.req, s.registry, name, "wl_output", 1, harness::alloc_id(s));
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, s.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
}

fn test_resize_during_busy_frame(t: goosetest::Test&) {
  var srv = wire::Server {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var pair: i32[2] = [-1; 2];
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, linux::SOCK_SEQPACKET, 0, pair[0]));
  defer linux::close_fd(pair[0]);
  defer linux::close_fd(pair[1]);

  var link = nested::Output {
    control: pair[0]
  };
  link.pending = true;
  var out = render::Renderer {};
  t.assert_true(nested::send_extent(pair[1], core::FIRST_OUTPUT, 800, 600));
  t.assert_true(nested::send_extent(pair[1], core::FIRST_OUTPUT, 700, 500));
  t.assert_true(linux::socket_write(pair[1], [1 as u8]));
  t.assert_true(nested::receive_parent(srv, tx, state, link, out));
  t.assert_eq(800, state.output.width);
  t.assert_true(nested::receive_parent(srv, tx, state, link, out));
  t.assert_eq(700, state.output.width);
  t.assert_eq(500, state.output.height);
  t.assert_false(link.ready);
  t.assert_true(out.redraw);
  t.assert_true(nested::receive_parent(srv, tx, state, link, out));
  t.assert_true(link.ready);
  t.assert_true(link.pending);
  t.assert_true(nested::send_extent(pair[1], core::FIRST_OUTPUT, 0, 0));
  t.assert_true(nested::receive_parent(srv, tx, state, link, out));
  t.assert_eq(0, state.output.width);
  t.assert_true(link.ready);
  t.assert_false(out.redraw);
  t.assert_true(link.ready);
}

fn test_output_membership_for_both_clients(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  core::report_output(srv, tx, state, core::FIRST_OUTPUT, 800, 600);

  var first = harness::Session {};
  var second = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, first);
  defer core::disconnect_client(srv, rx, tx, state, first.slot);
  harness::open_session(t, srv, rx, tx, state, second);
  defer core::disconnect_client(srv, rx, tx, state, second.slot);

  let a = harness::map_toplevel(t, srv, rx, tx, state, first);
  let b = harness::map_toplevel(t, srv, rx, tx, state, second);
  let one = harness::alloc_id(first);
  let two = harness::alloc_id(second);
  var events: u8[>..] = [];
  wl_req::req_registry_bind(first.req, first.registry, core::FIRST_OUTPUT, "wl_output", 1, one);
  description(events, one, 1, 800, 600);
  wl::send_surface_enter(events, a.wl_id, one);
  t.assert_true(exchange(srv, rx, tx, state, first, events));

  wl_req::req_registry_bind(second.req, second.registry, core::FIRST_OUTPUT, "wl_output", 2, two);
  description(events, two, 2, 800, 600);
  wl::send_surface_enter(events, b.wl_id, two);
  t.assert_true(exchange(srv, rx, tx, state, second, events));

  var move = core::Command {
    target: state.desktop.focus,
    revision: state.desktop.revision,
    action: core::Action.Move,
    x: 800,
    ..
  };
  t.assert_true(core::apply_command(srv, tx, state, move));
  wl::send_surface_leave(events, b.wl_id, two);
  t.assert_true(exchange(srv, rx, tx, state, second, events));
  move.x = 0;
  move.revision = state.desktop.revision;
  t.assert_true(core::apply_command(srv, tx, state, move));
  wl::send_surface_enter(events, b.wl_id, two);
  t.assert_true(exchange(srv, rx, tx, state, second, events));

  xdg_req::req_toplevel_destroy(first.req, a.role_id);
  wl::send_surface_leave(events, a.wl_id, one);
  wl::send_display_delete_id(events, wire::DISPLAY_ID, a.role_id);
  t.assert_true(exchange(srv, rx, tx, state, first, events));
  t.assert_true(exchange(srv, rx, tx, state, second, events));

  core::disconnect_client(srv, rx, tx, state, second.slot);
  t.assert_false(core::is_set(state.desktop.bottom));
  core::report_output(srv, tx, state, core::FIRST_OUTPUT, 0, 0);
  wl::send_registry_global_remove(events, first.registry, core::FIRST_OUTPUT);
  t.assert_true(exchange(srv, rx, tx, state, first, events));
}
