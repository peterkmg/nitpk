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
  let h = peek_next_handle(state.regions, state.free_regions);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    new_id,
    wire::Object.Region { slot: h.slot, gen: h.gen },
    call.version,
  );

  commit_slot(
    state.regions,
    state.free_regions,
    state.live_regions,
    Region {
      active: true,
      gen: h.gen,
      client_slot: call.client_slot,
      object_id: new_id,
    },
  );
}

// Destroys a `wl_region` entity and removes its wire object entry.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the region pool.
// - `call` — Request metadata targeting the `wl_region` to destroy.
fn destroy_region(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  // if region handle is stale, do nothing
  guard has_slot(state.regions, call.handle);

  release_handle_slot(state.regions, state.free_regions, state.live_regions, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
}

// Decodes and executes `wl_region` requests (`destroy`, `add`, `subtract`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `wl_region` object and entity handle.
// - `r` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_region(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  r: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::REGION_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, report bad args
      guard wl::decode_region_destroy(r) else { return DispatchResult.BadArgs; }

      destroy_region(srv, tx, state, call);
    },
    wl::REGION_REQ_ADD => {
      let _, ok = wl::decode_region_add(r);

      // if add payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }
    },
    wl::REGION_REQ_SUBTRACT => {
      let _, ok = wl::decode_region_subtract(r);

      // if subtract payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
