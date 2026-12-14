// Lifecycle handlers and dispatchers for wl_compositor and wl_surface.
namespace core;

// Updates repaint visibility for a live surface so invisible surfaces hold committed frame batches.
//
// **Parameters**
//
// - `state` — Core state owning the surface pool.
// - `surface` — Generation-checked surface handle.
// - `visible` — `true` when the surface is eligible for repaint opportunities, `false` when hidden.
//
// **Returns**
//
// `true` if the surface handle was live and updated, `false` otherwise.
fn set_surface_visible(state: State&, surface: Handle, visible: bool) -> bool {
  // if surface handle is stale, report failure
  guard is_live(state.surfaces, surface) else { return false; }

  state.surfaces[surface.slot].visible = visible;
  return true;
}

// Reports whether a live surface is currently eligible to receive repaint frame callbacks.
//
// **Parameters**
//
// - `state` — Core state owning the surface pool.
// - `surface` — Generation-checked surface handle.
//
// **Returns**
//
// `true` if the surface is live and visible, `false` otherwise.
fn is_surface_visible(state: State&, surface: Handle) -> bool {
  guard is_live(state.surfaces, surface) else { return false; }

  let target .= state.surfaces[surface.slot];
  if target.role == SurfaceRole.None { return target.visible; }

  return target.visible && is_live(state.xdg_surfaces, target.xdg_surface) && is_live(state.shm_images, target.image);
}

// Optional output restriction for mapped surfaces. Role-free probes remain independent.
struct Repaint {
  restricted: bool = false,
  surface: Handle = Handle {},
  commit: u64 = 0,
}

// Checks visibility and output capacity for this surface revision.
//
// **Parameters**
//
// - `state` — Surface and image pools.
// - `surface` — Batch owner.
// - `repaint` — Latest revision accepted by the selected output.
//
// **Returns**
//
// `true` for an eligible surface.
// `false` for stale, hidden or pending content.
fn can_repaint(state: State&, surface: Handle, repaint: Repaint) -> bool {
  guard is_surface_visible(state, surface) else { return false; }
  let current .= state.surfaces[surface.slot];
  return !repaint.restricted || current.role == SurfaceRole.None
    || (same_handle(surface, repaint.surface) && current.commit_seq == repaint.commit);
}

// Content change requested by the last attach since commit.
enum AttachmentKind {
  Unchanged,
  Detach,
  Replace,
}

// Pending buffer identity and version 1 displacement. No backing is retained until commit.
struct Attachment {
  kind: AttachmentKind = AttachmentKind.Unchanged,
  buffer: Handle = Handle {},
  x: i32 = 0,
  y: i32 = 0,
}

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
  let handle = next_handle(state.surfaces, state.free_surfaces);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    new_id,
    wire::Object.Surface { slot: handle.slot, gen: handle.gen },
    call.version,
  );

  commit_slot(
    state.surfaces,
    state.free_surfaces,
    state.live_surfaces,
    Surface {
      active: true,
      gen: handle.gen,
      client_slot: call.client_slot,
      object_id: new_id,
      ..
    },
  );
}

// Destroys a `wl_surface` after verifying no `xdg_surface` still references it,
// retires all outstanding frame callbacks (`delete_id` without `done`), and frees the wire entry.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the surface pool.
// - `call` — Request metadata targeting the `wl_surface` to destroy.
fn destroy_surface(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  // if surface handle is stale, do nothing
  guard is_live(state.surfaces, call.handle);

  // if an xdg_surface still references this surface, post defunct_role_object error
  guard !is_set(state.surfaces[call.handle.slot].xdg_surface) else {
    post_error(
      srv,
      tx,
      call,
      wl::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT,
      "wl_surface destroyed before its xdg_surface role",
    );

    return;
  }

  release_surface(srv, tx, state, call.handle, call.client_slot, true);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
}

// Registers a pending `wl_callback` for `wl_surface.frame` for the next commit.
// Posts `no_memory` if `MAX_PENDING_FRAME_CBS` callbacks are already pending on the surface.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the surface pool.
// - `call` — Request metadata targeting the `wl_surface`.
// - `callback_id` — Newly allocated `wl_callback` object ID from the client.
fn request_frame(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, callback_id: u32) {
  // if surface handle is stale, do nothing
  guard is_live(state.surfaces, call.handle);

  // if pending frame callback queue is full, post no_memory error
  guard state.surfaces[call.handle.slot].pending_frame_cbs.len < MAX_PENDING_FRAME_CBS else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many pending frame callbacks");
    return;
  }

  // if callback object id fails to bind, error was already posted so return
  guard wire::bind_object(srv, tx, call.client_slot, callback_id, wire::Object.Callback, 1);

  state.surfaces[call.handle.slot].pending_frame_cbs.push(callback_id);
}

// Stages the last attachment without reading or releasing the source.
//
// **Parameters**
//
// - `srv` — Wire object table and event queue.
// - `tx` — Shared transmit byte pool.
// - `state` — Owner of surfaces and SHM buffers.
// - `call` — Request targeting the surface.
// - `req` — Buffer ID and version 1 displacement.
fn stage_attach(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: wl::SurfaceAttach) {
  guard is_live(state.surfaces, call.handle);

  let slot = call.handle.slot;
  if req.buffer == 0 {
    state.surfaces[slot].attachment = Attachment {
      kind: AttachmentKind.Detach,
      ..
    };

    return;
  }

  let buffer, ok = resolve_object(srv, state, call.client_slot, req.buffer, ObjectKind.Buffer);
  guard ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown wl_buffer");
    return;
  }

  let xdg_handle = state.surfaces[slot].xdg_surface;
  if is_live(state.xdg_surfaces, xdg_handle) {
    let shell .= state.xdg_surfaces[xdg_handle.slot];
    guard shell.acked_configure.serial != 0 else {
      wire::post_error(
        srv,
        tx,
        call.client_slot,
        shell.object_id,
        xdg::SURFACE_ERROR_UNCONFIGURED_BUFFER,
        "buffer attached before initial configure acknowledgement",
      );
      return;
    }
  }

  state.surfaces[slot].attachment = Attachment {
    kind: AttachmentKind.Replace,
    buffer: buffer,
    x: req.x,
    y: req.y,
  };
}

// Captures the region value at request time, including the distinct null defaults.
//
// **Parameters**
//
// - `srv` — Wire object table and error queue.
// - `tx` — Shared transmit byte pool.
// - `state` — Surface and region pools.
// - `call` — Surface request identifying input or opacity by opcode.
// - `region_id` — Region to snapshot, or zero to restore the default.
fn stage_surface_region(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, region_id: u32) {
  guard is_live(state.surfaces, call.handle);

  var snapshot = RegionValue {};

  if region_id != 0 {
    let handle, ok = resolve_object(srv, state, call.client_slot, region_id, ObjectKind.Region);

    guard ok else {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid wl_region");
      return;
    }

    guard copy_region(snapshot, state.regions[handle.slot].value) else {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot copy surface region");
      return;
    }
  }

  let surface .= state.surfaces[call.handle.slot];

  if call.opcode == wl::SURFACE_REQ_SET_INPUT_REGION {
    move_region(surface.pending.input, snapshot);
    surface.pending.default_input = region_id == 0;
    surface.input_changed = true;
  } else {
    move_region(surface.pending.opaque, snapshot);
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::COMPOSITOR_REQ_CREATE_SURFACE => {
      let req, ok = wl::decode_compositor_create_surface(reader);

      // if create_surface payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      create_surface(srv, tx, state, call, req.id);
    },
    wl::COMPOSITOR_REQ_CREATE_REGION => {
      let req, ok = wl::decode_compositor_create_region(reader);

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
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_surface(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::SURFACE_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, report bad args
      guard wl::decode_surface_destroy(reader) else { return DispatchResult.BadArgs; }

      destroy_surface(srv, tx, state, call);
    },
    wl::SURFACE_REQ_COMMIT => {
      // if trailing payload bytes exist on commit, report bad args
      guard wl::decode_surface_commit(reader) else { return DispatchResult.BadArgs; }

      commit_surface(srv, tx, state, call);
    },
    wl::SURFACE_REQ_ATTACH => {
      let req, ok = wl::decode_surface_attach(reader);

      // if attach payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      stage_attach(srv, tx, state, call, req);
    },
    wl::SURFACE_REQ_DAMAGE => {
      let req, ok = wl::decode_surface_damage(reader);

      // if damage payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }
      guard is_live(state.surfaces, call.handle) else { return DispatchResult.Ok; }

      let damage .= state.surfaces[call.handle.slot].pending.damage;
      let rect = make_rect(req.x, req.y, req.width, req.height);

      if !apply_region_rect(damage, RegionOp.Add, rect) {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot store surface damage");
      }
    },
    wl::SURFACE_REQ_FRAME => {
      let req, ok = wl::decode_surface_frame(reader);

      // if frame payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      request_frame(srv, tx, state, call, req.callback);
    },
    wl::SURFACE_REQ_SET_OPAQUE_REGION => {
      let req, ok = wl::decode_surface_set_opaque_region(reader);

      // if set_opaque_region payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      stage_surface_region(srv, tx, state, call, req.region);
    },
    wl::SURFACE_REQ_SET_INPUT_REGION => {
      let req, ok = wl::decode_surface_set_input_region(reader);

      // if set_input_region payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      stage_surface_region(srv, tx, state, call, req.region);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
