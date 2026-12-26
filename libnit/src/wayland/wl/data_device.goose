// Lifecycle and request dispatch for wl_data_device_manager, wl_data_device, and wl_data_source (v1-v2).
namespace wayland;

// Include the terminating zero of each advertised format in the per-source budget.
const MAX_MIME_BYTES: i64 = 4096;

// Core wl_data_device entity bound to one client and logical seat.
struct DataDevice {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  offer: u32 = 0,
  version: u32 = 0,
}

// Core wl_data_source entity tracking offered MIME names and single-use consumption state.
struct DataSource {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  formats: u8[..MAX_MIME_BYTES] = [],
  used: bool = false,
}

// Allocates a `wl_data_source` entity and binds `new_id` in the client's wire object table.
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `tx` - Shared transmit byte pool.
// - `state` - Core state owning the data source pool.
// - `call` - Request metadata for the owning `wl_data_device_manager`.
// - `new_id` - Newly allocated client object ID for `wl_data_source`.
fn create_data_source(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_id: u32) {
  let handle = state.data_sources.next_handle();

  guard srv.bind_object(tx, call.client_slot, new_id, server::Object.DataSource {
    slot: handle.slot, gen: handle.gen
  }, call.version);

  let src .= state.data_sources.claim_slot();
  src.init_resource(handle.gen, call.client_slot, new_id);
  src.formats.clear();
  src.used = false;
}

// Validates `req.seat`, allocates a `wl_data_device` entity, and binds `req.id`.
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `tx` - Shared transmit byte pool.
// - `state` - Core state owning the data device pool.
// - `call` - Request metadata for the owning `wl_data_device_manager`.
// - `req` - Decoded `wl_data_device_manager.get_data_device` request.
fn create_data_device(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::DataDeviceManagerGetDataDevice,
) {
  guard srv.owns_seat(call.client_slot, req.seat) else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid wl_seat object");
    return;
  }

  let handle = state.data_devices.next_handle();

  guard srv.bind_object(tx, call.client_slot, req.id, server::Object.DataDevice {
    slot: handle.slot, gen: handle.gen
  }, call.version);

  let device .= state.data_devices.claim_slot();
  device.init_resource(handle.gen, call.client_slot, req.id);
  device.offer = 0;
  device.version = call.version;
  if state.seat.clipboard.enabled && state.seat.keyboard.owned_by(srv, call.client_slot) {
    srv.offer_selection(tx, state, handle, device);
  }
}

// Decodes and executes `wl_data_device_manager` v1-v2 requests (`create_data_source`, `get_data_device`).
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `tx` - Shared transmit byte pool.
// - `state` - Core protocol entity state.
// - `call` - Request metadata targeting the `wl_data_device_manager` object.
// - `reader` - Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_data_device_manager(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::DATA_DEVICE_MANAGER_REQ_CREATE_DATA_SOURCE => {
      let req, ok = wl::decode_data_device_manager_create_data_source(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.create_data_source(tx, state, call, req.id);
    },
    wl::DATA_DEVICE_MANAGER_REQ_GET_DATA_DEVICE => {
      let req, ok = wl::decode_data_device_manager_get_data_device(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.create_data_device(tx, state, call, req);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Validates a non-null `wl_data_source` reference and ensures it has not been used previously.
fn resolve_unused_source(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  source_id: u32,
) -> ds::Handle {
  let handle, ok = srv.resolve_object(state, call.client_slot, source_id, ObjectKind.DataSource);
  let src = state.data_sources.live_slot(handle);
  guard ok && src else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid wl_data_source object");
    return ds::Handle {};
  }

  guard !src.used else {
    post_error(srv, tx, call, wl::DATA_DEVICE_ERROR_USED_SOURCE, "data source already used");
    return ds::Handle {};
  }

  return handle;
}

// A rejected selection or unsupported drag still consumes its source.
fn consume_and_cancel_source(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  client_slot: i32,
  src: DataSource&,
) {
  src.used = true;
  wl::send_data_source_cancelled(srv.out_buf, src.object_id);
  srv.queue_events(tx, client_slot);
}

// Validates `wl_data_device.start_drag` object references, icon role, and source reuse rules.
fn handle_data_device_start_drag(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::DataDeviceStartDrag,
) {
  guard state.data_devices.is_live(call.handle);

  let _, origin_ok = srv.resolve_object(state, call.client_slot, req.origin, ObjectKind.Surface);
  guard origin_ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid drag origin surface");
    return;
  }

  let source = if req.source != 0 {
    srv.resolve_unused_source(tx, state, call, req.source)
  } else {
    ds::Handle {}
  };
  let src = state.data_sources.live_slot(source);
  guard req.source == 0 || src != null;

  if req.icon != 0 {
    let resolved, icon_ok = srv.resolve_object(state, call.client_slot, req.icon, ObjectKind.Surface);
    let icon = state.surfaces.live_slot(resolved);
    guard icon_ok && icon else {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid drag icon surface");
      return;
    }

    guard (icon.role == SurfaceRole.None || icon.role == SurfaceRole.DragIcon)
      && !icon.xdg_surface.is_set() else {
        post_error(srv, tx, call, wl::DATA_DEVICE_ERROR_ROLE, "drag icon surface already has a role");
        return;
    }

    icon.role = SurfaceRole.DragIcon;
  }

  if src { srv.consume_and_cancel_source(tx, call.client_slot, src); }
}

// Decodes and executes `wl_data_device` v1-v2 requests (`start_drag`, `set_selection`, `release`).
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `tx` - Shared transmit byte pool.
// - `state` - Core protocol entity state.
// - `call` - Request metadata targeting the `wl_data_device` object and entity handle.
// - `reader` - Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_data_device(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::DATA_DEVICE_REQ_START_DRAG => {
      let req, ok = wl::decode_data_device_start_drag(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.handle_data_device_start_drag(tx, state, call, req);
    },
    wl::DATA_DEVICE_REQ_SET_SELECTION => {
      let req, ok = wl::decode_data_device_set_selection(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.handle_data_device_set_selection(tx, state, call, req);
    },
    wl::DATA_DEVICE_REQ_RELEASE => {
      guard wl::decode_data_device_release(reader) else { return DispatchResult.BadArgs; }

      state.data_devices.release_slot(call.handle);
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Decodes and executes `wl_data_source` v1-v2 requests (`offer`, `destroy`).
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `tx` - Shared transmit byte pool.
// - `state` - Core protocol entity state.
// - `call` - Request metadata targeting the `wl_data_source` object and entity handle.
// - `reader` - Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_data_source(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::DATA_SOURCE_REQ_OFFER => {
      let req, ok = wl::decode_data_source_offer(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let src = state.data_sources.live_slot(call.handle);
      guard src else { return DispatchResult.Ok; }

      if !src.used && req.mime_type.len > 0 && !src.has_format(req.mime_type) {
        if req.mime_type.len >= MAX_MIME_BYTES - src.formats.len {
          post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many clipboard formats");
          return DispatchResult.Ok;
        }

        src.formats.append(req.mime_type);
        src.formats.push(0);
      }
    },
    wl::DATA_SOURCE_REQ_DESTROY => {
      guard wl::decode_data_source_destroy(reader) else { return DispatchResult.BadArgs; }

      srv.drop_data_source(tx, state, call.handle, false);
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
