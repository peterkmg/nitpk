// Request staging and dispatch for wl_compositor and wl_surface.
namespace wayland;

// Stages a pending `wl_callback` for `wl_surface.frame` until the next commit.
// Posts `no_memory` if `MAX_PENDING_FRAME_CBS` callbacks are already pending on the surface.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the surface pool.
// - `call` — Request metadata targeting the `wl_surface`.
// - `callback_id` — Newly allocated `wl_callback` object ID from the client.
fn stage_frame(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, callback_id: u32) {
  let surface = state.surfaces.live_slot(call.handle);
  guard surface;

  guard surface.pending_frame_cbs.len < MAX_PENDING_FRAME_CBS else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many pending frame callbacks");
    return;
  }

  // bind_object already posted the wire error on failure
  guard srv.bind_object(tx, call.client_slot, callback_id, server::Object.Callback, 1);

  surface.pending_frame_cbs.push(callback_id);
}

// Stages the last attachment without reading or releasing the source.
//
// **Parameters**
//
// - `srv` — Wire object table and event queue.
// - `tx` — Shared transmit byte pool.
// - `state` — Owner of surfaces and SHM buffers.
// - `call` — Request targeting the surface.
// - `req` — Buffer ID and legacy displacement.
fn stage_attach(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: wl::SurfaceAttach) {
  let surface = state.surfaces.live_slot(call.handle);
  guard surface;

  if call.version >= wl::SURFACE_REQ_OFFSET_SINCE {
    guard req.x == 0 && req.y == 0 else {
      post_error(srv, tx, call, wl::SURFACE_ERROR_INVALID_OFFSET, "use wl_surface.offset for displacement");
      return;
    }
  } else {
    surface.attachment.x = req.x;
    surface.attachment.y = req.y;
  }

  if req.buffer == 0 {
    surface.attachment.kind = AttachmentKind.Detach;
    surface.attachment.buffer = ds::Handle {};

    return;
  }

  let buffer, ok = srv.resolve_object(state, call.client_slot, req.buffer, ObjectKind.Buffer);
  guard ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown wl_buffer");
    return;
  }

  let shell = state.xdg_surfaces.live_slot(surface.xdg_surface);
  if shell {
    let top = state.toplevels.live_slot(shell.toplevel);
    if top && top.decoration.awaiting_initial {
      srv.post_error(
        tx,
        call.client_slot,
        top.decoration.id,
        decor::TOPLEVEL_DECORATION_V1_ERROR_UNCONFIGURED_BUFFER,
        "decoration not configured"
      );
      return;
    }

    guard shell.acked_configure.serial != 0 else {
      srv.post_error(
        tx,
        call.client_slot,
        shell.object_id,
        xdg::SURFACE_ERROR_UNCONFIGURED_BUFFER,
        "buffer attached before initial configure acknowledgement",
      );
      return;
    }
  }

  surface.attachment.kind = AttachmentKind.Replace;
  surface.attachment.buffer = buffer;
}

// Captures the region value at request time, including the distinct null defaults.
//
// **Parameters**
//
// - `srv` - Wire object table and error queue.
// - `tx` - Shared transmit byte pool.
// - `state` - Surface and region pools.
// - `call` - Surface request metadata.
// - `region_id` - Region to snapshot, or zero to restore the default.
// - `is_input` - `true` for `set_input_region`, `false` for `set_opaque_region`.
fn stage_surface_region(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  region_id: u32,
  is_input: bool,
) {
  let surface = state.surfaces.live_slot(call.handle);
  guard surface;

  var snapshot = geom::Region {};
  defer snapshot.clear_region();

  if region_id != 0 {
    let handle, ok = srv.resolve_object(state, call.client_slot, region_id, ObjectKind.Region);
    guard ok else {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid wl_region");
      return;
    }

    let region = state.regions.live_slot(handle);
    guard region else { return; }

    guard snapshot.copy_region(region.value) else {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot copy surface region");
      return;
    }
  }

  if is_input {
    surface.pending.input.move_region(snapshot);
    surface.pending.default_input = region_id == 0;
    surface.input_changed = true;
  } else {
    surface.pending.opaque.move_region(snapshot);
    surface.opaque_changed = true;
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
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_compositor(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::COMPOSITOR_REQ_CREATE_SURFACE => {
      let req, ok = wl::decode_compositor_create_surface(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.create_surface(tx, state, call, req.id);
    },
    wl::COMPOSITOR_REQ_CREATE_REGION => {
      let req, ok = wl::decode_compositor_create_region(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.create_region(tx, state, call, req.id);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Stage mapping and damage independently until the final buffer is known.
fn dispatch_mapping(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  let surface = state.surfaces.live_slot(call.handle);
  guard surface else { return DispatchResult.Ok; }

  match call.opcode {
    wl::SURFACE_REQ_OFFSET => {
      let req, ok = wl::decode_surface_offset(reader);
      guard ok else { return DispatchResult.BadArgs; }

      surface.attachment.x = req.x;
      surface.attachment.y = req.y;
    },
    wl::SURFACE_REQ_SET_BUFFER_TRANSFORM => {
      let req, ok = wl::decode_surface_set_buffer_transform(reader);
      guard ok else { return DispatchResult.BadArgs; }

      if req.transform < 0 || req.transform > 7 {
        post_error(srv, tx, call, wl::SURFACE_ERROR_INVALID_TRANSFORM, "invalid buffer transform");
      } else {
        surface.pending_mapping.transform = req.transform;
      }
    },
    wl::SURFACE_REQ_SET_BUFFER_SCALE => {
      let req, ok = wl::decode_surface_set_buffer_scale(reader);
      guard ok else { return DispatchResult.BadArgs; }

      if req.scale <= 0 {
        post_error(srv, tx, call, wl::SURFACE_ERROR_INVALID_SCALE, "invalid buffer scale");
      } else {
        surface.pending_mapping.scale = req.scale;
      }
    },
    wl::SURFACE_REQ_DAMAGE_BUFFER => {
      let req, ok = wl::decode_surface_damage_buffer(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let area = geom::Rect { x: req.x, y: req.y, width: req.width, height: req.height };
      if !surface.buffer_damage.apply_region_rect(geom::RegionOp.Add, area) {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot store buffer damage");
      }
    },
    wl::SURFACE_REQ_DAMAGE => {
      let req, ok = wl::decode_surface_damage(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let area = geom::Rect { x: req.x, y: req.y, width: req.width, height: req.height };
      if !surface.pending.damage.apply_region_rect(geom::RegionOp.Add, area) {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot store surface damage");
      }
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Decodes and executes `wl_surface` requests through v6.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `wl_surface` object and entity handle.
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_surface<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::SURFACE_REQ_DESTROY => {
      guard wl::decode_surface_destroy(reader) else { return DispatchResult.BadArgs; }

      srv.destroy_surface(tx, state, call, OnWindow);
    },
    wl::SURFACE_REQ_COMMIT => {
      guard wl::decode_surface_commit(reader) else { return DispatchResult.BadArgs; }

      srv.commit_surface(tx, state, call, OnWindow);
    },
    wl::SURFACE_REQ_ATTACH => {
      let req, ok = wl::decode_surface_attach(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.stage_attach(tx, state, call, req);
    },
    wl::SURFACE_REQ_FRAME => {
      let req, ok = wl::decode_surface_frame(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.stage_frame(tx, state, call, req.callback);
    },
    wl::SURFACE_REQ_SET_OPAQUE_REGION => {
      let req, ok = wl::decode_surface_set_opaque_region(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.stage_surface_region(tx, state, call, req.region, false);
    },
    wl::SURFACE_REQ_SET_INPUT_REGION => {
      let req, ok = wl::decode_surface_set_input_region(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.stage_surface_region(tx, state, call, req.region, true);
    },
    _ => { return srv.dispatch_mapping(tx, state, call, reader); },
  }

  return DispatchResult.Ok;
}
