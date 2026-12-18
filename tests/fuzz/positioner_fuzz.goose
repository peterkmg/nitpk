// Fuzz targets for xdg_positioner placement math and protocol constraint validation.
namespace positioner_fuzz;

import binary;
import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.geom.geom;
import src.io.fd_queue;
import src.log.level;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.objects;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

const MAX_POS_STEPS: i64 = 16;

// Tracked oracle state while driving an `xdg_positioner` protocol sequence.
struct PositionerModel {
  pos_id: u32 = 0,
  parent_xdg_id: u32 = 0,
  expected: core::XdgPositioner = core::XdgPositioner {},
  expect_error: bool = false,
  done: bool = false,
}

// Maps a single fuzzed byte to either a 32-bit boundary sentinel or a small signed value.
//
// **Parameters**
//
// - `raw` — Fuzzed byte.
//
// **Returns**
//
// Signed 32-bit value covering extremes and small coordinates.
fn decode_coord(raw: u8) -> i32 {
  if raw == 252 { return -2147483648; }
  if raw == 253 { return -2147483647; }
  if raw == 254 { return 2147483646; }
  if raw == 255 { return 2147483647; }
  return (raw as i32) - 120;
}

// Reference widened `i64` calculation for `core::popup_position` used as a fuzz oracle.
//
// **Parameters**
//
// - `pos` — Positioner geometry and anchor/gravity values.
//
// **Returns**
//
// Expected clamped `(x, y)` popup top-left coordinates.
fn expected_popup_position(pos: const core::XdgPositioner&) -> i32, i32 {
  let ax: i64 = match pos.anchor {
    xdg::POSITIONER_ANCHOR_LEFT,
    xdg::POSITIONER_ANCHOR_TOP_LEFT,
    xdg::POSITIONER_ANCHOR_BOTTOM_LEFT => pos.anchor_rect.x,
    xdg::POSITIONER_ANCHOR_RIGHT,
    xdg::POSITIONER_ANCHOR_TOP_RIGHT,
    xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT => (pos.anchor_rect.x as i64) + pos.anchor_rect.width,
    _ => pos.anchor_rect.x + ((pos.anchor_rect.width as i64) / 2),
  };

  let ay: i64 = match pos.anchor {
    xdg::POSITIONER_ANCHOR_TOP,
    xdg::POSITIONER_ANCHOR_TOP_LEFT,
    xdg::POSITIONER_ANCHOR_TOP_RIGHT => pos.anchor_rect.y,
    xdg::POSITIONER_ANCHOR_BOTTOM,
    xdg::POSITIONER_ANCHOR_BOTTOM_LEFT,
    xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT => (pos.anchor_rect.y as i64) + pos.anchor_rect.height,
    _ => pos.anchor_rect.y + ((pos.anchor_rect.height as i64) / 2),
  };

  let gx: i64 = match pos.gravity {
    xdg::POSITIONER_GRAVITY_RIGHT,
    xdg::POSITIONER_GRAVITY_TOP_RIGHT,
    xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT => 0,
    xdg::POSITIONER_GRAVITY_LEFT,
    xdg::POSITIONER_GRAVITY_TOP_LEFT,
    xdg::POSITIONER_GRAVITY_BOTTOM_LEFT => -(pos.width as i64),
    _ => -((pos.width as i64) / 2),
  };

  let gy: i64 = match pos.gravity {
    xdg::POSITIONER_GRAVITY_BOTTOM,
    xdg::POSITIONER_GRAVITY_BOTTOM_LEFT,
    xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT => 0,
    xdg::POSITIONER_GRAVITY_TOP,
    xdg::POSITIONER_GRAVITY_TOP_LEFT,
    xdg::POSITIONER_GRAVITY_TOP_RIGHT => -(pos.height as i64),
    _ => -((pos.height as i64) / 2),
  };

  return geom::clamp_i32(ax + gx + pos.offset_x), geom::clamp_i32(ay + gy + pos.offset_y);
}

// Exercises `core::popup_position` across extreme `i32` coordinates, anchors, gravities, and offsets.
//
// **Parameters**
//
// - `t` — Test context for coordinate-oracle assertions.
// - `data` — Raw fuzzed bytes encoding positioner fields.
fn fuzz_positioner_placement(t: goosetest::Test&, data: const u8[:]) {
  guard data.len >= 12 else { return; }

  var pos = core::XdgPositioner {};

  if (data[0] & 1) == 0 {
    // compact sentinel-biased coordinates for dense edge exploration
    pos.anchor_rect = geom::rect(
      decode_coord(data[1]),
      decode_coord(data[2]),
      decode_coord(data[3]),
      decode_coord(data[4]),
    );
    pos.width = decode_coord(data[5]);
    pos.height = decode_coord(data[6]);
    pos.offset_x = decode_coord(data[7]);
    pos.offset_y = decode_coord(data[8]);
    pos.anchor = data[9] & 15;
    pos.gravity = data[10] & 15;
    pos.constraint_adjustment = data[11];
  } else if data.len >= 45 {
    // full 32-bit raw fields
    var r = binary::reader(data[1..]);
    let ax, _ = binary::read_i32le(r);
    let ay, _ = binary::read_i32le(r);
    let aw, _ = binary::read_i32le(r);
    let ah, _ = binary::read_i32le(r);
    let w, _ = binary::read_i32le(r);
    let h, _ = binary::read_i32le(r);
    let ox, _ = binary::read_i32le(r);
    let oy, _ = binary::read_i32le(r);
    let anchor, _ = binary::read_u32le(r);
    let gravity, _ = binary::read_u32le(r);
    let constraint, _ = binary::read_u32le(r);

    pos.anchor_rect = geom::rect(ax, ay, aw, ah);
    pos.width = w;
    pos.height = h;
    pos.offset_x = ox;
    pos.offset_y = oy;
    pos.anchor = anchor;
    pos.gravity = gravity;
    pos.constraint_adjustment = constraint;
  } else {
    return;
  }

  let got_x, got_y = core::popup_position(pos);
  let exp_x, exp_y = expected_popup_position(pos);
  t.assert_eq(exp_x, got_x);
  t.assert_eq(exp_y, got_y);

  // a parent entirely on the output admits a fitting placement even at extreme offsets
  if pos.width > 0 {
    let axis = core::Axis {
      origin: 32,
      parent: 64,
      extent: 128
    };
    let flags = pos.constraint_adjustment | xdg::POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X |
      xdg::POSITIONER_CONSTRAINT_ADJUSTMENT_RESIZE_X;
    let x, width = core::constrain_axis(got_x, got_y, pos.width, axis, flags);
    t.assert_true(width > 0 && width <= pos.width);
    t.assert_true(x >= - 32 && (x as i64) + width <= 96);
    t.assert_true(x <= 64 && (x as i64) + width >= 0);
  }
}

// Queues one `xdg_positioner` setter request from a 5-byte command chunk and updates `model`.
//
// **Parameters**
//
// - `session` — Synthetic client session accumulating outbound requests.
// - `model` — Oracle model tracking validity and expected positioner state.
// - `cmd` — Five-byte command slice `(op, a, b, c, d)`.
//
// **Returns**
//
// `true` when the command requests popup attachment (`op == 6`), `false` otherwise.
fn queue_positioner_setter(session: harness::Session&, model: PositionerModel&, cmd: const u8[:]) -> bool {
  let op = cmd[0] & 7;
  let a = decode_coord(cmd[1]);
  let b = decode_coord(cmd[2]);

  match op {
    0 => {
      xdg_req::req_positioner_set_size(session.req, model.pos_id, a, b);
      if a > 0 && b > 0 {
        model.expected.width = a;
        model.expected.height = b;
        model.expected.has_size = true;
      } else {
        model.expect_error = true;
      }
    },
    1 => {
      let c = decode_coord(cmd[3]);
      let d = decode_coord(cmd[4]);
      xdg_req::req_positioner_set_anchor_rect(session.req, model.pos_id, a, b, c, d);
      if c > 0 && d > 0 {
        model.expected.anchor_rect = geom::rect(a, b, c, d);
        model.expected.has_anchor_rect = true;
      } else {
        model.expect_error = true;
      }
    },
    2 => {
      xdg_req::req_positioner_set_offset(session.req, model.pos_id, a, b);
      model.expected.offset_x = a;
      model.expected.offset_y = b;
    },
    3 => {
      let anchor = (cmd[1] & 15) as u32;
      xdg_req::req_positioner_set_anchor(session.req, model.pos_id, anchor);
      if anchor <= xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT { model.expected.anchor = anchor; } else {
        model.expect_error = true;
      }
    },
    4 => {
      let gravity = (cmd[1] & 15) as u32;
      xdg_req::req_positioner_set_gravity(session.req, model.pos_id, gravity);
      if gravity <= xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT { model.expected.gravity = gravity; } else {
        model.expect_error = true;
      }
    },
    5 => {
      let adj = cmd[1] as u32;
      xdg_req::req_positioner_set_constraint_adjustment(session.req, model.pos_id, adj);
      model.expected.constraint_adjustment = adj;
    },
    6 => { return true; },
    _ => {
      xdg_req::req_positioner_destroy(session.req, model.pos_id);
      model.done = true;
    },
  }

  return false;
}

// Verifies popup configure coordinates or protocol error after attaching with `model`.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `session` — Synthetic client session holding decoded events.
// - `model` — Expected positioner state and error expectation.
// - `role_id` — Newly created `xdg_popup` wire ID.
fn verify_popup_outcome<C>(
  t: C&,
  session: const harness::Session&,
  model: PositionerModel&,
  role_id: u32,
) {
  if model.expect_error {
    t.assert_true(session.has_error);
    return;
  }

  t.assert_false(session.has_error);
  t.assert_true(session.popup_configures.len > 0);
  let last = session.popup_configures[session.popup_configures.len - 1];
  let exp_x, exp_y = core::popup_position(model.expected);
  t.assert_eq(role_id, last.role_id);
  t.assert_eq(exp_x, last.x);
  t.assert_eq(exp_y, last.y);
  t.assert_eq(model.expected.width, last.width);
  t.assert_eq(model.expected.height, last.height);
}

// Exercises `xdg_positioner` request validation and `xdg_surface.get_popup` configure invariants.
//
// **Parameters**
//
// - `t` — Test context for protocol error, configure, and teardown assertions.
// - `data` — Raw fuzzed sequence of positioner setters and popup creation triggers.
fn fuzz_positioner_protocol(t: goosetest::Test&, data: const u8[:]) {
  guard data.len >= 5 else { return; }

  let prev_log = log::get_level();
  log::set_level(log::Level.Off);
  defer log::set_level(prev_log);

  var srv = wire::Server {};
  srv.manual_clock = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var session = harness::Session {};

  harness::open_session(t, srv, rx, tx, state, session);
  let parent, _ = harness::create_configured_toplevel(t, srv, rx, tx, state, session);

  let pos_id = harness::alloc_id(session);
  xdg_req::req_wm_base_create_positioner(session.req, session.wm_base, pos_id);

  var model = PositionerModel {
    pos_id: pos_id,
    parent_xdg_id: parent.xdg_id,
    ..
  };

  var offset: i64 = 0;
  var steps: i64 = 0;
  while offset + 5 <= data.len && steps < MAX_POS_STEPS && !model.done {
    let want_popup = queue_positioner_setter(session, model, data[offset..offset + 5]);
    offset += 5;
    steps += 1;

    if want_popup {
      let popup_ids = harness::create_xdg_surface(session);
      let role_id = harness::alloc_id(session);
      harness::track(session, role_id, harness::TrackKind.Popup);
      xdg_req::req_surface_get_popup(session.req, popup_ids.xdg_id, role_id, model.parent_xdg_id, model.pos_id);
      wl_req::req_surface_commit(session.req, popup_ids.wl_id);

      if !core::is_positioner_complete(model.expected) {
        model.expect_error = true;
      }

      let _ = harness::flush(srv, rx, tx, state, session);
      verify_popup_outcome(t, session, model, role_id);
      model.done = true;
    } else if model.expect_error && !model.done {
      let _ = harness::flush(srv, rx, tx, state, session);
      t.assert_true(session.has_error);
      model.done = true;
    }
  }

  if session.req.len > 0 {
    let _ = harness::flush(srv, rx, tx, state, session);
  }

  core::disconnect_client(srv, rx, tx, state, session.slot);

  // disconnecting must reclaim every positioner, surface, popup, and wire object
  t.assert_eq(0, core::object_count(state));
  t.assert_eq(0, wire::object_count(srv));
  t.assert_eq(0, srv.live_clients);
}
