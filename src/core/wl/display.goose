// Global advertisement, wl_display, and wl_registry request handlers.
namespace core;

// Only advertise levels supported by both child interfaces.
const ADVERTISED_COMPOSITOR_VERSION: u32 = 4;
const GLOBAL_COMPOSITOR: u32 = 1;
const GLOBAL_XDG_WM_BASE: u32 = 2;
const GLOBAL_SHM: u32 = 3;
const GLOBAL_FIXES: u32 = 4;
const GLOBAL_SEAT: u32 = 5;
const GLOBAL_SUBCOMPOSITOR: u32 = 6;
const GLOBAL_DATA_DEVICE_MANAGER: u32 = 7;

// Checks both prerequisites for advertising and binding the SHM global.
//
// **Parameters**
//
// - `srv` — Server receiving client descriptors.
// - `state` — Protocol state borrowing private pixel storage.
//
// **Returns**
//
// `true` when descriptor reception and private copies are enabled.
// `false` when either prerequisite is missing.
fn can_bind_shm(srv: wire::Server&, state: State&) -> bool {
  srv.allow_client_fds && state.pixels != null
}

// Advertises the protocol globals supported by this server on a newly bound registry.
//
// **Parameters**
//
// - `srv` — Server holding the staging buffer and client table.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Client slot owning the registry.
// - `registry_id` — Newly bound `wl_registry` object ID.
// - `state` - Protocol capabilities and current nested output.
fn advertise_globals(srv: wire::Server&, tx: slice_pool<u8>&, client_slot: i32, registry_id: u32, state: State&) {
  wl::send_registry_global(
    srv.out_buf,
    registry_id,
    GLOBAL_COMPOSITOR,
    wl::COMPOSITOR_INTERFACE,
    ADVERTISED_COMPOSITOR_VERSION,
  );

  wl::send_registry_global(
    srv.out_buf,
    registry_id,
    GLOBAL_XDG_WM_BASE,
    xdg::WM_BASE_INTERFACE,
    xdg::WM_BASE_VERSION,
  );

  if can_bind_shm(srv, state) {
    wl::send_registry_global(
      srv.out_buf,
      registry_id,
      GLOBAL_SHM,
      wl::SHM_INTERFACE,
      wl::SHM_VERSION,
    );
  }

  wl::send_registry_global(
    srv.out_buf,
    registry_id,
    GLOBAL_FIXES,
    wl::FIXES_INTERFACE,
    wl::FIXES_VERSION,
  );

  wl::send_registry_global(
    srv.out_buf,
    registry_id,
    GLOBAL_SUBCOMPOSITOR,
    wl::SUBCOMPOSITOR_INTERFACE,
    wl::SUBCOMPOSITOR_VERSION,
  );

  wl::send_registry_global(
    srv.out_buf,
    registry_id,
    GLOBAL_DATA_DEVICE_MANAGER,
    wl::DATA_DEVICE_MANAGER_INTERFACE,
    wl::DATA_DEVICE_MANAGER_VERSION,
  );

  if state.seat.enabled {
    wl::send_registry_global(srv.out_buf, registry_id, GLOBAL_SEAT, wl::SEAT_INTERFACE, wl::SEAT_VERSION);
  }

  if state.output.width > 0 {
    wl::send_registry_global(srv.out_buf, registry_id, state.output.name, wl::OUTPUT_INTERFACE, wl::OUTPUT_VERSION);
  }

  wire::queue_events(srv, tx, client_slot);
}

// Decodes and executes `wl_display` requests (`sync` and `get_registry`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table and staging buffer.
// - `tx` — Shared transmit byte pool.
// - `state` — Protocol state with optional SHM storage.
// - `call` — Request metadata targeting `wl_display` (object ID 1).
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_display(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::DISPLAY_REQ_SYNC => {
      let req, ok = wl::decode_display_sync(reader);
      guard ok else { return DispatchResult.BadArgs; }

      // bind_object already posted an error on failure, so return Ok without a duplicate error
      guard wire::bind_object(srv, tx, call.client_slot, req.callback, wire::Object.Callback, 1) else {
        return DispatchResult.Ok;
      }

      wl::send_callback_done(srv.out_buf, req.callback, 0);
      wire::destroy_object(srv, tx, call.client_slot, req.callback, true);
    },

    wl::DISPLAY_REQ_GET_REGISTRY => {
      let req, ok = wl::decode_display_get_registry(reader);
      guard ok else { return DispatchResult.BadArgs; }

      // create_registry already posted an error on failure, so return Ok without a duplicate error
      guard create_registry(srv, tx, state, call.client_slot, req.registry) else {
        return DispatchResult.Ok;
      }

      advertise_globals(srv, tx, call.client_slot, req.registry, state);
    },

    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Validates that a `wl_registry.bind` request matches the expected global interface and version range.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `call` — Request metadata targeting the `wl_registry` object.
// - `req` — Decoded `wl_registry.bind` request.
// - `expected_iface` — Advertised interface name for the global.
// - `max_version` — Maximum advertised interface version for the global.
//
// **Returns**
//
// `true` if interface and version are valid, `false` after posting `invalid_object`.
fn validate_global_bind(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  call: Call,
  req: wl::RegistryBind,
  expected_iface: const u8[:],
  max_version: u32,
) -> bool {
  // if requested interface name does not match the advertised global, post invalid_object error
  guard req.interface_name == expected_iface else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown global binding");
    return false;
  }

  // if requested version is 0 or above the advertised version, post invalid_object error
  guard req.version >= 1 && req.version <= max_version else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unsupported global version");
    return false;
  }

  return true;
}

// Logs a completed `wl_registry.bind` request at debug level.
//
// **Parameters**
//
// - `client_slot` — Owning client slot index.
// - `req` — Decoded `wl_registry.bind` request fields.
fn log_global_bound(client_slot: i32, req: wl::RegistryBind) {
  log::debug("core", "bound global") {
    it.int("client", client_slot)
    .str("iface", req.interface_name)
    .uint("version", req.version)
    .uint("id", req.id);
  };
}

// Validates and binds a stateless global (`wl_compositor`, `wl_fixes`, `wl_subcompositor`, `wl_data_device_manager`).
fn bind_stateless_global(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  call: Call,
  req: wl::RegistryBind,
  obj: wire::Object,
  max_version: u32,
) {
  let expected_iface = match obj {
    Compositor => wl::COMPOSITOR_INTERFACE,
    Fixes => wl::FIXES_INTERFACE,
    Subcompositor => wl::SUBCOMPOSITOR_INTERFACE,
    DataDeviceManager => wl::DATA_DEVICE_MANAGER_INTERFACE,
    _ => "",
  };
  let id = req.id;
  let version = req.version;
  guard validate_global_bind(srv, tx, call, req, expected_iface, max_version);
  if wire::bind_object(srv, tx, call.client_slot, id, obj, version) {
    log::debug("core", "bound global") {
      it.int("client", call.client_slot).str("iface", expected_iface).uint("version", version).uint("id", id);
    };
  }
}

// Decodes and executes `wl_registry.bind` requests, verifying global ID, interface name, and version.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state (used when binding `xdg_wm_base`).
// - `call` — Request metadata targeting the `wl_registry` object.
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_registry(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  guard call.opcode == wl::REGISTRY_REQ_BIND else { return DispatchResult.BadOpcode; }

  let req, ok = wl::decode_registry_bind(reader);
  guard ok else { return DispatchResult.BadArgs; }

  match req.name {
    GLOBAL_COMPOSITOR => bind_stateless_global(
      srv, tx, call, req, wire::Object.Compositor, ADVERTISED_COMPOSITOR_VERSION,
    ),
    GLOBAL_XDG_WM_BASE => {
      guard validate_global_bind(srv, tx, call, req, xdg::WM_BASE_INTERFACE, xdg::WM_BASE_VERSION) else {
        return DispatchResult.Ok;
      }
      create_wm_base(srv, tx, state, call.client_slot, req.id, req.version);
      log_global_bound(call.client_slot, req);
    },
    GLOBAL_SHM => {
      guard can_bind_shm(srv, state) else {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown global binding");
        return DispatchResult.Ok;
      }
      guard validate_global_bind(srv, tx, call, req, wl::SHM_INTERFACE, wl::SHM_VERSION) else {
        return DispatchResult.Ok;
      }
      if wire::bind_object(srv, tx, call.client_slot, req.id, wire::Object.Shm, req.version) {
        advertise_shm_formats(srv, tx, call.client_slot, req.id);
        log_global_bound(call.client_slot, req);
      }
    },
    GLOBAL_SEAT => bind_seat(srv, tx, state, call, req),
    GLOBAL_FIXES => bind_stateless_global(srv, tx, call, req, wire::Object.Fixes, wl::FIXES_VERSION),
    GLOBAL_SUBCOMPOSITOR => bind_stateless_global(
      srv, tx, call, req, wire::Object.Subcompositor, wl::SUBCOMPOSITOR_VERSION,
    ),
    GLOBAL_DATA_DEVICE_MANAGER => bind_stateless_global(
      srv, tx, call, req, wire::Object.DataDeviceManager, wl::DATA_DEVICE_MANAGER_VERSION,
    ),
    _ => bind_output(srv, tx, state, call, req),
  }

  return DispatchResult.Ok;
}
