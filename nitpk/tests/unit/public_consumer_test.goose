// Alternate tiling/focus-only consumer regression test built strictly through `import libnit;`.
namespace public_consumer_test;

import binary;
import os;
import slice_pool;

import goosetest;
import libnit;

// Tracks configure counts, latest dimensions, and latest configure serials for two test windows.
struct ClientProbe {
  ser_a: u32 = 0,
  ser_b: u32 = 0,
  cfg_a: i32 = 0,
  cfg_b: i32 = 0,
  w_a: i32 = 0,
  h_a: i32 = 0,
  w_b: i32 = 0,
  h_b: i32 = 0,
}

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

// Drains pending server outbound bytes on `fd` and counts configures for toplevels 12/22 and xdg_surfaces 11/21.
fn drain_probe(fd: i32, probe: ClientProbe&) {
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
    if obj == 11 && op == 0 && size >= 16 {
      probe.cfg_a += 1;
      probe.w_a = binary::u32le(acc, pos + 8) as i32;
      probe.h_a = binary::u32le(acc, pos + 12) as i32;
    }
    if obj == 14 && op == 0 && size >= 16 {
      probe.cfg_b += 1;
      probe.w_b = binary::u32le(acc, pos + 8) as i32;
      probe.h_b = binary::u32le(acc, pos + 12) as i32;
    }
    if obj == 10 && op == 0 && size >= 12 { probe.ser_a = binary::u32le(acc, pos + 8); }
    if obj == 13 && op == 0 && size >= 12 { probe.ser_b = binary::u32le(acc, pos + 8); }
    pos += size;
  }
}

// Minimal side-by-side tiler state built purely on public `libnit` building blocks.
struct TilerState {
  declined_maxes: i32 = 0,
  geom_ok: bool = true,
  windows: ds::Handle[>..] = [],
}

// Tiles all tracked windows side by side across `state.output` and configures their sizes.
fn tile_windows(tiler: TilerState&, srv: server::Server&, tx: slice_pool<u8>&, state: wayland::State&) {
  guard tiler.windows.len > 0 && state.output.width > 0;
  let w = state.output.width / (tiler.windows.len as i32);
  let h = state.output.height;
  for win, i in tiler.windows {
    let x = (i as i32) * w;
    let width = if i == tiler.windows.len - 1 { state.output.width - x } else { w };
    let _ = wayland::move_window_staged(srv, tx, state, win, x, 0);
    let _ = wayland::configure_toplevel_size(srv, tx, state, win, width, h);
  }
  wayland::commit_desktop(srv, tx, state);
}

// Cycles keyboard focus through `state`'s stack without raising any window.
fn cycle_focus_only(srv: server::Server&, tx: slice_pool<u8>&, state: wayland::State&) {
  let focused = state.seat_keyboard_focus_toplevel();
  guard focused.is_set();
  var first = ds::Handle {};
  var seen = false;
  state.visit_toplevels_top_down() {
    win =>
      if !first.is_set() { first = win; }
    if seen {
      let _ = wayland::set_focus(srv, tx, state, win);
      return;
    }
    seen = win.same_handle(focused);
  };
  if first.is_set() && !first.same_handle(focused) {
    let _ = wayland::set_focus(srv, tx, state, first);
  }
}

// Encodes registry bind + compositor/shm/wm_base/seat + two unmapped xdg_toplevels with one 4x4 buffer.
fn send_client_setup(client_fd: i32, shm_fd: i32) -> bool {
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
  for base in [9 as u32, 12] {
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
    req.write_req(base, 6, []);
  }
  return platform::socket_write(client_fd, req);
}

// Sends ack_configure + attach(buffer=8) + commit for both surfaces (10 and 20).
fn send_map_both(client_fd: i32, ser_a: u32, ser_b: u32) -> bool {
  var req: u8[>..] = [];
  var b: u8[>..] = [];
  for pair_id in [[9 as u32, ser_a], [12, ser_b]] {
    b.clear();
    binary::write_u32le(b, pair_id[1]);
    req.write_req(pair_id[0] + 1, 4, b);
    b.clear();
    binary::write_u32le(b, 8);
    binary::write_i32le(b, 0);
    binary::write_i32le(b, 0);
    req.write_req(pair_id[0], 1, b);
    req.write_req(pair_id[0], 6, []);
  }
  return platform::socket_write(client_fd, req);
}

// Pumps server reads, request drain, and outbound flush for client slot 0.
fn pump_slot<OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) -> bool {
  loop {
    let status = server::read_chunk(rx, srv.clients[0], srv.allow_client_fds);
    if status != server::ReadStatus.Read { break; }
  }
  while wayland::drain_requests(srv, rx, tx, state, 0, 0, OnWindow) {}
  return server::flush_client(srv.epfd, tx, 0, srv.clients[0]);
}

// Handles window events for the alternate tiling/focus-only consumer.
fn tiler_on_window(tiler: TilerState&, state: wayland::State&, ev: wayland::WindowEvent) {
  match ev {
    Mapped m => {
      tiler.windows.push(m.toplevel);
      if state.window_geometry(m.toplevel) == null { tiler.geom_ok = false; }
      let _ = state.place_toplevel(m.toplevel, ((tiler.windows.len - 1) as i32) * 400, 0);
      state.desktop.focus = m.toplevel;
    },
    Unmapped u => {
      for win, i in tiler.windows {
        if win.same_handle(u.toplevel) {
          let last = tiler.windows.pop();
          if i < tiler.windows.len { tiler.windows[i] = last; }
          break;
        }
      }
      if u.was_focused { state.desktop.focus = state.top_toplevel(); }
    },
    MaximizeRequest _ => { tiler.declined_maxes += 1; },
    _ => {},
  }
}

// Sends a null-buffer detach + commit on surface `surf_id` to unmap it.
fn send_unmap(client_fd: i32, surf_id: u32) -> bool {
  var req: u8[>..] = [];
  var b: u8[>..] = [];
  binary::write_u32le(b, 0);
  binary::write_i32le(b, 0);
  binary::write_i32le(b, 0);
  req.write_req(surf_id, 1, b);
  req.write_req(surf_id, 6, []);
  return platform::socket_write(client_fd, req);
}

// Formats a unique socket name suffix into `out`.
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

// Opens a temporary unique server socket and connects one client descriptor through public `libnit` APIs.
fn open_test_connection(srv: server::Server&) -> i32 {
  var runtime_dir: u8[>..] = [];
  guard env("XDG_RUNTIME_DIR", runtime_dir) && runtime_dir.len > 0 else { return -1; }
  var sock_name: u8[>..] = [];
  sock_name.append("nitpk-pub-");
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

// Asserts configure counts and dimensions for both windows against expected values.
fn assert_probe_dims(t: goosetest::Test&, probe: const ClientProbe&, cfg_a: i32, cfg_b: i32, w: i32, h: i32) {
  t.assert_eq(cfg_a, probe.cfg_a);
  t.assert_eq(cfg_b, probe.cfg_b);
  t.assert_eq(w, probe.w_a);
  t.assert_eq(h, probe.h_a);
  t.assert_eq(w, probe.w_b);
  t.assert_eq(h, probe.h_b);
}

// Verifies decline-maximize, focus/resize, and unmap-retile phases on the mapped two-window session.
fn verify_tiler_phases<OnWindow>(
  t: goosetest::Test&,
  tiler: TilerState&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let win_a = tiler.windows[0];
  let win_b = tiler.windows[1];
  t.assert_true(wayland::set_focus(srv, tx, state, win_a));
  var order: ds::Handle[>..] = [];
  wayland::collect_paint_order(srv, state, order);
  t.assert_eq(2, order.len);
  t.assert_true(win_a.same_handle(state.seat_keyboard_focus_toplevel()));
  t.assert_true(win_b.same_handle(state.surfaces.items[order[1].slot].window.toplevel));

  srv.cycle_focus_only(tx, state);
  t.assert_true(win_b.same_handle(state.seat_keyboard_focus_toplevel()));

  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 1000, 700);
  tiler.tile_windows(srv, tx, state);
  t.assert_true(server::flush_client(srv.epfd, tx, 0, srv.clients[0]));
}

// Sends decline-maximize and unmap checks on `client_fd` and asserts resulting configure payloads.
fn verify_client_maximize_and_unmap<OnWindow>(
  t: goosetest::Test&,
  client_fd: i32,
  probe: ClientProbe&,
  tiler: TilerState&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
) -> bool {
  var req: u8[>..] = [];
  req.write_req(11, 9, []);
  return platform::socket_write(client_fd, req);
}

// Verifies an alternate side-by-side tiling consumer built strictly via `import libnit;`.
fn test_public_import_tiling_consumer(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  state.enable_seat("public-seat");
  state.seat.active = true;
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 800, 600);

  let client_fd = srv.open_test_connection();
  t.assert_true(client_fd >= 0);
  var tiler = TilerState {};

  fn on_window(s: server::Server&, out_tx: slice_pool<u8>&, st: wayland::State&, ev: wayland::WindowEvent) {
    tiler.tiler_on_window(st, ev);
  }

  defer {
    platform::close_fd(client_fd);
    wayland::disconnect_client(srv, rx, tx, state, 0, on_window);
    srv.close_server();
  }

  let shm_fd = platform::create_memfd_sealable("pub-shm\0");
  t.assert_true(shm_fd >= 0);
  defer platform::close_fd(shm_fd);
  var zeros = default<u8[64]>();
  t.assert_true(platform::pwrite_all(shm_fd, zeros, 0));

  var probe = ClientProbe {};
  t.assert_true(send_client_setup(client_fd, shm_fd));
  t.assert_true(srv.pump_slot(rx, tx, state, on_window));
  drain_probe(client_fd, probe);
  t.assert_true(send_map_both(client_fd, probe.ser_a, probe.ser_b));
  t.assert_true(srv.pump_slot(rx, tx, state, on_window));
  t.assert_true(tiler.geom_ok);
  t.assert_eq(2, tiler.windows.len);

  tiler.tile_windows(srv, tx, state);
  t.assert_true(server::flush_client(srv.epfd, tx, 0, srv.clients[0]));
  drain_probe(client_fd, probe);
  assert_probe_dims(t, probe, 2, 2, 400, 600);

  t.assert_true(verify_client_maximize_and_unmap(t, client_fd, probe, tiler, srv, rx, on_window));
  t.assert_true(srv.pump_slot(rx, tx, state, on_window));
  drain_probe(client_fd, probe);
  t.assert_eq(1, tiler.declined_maxes);
  t.assert_eq(3, probe.cfg_a);

  let win_a = tiler.windows[0];
  verify_tiler_phases(t, tiler, srv, rx, tx, state, on_window);
  drain_probe(client_fd, probe);
  assert_probe_dims(t, probe, 4, 3, 500, 700);

  t.assert_true(send_unmap(client_fd, 12));
  t.assert_true(srv.pump_slot(rx, tx, state, on_window));
  t.assert_eq(1, tiler.windows.len);
  t.assert_true(win_a.same_handle(state.seat_keyboard_focus_toplevel()));
  tiler.tile_windows(srv, tx, state);
  t.assert_true(server::flush_client(srv.epfd, tx, 0, srv.clients[0]));
  drain_probe(client_fd, probe);
  t.assert_eq(5, probe.cfg_a);
  t.assert_eq(1000, probe.w_a);
  t.assert_eq(700, probe.h_a);
}
