// Lifecycle handlers and dispatchers for wl_compositor, wl_surface, and wl_region.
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

  // retire uncommitted frame callbacks from the wire table (delete_id without done)
  for i in state.surfaces[call.handle.slot].pending_frame_cbs.len {
    let cb_id = state.surfaces[call.handle.slot].pending_frame_cbs[i];
    wire::destroy_object(srv, tx, call.client_slot, cb_id, true);
  }

  state.surfaces[call.handle.slot].pending_frame_cbs.clear();

  release_handle_slot(state.surfaces, state.free_surfaces, state.live_surfaces, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
}

// Registers a pending `wl_callback` for `wl_surface.frame` to fire on the next commit.
// Posts `no_memory` if 16 callbacks are already pending on the surface.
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

  // if 16 frame callbacks are already queued on this surface, post no_memory error
  guard state.surfaces[call.handle.slot].pending_frame_cbs.len < 16 else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many pending frame callbacks");
    return;
  }

  // if callback object id fails to bind, error was already posted so return
  guard wire::bind_object(srv, tx, call.client_slot, callback_id, wire::Object.Callback, 1);

  state.surfaces[call.handle.slot].pending_frame_cbs.push(callback_id);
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

  let entry = wire::lookup_object(srv, call.client_slot, region_id);

  // if region object id is unknown, post invalid_object error
  guard entry else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown wl_region");
    return;
  }

  match entry.obj {
    Region reg => {
      // if region entity slot is defunct, post invalid_object error
      guard has_slot(state.regions, Handle { slot: reg.slot, gen: reg.gen }) else {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "defunct wl_region");
        return;
      }
    },
    _ => {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "object is not a wl_region");
    },
  }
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

  // complete pending wl_surface.frame callbacks on commit with monotonic millisecond time
  if state.surfaces[call.handle.slot].pending_frame_cbs.len > 0 {
    let now_ms = (clock_ns() / 1_000_000) as! u32;

    for i in state.surfaces[call.handle.slot].pending_frame_cbs.len {
      let cb_id = state.surfaces[call.handle.slot].pending_frame_cbs[i];
      wl::send_callback_done(srv.out_buf, cb_id, now_ms);
      wire::queue_events(srv, tx, call.client_slot);
      wire::destroy_object(srv, tx, call.client_slot, cb_id, true);
    }

    state.surfaces[call.handle.slot].pending_frame_cbs.clear();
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

// Decodes and executes `wl_compositor` requests (`create_surface` and `create_region`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata for the bound `wl_compositor` object.
// - `r` — Payload reader positioned at the request arguments.
fn dispatch_compositor(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, r: binary::Reader&) {
  match call.opcode {
    wl::COMPOSITOR_REQ_CREATE_SURFACE => {
      let req, ok = wl::decode_compositor_create_surface(r);
      // if create_surface payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }
      create_surface(srv, tx, state, call, req.id);
    },
    wl::COMPOSITOR_REQ_CREATE_REGION => {
      let req, ok = wl::decode_compositor_create_region(r);
      // if create_region payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }
      create_region(srv, tx, state, call, req.id);
    },
    _ => bad_opcode(srv, tx, call),
  }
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
fn dispatch_surface(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, r: binary::Reader&) {
  match call.opcode {
    wl::SURFACE_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, post invalid_method error
      guard wl::decode_surface_destroy(r) else {
        bad_args(srv, tx, call);
        return;
      }

      destroy_surface(srv, tx, state, call);
    },
    wl::SURFACE_REQ_COMMIT => {
      // if trailing payload bytes exist on commit, post invalid_method error
      guard wl::decode_surface_commit(r) else {
        bad_args(srv, tx, call);
        return;
      }

      commit_surface(srv, tx, state, call);
    },
    wl::SURFACE_REQ_ATTACH => {
      let req, ok = wl::decode_surface_attach(r);

      // if attach payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      attach_surface_buffer(srv, tx, state, call, req.buffer);
    },
    wl::SURFACE_REQ_DAMAGE => {
      let _, ok = wl::decode_surface_damage(r);

      // if damage payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }
    },
    wl::SURFACE_REQ_FRAME => {
      let req, ok = wl::decode_surface_frame(r);

      // if frame payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      request_surface_frame(srv, tx, state, call, req.callback);
    },
    wl::SURFACE_REQ_SET_OPAQUE_REGION => {
      let req, ok = wl::decode_surface_set_opaque_region(r);

      // if set_opaque_region payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      validate_surface_region(srv, tx, state, call, req.region);
    },
    wl::SURFACE_REQ_SET_INPUT_REGION => {
      let req, ok = wl::decode_surface_set_input_region(r);

      // if set_input_region payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      validate_surface_region(srv, tx, state, call, req.region);
    },
    _ => bad_opcode(srv, tx, call),
  }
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
fn dispatch_region(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, r: binary::Reader&) {
  match call.opcode {
    wl::REGION_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, post invalid_method error
      guard wl::decode_region_destroy(r) else {
        bad_args(srv, tx, call);
        return;
      }

      destroy_region(srv, tx, state, call);
    },
    wl::REGION_REQ_ADD => {
      let _, ok = wl::decode_region_add(r);

      // if add payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }
    },
    wl::REGION_REQ_SUBTRACT => {
      let _, ok = wl::decode_region_subtract(r);

      // if subtract payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }
    },
    _ => bad_opcode(srv, tx, call),
  }
}
