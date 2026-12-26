// Unit tests for nitpk's own window-management policy (`wm::on_window`, `wm::cycle_focus`).
namespace wm_test;

import binary;
import os;
import slice_pool;

import goosetest;
import libnit;
import src.config.model;
import src.wm;

// Appends one framed Wayland request (object_id, opcode, body bytes) onto `out`.
fn write_req(out: u8[>..]&, obj_id: u32, opcode: u16, body: const u8[:]) {
  let size = (8 + body.len) as u32;
  binary::write_u32le(out, obj_id);
  binary::write_u32le(out, opcode | (size << 16));
  out.append(body);
}

// Appends a Wayland string (`u32` len including NUL, bytes, NUL, 4-byte padding).
fn write_wl_str(out: u8[>..]&, s: const u8[:]) {
  binary::write_u32le(out, (s.len + 1) as u32);
  out.append(s);
  out.push(0);
  while out.len % 4 != 0 { out.push(0); }
}

// Formats an unsigned integer in decimal into `out`.
fn append_u64(out: u8[>..]&, value: u64) {
  var digits: u8[..24] = [];
  var v = value;
  if v == 0 {
    out.push('0');
    return;
  }
  while v > 0 {
    digits.push(('0' + (v % 10)) as u8);
    v /= 10;
  }
  var i = digits.len;
  while i > 0 {
    i -= 1;
    out.push(digits[i]);
  }
}

// Opens a temporary unique server socket and connects one client descriptor.
fn open_test_connection(srv: server::Server&) -> i32 {
  var runtime_dir: u8[>..] = [];
  guard env("XDG_RUNTIME_DIR", runtime_dir) && runtime_dir.len > 0 else { return -1; }
  var sock_name: u8[>..] = [];
  sock_name.append("nitpk-wm-test-");
  sock_name.append_u64(clock_ns() as u64);
  guard srv.open_server(runtime_dir, sock_name) else { return -1; }
  var sock_path: u8[>..] = [];
  sock_path.append(runtime_dir);
  sock_path.push('/');
  sock_path.append(sock_name);
  let client_fd = platform::unix_connect(sock_path);
  guard client_fd >= 0 else { return -1; }
  srv.accept_clients();
  return client_fd;
}

// Drains outbound events and records latest configure serials for xdg_surfaces 10, 13, 16.
fn drain_serials(fd: i32, serials: u32[3]&) {
  var buf = default<u8[4096]>();
  var fds: i32[1] = [-1];
  var nfds: i32 = 0;
  var acc: u8[>..] = [];
  loop {
    let n = platform::recv_msg(fd, buf, fds, nfds);
    if nfds > 0 { platform::close_fd(fds[0]); }
    if n <= 0 { break; }
    acc.append(buf[..n]);
  }
  var pos: i64 = 0;
  while pos + 8 <= acc.len {
    let obj = binary::u32le(acc, pos);
    let word = binary::u32le(acc, pos + 4);
    let op = (word & 0xFFFF) as u16;
    let size = (word >> 16) as i64;
    guard size >= 8 && pos + size <= acc.len else { break; }
    if op == 0 && size >= 12 {
      if obj == 10 { serials[0] = binary::u32le(acc, pos + 8); }
      if obj == 13 { serials[1] = binary::u32le(acc, pos + 8); }
      if obj == 16 { serials[2] = binary::u32le(acc, pos + 8); }
    }
    pos += size;
  }
}

// Pumps slot 0 reads, request drain through `wm::on_window`, and outbound flush.
fn pump_wm(
  nit: wm::Nitpk&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) -> bool {
  fn on_win(s: server::Server&, out_tx: slice_pool<u8>&, st: wayland::State&, ev: wayland::WindowEvent) {
    nit.on_window(s, out_tx, st, ev);
  }
  loop {
    let status = server::read_chunk(rx, srv.clients[0], srv.allow_client_fds);
    if status != server::ReadStatus.Read { break; }
  }
  while wayland::drain_requests(srv, rx, tx, state, 0, 0, on_win) {}
  return server::flush_client(srv.epfd, tx, 0, srv.clients[0]);
}

// Binds globals and creates three unmapped xdg_toplevels (surfaces 9/12/15, xdg 10/13/16, toplevel 11/14/17).
fn setup_three_windows(client_fd: i32, shm_fd: i32) -> bool {
  var req: u8[>..] = [];
  var b: u8[>..] = [];
  binary::write_u32le(b, 2);
  req.write_req(1, 1, b);
  fn bind(out: u8[>..]&, name: u32, iface: const u8[:], ver: u32, id: u32) {
    var body: u8[>..] = [];
    binary::write_u32le(body, name);
    body.write_wl_str(iface);
    binary::write_u32le(body, ver);
    binary::write_u32le(body, id);
    out.write_req(2, 0, body);
  }
  bind(req, 1, "wl_compositor", 1, 3);
  bind(req, 3, "wl_shm", 1, 4);
  bind(req, 2, "xdg_wm_base", 1, 5);
  bind(req, 5, "wl_seat", 1, 6);
  guard platform::socket_write(client_fd, req) else { return false; }

  req.clear();
  b.clear();
  binary::write_u32le(b, 7);
  binary::write_i32le(b, 64);
  req.write_req(4, 0, b);
  guard platform::socket_send_msg(client_fd, req, [shm_fd]) == req.len else { return false; }

  req.clear();
  b.clear();
  binary::write_u32le(b, 8);
  binary::write_i32le(b, 0);
  binary::write_i32le(b, 4);
  binary::write_i32le(b, 4);
  binary::write_i32le(b, 16);
  binary::write_u32le(b, 0);
  req.write_req(7, 0, b);
  for base in [9 as u32, 12, 15] {
    b.clear();
    binary::write_u32le(b, base);
    req.write_req(3, 0, b);
    b.clear();
    binary::write_u32le(b, base + 1);
    binary::write_u32le(b, base);
    req.write_req(5, 2, b);
    b.clear();
    binary::write_u32le(b, base + 2);
    req.write_req(base + 1, 1, b);
    if base == 9 {
      b.clear();
      b.write_wl_str("org.example.Editor");
      req.write_req(base + 2, 3, b);
    }
    req.write_req(base, 6, []);
  }
  return platform::socket_write(client_fd, req);
}

// Maps all three windows with ack_configure + attach(buffer=8) + commit.
fn map_three_windows(client_fd: i32, serials: u32[3]) -> bool {
  var req: u8[>..] = [];
  var b: u8[>..] = [];
  let bases: u32[3] = [9, 12, 15];
  for i in 3 {
    b.clear();
    binary::write_u32le(b, serials[i]);
    req.write_req(bases[i] + 1, 4, b);
    b.clear();
    binary::write_u32le(b, 8);
    binary::write_i32le(b, 0);
    binary::write_i32le(b, 0);
    req.write_req(bases[i], 1, b);
    req.write_req(bases[i], 6, []);
  }
  return platform::socket_write(client_fd, req);
}

// Sends set_fullscreen (`want == true`) or unset_fullscreen (`want == false`) on toplevel `obj_id`.
fn send_fullscreen_req(client_fd: i32, obj_id: u32, want: bool) -> bool {
  var req: u8[>..] = [];
  if want {
    var b: u8[>..] = [];
    binary::write_u32le(b, 0);
    req.write_req(obj_id, 11, b);
  } else {
    req.write_req(obj_id, 12, []);
  }
  return platform::socket_write(client_fd, req);
}

// Reloads may replace future map policy but cannot move a live surface or cause repaint.
fn check_reload(t: goosetest::Test&, nit: wm::Nitpk&, state: wayland::State&, handle: ds::Handle) {
  let revision = state.desktop.revision;
  let before = state.surfaces.items[handle.slot].window.visual;
  t.assert_eq(48, before.x);
  t.assert_eq(38, before.y);

  let tab, ok = config::parse_chord("Super+Tab");
  t.assert_true(ok);
  nit.active.latest = 1;
  var candidate = config::Candidate { sequence: 1, .. };
  candidate.settings.bindings.push(config::Binding { chord: tab, action: config::Action.Unbind });
  t.assert_true(nit.active.publish(candidate));

  nit.active.latest = 2;
  candidate.sequence = 2;
  candidate.settings.bindings.clear();
  candidate.error.append("broken include");
  t.assert_false(nit.active.publish(candidate));
  t.assert_true(nit.active.settings.resolve(tab) == config::Action.Unbind);
  t.assert_eq(revision, state.desktop.revision);
  t.assert_eq(before.x, state.surfaces.items[handle.slot].window.visual.x);
  t.assert_eq(before.y, state.surfaces.items[handle.slot].window.visual.y);
}

// Verifies nitpk's `wm::on_window` preserves baseline fullscreen/maximize handling and `wm::cycle_focus`
// skips hidden middle candidates and wraps cleanly.
fn test_wm_fullscreen_and_cycle_skips_hidden(t: goosetest::Test&) {
  var nit = wm::Nitpk {};
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  state.enable_seat("wm-test");
  state.seat.active = true;

  let client_fd = srv.open_test_connection();
  t.assert_true(client_fd >= 0);

  fn on_win(s: server::Server&, out_tx: slice_pool<u8>&, st: wayland::State&, ev: wayland::WindowEvent) {
    nit.on_window(s, out_tx, st, ev);
  }

  defer {
    platform::close_fd(client_fd);
    wayland::disconnect_client(srv, rx, tx, state, 0, on_win);
    srv.close_server();
  }

  let shm_fd = platform::create_memfd_sealable("wm-shm\0");
  t.assert_true(shm_fd >= 0);
  defer platform::close_fd(shm_fd);
  var zeros = default<u8[64]>();
  t.assert_true(platform::pwrite_all(shm_fd, zeros, 0));

  var serials: u32[3] = [0, 0, 0];
  t.assert_true(setup_three_windows(client_fd, shm_fd));
  t.assert_true(nit.pump_wm(srv, rx, tx, state));
  drain_serials(client_fd, serials);
  t.assert_true(serials[0] != 0 && serials[1] != 0 && serials[2] != 0);

  state.output.width = 100;
  state.output.height = 80;
  var rule = config::Rule { placement: config::Placement.Center, .. };
  rule.app_id.append("org.example.Editor");
  nit.active.settings.rules.push(rule);

  t.assert_true(map_three_windows(client_fd, serials));
  t.assert_true(nit.pump_wm(srv, rx, tx, state));

  var order: ds::Handle[>..] = [];
  wayland::collect_paint_order(srv, state, order);
  t.assert_eq(3, order.len);
  t.check_reload(nit, state, order[0]);
  let top0 = state.surfaces.items[order[0].slot].window.toplevel;
  let surf1 = order[1];
  let top2 = state.surfaces.items[order[2].slot].window.toplevel;
  t.assert_true(top2.same_handle(state.seat_keyboard_focus_toplevel()));

  t.assert_true(send_fullscreen_req(client_fd, 17, true));
  t.assert_true(nit.pump_wm(srv, rx, tx, state));
  t.assert_true(state.is_toplevel_fullscreen(top2));

  t.assert_true(send_fullscreen_req(client_fd, 17, false));
  t.assert_true(nit.pump_wm(srv, rx, tx, state));
  t.assert_false(state.is_toplevel_fullscreen(top2));

  // hide middle window (surf1); cycle_focus must skip it and jump from top2 to top0, then wrap to top2
  t.assert_true(state.set_surface_visible(surf1, false));
  wm::cycle_focus(srv, tx, state);
  t.assert_true(top0.same_handle(state.seat_keyboard_focus_toplevel()));
  wm::cycle_focus(srv, tx, state);
  t.assert_true(top2.same_handle(state.seat_keyboard_focus_toplevel()));
  t.check_title_drag(nit, srv, tx, state, order[0]);
}

fn check_title_drag(
  t: goosetest::Test&,
  nit: wm::Nitpk&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  handle: ds::Handle,
) {
  nit.apply_style(srv, tx, state);
  let win .= state.surfaces.items[handle.slot].window;
  state.refresh_frame(win, true);
  let before = state.desktop.revision;
  nit.apply_style(srv, tx, state);
  t.assert_eq(before, state.desktop.revision);
  t.assert_eq(1, state.frame_rebuilds);

  wayland::set_capabilities(srv, tx, state, wl::SEAT_CAPABILITY_POINTER);
  let motion = wayland::Motion { x: 50 * 256, y: 20 * 256, time: 1, enter: true };
  wayland::pointer_motion(srv, tx, state, motion);
  t.assert_false(state.seat.pointer.surface.is_set());
  nit.on_button(srv, tx, state, backend::PointerButton { time: 2, button: 0x110, value: 1 });
  t.assert_true(state.seat.drag.surface.same_handle(handle));
  t.assert_eq(0, state.seat.drag.edges);
  t.assert_eq(0, state.seat.grab_serial);
  nit.on_button(srv, tx, state, backend::PointerButton { time: 3, button: 0x110, value: 0 });
  t.assert_false(state.seat.drag.surface.is_set());
}
