// Wire request router, wl_display/wl_registry dispatch, and O(client objects) client teardown.
namespace core;

import .wl.frame;
import .wl.region;
import .wl.surface;
import .xdg.popup;
import .xdg.positioner;
import .xdg.surface;
import .xdg.toplevel;
import .xdg.wm;

const MAX_FRAMES_PER_DRAIN: i64 = 64;

// Decodes and executes `wl_display` requests (`sync` and `get_registry`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table and staging buffer.
// - `tx` — Shared transmit byte pool.
// - `call` — Request metadata targeting `wl_display` (object ID 1).
// - `r` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_display(srv: wire::Server&, tx: slice_pool<u8>&, call: Call, r: binary::Reader&) -> DispatchResult {
  match call.opcode {
    wl::DISPLAY_REQ_SYNC => {
      let req, ok = wl::decode_display_sync(r);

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
      let req, ok = wl::decode_display_get_registry(r);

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
// - `r` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_registry(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  r: binary::Reader&,
) -> DispatchResult {
  // if opcode is not wl_registry.bind, report bad opcode
  guard call.opcode == wl::REGISTRY_REQ_BIND else { return DispatchResult.BadOpcode; }

  let req, ok = wl::decode_registry_bind(r);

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
fn dispatch_message(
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

  var r = binary::reader(payload);

  let res = match entry.obj {
    Display => dispatch_display(srv, tx, call, r),
    Registry => dispatch_registry(srv, tx, state, call, r),
    Callback => DispatchResult.BadOpcode,
    Compositor => dispatch_compositor(srv, tx, state, call, r),
    Surface s => {
      call.handle = make_handle(s.slot, s.gen);
      dispatch_surface(srv, tx, state, call, r)
    },
    Region reg => {
      call.handle = make_handle(reg.slot, reg.gen);
      dispatch_region(srv, tx, state, call, r)
    },
    XdgWmBase wm => {
      call.handle = make_handle(wm.slot, wm.gen);
      dispatch_wm_base(srv, tx, state, call, r)
    },
    XdgPositioner pos => {
      call.handle = make_handle(pos.slot, pos.gen);
      dispatch_positioner(srv, tx, state, call, r)
    },
    XdgSurface xs => {
      call.handle = make_handle(xs.slot, xs.gen);
      dispatch_xdg_surface(srv, tx, state, call, r)
    },
    XdgToplevel top => {
      call.handle = make_handle(top.slot, top.gen);
      dispatch_toplevel(srv, tx, state, call, r)
    },
    XdgPopup pop => {
      call.handle = make_handle(pop.slot, pop.gen);
      dispatch_popup(srv, tx, state, call, r)
    },
  };

  match res {
    Ok => {},
    BadArgs => bad_args(srv, tx, call),
    BadOpcode => bad_opcode(srv, tx, call),
  }
}

// Processes up to `MAX_FRAMES_PER_DRAIN` buffered complete frames for a client for multi-client fairness.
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
fn drain_client_messages(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
) -> bool {
  var processed: i64 = 0;
  while processed < MAX_FRAMES_PER_DRAIN {
    if srv.clients[client_slot].closing {
      return false;
    }

    let view = wire::recv_view(rx, srv.clients[client_slot]);
    match wire::peek_header(view) {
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
      Complete c => {
        let msg_len = c.header.size as i64;

        // borrow payload zero-copy from rx while dispatch mutates tx, state, and srv
        dispatch_message(srv, tx, state, client_slot, c.header, view[wire::HEADER_BYTES..msg_len]);
        wire::consume_recv(srv.clients[client_slot], msg_len);
        processed += 1;
      },
    }
  }

  if srv.clients[client_slot].closing { return false; }

  return match wire::peek_header(wire::recv_view(rx, srv.clients[client_slot])) {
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
fn teardown_client(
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
      Surface s => {
        let h = Handle {
          slot: s.slot,
          gen: s.gen
        };

        if has_slot(state.surfaces, h) {
          retire_surface_batches(srv, tx, state, h, client_slot, false);
        }

        release_handle_slot(state.surfaces, state.free_surfaces, state.live_surfaces, h);
      },
      Region reg => release_handle_slot(
        state.regions,
        state.free_regions,
        state.live_regions,
        Handle { slot: reg.slot, gen: reg.gen },
      ),
      XdgWmBase wm => release_handle_slot(
        state.wm_bases,
        state.free_wm_bases,
        state.live_wm_bases,
        Handle { slot: wm.slot, gen: wm.gen },
      ),
      XdgPositioner pos => release_handle_slot(
        state.positioners,
        state.free_positioners,
        state.live_positioners,
        Handle { slot: pos.slot, gen: pos.gen },
      ),
      XdgSurface xs => release_handle_slot(
        state.xdg_surfaces,
        state.free_xdg_surfaces,
        state.live_xdg_surfaces,
        Handle { slot: xs.slot, gen: xs.gen },
      ),
      XdgToplevel top => release_handle_slot(
        state.toplevels,
        state.free_toplevels,
        state.live_toplevels,
        Handle { slot: top.slot, gen: top.gen },
      ),
      XdgPopup pop => release_handle_slot(
        state.popups,
        state.free_popups,
        state.live_popups,
        Handle { slot: pop.slot, gen: pop.gen },
      ),
      Display,
      Registry,
      Callback,
      Compositor => {},
    }
  }

  wire::disconnect_wire_client(srv, rx, tx, client_slot);
}
