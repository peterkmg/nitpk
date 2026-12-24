// Lifecycle, placement math, and request dispatch for xdg_positioner.
namespace wayland;

// Core xdg_positioner entity storing popup size, anchor rect, gravity, and offset rules.
struct XdgPositioner {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  width: i32 = 0,
  height: i32 = 0,
  anchor_rect: geom::Rect = geom::Rect {},
  anchor: u32 = 0,
  gravity: u32 = 0,
  constraint_adjustment: u32 = 0,
  offset_x: i32 = 0,
  offset_y: i32 = 0,
  has_size: bool = false,
  has_anchor_rect: bool = false,
}

// Allocates an `xdg_positioner` entity and binds `new_id` in the client's wire object table.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the positioner pool.
// - `call` — Request metadata for the owning `xdg_wm_base` (supplies `client_slot` and `version`).
// - `new_id` — Newly allocated client object ID for `xdg_positioner`.
fn create_positioner(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_id: u32) {
  let handle = state.positioners.next_handle();

  guard srv.bind_object(tx, call.client_slot, new_id, server::Object.XdgPositioner {
    slot: handle.slot, gen: handle.gen
  }, call.version);

  state.positioners.commit_slot(XdgPositioner {
    active: true,
    gen: handle.gen,
    client_slot: call.client_slot,
    object_id: new_id,
    ..
  });
}

// Destroys an `xdg_positioner` entity and removes its wire object entry.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the positioner pool.
// - `call` — Request metadata targeting the `xdg_positioner` to destroy.
fn destroy_positioner(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  guard state.positioners.is_live(call.handle);

  state.positioners.release_slot(call.handle);
  srv.destroy_object(tx, call.client_slot, call.obj_id, true);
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
fn popup_position(positioner: XdgPositioner&) -> i32, i32 {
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

  return geom::clamp_i32(popup_x), geom::clamp_i32(popup_y);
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
fn dispatch_positioner_geometry(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::POSITIONER_REQ_SET_SIZE => {
      let req, ok = xdg::decode_positioner_set_size(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let positioner = state.positioners.live_slot(call.handle);
      guard positioner else { return DispatchResult.Ok; }

      guard req.width > 0 && req.height > 0 else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "positioner size must be positive");
        return DispatchResult.Ok;
      }

      positioner.width = req.width;
      positioner.height = req.height;
      positioner.has_size = true;
    },
    xdg::POSITIONER_REQ_SET_ANCHOR_RECT => {
      let req, ok = xdg::decode_positioner_set_anchor_rect(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let positioner = state.positioners.live_slot(call.handle);
      guard positioner else { return DispatchResult.Ok; }

      guard req.width > 0 && req.height > 0 else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "positioner anchor rect size must be positive");
        return DispatchResult.Ok;
      }

      positioner.anchor_rect = geom::Rect { x: req.x, y: req.y, width: req.width, height: req.height };
      positioner.has_anchor_rect = true;
    },
    xdg::POSITIONER_REQ_SET_OFFSET => {
      let req, ok = xdg::decode_positioner_set_offset(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let positioner = state.positioners.live_slot(call.handle);
      guard positioner else { return DispatchResult.Ok; }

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
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::POSITIONER_REQ_DESTROY => {
      guard xdg::decode_positioner_destroy(reader) else { return DispatchResult.BadArgs; }

      srv.destroy_positioner(tx, state, call);
    },
    xdg::POSITIONER_REQ_SET_ANCHOR => {
      let req, ok = xdg::decode_positioner_set_anchor(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let positioner = state.positioners.live_slot(call.handle);
      guard positioner else { return DispatchResult.Ok; }

      guard req.anchor <= xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "invalid positioner anchor");
        return DispatchResult.Ok;
      }

      positioner.anchor = req.anchor;
    },
    xdg::POSITIONER_REQ_SET_GRAVITY => {
      let req, ok = xdg::decode_positioner_set_gravity(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let positioner = state.positioners.live_slot(call.handle);
      guard positioner else { return DispatchResult.Ok; }

      guard req.gravity <= xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT else {
        post_error(srv, tx, call, xdg::POSITIONER_ERROR_INVALID_INPUT, "invalid positioner gravity");
        return DispatchResult.Ok;
      }

      positioner.gravity = req.gravity;
    },
    xdg::POSITIONER_REQ_SET_CONSTRAINT_ADJUSTMENT => {
      let req, ok = xdg::decode_positioner_set_constraint_adjustment(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let positioner = state.positioners.live_slot(call.handle);
      guard positioner else { return DispatchResult.Ok; }

      positioner.constraint_adjustment = req.constraint_adjustment;
    },
    _ => { return srv.dispatch_positioner_geometry(tx, state, call, reader); },
  }

  return DispatchResult.Ok;
}
