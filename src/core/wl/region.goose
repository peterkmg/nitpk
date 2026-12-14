// Lifecycle handlers and dispatcher for wl_region.
namespace core;

// Allocates a `wl_region` entity and binds `new_id` in the client's wire object table.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the region pool.
// - `call` — Request metadata for the owning `wl_compositor` (supplies `client_slot` and `version`).
// - `new_id` — Newly allocated client object ID for `wl_region`.
fn create_region(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_id: u32) {
  let handle = next_handle(state.regions, state.free_regions);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    new_id,
    wire::Object.Region { slot: handle.slot, gen: handle.gen },
    call.version,
  );

  commit_slot(
    state.regions,
    state.free_regions,
    state.live_regions,
    RegionResource {
      active: true,
      gen: handle.gen,
      client_slot: call.client_slot,
      object_id: new_id,
      ..
    },
  );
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
fn release_region(state: State&, handle: Handle) -> bool {
  guard is_live(state.regions, handle) else { return false; }

  geom::clear_region(state.regions[handle.slot].value);
  release_slot(state.regions, state.free_regions, state.live_regions, handle);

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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  var area = geom::Rect {};
  let op = match call.opcode {
    wl::REGION_REQ_DESTROY => {
      guard wl::decode_region_destroy(reader) else { return DispatchResult.BadArgs; }

      if release_region(state, call.handle) {
        wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
      }

      return DispatchResult.Ok;
    },
    wl::REGION_REQ_ADD => {
      let req, ok = wl::decode_region_add(reader);
      guard ok else { return DispatchResult.BadArgs; }

      area = geom::rect(req.x, req.y, req.width, req.height);
      geom::RegionOp.Add
    },
    wl::REGION_REQ_SUBTRACT => {
      let req, ok = wl::decode_region_subtract(reader);
      guard ok else { return DispatchResult.BadArgs; }

      area = geom::rect(req.x, req.y, req.width, req.height);
      geom::RegionOp.Subtract
    },
    _ => { return DispatchResult.BadOpcode; },
  };

  guard is_live(state.regions, call.handle) else { return DispatchResult.Ok; }

  let value .= state.regions[call.handle.slot].value;
  if !geom::apply_region_rect(value, op, area) {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot store region");
  }

  return DispatchResult.Ok;
}
