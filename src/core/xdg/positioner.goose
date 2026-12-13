// Lifecycle, placement math, and request dispatch for xdg_positioner.
namespace core;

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
  let handle = peek_next_handle(state.positioners, state.free_positioners);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    new_id,
    wire::Object.XdgPositioner { slot: handle.slot, gen: handle.gen },
    call.version,
  );

  commit_slot(
    state.positioners,
    state.free_positioners,
    state.live_positioners,
    XdgPositioner {
      active: true,
      gen: handle.gen,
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
// - `positioner` — Positioner entity to check.
//
// **Returns**
//
// `true` if both `set_size` and `set_anchor_rect` have succeeded on `positioner`.
fn is_positioner_complete(positioner: XdgPositioner&) -> bool {
  positioner.has_size && positioner.has_anchor_rect
}

// Computes parent-relative popup `(x, y)` coordinates from an `xdg_positioner`'s anchor rect,
// anchor edge/corner, gravity, and offset using widened `i64` arithmetic clamped to `i32`.
//
// **Parameters**
//
// - `positioner` — Complete `xdg_positioner` entity supplying geometry and placement rules.
//
// **Returns**
//
// Clamped `(x, y)` popup top-left coordinates relative to the parent window geometry.
fn compute_popup_position(positioner: XdgPositioner&) -> i32, i32 {
  let left: i64 = positioner.anchor_rect.x;
  let top: i64 = positioner.anchor_rect.y;
  let anchor_width: i64 = positioner.anchor_rect.width;
  let anchor_height: i64 = positioner.anchor_rect.height;
  let popup_width: i64 = positioner.width;
  let popup_height: i64 = positioner.height;

  // resolve anchor point on the parent anchor rectangle (default/NONE uses center)
  let anchor_x: i64 = match positioner.anchor {
    xdg::POSITIONER_ANCHOR_LEFT,
    xdg::POSITIONER_ANCHOR_TOP_LEFT,
    xdg::POSITIONER_ANCHOR_BOTTOM_LEFT => left,
    xdg::POSITIONER_ANCHOR_RIGHT,
    xdg::POSITIONER_ANCHOR_TOP_RIGHT,
    xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT => left + anchor_width,
    _ => left + (anchor_width / 2),
  };

  let anchor_y: i64 = match positioner.anchor {
    xdg::POSITIONER_ANCHOR_TOP,
    xdg::POSITIONER_ANCHOR_TOP_LEFT,
    xdg::POSITIONER_ANCHOR_TOP_RIGHT => top,
    xdg::POSITIONER_ANCHOR_BOTTOM,
    xdg::POSITIONER_ANCHOR_BOTTOM_LEFT,
    xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT => top + anchor_height,
    _ => top + (anchor_height / 2),
  };

  // shift popup top-left relative to anchor point according to gravity (default/NONE centers)
  let gravity_x: i64 = match positioner.gravity {
    xdg::POSITIONER_GRAVITY_RIGHT,
    xdg::POSITIONER_GRAVITY_TOP_RIGHT,
    xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT => 0,
    xdg::POSITIONER_GRAVITY_LEFT,
    xdg::POSITIONER_GRAVITY_TOP_LEFT,
    xdg::POSITIONER_GRAVITY_BOTTOM_LEFT => -popup_width,
    _ => -(popup_width / 2),
  };

  let gravity_y: i64 = match positioner.gravity {
    xdg::POSITIONER_GRAVITY_BOTTOM,
    xdg::POSITIONER_GRAVITY_BOTTOM_LEFT,
    xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT => 0,
    xdg::POSITIONER_GRAVITY_TOP,
    xdg::POSITIONER_GRAVITY_TOP_LEFT,
    xdg::POSITIONER_GRAVITY_TOP_RIGHT => -popup_height,
    _ => -(popup_height / 2),
  };

  let popup_x = anchor_x + gravity_x + positioner.offset_x;
  let popup_y = anchor_y + gravity_y + positioner.offset_y;

  return clamp_i32(popup_x), clamp_i32(popup_y);
}

// Updates validated geometry properties (`size` and `anchor_rect`) on an `xdg_positioner`.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the positioner pool.
// - `call` — Request metadata targeting the `xdg_positioner` object and entity handle.
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn apply_positioner_geometry(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::POSITIONER_REQ_SET_SIZE => {
      let req, ok = xdg::decode_positioner_set_size(reader);

      // if set_size payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle) else { return DispatchResult.Ok; }

      // if width or height is <= 0, post invalid_input error
      guard req.width > 0 && req.height > 0 else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "positioner size must be positive");
        return DispatchResult.Ok;
      }

      let positioner .= state.positioners[call.handle.slot];
      positioner.width = req.width;
      positioner.height = req.height;
      positioner.has_size = true;
    },
    xdg::POSITIONER_REQ_SET_ANCHOR_RECT => {
      let req, ok = xdg::decode_positioner_set_anchor_rect(reader);

      // if set_anchor_rect payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle) else { return DispatchResult.Ok; }

      // if anchor rect width or height is <= 0, post invalid_input error
      guard req.width > 0 && req.height > 0 else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "positioner anchor rect size must be positive");
        return DispatchResult.Ok;
      }

      let positioner .= state.positioners[call.handle.slot];
      positioner.anchor_rect = make_rect(req.x, req.y, req.width, req.height);
      positioner.has_anchor_rect = true;
    },
    xdg::POSITIONER_REQ_SET_OFFSET => {
      let req, ok = xdg::decode_positioner_set_offset(reader);

      // if set_offset payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle) else { return DispatchResult.Ok; }

      let positioner .= state.positioners[call.handle.slot];
      positioner.offset_x = req.x;
      positioner.offset_y = req.y;
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Decodes and executes `xdg_positioner` requests (`destroy` and placement property setters).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_positioner` object and entity handle.
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_positioner(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::POSITIONER_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, report bad args
      guard xdg::decode_positioner_destroy(reader) else { return DispatchResult.BadArgs; }

      destroy_positioner(srv, tx, state, call);
    },
    xdg::POSITIONER_REQ_SET_ANCHOR => {
      let req, ok = xdg::decode_positioner_set_anchor(reader);

      // if set_anchor payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle) else { return DispatchResult.Ok; }

      // if anchor enum is out of range, post invalid_input error
      guard req.anchor <= xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "invalid positioner anchor");
        return DispatchResult.Ok;
      }

      state.positioners[call.handle.slot].anchor = req.anchor;
    },
    xdg::POSITIONER_REQ_SET_GRAVITY => {
      let req, ok = xdg::decode_positioner_set_gravity(reader);

      // if set_gravity payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle) else { return DispatchResult.Ok; }

      // if gravity enum is out of range, post invalid_input error
      guard req.gravity <= xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "invalid positioner gravity");
        return DispatchResult.Ok;
      }

      state.positioners[call.handle.slot].gravity = req.gravity;
    },
    xdg::POSITIONER_REQ_SET_CONSTRAINT_ADJUSTMENT => {
      let req, ok = xdg::decode_positioner_set_constraint_adjustment(reader);

      // if set_constraint_adjustment payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      // if positioner handle is stale, do nothing
      guard has_slot(state.positioners, call.handle) else { return DispatchResult.Ok; }

      state.positioners[call.handle.slot].constraint_adjustment = req.constraint_adjustment;
    },
    _ => { return apply_positioner_geometry(srv, tx, state, call, reader); },
  }

  return DispatchResult.Ok;
}
