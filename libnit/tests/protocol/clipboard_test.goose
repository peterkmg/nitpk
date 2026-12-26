// Exercise clipboard grants, server-owned offers and descriptor handoff on two wire connections.
namespace clipboard_test;

import slice_pool;

import goosetest;
import native.linux;
import src.platform.os;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import src.wire.codec;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;

fn enable_clipboard(srv: server::Server&, state: wayland::State&) {
  srv.allow_client_fds = true;
  state.enable_seat("test");
  state.seat.active = true;
  state.seat.clipboard.enabled = true;
}

fn bind_device(s: harness::Session&, version: u32) {
  s.data_manager = s.queue_manager_bind(version);
  let seat = s.queue_seat_bind(1);
  s.data_device = s.alloc_id();
  s.track(s.data_device, harness::TrackKind.DataDevice);
  wl_req::req_data_device_manager_get_data_device(s.req, s.data_manager, s.data_device, seat);
}

fn focus_peer(srv: server::Server&, tx: slice_pool<u8>&, state: wayland::State&, index: i64) -> bool {
  let top = state.surfaces.items[index].window.toplevel;
  return wayland::set_focus(srv, tx, state, top);
}

fn select_text(s: harness::Session&, serial: u32) -> u32 {
  let source = s.alloc_id();
  s.track(source, harness::TrackKind.DataSource);
  wl_req::req_data_device_manager_create_data_source(s.req, s.data_manager, source);
  wl_req::req_data_source_offer(s.req, source, "text/plain");
  wl_req::req_data_source_offer(s.req, source, "text/plain;charset=utf-8");
  wl_req::req_data_source_offer(s.req, source, "text/plain");
  wl_req::req_data_device_set_selection(s.req, s.data_device, source, serial);
  return source;
}

fn queue_transfer<C>(srv: server::Server&, t: C&, s: harness::Session&, id: u32, mime: const u8[:]) -> i32 {
  let reader, writer = os_fd::make_pipe(t);
  t.assert_true(wl_req::req_data_offer_receive(s.req, srv.clients[s.slot].recv_fds, id, mime, writer));
  return reader;
}

fn test_clipboard_focus_and_offer_lifetime(t: goosetest::Test&) {
  let before = os_fd::probe_lowest_fd(t);
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var pixels = slice_pool<u8> {};
  state.pixels .= pixels;
  var a = harness::Session {};
  var b = harness::Session {};
  enable_clipboard(srv, state);
  harness::open_session(t, srv, rx, tx, state, a);
  a.bind_device(1);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  b.bind_device(2);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);

  state.seat.clipboard.record_serial(71);
  let denied = a.select_text(71);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_eq(denied, a.cancelled_sources[0]);

  let source = b.select_text(71);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  let original = b.selection;
  t.assert_eq(wire::MAX_CLIENT_ID + 1, original);
  t.assert_eq(2, b.offered_formats);

  let stale = b.select_text(71);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(stale, b.cancelled_sources[0]);
  t.assert_eq(original, b.selection);

  state.seat.clipboard.record_serial(72);
  t.assert_true(focus_peer(srv, tx, state, 0));
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_eq(original, a.selection);
  let old_focus = a.select_text(72);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_eq(old_focus, a.cancelled_sources[1]);

  let unfocused = queue_transfer(srv, t, b, original, "text/plain");
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_true(os_fd::is_pipe_eof(unfocused));
  platform::close_fd(unfocused);
  let invalid = queue_transfer(srv, t, a, original, "image/png");
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_true(os_fd::is_pipe_eof(invalid));
  platform::close_fd(invalid);

  wl_req::req_data_offer_destroy(a.req, original);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_false(a.has_deleted(original));
  t.assert_true(focus_peer(srv, tx, state, 1));
  t.assert_true(focus_peer(srv, tx, state, 0));
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_eq(original, a.selection);
  t.assert_eq(2, a.offers.len);

  wl_req::req_data_source_destroy(b.req, source);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_eq(0, a.selection);
  wayland::disconnect_client(srv, rx, tx, state, b.slot);
  harness::close_session(t, srv, rx, tx, state, a);
  t.assert_eq(before, os_fd::probe_lowest_fd(t));
}

fn stall_writer<C>(srv: server::Server&, t: C&, b: harness::Session&) -> i32 {
  let writer, ok = srv.clients[b.slot].send_fds.pop_fd();
  t.assert_true(ok);
  var page = default<u8[4096]>();
  t.assert_eq(4096, linux::write(writer, page[0], 4096));
  while linux::write(writer, page[0], 4096) > 0 {}
  t.assert_true(linux::write(writer, page[0], 1) < 0);
  return writer;
}

fn test_clipboard_replacement_during_stalled_paste(t: goosetest::Test&) {
  let before = os_fd::probe_lowest_fd(t);
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var pixels = slice_pool<u8> {};
  state.pixels .= pixels;
  var a = harness::Session {};
  var b = harness::Session {};
  enable_clipboard(srv, state);
  harness::open_session(t, srv, rx, tx, state, a);
  a.bind_device(1);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  b.bind_device(2);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  state.seat.clipboard.record_serial(15);
  let source = b.select_text(15);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_true(focus_peer(srv, tx, state, 0));
  t.assert_true(harness::sync(srv, rx, tx, state, a));

  let original = a.selection;
  let reader = queue_transfer(srv, t, a, original, "text/plain");
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  let writer = stall_writer(srv, t, b);

  let cb = a.commit_frame(ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  let _ = wayland::deliver_repaint_batches(srv, tx, state, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_true(a.has_done_callback(cb));

  state.seat.clipboard.record_serial(16);
  let _ = a.select_text(16);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(1, b.sent_formats);
  t.assert_eq(source, b.cancelled_sources[0]);
  let stale = queue_transfer(srv, t, a, original, "text/plain");
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_true(os_fd::is_pipe_eof(stale));
  platform::close_fd(stale);
  t.assert_true(focus_peer(srv, tx, state, 1));
  t.assert_true(harness::sync(srv, rx, tx, state, b));

  let queued = queue_transfer(srv, t, b, b.selection, "text/plain;charset=utf-8");
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_false(os_fd::is_pipe_eof(queued));
  wayland::disconnect_client(srv, rx, tx, state, a.slot);
  t.assert_true(os_fd::is_pipe_eof(queued));
  platform::close_fd(queued);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(0, b.selection);
  platform::close_fd(writer);
  platform::close_fd(reader);
  harness::close_session(t, srv, rx, tx, state, b);
  t.assert_eq(before, os_fd::probe_lowest_fd(t));
}
