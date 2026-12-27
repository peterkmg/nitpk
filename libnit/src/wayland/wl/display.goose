// Global advertisement, wl_display, and wl_registry request handlers.
namespace wayland;

// Only advertise levels supported by both child interfaces.
const ADVERTISED_COMPOSITOR_VERSION: u32 = 6;
const GLOBAL_COMPOSITOR: u32 = 1;
const GLOBAL_XDG_WM_BASE: u32 = 2;
const GLOBAL_SHM: u32 = 3;
const GLOBAL_FIXES: u32 = 4;
const GLOBAL_SEAT: u32 = 5;
const GLOBAL_SUBCOMPOSITOR: u32 = 6;
const GLOBAL_DATA_DEVICE_MANAGER: u32 = 7;
const GLOBAL_DECORATION: u32 = 8;
const GLOBAL_VIEWPORTER: u32 = 9;
const GLOBAL_FRACTIONAL: u32 = 10;
const GLOBAL_DMABUF: u32 = 11;

// Checks both prerequisites for advertising and binding the SHM global.
fn can_bind_shm(srv: server::Server&, state: State&) -> bool {
  srv.allow_client_fds && state.pixels != null
}

// Returns the Wayland interface name for a static global identifier.
inline fn global_iface(name: u32) -> const u8[:] {
  return match name {
    GLOBAL_COMPOSITOR => wl::COMPOSITOR_INTERFACE,
    GLOBAL_XDG_WM_BASE => xdg::WM_BASE_INTERFACE,
    GLOBAL_DMABUF => dma::DMABUF_V1_INTERFACE,
    GLOBAL_SHM => wl::SHM_INTERFACE,
    GLOBAL_FIXES => wl::FIXES_INTERFACE,
    GLOBAL_SUBCOMPOSITOR => wl::SUBCOMPOSITOR_INTERFACE,
    GLOBAL_DATA_DEVICE_MANAGER => wl::DATA_DEVICE_MANAGER_INTERFACE,
    GLOBAL_VIEWPORTER => view::VIEWPORTER_INTERFACE,
    GLOBAL_FRACTIONAL => frac::FRACTIONAL_SCALE_MANAGER_V1_INTERFACE,
    GLOBAL_DECORATION => decor::DECORATION_MANAGER_V1_INTERFACE,
    GLOBAL_SEAT => wl::SEAT_INTERFACE,
    _ => "",
  };
}

// Returns the advertised version for a static global, or 0 when disabled.
inline fn global_version(srv: server::Server&, state: State&, name: u32) -> u32 {
  return match name {
    GLOBAL_COMPOSITOR => ADVERTISED_COMPOSITOR_VERSION,
    GLOBAL_XDG_WM_BASE => xdg::WM_BASE_VERSION,
    GLOBAL_DMABUF => if state.dma_device != 0 { dma::DMABUF_V1_VERSION } else { 0 },
    GLOBAL_SHM => if srv.can_bind_shm(state) { wl::SHM_VERSION } else { 0 },
    GLOBAL_FIXES => wl::FIXES_VERSION,
    GLOBAL_SUBCOMPOSITOR => wl::SUBCOMPOSITOR_VERSION,
    GLOBAL_DATA_DEVICE_MANAGER => wl::DATA_DEVICE_MANAGER_VERSION,
    GLOBAL_VIEWPORTER => view::VIEWPORTER_VERSION,
    GLOBAL_FRACTIONAL => frac::FRACTIONAL_SCALE_MANAGER_V1_VERSION,
    GLOBAL_DECORATION => if state.frame_style.title > 0 { decor::DECORATION_MANAGER_V1_VERSION } else { 0 },
    GLOBAL_SEAT => if state.seat.enabled { wl::SEAT_VERSION } else { 0 },
    _ => 0,
  };
}

// Advertises the protocol globals supported by this server on a newly bound registry.
//
// **Parameters**
//
// - `srv` — Server holding the staging buffer and client table.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Client slot owning the registry.
// - `registry_id` — Newly bound `wl_registry` object ID.
// - `state` — Protocol capabilities and current output.
fn advertise_globals(srv: server::Server&, tx: slice_pool<u8>&, client_slot: i32, registry_id: u32, state: State&) {
  const for <Name> in [
    GLOBAL_COMPOSITOR,
    GLOBAL_XDG_WM_BASE,
    GLOBAL_SHM,
    GLOBAL_DMABUF,
    GLOBAL_FIXES,
    GLOBAL_SUBCOMPOSITOR,
    GLOBAL_DATA_DEVICE_MANAGER,
    GLOBAL_SEAT,
    GLOBAL_DECORATION,
    GLOBAL_VIEWPORTER,
    GLOBAL_FRACTIONAL
  ] {
    let version = srv.global_version(state, Name);
    if version != 0 {
      wl::send_registry_global(srv.out_buf, registry_id, Name, global_iface(Name), version);
    }
  }

  if state.output.width > 0 {
    wl::send_registry_global(srv.out_buf, registry_id, state.output.name, wl::OUTPUT_INTERFACE, wl::OUTPUT_VERSION);
  }

  srv.queue_events(tx, client_slot);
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
  srv: server::Server&,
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
      guard srv.bind_object(tx, call.client_slot, req.callback, server::Object.Callback, 1) else {
        return DispatchResult.Ok;
      }

      wl::send_callback_done(srv.out_buf, req.callback, 0);
      srv.destroy_object(tx, call.client_slot, req.callback, true);
    },
    wl::DISPLAY_REQ_GET_REGISTRY => {
      let req, ok = wl::decode_display_get_registry(reader);
      guard ok else { return DispatchResult.BadArgs; }

      // create_registry already posted an error on failure, so return Ok without a duplicate error
      guard srv.create_registry(tx, state, call.client_slot, req.registry) else {
        return DispatchResult.Ok;
      }

      srv.advertise_globals(tx, call.client_slot, req.registry, state);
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
  srv: server::Server&,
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
fn log_global_bound(client_slot: i32, req: wl::RegistryBind) {
  log::debug("wayland", "bound global") {
    it.int("client", client_slot)
      .str("iface", req.interface_name)
      .uint("version", req.version)
      .uint("id", req.id);
  };
}

// Validates and binds a stateless global (`wl_compositor`, `wl_fixes`, `wl_subcompositor`, `wl_data_device_manager`).
fn bind_stateless_global(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  call: Call,
  req: wl::RegistryBind,
  obj: server::Object,
  max_version: u32,
) {
  let expected_iface = match obj {
    Compositor => wl::COMPOSITOR_INTERFACE,
    Fixes => wl::FIXES_INTERFACE,
    Subcompositor => wl::SUBCOMPOSITOR_INTERFACE,
    Viewporter => view::VIEWPORTER_INTERFACE,
    FractionalManager => frac::FRACTIONAL_SCALE_MANAGER_V1_INTERFACE,
    DecorationManager => decor::DECORATION_MANAGER_V1_INTERFACE,
    DataDeviceManager => wl::DATA_DEVICE_MANAGER_INTERFACE,
    _ => "",
  };

  let id = req.id;
  let version = req.version;

  guard srv.validate_global_bind(tx, call, req, expected_iface, max_version);

  if srv.bind_object(tx, call.client_slot, id, obj, version) {
    log::debug("wayland", "bound global") {
      it.int("client", call.client_slot)
        .str("iface", expected_iface)
        .uint("version", version)
        .uint("id", id);
    };
  }
}

// Returns the wire object kind for a stateless global identifier.
inline fn global_object(name: u32) -> server::Object {
  return match name {
    GLOBAL_COMPOSITOR => server::Object.Compositor,
    GLOBAL_FIXES => server::Object.Fixes,
    GLOBAL_SUBCOMPOSITOR => server::Object.Subcompositor,
    GLOBAL_VIEWPORTER => server::Object.Viewporter,
    GLOBAL_FRACTIONAL => server::Object.FractionalManager,
    GLOBAL_DECORATION => server::Object.DecorationManager,
    _ => server::Object.DataDeviceManager,
  };
}

// Decodes and executes `wl_registry.bind` requests, verifying global ID, interface name, and version.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `wl_registry` object.
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_registry(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  guard call.opcode == wl::REGISTRY_REQ_BIND else { return DispatchResult.BadOpcode; }

  let req, ok = wl::decode_registry_bind(reader);
  guard ok else { return DispatchResult.BadArgs; }

  match req.name {
    GLOBAL_XDG_WM_BASE => {
      guard srv.validate_global_bind(
        tx,
        call,
        req,
        global_iface(GLOBAL_XDG_WM_BASE),
        srv.global_version(state, GLOBAL_XDG_WM_BASE),
      ) else {
        return DispatchResult.Ok;
      }

      srv.create_wm_base(tx, state, call.client_slot, req.id, req.version);
      log_global_bound(call.client_slot, req);
    },
    GLOBAL_DMABUF => { srv.bind_dma(tx, state, call, req); },
    GLOBAL_SHM => {
      guard srv.can_bind_shm(state) else {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown global binding");
        return DispatchResult.Ok;
      }

      guard srv.validate_global_bind(tx, call, req, wl::SHM_INTERFACE, wl::SHM_VERSION) else {
        return DispatchResult.Ok;
      }

      if srv.bind_object(tx, call.client_slot, req.id, server::Object.Shm, req.version) {
        srv.advertise_shm_formats(tx, call.client_slot, req.id);
        log_global_bound(call.client_slot, req);
      }
    },
    GLOBAL_SEAT => { srv.bind_seat(tx, state, call, req) },
    const for <Name> in [
      GLOBAL_COMPOSITOR,
      GLOBAL_FIXES,
      GLOBAL_SUBCOMPOSITOR,
      GLOBAL_DATA_DEVICE_MANAGER,
      GLOBAL_DECORATION,
      GLOBAL_VIEWPORTER,
      GLOBAL_FRACTIONAL
    ] {
      Name => srv.bind_stateless_global(tx, call, req, global_object(Name), srv.global_version(state, Name)),
    },
    _ => { srv.bind_output(tx, state, call, req) },
  }

  return DispatchResult.Ok;
}
