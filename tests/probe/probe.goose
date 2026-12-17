// Live Wayland configure, SHM motion and nitpk transport probes.
// Usage: probe [configure|transport|motion COUNT]

import codec from "../../src/wire";
import fd_queue from "../../src/io";
import linux from "../../native";
import motion from "../../bench/motion";
import probe_client from "../probe_client";
import proto from "../../src/proto";
import test_proto from "../common/proto";

import os;
import std;

import probe_client.burst;

namespace client = probe_client;

fn fail(message: const u8[:]) {
  print(message);
  exit(1);
}

fn check_case(name: const u8[:], ok: bool) {
  // if a live transport check fails, report its name and exit non-zero
  guard ok else {
    print("FAIL: ", name);
    exit(1);
  }
}

fn run_configure() {
  var c = client::Client {};

  // if display connection or initial global binding fails, abort probe
  guard client::connect(c) else { fail("Could not bind wl_compositor and xdg_wm_base"); }

  defer client::disconnect(c);

  for _ in 2 {
    let slot = client::create_toplevel(c);
    client::commit(c, slot);
    var serial: u32 = 0;

    // if compositor closed or failed before sending initial configure, fail probe
    guard client::await_configure(c, slot, serial) else { fail("Connection closed before configure"); }

    client::ack_configure(c, slot, serial);

    // exercise a state-only response after destroying the region used for both hints
    let surf = c.surfaces[slot];
    let reg = client::allocate_id(c);
    wl_req::req_compositor_create_region(c.tx, c.compositor, reg);
    wl_req::req_region_add(c.tx, reg, -12, -12, 664, 504);
    wl_req::req_region_subtract(c.tx, reg, 10, 10, 20, 20);
    wl_req::req_surface_set_input_region(c.tx, surf.wl_id, reg);
    wl_req::req_region_add(c.tx, reg, 10, 10, 20, 20);
    wl_req::req_surface_set_opaque_region(c.tx, surf.wl_id, reg);
    wl_req::req_region_destroy(c.tx, reg);
    wl_req::req_surface_damage(c.tx, surf.wl_id, 0, 0, 640, 480);
    xdg_req::req_surface_set_window_geometry(c.tx, surf.xdg_id, 0, 0, 640, 480);
    xdg_req::req_toplevel_set_min_size(c.tx, surf.role_id, 320, 240);
    client::commit(c, slot);

    client::destroy_role(c, slot);
    client::destroy_xdg_surface(c, slot);
    client::destroy_wl_surface(c, slot);

    // if post-destruction roundtrip fails, fail probe
    guard client::roundtrip(c) else { fail("Round trip after destruction failed"); }
  }

  // keep both v1 cycles above and exercise each newer child at its own bind
  guard c.compositor_version >= 4 else { fail("Expected wl_compositor v4"); }
  for level in 3 {
    let version = (level + 2) as u32;
    let compositor = client::allocate_id(c);
    let surface = client::allocate_id(c);
    wl_req::req_registry_bind(c.tx, c.registry, c.compositor_global, wl::COMPOSITOR_INTERFACE, version, compositor);
    wl_req::req_compositor_create_surface(c.tx, compositor, surface);
    wl_req::req_surface_set_buffer_transform(c.tx, surface, 1);
    if version >= 3 { wl_req::req_surface_set_buffer_scale(c.tx, surface, 2); }
    if version >= 4 { wl_req::req_surface_damage_buffer(c.tx, surface, 0, 0, 2147483647, 2147483647); }
    wl_req::req_surface_commit(c.tx, surface);
    wl_req::req_surface_destroy(c.tx, surface);
    guard client::roundtrip(c) else { fail("Versioned surface round trip failed"); }
  }

  print(
    "PASS: two xdg-toplevel configure/ack/commit/destroy cycles (wl_compositor advertised v",
    c.compositor_version,
    " bound v1 through v4, xdg_wm_base advertised v",
    c.shell_version,
    " bound v1)",
  );
}

fn setup_configured(c: client::Client&) -> i32, u32, bool {
  // if connection or initial global bind fails, abort setup
  guard client::connect(c) else { return -1, 0, false; }

  let slot = client::create_toplevel(c);
  client::commit(c, slot);
  var serial: u32 = 0;

  // if configure never arrives, close socket and fail setup
  guard client::await_configure(c, slot, serial) else {
    client::disconnect(c);
    return -1, 0, false;
  }

  return slot, serial, true;
}

fn test_abrupt_before_commit() -> bool {
  var c = client::Client {};

  // if connect fails, fail case
  guard client::connect(c) else { return false; }

  defer client::disconnect(c);
  let _ = client::create_toplevel(c);
  return client::roundtrip(c);
}

fn test_abrupt_after_commit() -> bool {
  var c = client::Client {};
  let _, _, ok = setup_configured(c);

  // if configured setup fails, fail case
  guard ok else { return false; }

  client::disconnect(c);
  return true;
}

fn test_abrupt_after_ack() -> bool {
  var c = client::Client {};
  let slot, serial, ok = setup_configured(c);

  // if configured setup fails, fail case
  guard ok else { return false; }

  defer client::disconnect(c);
  client::ack_configure(c, slot, serial);
  return client::roundtrip(c);
}

fn test_live_protocol_error_and_disconnect() -> bool {
  var c = client::Client {};
  let slot, serial, ok = setup_configured(c);

  // if configured setup fails, fail case
  guard ok else { return false; }

  defer client::disconnect(c);
  client::ack_configure(c, slot, serial + 999);
  return client::expect_error(c, c.surfaces[slot].xdg_id, xdg::SURFACE_ERROR_INVALID_SERIAL);
}

fn test_raw_burst_and_eof() -> bool {
  client::burst_sync(200, client::BurstEnd.ShutdownWrite)
}

fn test_raw_burst_and_hup() -> bool {
  var c = client::Client {};

  // if burst write followed by immediate close fails, fail case
  guard client::burst_sync(80, client::BurstEnd.Close) else { return false; }

  // if compositor cannot accept a fresh client after EPOLLHUP, fail case
  guard client::connect(c) else { return false; }

  defer client::disconnect(c);
  return client::roundtrip(c);
}

fn test_live_frame_pacing_and_quiet_reader() -> bool {
  var quiet = client::Client {};
  var busy = client::Client {};

  // if either client fails to connect, fail case
  guard client::connect(quiet) else { return false; }
  defer client::disconnect(quiet);
  guard client::connect(busy) else { return false; }
  defer client::disconnect(busy);

  let surf = client::allocate_id(quiet);
  let cb1 = client::allocate_id(quiet);
  let cb2 = client::allocate_id(quiet);
  quiet.tracked_callbacks.push(cb1);
  quiet.tracked_callbacks.push(cb2);

  wl_req::req_compositor_create_surface(quiet.tx, quiet.compositor, surf);
  wl_req::req_surface_frame(quiet.tx, surf, cb1);
  wl_req::req_surface_frame(quiet.tx, surf, cb2);
  wl_req::req_surface_commit(quiet.tx, surf);

  // sync must complete before paced frame callbacks fire
  guard client::roundtrip(quiet) && quiet.frame_done_ids.len == 0 else { return false; }

  // busy peer completes 25 independent roundtrips while quiet reader sends nothing else
  for _ in 25 {
    guard client::roundtrip(busy) else { return false; }
  }

  // quiet reader receives cb1 and cb2 in order without sending any further requests
  while quiet.frame_done_ids.len < 2 {
    guard client::dispatch(quiet) else { return false; }
  }

  guard quiet.frame_done_ids.len == 2
    && quiet.frame_done_ids[0] == cb1
    && quiet.frame_done_ids[1] == cb2
    && quiet.frame_done_times[0] == quiet.frame_done_times[1] else {
      return false;
  }
  let first_ms = quiet.frame_done_times[0];

  // callback-only commit also waits for the next repaint opportunity
  let cb3 = client::allocate_id(quiet);
  quiet.tracked_callbacks.push(cb3);
  wl_req::req_surface_frame(quiet.tx, surf, cb3);
  wl_req::req_surface_commit(quiet.tx, surf);
  guard client::roundtrip(quiet) && quiet.frame_done_ids.len == 2 else { return false; }

  while quiet.frame_done_ids.len < 3 {
    guard client::dispatch(quiet) else { return false; }
  }

  guard quiet.frame_done_ids.len == 3 && quiet.frame_done_ids[2] == cb3 else { return false; }

  // callback timestamps wrap at 2^32 milliseconds
  let elapsed = (quiet.frame_done_times[2] as i64 - first_ms) as! u32;
  guard elapsed > 0 && elapsed < 0x80000000 else { return false; }

  wl_req::req_surface_destroy(quiet.tx, surf);
  return client::roundtrip(quiet) && quiet.frame_done_ids.len == 3;
}

fn test_unexpected_fd_rejected_and_recovered() -> bool {
  var bad = client::Client {};
  guard client::connect(bad) else { return false; }
  defer client::disconnect(bad);

  var pipe: i32[2] = [-1; 2];
  guard linux::pipe2(pipe[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC) == 0 else { return false; }
  defer linux::close_fd(pipe[0]);

  let cb = client::allocate_id(bad);
  wl_req::req_display_sync(bad.tx, wire::DISPLAY_ID, cb);
  guard io::push_fd(bad.tx_fds, pipe[1]) else { return false; }
  guard client::flush_once(bad) == client::FlushStatus.Flushed else { return false; }

  // server must reject unexpected SCM_RIGHTS under default policy and close the connection
  guard !client::roundtrip(bad) else { return false; }

  // server must also have closed its received copy of pipe[1] so pipe[0] reaches EOF
  var eof_buf: u8[1] = [0; 1];
  guard linux::read(pipe[0], eof_buf[0], 1) == 0 else { return false; }

  // a subsequent healthy client must still complete a clean roundtrip
  var good = client::Client {};
  guard client::connect(good) else { return false; }
  defer client::disconnect(good);
  return client::roundtrip(good);
}

fn run_transport() {
  check_case("abrupt disconnect before initial commit", test_abrupt_before_commit());
  check_case("abrupt disconnect after initial commit", test_abrupt_after_commit());
  check_case("abrupt disconnect after ack_configure", test_abrupt_after_ack());
  check_case("live protocol error delivered before close", test_live_protocol_error_and_disconnect());
  check_case("multi-batch 200-frame burst flushed before EOF disconnect", test_raw_burst_and_eof());
  check_case("burst write followed by immediate close (EPOLLHUP)", test_raw_burst_and_hup());
  check_case(
    "paced frame callbacks flushed to quiet reader alongside busy peer",
    test_live_frame_pacing_and_quiet_reader(),
  );
  check_case("unexpected SCM_RIGHTS fd rejected without leak", test_unexpected_fd_rejected_and_recovered());
  print("PASS: 8 nitpk live transport and pacing checks");
}

fn main() {
  let argv = args();
  if argv.len <= 1 || argv[1] == "configure" {
    run_configure();
    return;
  }

  if argv.len == 2 && argv[1] == "transport" {
    run_transport();
    return;
  }

  if argv.len == 3 && argv[1] == "motion" {
    let count, ok = parse_uint(argv[2], 10);
    guard ok && count > 0 && count <= 100_000 else { fail("motion requires 1..100000 frames"); }
    guard motion::run_motion(count as i64) else { fail("motion run failed"); }
    return;
  }

  fail("usage: probe [configure|transport|motion COUNT]");
}
