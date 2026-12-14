// Global advertisement, wl_display, and wl_registry request handlers.
namespace core;

const GLOBAL_COMPOSITOR: u32 = 1;
const GLOBAL_XDG_WM_BASE: u32 = 2;
const GLOBAL_SHM: u32 = 3;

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
// - `enable_shm` — Whether the compositor accepts SHM buffers.
fn advertise_globals(srv: wire::Server&, tx: slice_pool<u8>&, client_slot: i32, registry_id: u32, enable_shm: bool) {
  wl::send_registry_global(
    srv.out_buf,
    registry_id,
    GLOBAL_COMPOSITOR,
    wl::COMPOSITOR_INTERFACE,
    wl::COMPOSITOR_VERSION,
  );

  wl::send_registry_global(
    srv.out_buf,
    registry_id,
    GLOBAL_XDG_WM_BASE,
    xdg::WM_BASE_INTERFACE,
    xdg::WM_BASE_VERSION,
  );

  if enable_shm {
    wl::send_registry_global(
      srv.out_buf,
      registry_id,
      GLOBAL_SHM,
      wl::SHM_INTERFACE,
      wl::SHM_VERSION,
    );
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

      // if sync payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      // if callback id fails to bind, error was already posted so return
      guard wire::bind_object(srv, tx, call.client_slot, req.callback, wire::Object.Callback, 1) else {
        return DispatchResult.Ok;
      }

      wl::send_callback_done(srv.out_buf, req.callback, 0);
      wire::destroy_object(srv, tx, call.client_slot, req.callback, true);
    },
    wl::DISPLAY_REQ_GET_REGISTRY => {
      let req, ok = wl::decode_display_get_registry(reader);

      // if get_registry payload is malformed, report bad args
      guard ok else { return DispatchResult.BadArgs; }

      // if registry id fails to bind, error was already posted so return
      guard wire::bind_object(srv, tx, call.client_slot, req.registry, wire::Object.Registry, 1) else {
        return DispatchResult.Ok;
      }

      advertise_globals(srv, tx, call.client_slot, req.registry, can_bind_shm(srv, state));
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
  // if opcode is not wl_registry.bind, report bad opcode
  guard call.opcode == wl::REGISTRY_REQ_BIND else { return DispatchResult.BadOpcode; }

  let req, ok = wl::decode_registry_bind(reader);

  // if bind payload is malformed, report bad args
  guard ok else { return DispatchResult.BadArgs; }

  match req.name {
    GLOBAL_COMPOSITOR => {
      // if interface or version check failed, error was already posted so return
      guard validate_global_bind(srv, tx, call, req, wl::COMPOSITOR_INTERFACE, wl::COMPOSITOR_VERSION) else {
        return DispatchResult.Ok;
      }

      if wire::bind_object(srv, tx, call.client_slot, req.id, wire::Object.Compositor, req.version) {
        log::debug("core", "bound global") {
          it.int("client", call.client_slot)
          .str("iface", req.interface_name)
          .uint("version", req.version)
          .uint("id", req.id);
        };
      }
    },
    GLOBAL_XDG_WM_BASE => {
      // if interface or version check failed, error was already posted so return
      guard validate_global_bind(srv, tx, call, req, xdg::WM_BASE_INTERFACE, xdg::WM_BASE_VERSION) else {
        return DispatchResult.Ok;
      }

      create_wm_base(srv, tx, state, call.client_slot, req.id, req.version);
      log::debug("core", "bound global") {
        it.int("client", call.client_slot)
        .str("iface", req.interface_name)
        .uint("version", req.version)
        .uint("id", req.id);
      };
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
        log::debug("core", "bound global") {
          it.int("client", call.client_slot)
          .str("iface", req.interface_name)
          .uint("version", req.version)
          .uint("id", req.id);
        };
      }
    },
    _ => post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown global binding"),
  }

  return DispatchResult.Ok;
}
