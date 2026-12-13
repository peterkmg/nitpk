// Lifecycle and request dispatch for xdg_wm_base.
namespace core;

// Allocates an `xdg_wm_base` entity and binds `new_id` in the client's wire object table.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `xdg_wm_base` pool.
// - `client_slot` — Owning client slot index.
// - `new_id` — Newly allocated client object ID for `xdg_wm_base`.
// - `version` — Negotiated `xdg_wm_base` interface version.
fn create_wm_base(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, client_slot: i32, new_id: u32, version: u32) {
  let handle = peek_next_handle(state.wm_bases, state.free_wm_bases);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    client_slot,
    new_id,
    wire::Object.XdgWmBase { slot: handle.slot, gen: handle.gen },
    version,
  );

  commit_slot(
    state.wm_bases,
    state.free_wm_bases,
    state.live_wm_bases,
    XdgWmBase {
      active: true,
      gen: handle.gen,
      client_slot: client_slot,
      object_id: new_id,
      ..
    },
  );
}

// Destroys an `xdg_wm_base` object, posting `defunct_surfaces` if any `xdg_surface` still uses it.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `xdg_wm_base` pool.
// - `call` — Request metadata targeting the `xdg_wm_base` to destroy.
fn destroy_wm_base(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  // if wm_base handle is stale, do nothing
  guard has_slot(state.wm_bases, call.handle);

  // if any xdg_surface created from this wm_base is still alive, post defunct_surfaces error
  guard state.wm_bases[call.handle.slot].live_surfaces == 0 else {
    post_error(
      srv,
      tx,
      call,
      xdg::WM_BASE_ERROR_DEFUNCT_SURFACES,
      "xdg_wm_base destroyed while xdg_surfaces are still alive",
    );
    return;
  }

  release_handle_slot(state.wm_bases, state.free_wm_bases, state.live_wm_bases, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
}

// Resolves the owning `xdg_wm_base` object ID for posting `wm_base` protocol errors.
//
// **Parameters**
//
// - `state` — Core state owning `xdg_surface` and `wm_base` pools.
// - `xdg_handle` — Handle to the `xdg_surface` whose `wm_base` is looked up.
// - `fallback_id` — Object ID returned when `xdg_handle` or its `wm_base` is no longer active.
//
// **Returns**
//
// Owning `xdg_wm_base` object ID if active, otherwise `fallback_id`.
fn wm_error_target(state: State&, xdg_handle: Handle, fallback_id: u32) -> u32 {
  if !has_slot(state.xdg_surfaces, xdg_handle) {
    return fallback_id;
  }

  let wm_handle = state.xdg_surfaces[xdg_handle.slot].wm_base;

  return if has_slot(state.wm_bases, wm_handle) {
    state.wm_bases[wm_handle.slot].object_id
  } else {
    fallback_id
  };
}

// Decodes and executes `xdg_wm_base` requests (`destroy`, `create_positioner`, `get_xdg_surface`, `pong`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_wm_base` object and entity handle.
// - `reader` — Payload reader positioned at the request arguments.
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_wm_base(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::WM_BASE_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, report bad args
      guard xdg::decode_wm_base_destroy(reader) else { return DispatchResult.BadArgs; }

      destroy_wm_base(srv, tx, state, call);
    },
    xdg::WM_BASE_REQ_CREATE_POSITIONER => {
      let req, ok = xdg::decode_wm_base_create_positioner(reader);

      // if create_positioner payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      create_positioner(srv, tx, state, call, req.id);
    },
    xdg::WM_BASE_REQ_GET_XDG_SURFACE => {
      let req, ok = xdg::decode_wm_base_get_xdg_surface(reader);

      // if get_xdg_surface payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      create_xdg_surface(srv, tx, state, call, req);
    },
    xdg::WM_BASE_REQ_PONG => {
      let _, ok = xdg::decode_wm_base_pong(reader);

      // if pong payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
