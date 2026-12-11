// Live Wayland probe client supporting cross-compositor configure and nitpk transport modes.
// Usage: probe [configure|transport]

import codec from "../../src/wire";
import linux from "../../native";
import probe_client from "../probe_client";
import proto from "../../src/proto";
import test_proto from "../common/proto";

import os;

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
    client::destroy_role(c, slot);
    client::destroy_xdg_surface(c, slot);
    client::destroy_wl_surface(c, slot);

    // if post-destruction roundtrip fails, fail probe
    guard client::roundtrip(c) else { fail("Round trip after destruction failed"); }
  }

  print(
    "PASS: two xdg-toplevel configure/ack/destroy cycles (wl_compositor advertised v",
    c.compositor_version,
    " bound v1, xdg_wm_base advertised v",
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

fn run_transport() {
  check_case("abrupt disconnect before initial commit", test_abrupt_before_commit());
  check_case("abrupt disconnect after initial commit", test_abrupt_after_commit());
  check_case("abrupt disconnect after ack_configure", test_abrupt_after_ack());
  check_case("live protocol error delivered before close", test_live_protocol_error_and_disconnect());
  check_case("multi-batch 200-frame burst flushed before EOF disconnect", test_raw_burst_and_eof());
  check_case("burst write followed by immediate close (EPOLLHUP)", test_raw_burst_and_hup());
  print("PASS: 6 nitpk live transport and disconnect checks");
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

  fail("usage: probe [configure|transport]");
}
