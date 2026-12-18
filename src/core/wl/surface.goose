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
  let target = live_slot(state.surfaces, surface);
  guard target else { return false; }

  if target.visible != visible && (target.role == SurfaceRole.XdgToplevel || target.role == SurfaceRole.Subsurface) {
    state.desktop.revision += 1;
  }
  target.visible = visible;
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
  let target = live_slot(state.surfaces, surface);
  guard target else { return false; }

  if target.role == SurfaceRole.None || target.role == SurfaceRole.Cursor || target.role == SurfaceRole.DragIcon {
    return target.visible;
  }

  if target.role == SurfaceRole.Subsurface {
    return is_tree_visible(state, surface) && is_subsurface_mapped(state, surface);
  }

  return target.visible && is_live(state.xdg_surfaces, target.xdg_surface) && is_live(state.shm_images, target.image);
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

// Reinitializes a `Surface` slot in place to avoid zero-initializing and copying a 325 B temporary.
//
// **Parameters**
//
// - `surface` — Fresh or recycled surface slot to initialize.
// - `gen` — Non-zero generation counter assigned to this slot lifecycle.
// - `client_slot` — Owning client slot index.
// - `object_id` — Bound `wl_surface` wire object ID.
fn init_surface_slot(surface: Surface&, gen: u32, client_slot: i32, object_id: u32) {
  surface.active = true;
  surface.gen = gen;
  surface.client_slot = client_slot;
  surface.object_id = object_id;

  surface.xdg_surface = Handle {};
  surface.subsurface = Handle {};
  surface.children = [SubsurfaceOrder {}; 2];
  surface.role = SurfaceRole.None;
  surface.commit_seq = 0;
  surface.painted = 0;
  surface.window = Window {};
  surface.attachment = Attachment {};
  surface.image = Handle {};
  surface.pending_mapping = geom::BufferMapping {};
  surface.mapping = geom::BufferMapping {};
  geom::clear_region(surface.buffer_damage);
  surface.offset_x = 0;
  surface.offset_y = 0;

  clear_surface_regions(surface.pending);
  clear_surface_regions(surface.current);
  surface.pending.default_input = true;
  surface.current.default_input = true;
  surface.input_changed = false;
  surface.opaque_changed = false;
  surface.visible = true;

  surface.first_batch = Handle {};
  surface.last_batch = Handle {};
  surface.batch_count = 0;
  surface.pending_frame_cbs.clear();
  surface.trace = CommitTrace {};
  surface.unlatched_commits = 0;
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

  // bind_object posts the wire error on failure, so skip slot allocation
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    new_id,
    wire::Object.Surface { slot: handle.slot, gen: handle.gen },
    call.version,
  );

  // reset recycled slots in place instead of copying a fresh Surface literal
  if state.free_surfaces.len > 0 {
    let _ = state.free_surfaces.pop();
  } else {
    state.surfaces.push(Surface {});
  }

  init_surface_slot(state.surfaces[handle.slot], handle.gen, call.client_slot, new_id);
  state.live_surfaces += 1;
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
  let surface = live_slot(state.surfaces, call.handle);
  guard surface;

  guard !is_set(surface.xdg_surface) else {
    post_error(
      srv,
      tx,
      call,
      wl::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT,
      "wl_surface destroyed before its xdg_surface role",
    );

    return;
  }

  guard !is_set(surface.subsurface) else {
    post_error(
      srv,
      tx,
      call,
      wl::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT,
      "wl_surface destroyed before its wl_subsurface role",
    );

    return;
  }

  release_surface(srv, tx, state, call.handle, call.client_slot, true);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
}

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
fn stage_frame(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, callback_id: u32) {
  let surface = live_slot(state.surfaces, call.handle);
  guard surface;

  guard surface.pending_frame_cbs.len < MAX_PENDING_FRAME_CBS else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many pending frame callbacks");
    return;
  }

  // bind_object already posted the wire error on failure
  guard wire::bind_object(srv, tx, call.client_slot, callback_id, wire::Object.Callback, 1);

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
// - `req` — Buffer ID and version 1 displacement.
fn stage_attach(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: wl::SurfaceAttach) {
  let initial = live_slot(state.surfaces, call.handle);
  guard initial;

  if req.buffer == 0 {
    initial.attachment = Attachment {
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

  let surface = live_slot(state.surfaces, call.handle);
  guard surface;

  let shell = live_slot(state.xdg_surfaces, surface.xdg_surface);
  if shell {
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

  surface.attachment = Attachment {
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

  var snapshot = geom::Region {};
  defer geom::clear_region(snapshot);

  if region_id != 0 {
    let handle, ok = resolve_object(srv, state, call.client_slot, region_id, ObjectKind.Region);
    guard ok else {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid wl_region");
      return;
    }

    let region = live_slot(state.regions, handle);
    guard region else { return; }

    guard geom::copy_region(snapshot, region.value) else {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot copy surface region");
      return;
    }
  }

  let surface = live_slot(state.surfaces, call.handle);
  guard surface;

  if call.opcode == wl::SURFACE_REQ_SET_INPUT_REGION {
    geom::move_region(surface.pending.input, snapshot);
    surface.pending.default_input = region_id == 0;
    surface.input_changed = true;
  } else {
    geom::move_region(surface.pending.opaque, snapshot);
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
      guard ok else { return DispatchResult.BadArgs; }

      create_surface(srv, tx, state, call, req.id);
    },

    wl::COMPOSITOR_REQ_CREATE_REGION => {
      let req, ok = wl::decode_compositor_create_region(reader);
      guard ok else { return DispatchResult.BadArgs; }

      create_region(srv, tx, state, call, req.id);
    },

    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Stage mapping and damage independently until the final buffer is known.
fn dispatch_mapping(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  let surface = live_slot(state.surfaces, call.handle);
  guard surface else { return DispatchResult.Ok; }

  match call.opcode {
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

      let area = geom::rect(req.x, req.y, req.width, req.height);
      if !geom::apply_region_rect(surface.buffer_damage, geom::RegionOp.Add, area) {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot store buffer damage");
      }
    },

    wl::SURFACE_REQ_DAMAGE => {
      let req, ok = wl::decode_surface_damage(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let area = geom::rect(req.x, req.y, req.width, req.height);
      if !geom::apply_region_rect(surface.pending.damage, geom::RegionOp.Add, area) {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot store surface damage");
      }
    },

    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Decodes and executes `wl_surface` requests through v4.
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
      guard wl::decode_surface_destroy(reader) else { return DispatchResult.BadArgs; }
      destroy_surface(srv, tx, state, call);
    },

    wl::SURFACE_REQ_COMMIT => {
      guard wl::decode_surface_commit(reader) else { return DispatchResult.BadArgs; }
      commit_surface(srv, tx, state, call);
    },

    wl::SURFACE_REQ_ATTACH => {
      let req, ok = wl::decode_surface_attach(reader);
      guard ok else { return DispatchResult.BadArgs; }

      stage_attach(srv, tx, state, call, req);
    },

    wl::SURFACE_REQ_FRAME => {
      let req, ok = wl::decode_surface_frame(reader);
      guard ok else { return DispatchResult.BadArgs; }

      stage_frame(srv, tx, state, call, req.callback);
    },

    wl::SURFACE_REQ_SET_OPAQUE_REGION => {
      let req, ok = wl::decode_surface_set_opaque_region(reader);
      guard ok else { return DispatchResult.BadArgs; }

      stage_surface_region(srv, tx, state, call, req.region);
    },

    wl::SURFACE_REQ_SET_INPUT_REGION => {
      let req, ok = wl::decode_surface_set_input_region(reader);
      guard ok else { return DispatchResult.BadArgs; }

      stage_surface_region(srv, tx, state, call, req.region);
    },

    _ => { return dispatch_mapping(srv, tx, state, call, reader); },
  }

  return DispatchResult.Ok;
}
