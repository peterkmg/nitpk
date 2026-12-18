// Lifecycle and request dispatch for wl_data_device_manager, wl_data_device, and wl_data_source (v1-v2).
namespace core;

// Core wl_data_device entity bound to one client and logical seat.
struct DataDevice {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
}

// Core wl_data_source entity tracking offered MIME count and single-use consumption state.
struct DataSource {
  active: bool = false,
  gen: u32 = 0,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  mime_count: i32 = 0,
  used: bool = false,
}

// Initializes a `DataDevice` slot in place after wire binding succeeds.
fn commit_data_device_slot(state: State&, gen: u32, client_slot: i32, object_id: u32) {
  if state.free_data_devices.len > 0 {
    let slot = state.free_data_devices.pop();
    let dev .= state.data_devices[slot];
    dev.active = true;
    dev.gen = gen;
    dev.client_slot = client_slot;
    dev.object_id = object_id;
  } else {
    state.data_devices.push(DataDevice {
      active: true,
      gen: gen,
      client_slot: client_slot,
      object_id: object_id,
    });
  }

  state.live_data_devices += 1;
}

// Initializes a `DataSource` slot in place after wire binding succeeds.
fn commit_data_source_slot(state: State&, gen: u32, client_slot: i32, object_id: u32) {
  if state.free_data_sources.len > 0 {
    let slot = state.free_data_sources.pop();
    let src .= state.data_sources[slot];
    src.active = true;
    src.gen = gen;
    src.client_slot = client_slot;
    src.object_id = object_id;
    src.mime_count = 0;
    src.used = false;
  } else {
    state.data_sources.push(DataSource {
      active: true,
      gen: gen,
      client_slot: client_slot,
      object_id: object_id,
      mime_count: 0,
      used: false,
    });
  }

  state.live_data_sources += 1;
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
fn create_data_source(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_id: u32) {
  let handle = next_handle(state.data_sources, state.free_data_sources);

  // bind_object posts the wire error on failure, so skip slot allocation
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    new_id,
    wire::Object.DataSource { slot: handle.slot, gen: handle.gen },
    call.version,
  );

  commit_data_source_slot(state, handle.gen, call.client_slot, new_id);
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::DataDeviceManagerGetDataDevice,
) {
  guard owns_seat(srv, call.client_slot, req.seat) else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid wl_seat object");
    return;
  }

  let handle = next_handle(state.data_devices, state.free_data_devices);

  // bind_object posts the wire error on failure, so skip slot allocation
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    req.id,
    wire::Object.DataDevice { slot: handle.slot, gen: handle.gen },
    call.version,
  );

  commit_data_device_slot(state, handle.gen, call.client_slot, req.id);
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::DATA_DEVICE_MANAGER_REQ_CREATE_DATA_SOURCE => {
      let req, ok = wl::decode_data_device_manager_create_data_source(reader);
      guard ok else { return DispatchResult.BadArgs; }

      create_data_source(srv, tx, state, call, req.id);
    },

    wl::DATA_DEVICE_MANAGER_REQ_GET_DATA_DEVICE => {
      let req, ok = wl::decode_data_device_manager_get_data_device(reader);
      guard ok else { return DispatchResult.BadArgs; }

      create_data_device(srv, tx, state, call, req);
    },

    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Validates a non-null `wl_data_source` reference and ensures it has not been used previously.
fn resolve_unused_source(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  source_id: u32,
) -> Handle, bool {
  let handle, ok = resolve_object(srv, state, call.client_slot, source_id, ObjectKind.DataSource);
  let src = live_slot(state.data_sources, handle);
  guard ok && src else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid wl_data_source object");
    return Handle {}, false;
  }

  guard !src.used else {
    post_error(srv, tx, call, wl::DATA_DEVICE_ERROR_USED_SOURCE, "data source already used");
    return Handle {}, false;
  }

  return handle, true;
}

// Marks `src_handle` consumed and cancels it immediately while cross-client transfer is deferred.
fn consume_and_cancel_source(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  src_handle: Handle,
) {
  let src = live_slot(state.data_sources, src_handle);
  guard src;

  src.used = true;
  wl::send_data_source_cancelled(srv.out_buf, src.object_id);
  wire::queue_events(srv, tx, client_slot);
}

// Validates `wl_data_device.set_selection` without retaining cross-client clipboard state.
fn handle_data_device_set_selection(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::DataDeviceSetSelection,
) {
  guard is_live(state.data_devices, call.handle);
  if req.source == 0 { return; }

  let src_handle, ok = resolve_unused_source(srv, tx, state, call, req.source);
  guard ok;

  consume_and_cancel_source(srv, tx, state, call.client_slot, src_handle);
}

// Validates `wl_data_device.start_drag` object references, icon role, and source reuse rules.
fn handle_data_device_start_drag(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::DataDeviceStartDrag,
) {
  guard is_live(state.data_devices, call.handle);

  let _, origin_ok = resolve_object(srv, state, call.client_slot, req.origin, ObjectKind.Surface);
  guard origin_ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid drag origin surface");
    return;
  }

  var src_handle = Handle {};
  if req.source != 0 {
    let resolved, ok = resolve_unused_source(srv, tx, state, call, req.source);
    guard ok else { return; }
    src_handle = resolved;
  }

  var icon_handle = Handle {};
  if req.icon != 0 {
    let resolved, icon_ok = resolve_object(srv, state, call.client_slot, req.icon, ObjectKind.Surface);
    let icon = live_slot(state.surfaces, resolved);
    guard icon_ok && icon else {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid drag icon surface");
      return;
    }

    guard (icon.role == SurfaceRole.None || icon.role == SurfaceRole.DragIcon) &&
      !is_set(icon.xdg_surface) else {
        post_error(srv, tx, call, wl::DATA_DEVICE_ERROR_ROLE, "drag icon surface already has a role");
        return;
    }

    icon_handle = resolved;
  }

  if is_set(icon_handle) {
    let icon = live_slot(state.surfaces, icon_handle);
    if icon { icon.role = SurfaceRole.DragIcon; }
  }

  if is_set(src_handle) {
    consume_and_cancel_source(srv, tx, state, call.client_slot, src_handle);
  }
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::DATA_DEVICE_REQ_START_DRAG => {
      let req, ok = wl::decode_data_device_start_drag(reader);
      guard ok else { return DispatchResult.BadArgs; }

      handle_data_device_start_drag(srv, tx, state, call, req);
    },

    wl::DATA_DEVICE_REQ_SET_SELECTION => {
      let req, ok = wl::decode_data_device_set_selection(reader);
      guard ok else { return DispatchResult.BadArgs; }

      handle_data_device_set_selection(srv, tx, state, call, req);
    },

    wl::DATA_DEVICE_REQ_RELEASE => {
      guard wl::decode_data_device_release(reader) else { return DispatchResult.BadArgs; }

      release_slot(state.data_devices, state.free_data_devices, state.live_data_devices, call.handle);
      wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::DATA_SOURCE_REQ_OFFER => {
      let _, ok = wl::decode_data_source_offer(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let src = live_slot(state.data_sources, call.handle);
      guard src else { return DispatchResult.Ok; }

      if src.mime_count < 0x7FFFFFFF { src.mime_count += 1; }
    },

    wl::DATA_SOURCE_REQ_DESTROY => {
      guard wl::decode_data_source_destroy(reader) else { return DispatchResult.BadArgs; }

      release_slot(state.data_sources, state.free_data_sources, state.live_data_sources, call.handle);
      wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
    },

    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
