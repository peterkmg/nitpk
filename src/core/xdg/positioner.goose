// Lifecycle, placement math, and request dispatch for xdg_positioner.
namespace core;

const I32_MIN: i64 = -2147483648;
const I32_MAX: i64 = 2147483647;

// Allocates an `xdg_positioner` entity and binds `new_id` in the client's wire object table.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the positioner pool.
// - `call` — Request metadata for the owning `xdg_wm_base` (supplies `client_slot` and `version`).
// - `new_id` — Newly allocated client object ID for `xdg_positioner`.
fn create_positioner(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_id: u32) {
  let h = peek_next_handle(state.positioners, state.free_positioners);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    new_id,
    wire::Object.XdgPositioner { slot: h.slot, gen: h.gen },
    call.version,
  );

  commit_slot(
    state.positioners,
    state.free_positioners,
    state.live_positioners,
    XdgPositioner {
      active: true,
      gen: h.gen,
      client_slot: call.client_slot,
      object_id: new_id,
      ..
    },
  );
}

// Destroys an `xdg_positioner` entity and removes its wire object entry.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the positioner pool.
// - `call` — Request metadata targeting the `xdg_positioner` to destroy.
fn destroy_positioner(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  // if positioner handle is stale, do nothing
  guard has_slot(state.positioners, call.handle);

  release_handle_slot(state.positioners, state.free_positioners, state.live_positioners, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
}

// Reports whether an `xdg_positioner` has both required fields (`size` and `anchor_rect`) set.
//
// **Parameters**
//
// - `pos` — Positioner entity to check.
//
// **Returns**
//
// `true` if both `set_size` and `set_anchor_rect` have succeeded on `pos`.
fn is_positioner_complete(pos: XdgPositioner&) -> bool {
  pos.has_size && pos.has_anchor_rect
}

// Clamps a widened `i64` coordinate into the signed 32-bit Wayland coordinate range.
//
// **Parameters**
//
// - `v` — Widened coordinate value computed in `i64` to avoid debug overflow traps.
//
// **Returns**
//
// `v` clamped to `[I32_MIN, I32_MAX]` as `i32`.
fn clamp_i32(v: i64) -> i32 {
  if v < I32_MIN {
    return I32_MIN as i32;
  }

  if v > I32_MAX {
    return I32_MAX as i32;
  }

  return v as i32;
}

// Computes parent-relative popup `(x, y)` coordinates from an `xdg_positioner`'s anchor rect,
// anchor edge/corner, gravity, and offset using widened `i64` arithmetic clamped to `i32`.
//
// **Parameters**
//
// - `pos` — Complete `xdg_positioner` entity supplying geometry and placement rules.
//
// **Returns**
//
// Clamped `(x, y)` popup top-left coordinates relative to the parent window geometry.
fn compute_popup_pos(pos: XdgPositioner&) -> i32, i32 {
  let ax_base: i64 = pos.anchor_rect.x;
  let ay_base: i64 = pos.anchor_rect.y;
  let aw: i64 = pos.anchor_rect.width;
  let ah: i64 = pos.anchor_rect.height;
  let pw: i64 = pos.width;
  let ph: i64 = pos.height;

  // resolve anchor point on the parent anchor rectangle (default/NONE uses center)
  let anchor_x: i64 = match pos.anchor {
    xdg::POSITIONER_ANCHOR_LEFT,
    xdg::POSITIONER_ANCHOR_TOP_LEFT,
    xdg::POSITIONER_ANCHOR_BOTTOM_LEFT => ax_base,
    xdg::POSITIONER_ANCHOR_RIGHT,
    xdg::POSITIONER_ANCHOR_TOP_RIGHT,
    xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT => ax_base + aw,
    _ => ax_base + (aw / 2),
  };

  let anchor_y: i64 = match pos.anchor {
    xdg::POSITIONER_ANCHOR_TOP,
    xdg::POSITIONER_ANCHOR_TOP_LEFT,
    xdg::POSITIONER_ANCHOR_TOP_RIGHT => ay_base,
    xdg::POSITIONER_ANCHOR_BOTTOM,
    xdg::POSITIONER_ANCHOR_BOTTOM_LEFT,
    xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT => ay_base + ah,
    _ => ay_base + (ah / 2),
  };

  // shift popup top-left relative to anchor point according to gravity (default/NONE centers)
  let grav_dx: i64 = match pos.gravity {
    xdg::POSITIONER_GRAVITY_RIGHT,
    xdg::POSITIONER_GRAVITY_TOP_RIGHT,
    xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT => 0,
    xdg::POSITIONER_GRAVITY_LEFT,
    xdg::POSITIONER_GRAVITY_TOP_LEFT,
    xdg::POSITIONER_GRAVITY_BOTTOM_LEFT => -pw,
    _ => -(pw / 2),
  };

  let grav_dy: i64 = match pos.gravity {
    xdg::POSITIONER_GRAVITY_BOTTOM,
    xdg::POSITIONER_GRAVITY_BOTTOM_LEFT,
    xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT => 0,
    xdg::POSITIONER_GRAVITY_TOP,
    xdg::POSITIONER_GRAVITY_TOP_LEFT,
    xdg::POSITIONER_GRAVITY_TOP_RIGHT => -ph,
    _ => -(ph / 2),
  };

  let px = anchor_x + grav_dx + pos.offset_x;
  let py = anchor_y + grav_dy + pos.offset_y;

  return clamp_i32(px), clamp_i32(py);
}

// Updates validated geometry properties (`size` and `anchor_rect`) on an `xdg_positioner`.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the positioner pool.
// - `call` — Request metadata targeting the `xdg_positioner` object and entity handle.
// - `r` — Payload reader positioned at the request arguments.
fn apply_positioner_geom(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, r: binary::Reader&) {
  match call.opcode {
    xdg::POSITIONER_REQ_SET_SIZE => {
      let req, ok = xdg::decode_positioner_set_size(r);

      // if set_size payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle);

      // if width or height is <= 0, post invalid_input error
      guard req.width > 0 && req.height > 0 else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "positioner size must be positive");
        return;
      }

      let pos .= state.positioners[call.handle.slot];
      pos.width = req.width;
      pos.height = req.height;
      pos.has_size = true;
    },
    xdg::POSITIONER_REQ_SET_ANCHOR_RECT => {
      let req, ok = xdg::decode_positioner_set_anchor_rect(r);

      // if set_anchor_rect payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle);

      // if anchor rect width or height is <= 0, post invalid_input error
      guard req.width > 0 && req.height > 0 else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "positioner anchor rect size must be positive");
        return;
      }

      let pos .= state.positioners[call.handle.slot];
      pos.anchor_rect = Rect {
        x: req.x,
        y: req.y,
        width: req.width,
        height: req.height
      };

      pos.has_anchor_rect = true;
    },
    _ => bad_opcode(srv, tx, call),
  }
}

// Updates validated enum properties (`anchor` and `gravity`) on an `xdg_positioner`.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the positioner pool.
// - `call` — Request metadata targeting the `xdg_positioner` object and entity handle.
// - `r` — Payload reader positioned at the request arguments.
fn apply_positioner_enum(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, r: binary::Reader&) {
  match call.opcode {
    xdg::POSITIONER_REQ_SET_ANCHOR => {
      let req, ok = xdg::decode_positioner_set_anchor(r);
      // if set_anchor payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }
      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle);

      // if anchor enum is out of range, post invalid_input error
      guard req.anchor <= xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "invalid positioner anchor");
        return;
      }

      state.positioners[call.handle.slot].anchor = req.anchor;
    },
    xdg::POSITIONER_REQ_SET_GRAVITY => {
      let req, ok = xdg::decode_positioner_set_gravity(r);

      // if set_gravity payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle);

      // if gravity enum is out of range, post invalid_input error
      guard req.gravity <= xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "invalid positioner gravity");
        return;
      }

      state.positioners[call.handle.slot].gravity = req.gravity;
    },
    _ => apply_positioner_geom(srv, tx, state, call, r),
  }
}

// Decodes and executes `xdg_positioner` requests (`destroy` and placement property setters).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_positioner` object and entity handle.
// - `r` — Payload reader positioned at the request arguments.
fn dispatch_positioner(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, r: binary::Reader&) {
  match call.opcode {
    xdg::POSITIONER_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, post invalid_method error
      guard xdg::decode_positioner_destroy(r) else {
        bad_args(srv, tx, call);
        return;
      }

      destroy_positioner(srv, tx, state, call);
    },
    xdg::POSITIONER_REQ_SET_CONSTRAINT_ADJUSTMENT => {
      let req, ok = xdg::decode_positioner_set_constraint_adjustment(r);

      // if set_constraint_adjustment payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle);

      state.positioners[call.handle.slot].constraint_adjustment = req.constraint_adjustment;
    },
    xdg::POSITIONER_REQ_SET_OFFSET => {
      let req, ok = xdg::decode_positioner_set_offset(r);

      // if set_offset payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle);

      let pos .= state.positioners[call.handle.slot];
      pos.offset_x = req.x;
      pos.offset_y = req.y;
    },
    _ => apply_positioner_enum(srv, tx, state, call, r),
  }
}
