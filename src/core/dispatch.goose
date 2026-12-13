// Wire request router, wl_display/wl_registry dispatch, and O(client objects) client teardown.
namespace core;

import .wl.commit;
import .wl.frame;
import .wl.region;
import .wl.surface;
import .xdg.configure;
import .xdg.popup;
import .xdg.positioner;
import .xdg.surface;
import .xdg.toplevel;
import .xdg.wm;

const MAX_REQUESTS_PER_DRAIN: i64 = 64;

// Decodes and executes `wl_display` requests (`sync` and `get_registry`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table and staging buffer.
// - `tx` — Shared transmit byte pool.
// - `call` — Request metadata targeting `wl_display` (object ID 1).
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_display(srv: wire::Server&, tx: slice_pool<u8>&, call: Call, reader: binary::Reader&) -> DispatchResult {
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

      wire::advertise_globals(srv, tx, call.client_slot, req.registry);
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
    wire::GLOBAL_COMPOSITOR => {
      // if interface or version check failed, error was already posted so return
      guard validate_global_bind(srv, tx, call, req, wl::COMPOSITOR_INTERFACE, wl::COMPOSITOR_VERSION) else {
        return DispatchResult.Ok;
      }

      wire::bind_object(srv, tx, call.client_slot, req.id, wire::Object.Compositor, req.version);
    },
    wire::GLOBAL_XDG_WM_BASE => {
      // if interface or version check failed, error was already posted so return
      guard validate_global_bind(srv, tx, call, req, xdg::WM_BASE_INTERFACE, xdg::WM_BASE_VERSION) else {
        return DispatchResult.Ok;
      }

      create_wm_base(srv, tx, state, call.client_slot, req.id, req.version);
    },
    _ => post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown global binding"),
  }

  return DispatchResult.Ok;
}

// Resolves `hdr.object_id` in the wire table and routes `payload` to its interface dispatcher,
// posting `wl_display.invalid_object` if the object ID is unknown or already destroyed.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `client_slot` — Requesting client slot index.
// - `hdr` — Decoded 8-byte Wayland message header.
// - `payload` — Zero-copy request argument bytes following `hdr`.
fn dispatch_request(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  hdr: wire::Header,
  payload: const u8[:],
) {
  let entry = wire::lookup_object(srv, client_slot, hdr.object_id);

  // if object id is unknown or destroyed, post invalid_object error
  guard entry else {
    wire::post_error(srv, tx, client_slot, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown object id");
    return;
  }

  var call = Call {
    client_slot: client_slot,
    obj_id: hdr.object_id,
    opcode: hdr.opcode,
    version: entry.version,
    handle: Handle {},
  };

  var reader = binary::reader(payload);

  let result = match entry.obj {
    Display => dispatch_display(srv, tx, call, reader),
    Registry => dispatch_registry(srv, tx, state, call, reader),
    Callback => DispatchResult.BadOpcode,
    Compositor => dispatch_compositor(srv, tx, state, call, reader),
    Surface surface => {
      call.handle = make_handle(surface.slot, surface.gen);
      dispatch_surface(srv, tx, state, call, reader)
    },
    Region region => {
      call.handle = make_handle(region.slot, region.gen);
      dispatch_region(srv, tx, state, call, reader)
    },
    XdgWmBase wm_base => {
      call.handle = make_handle(wm_base.slot, wm_base.gen);
      dispatch_wm_base(srv, tx, state, call, reader)
    },
    XdgPositioner positioner => {
      call.handle = make_handle(positioner.slot, positioner.gen);
      dispatch_positioner(srv, tx, state, call, reader)
    },
    XdgSurface xdg_surface => {
      call.handle = make_handle(xdg_surface.slot, xdg_surface.gen);
      dispatch_xdg_surface(srv, tx, state, call, reader)
    },
    XdgToplevel toplevel => {
      call.handle = make_handle(toplevel.slot, toplevel.gen);
      dispatch_toplevel(srv, tx, state, call, reader)
    },
    XdgPopup popup => {
      call.handle = make_handle(popup.slot, popup.gen);
      dispatch_popup(srv, tx, state, call, reader)
    },
  };

  match result {
    Ok => {},
    BadArgs => post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_METHOD, "malformed request payload"),
    BadOpcode => post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_METHOD, "unknown opcode for interface"),
  }
}

// Dispatches up to `MAX_REQUESTS_PER_DRAIN` complete requests per client turn.
// Borrows request payloads zero-copy directly from `rx` while handlers stage replies into `tx`.
//
// **Parameters**
//
// - `srv` — Wire server owning client state and the object table.
// - `rx` — Shared receive byte pool holding unread client frames.
// - `tx` — Shared transmit byte pool receiving generated events.
// - `state` — Core protocol entity state.
// - `client_slot` — Client slot index to drain.
//
// **Returns**
//
// `true` if a complete or malformed frame remains after hitting the drain cap.
fn drain_requests(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
) -> bool {
  var processed: i64 = 0;
  while processed < MAX_REQUESTS_PER_DRAIN {
    if srv.clients[client_slot].closing {
      return false;
    }

    let view = wire::recv_view(rx, srv.clients[client_slot]);
    match wire::peek_msg(view) {
      Incomplete => {
        return false;
      },
      Malformed => {
        wire::post_error(
          srv,
          tx,
          client_slot,
          wire::DISPLAY_ID,
          wl::DISPLAY_ERROR_INVALID_METHOD,
          "invalid wire header",
        );

        return false;
      },
      Complete message => {
        let msg_len = message.header.size as i64;

        // borrow payload zero-copy from rx while dispatch mutates tx, state, and srv
        dispatch_request(srv, tx, state, client_slot, message.header, view[wire::HEADER_BYTES..msg_len]);
        wire::consume_recv(srv.clients[client_slot], msg_len);
        processed += 1;
      },
    }
  }

  if srv.clients[client_slot].closing { return false; }

  return match wire::peek_msg(wire::recv_view(rx, srv.clients[client_slot])) {
    Incomplete => false,
    _ => true,
  };
}

// Releases all core protocol entities owned by a disconnecting client in `O(client objects)`
// and then tears down the client's wire resources and pooled I/O spans.
//
// **Parameters**
//
// - `srv` — Wire server owning the client table and wire object dictionary.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity pools.
// - `client_slot` — Disconnecting client slot index.
fn disconnect_client(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
) {
  // if client_slot is out of range or already inactive, skip teardown
  guard client_slot >= 0 && client_slot < srv.clients.len && srv.clients[client_slot].active;

  for i in srv.clients[client_slot].owned_ids.len {
    let obj_id = srv.clients[client_slot].owned_ids[i];
    let entry = wire::lookup_object(srv, client_slot, obj_id);

    // if owned_ids entry is already absent from srv.objects, skip it
    guard entry else { continue; }

    match entry.obj {
      Surface surface => release_surface(srv, tx, state, make_handle(surface.slot, surface.gen), client_slot, false),
      Region region => release_region(state, make_handle(region.slot, region.gen)),
      XdgWmBase wm_base => release_slot(
        state.wm_bases,
        state.free_wm_bases,
        state.live_wm_bases,
        make_handle(wm_base.slot, wm_base.gen),
      ),
      XdgPositioner positioner => release_slot(
        state.positioners,
        state.free_positioners,
        state.live_positioners,
        make_handle(positioner.slot, positioner.gen),
      ),
      XdgSurface xdg_surface => release_slot(
        state.xdg_surfaces,
        state.free_xdg_surfaces,
        state.live_xdg_surfaces,
        make_handle(xdg_surface.slot, xdg_surface.gen),
      ),
      XdgToplevel toplevel => release_slot(
        state.toplevels,
        state.free_toplevels,
        state.live_toplevels,
        make_handle(toplevel.slot, toplevel.gen),
      ),
      XdgPopup popup => release_slot(
        state.popups,
        state.free_popups,
        state.live_popups,
        make_handle(popup.slot, popup.gen),
      ),
      Display,
      Registry,
      Callback,
      Compositor => {},
    }
  }

  wire::close_client(srv, rx, tx, client_slot);
}
