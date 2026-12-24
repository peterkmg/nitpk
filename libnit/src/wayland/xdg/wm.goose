// Lifecycle and request dispatch for xdg_wm_base.
namespace wayland;

// Core xdg_wm_base entity tracking live child xdg_surface count for defunct_surfaces checks.
struct XdgWmBase {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  live_surfaces: i32 = 0,
}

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
fn create_wm_base(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  new_id: u32,
  version: u32,
) {
  let handle = state.wm_bases.next_handle();

  guard srv.bind_object(tx, client_slot, new_id, server::Object.XdgWmBase {
    slot: handle.slot, gen: handle.gen
  }, version);

  state.wm_bases.commit_slot(XdgWmBase {
    active: true,
    gen: handle.gen,
    client_slot: client_slot,
    object_id: new_id,
    ..
  });
}

// Destroys an `xdg_wm_base` object, posting `defunct_surfaces` if any `xdg_surface` still uses it.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `xdg_wm_base` pool.
// - `call` — Request metadata targeting the `xdg_wm_base` to destroy.
fn destroy_wm_base(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  let wm_base = state.wm_bases.live_slot(call.handle);
  guard wm_base;

  guard wm_base.live_surfaces == 0 else {
    post_error(
      srv,
      tx,
      call,
      xdg::WM_BASE_ERROR_DEFUNCT_SURFACES,
      "xdg_wm_base destroyed while xdg_surfaces are still alive",
    );

    return;
  }

  state.wm_bases.release_slot(call.handle);
  srv.destroy_object(tx, call.client_slot, call.obj_id, true);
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
fn wm_error_target(state: State&, xdg_handle: ds::Handle, fallback_id: u32) -> u32 {
  let xdg_surface = state.xdg_surfaces.live_slot(xdg_handle);
  guard xdg_surface else { return fallback_id; }

  let wm_base = state.wm_bases.live_slot(xdg_surface.wm_base);
  return if wm_base { wm_base.object_id } else { fallback_id };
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
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::WM_BASE_REQ_DESTROY => {
      guard xdg::decode_wm_base_destroy(reader) else { return DispatchResult.BadArgs; }

      srv.destroy_wm_base(tx, state, call);
    },
    xdg::WM_BASE_REQ_CREATE_POSITIONER => {
      let req, ok = xdg::decode_wm_base_create_positioner(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.create_positioner(tx, state, call, req.id);
    },
    xdg::WM_BASE_REQ_GET_XDG_SURFACE => {
      let req, ok = xdg::decode_wm_base_get_xdg_surface(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.create_xdg_surface(tx, state, call, req);
    },
    xdg::WM_BASE_REQ_PONG => {
      let _, ok = xdg::decode_wm_base_pong(reader);
      guard ok else { return DispatchResult.BadArgs; }
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
