// Lifecycle handlers and dispatchers for wl_compositor and wl_surface.
namespace core;

// Allocates a `wl_surface` entity and binds `new_id` in the client's wire object table.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the surface pool.
// - `call` — Request metadata for the owning `wl_compositor` (supplies `client_slot` and `version`).
// - `new_id` — Newly allocated client object ID for `wl_surface`.
fn create_surface(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_id: u32) {
  let h = peek_next_handle(state.surfaces, state.free_surfaces);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    new_id,
    wire::Object.Surface { slot: h.slot, gen: h.gen },
    call.version,
  );

  commit_slot(
    state.surfaces,
    state.free_surfaces,
    state.live_surfaces,
    Surface {
      active: true,
      gen: h.gen,
      client_slot: call.client_slot,
      object_id: new_id,
      ..
    },
  );
}

// Destroys a `wl_surface` after verifying no `xdg_surface` still references it,
// retires any uncommitted frame callbacks (`delete_id` without `done`), and frees the wire entry.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the surface pool.
// - `call` — Request metadata targeting the `wl_surface` to destroy.
fn destroy_surface(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  // if surface handle is stale, do nothing
  guard has_slot(state.surfaces, call.handle);

  // if an xdg_surface still references this surface, post defunct_role_object error
  guard !is_valid(state.surfaces[call.handle.slot].xdg_surface) else {
    post_error(
      srv,
      tx,
      call,
      wl::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT,
      "wl_surface destroyed before its xdg_surface role",
    );

    return;
  }

  let surf .= state.surfaces[call.handle.slot];

  // retire uncommitted frame callbacks from the wire table (delete_id without done)
  for i in surf.pending_frame_cbs.len {
    wire::destroy_object(srv, tx, call.client_slot, surf.pending_frame_cbs[i], true);
  }

  surf.pending_frame_cbs.clear();
  release_handle_slot(state.surfaces, state.free_surfaces, state.live_surfaces, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
}

// Registers a pending `wl_callback` for `wl_surface.frame` to fire on the next commit.
// Posts `no_memory` if `MAX_PENDING_FRAME_CBS` callbacks are already pending on the surface.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the surface pool.
// - `call` — Request metadata targeting the `wl_surface`.
// - `callback_id` — Newly allocated `wl_callback` object ID from the client.
fn request_surface_frame(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, callback_id: u32) {
  // if surface handle is stale, do nothing
  guard has_slot(state.surfaces, call.handle);

  // if pending frame callback queue is full, post no_memory error
  guard state.surfaces[call.handle.slot].pending_frame_cbs.len < MAX_PENDING_FRAME_CBS else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many pending frame callbacks");
    return;
  }

  // if callback object id fails to bind, error was already posted so return
  guard wire::bind_object(srv, tx, call.client_slot, callback_id, wire::Object.Callback, 1);

  let surf .= state.surfaces[call.handle.slot];
  surf.pending_frame_cbs.push(callback_id);
  surf.frame_generation = next_gen(surf.frame_generation);
}

// Validates `wl_surface.attach` buffer references; accepts null buffer `0` and rejects nonzero IDs
// with `invalid_object` until a buffer global (`wl_shm` / `dmabuf`) is advertised.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the surface pool.
// - `call` — Request metadata targeting the `wl_surface`.
// - `buffer_id` — Client-supplied `wl_buffer` object ID (`0` detaches any buffer).
fn attach_surface_buffer(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, buffer_id: u32) {
  // if surface handle is stale, do nothing
  guard has_slot(state.surfaces, call.handle);

  if buffer_id == 0 { return; }

  // no buffer global is advertised yet, so any nonzero buffer id is invalid
  post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown wl_buffer");
}

// Validates a nullable `wl_region` object ID passed to `set_opaque_region` or `set_input_region`,
// posting `invalid_object` if a nonzero ID is missing, defunct, or not a `wl_region`.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the surface and region pools.
// - `call` — Request metadata targeting the `wl_surface`.
// - `region_id` — Client-supplied `wl_region` object ID (`0` clears the region).
fn validate_surface_region(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, region_id: u32) {
  // if surface handle is stale, do nothing
  guard has_slot(state.surfaces, call.handle);

  if region_id == 0 { return; }

  let _, ok = resolve_object(srv, state, call.client_slot, region_id, ObjectKind.Region);

  // if region object id is missing, wrong type, or defunct, post invalid_object error
  guard ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid wl_region");
    return;
  }
}

// Authority for one pending callback list. Wire IDs can repeat even on the same surface.
struct FrameBatch {
  client: Handle,
  surface: Handle,
  generation: u32,
}

// Snapshots the pending callback list of a validated surface.
//
// **Parameters**
//
// - `srv` — Server owning the current connection.
// - `state` — Core surface pool.
// - `surface` — Live surface handle from request dispatch.
//
// **Returns**
//
// A value identifying this connection, surface and callback list.
fn frame_batch(srv: wire::Server&, state: State&, surface: Handle) -> FrameBatch {
  let surf .= state.surfaces[surface.slot];
  let slot = surf.client_slot;

  return FrameBatch {
    client: make_handle(slot, srv.clients[slot].gen),
    surface: surface,
    generation: surf.frame_generation,
  };
}

// Sends done and delete_id once for a still-current callback list.
//
// **Parameters**
//
// - `srv` — Server owning client slots and wire objects.
// - `tx` — Shared transmit byte pool.
// - `state` — Core surface pool.
// - `batch` — Authority captured before delivery.
fn complete_frame(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, batch: FrameBatch) {
  let slot = batch.client.slot;

  // a closing connection cannot receive normal events.
  guard has_slot(srv.clients, batch.client) && !srv.clients[slot].closing;
  guard has_slot(state.surfaces, batch.surface);

  let surf .= state.surfaces[batch.surface.slot];

  // a new frame request can reuse an already completed callback ID.
  guard surf.client_slot == slot && surf.frame_generation == batch.generation && surf.pending_frame_cbs.len > 0;

  let now_ms = (clock_ns() / 1_000_000) as! u32;
  for cb_id in surf.pending_frame_cbs {
    wl::send_callback_done(srv.out_buf, cb_id, now_ms);
    wire::queue_events(srv, tx, slot);
    wire::destroy_object(srv, tx, slot, cb_id, true);
  }
  surf.pending_frame_cbs.clear();
}

// Handles `wl_surface.commit`: completes pending frame callbacks with monotonic milliseconds
// and emits the initial xdg configure sequence once a toplevel or popup role is constructed.
//
// **Parameters**
//
// - `srv` — Wire server owning the staging buffer and wire object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning surfaces and xdg role entities.
// - `call` — Request metadata targeting the committed `wl_surface`.
fn commit_surface(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  // if surface handle is stale, do nothing
  guard has_slot(state.surfaces, call.handle);

  if state.surfaces[call.handle.slot].pending_frame_cbs.len > 0 {
    let batch = frame_batch(srv, state, call.handle);
    complete_frame(srv, tx, state, batch);
  }

  let xdg_h = state.surfaces[call.handle.slot].xdg_surface;
  if !has_slot(state.xdg_surfaces, xdg_h) || state.xdg_surfaces[xdg_h.slot].initial_commit_done {
    return;
  }

  // mark initial commit done only once a toplevel or popup role is actually constructed
  if emit_role_configure(srv, tx, state, call.client_slot, xdg_h) {
    state.xdg_surfaces[xdg_h.slot].initial_commit_done = true;
  }
}

// Decodes and executes `wl_compositor` requests (`create_surface` and `create_region`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata for the bound `wl_compositor` object.
// - `r` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_compositor(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  r: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::COMPOSITOR_REQ_CREATE_SURFACE => {
      let req, ok = wl::decode_compositor_create_surface(r);

      // if create_surface payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      create_surface(srv, tx, state, call, req.id);
    },
    wl::COMPOSITOR_REQ_CREATE_REGION => {
      let req, ok = wl::decode_compositor_create_region(r);

      // if create_region payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      create_region(srv, tx, state, call, req.id);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Decodes and executes `wl_surface` requests (`destroy`, `commit`, `attach`, `damage`, `frame`, regions).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `wl_surface` object and entity handle.
// - `r` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_surface(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  r: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::SURFACE_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, report bad args
      guard wl::decode_surface_destroy(r) else { return DispatchResult.BadArgs; }

      destroy_surface(srv, tx, state, call);
    },
    wl::SURFACE_REQ_COMMIT => {
      // if trailing payload bytes exist on commit, report bad args
      guard wl::decode_surface_commit(r) else { return DispatchResult.BadArgs; }

      commit_surface(srv, tx, state, call);
    },
    wl::SURFACE_REQ_ATTACH => {
      let req, ok = wl::decode_surface_attach(r);

      // if attach payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      attach_surface_buffer(srv, tx, state, call, req.buffer);
    },
    wl::SURFACE_REQ_DAMAGE => {
      let _, ok = wl::decode_surface_damage(r);

      // if damage payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }
    },
    wl::SURFACE_REQ_FRAME => {
      let req, ok = wl::decode_surface_frame(r);

      // if frame payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      request_surface_frame(srv, tx, state, call, req.callback);
    },
    wl::SURFACE_REQ_SET_OPAQUE_REGION => {
      let req, ok = wl::decode_surface_set_opaque_region(r);

      // if set_opaque_region payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      validate_surface_region(srv, tx, state, call, req.region);
    },
    wl::SURFACE_REQ_SET_INPUT_REGION => {
      let req, ok = wl::decode_surface_set_input_region(r);

      // if set_input_region payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      validate_surface_region(srv, tx, state, call, req.region);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
