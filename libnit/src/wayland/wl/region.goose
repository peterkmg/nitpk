// Lifecycle handlers and dispatcher for wl_region.
namespace wayland;

// Core wl_region entity slot.
struct RegionResource {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  value: geom::Region = geom::Region {},
}

// Allocates a `wl_region` entity and binds `new_id` in the client's wire object table.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the region pool.
// - `call` — Request metadata for the owning `wl_compositor` (supplies `client_slot` and `version`).
// - `new_id` — Newly allocated client object ID for `wl_region`.
fn create_region(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_id: u32) {
  let handle = state.regions.next_handle();

  guard srv.bind_object(tx, call.client_slot, new_id, server::Object.Region {
    slot: handle.slot, gen: handle.gen
  }, call.version);

  state.regions.commit_slot(RegionResource {
    active: true,
    gen: handle.gen,
    client_slot: call.client_slot,
    object_id: new_id,
    ..
  });
}

// Releases the native value before recycling the protocol slot.
//
// **Parameters**
//
// - `state` — Owner of the region pool.
// - `handle` — Region being destroyed or disconnected.
//
// **Returns**
//
// `true` if the resource was released.
// `false` for a stale handle.
fn release_region(state: State&, handle: ds::Handle) -> bool {
  let region = state.regions.live_slot(handle);
  guard region else { return false; }

  region.value.clear_region();
  state.regions.release_slot(handle);

  return true;
}

// Decodes and executes `wl_region` requests (`destroy`, `add`, `subtract`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `wl_region` object and entity handle.
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok` after handling a valid request or ignoring a stale handle.
// `DispatchResult.BadArgs` for a malformed payload.
// `DispatchResult.BadOpcode` for an unknown request.
fn dispatch_region(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  var area = geom::Rect {};
  let op = match call.opcode {
    wl::REGION_REQ_DESTROY => {
      guard wl::decode_region_destroy(reader) else { return DispatchResult.BadArgs; }

      if state.release_region(call.handle) {
        srv.destroy_object(tx, call.client_slot, call.obj_id, true);
      }

      return DispatchResult.Ok;
    },
    wl::REGION_REQ_ADD => {
      let req, ok = wl::decode_region_add(reader);
      guard ok else { return DispatchResult.BadArgs; }

      area = geom::Rect { x: req.x, y: req.y, width: req.width, height: req.height };
      geom::RegionOp.Add
    },
    wl::REGION_REQ_SUBTRACT => {
      let req, ok = wl::decode_region_subtract(reader);
      guard ok else { return DispatchResult.BadArgs; }

      area = geom::Rect { x: req.x, y: req.y, width: req.width, height: req.height };
      geom::RegionOp.Subtract
    },
    _ => { return DispatchResult.BadOpcode; },
  };

  let region = state.regions.live_slot(call.handle);
  guard region else { return DispatchResult.Ok; }

  if !region.value.apply_region_rect(op, area) {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot store region");
  }

  return DispatchResult.Ok;
}
