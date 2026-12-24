// Fuzz target for in-process Wayland protocol dispatch, core state machines, and teardown invariants.
namespace protocol_fuzz;

import slice_pool;

import goosetest;
import native.linux;
import src.io.span;
import src.log.level;
import src.server.client;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;

const MAX_DRAIN_ROUNDS: i64 = 32;

// Exercises in-process protocol dispatch and client-disconnect cleanup invariants on one buffer.
//
// **Parameters**
//
// - `t` — Test context for teardown assertions.
// - `data` — Raw fuzzed input; bit 0 of byte 0 selects raw `wl_display` startup (`0`) vs pre-bound globals (`1`).
//   Bit 1 enables a pointer-only seat.
fn fuzz_protocol_dispatch(t: goosetest::Test&, data: const u8[:]) {
  // require one mode byte and at least one payload byte
  guard data.len >= 2 else { return; }

  let prev_log = log::get_level();
  log::set_level(log::Level.Off);
  defer log::set_level(prev_log);

  var srv = server::Server {};
  srv.manual_clock = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};

  if (data[0] & 2) != 0 {
    state.seat.enabled = true;
    wayland::set_capabilities(srv, tx, state, 1);
  }
  var session = harness::Session {};
  if (data[0] & 1) != 0 {
    harness::open_session(t, srv, rx, tx, state, session);
  } else {
    harness::attach_client(srv, session);
  }

  let slot = session.slot;
  let body = data[1..];
  let capped_len = if body.len > server::RECV_BUF_CAP { server::RECV_BUF_CAP } else { body.len };
  let queued = io::append_bytes(
    rx,
    srv.clients[slot].recv,
    body[..capped_len],
    server::RECV_BUF_CAP,
    server::RECV_BUF_CAP,
  );
  t.assert_true(queued);

  for _ in MAX_DRAIN_ROUNDS {
    if !wayland::drain_requests(srv, rx, tx, state, slot) {
      break;
    }
  }

  wayland::disconnect_client(srv, rx, tx, state, slot);

  // every core entity and wire object must be released cleanly on client disconnect
  t.assert_eq(0, state.object_count());
  t.assert_eq(0, srv.object_count());
  t.assert_eq(0, srv.live_clients);
}
