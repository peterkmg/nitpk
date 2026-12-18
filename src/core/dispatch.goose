// Wire request router and O(client objects) client teardown.
namespace core;

import .desktop;
import .input.keyboard;
import .input.pointer;
import .input.seat;
import .pixels;
import .wl.commit;
import .wl.data_device;
import .wl.display;
import .wl.fixes;
import .wl.frame;
import .wl.geometry;
import .wl.output;
import .wl.region;
import .wl.repaint;
import .wl.seat;
import .wl.shm;
import .wl.shm_copy;
import .wl.shm_direct;
import .wl.shm_dispatch;
import .wl.shm_image;
import .wl.shm_meta;
import .wl.shm_worker;
import .wl.shm_worker_io;
import .wl.shm_worker_queue;
import .wl.subsurface;
import .wl.subsurface_cache;
import .wl.subsurface_order;
import .wl.subsurface_scene;
import .wl.subsurface_tree;
import .wl.surface;
import .xdg.configure;
import .xdg.interactive;
import .xdg.placement;
import .xdg.popup;
import .xdg.popup_stack;
import .xdg.positioner;
import .xdg.surface;
import .xdg.toplevel;
import .xdg.toplevel_dispatch;
import .xdg.wm;
import src.log.log;
import src.proto.wayland;
import src.proto.xdg_shell;

const SHM_BYTES_PER_TURN: u64 = 4 * 1024 * 1024;
const MAX_REQUESTS_PER_DRAIN: i64 = 64;

// Resolves the generated request signature metadata for `obj` at `(opcode, version)`.
//
// **Parameters**
//
// - `obj` — Bound wire object variant.
// - `opcode` — Incoming Wayland request opcode.
// - `version` — Negotiated bound interface version for `obj`.
//
// **Returns**
//
// Validated `wire::RequestSpec` (`valid == false` if the opcode is unsupported at `version`).
fn request_spec(obj: wire::Object, opcode: u16, version: u32) -> wire::RequestSpec {
  match obj {
    Display => wl::display_request_spec(opcode, version),
    Registry _ => wl::registry_request_spec(opcode, version),
    Seat => wl::seat_request_spec(opcode, version),
    Pointer _ => wl::pointer_request_spec(opcode, version),
    Keyboard _ => wl::keyboard_request_spec(opcode, version),
    Fixes => wl::fixes_request_spec(opcode, version),
    Output _ => wire::RequestSpec {},
    Callback => wire::RequestSpec {},
    Compositor => wl::compositor_request_spec(opcode, version),
    Shm => wl::shm_request_spec(opcode, version),
    ShmPool _ => wl::shm_pool_request_spec(opcode, version),
    Buffer _ => wl::buffer_request_spec(opcode, version),
    Surface _ => wl::surface_request_spec(opcode, version),
    Region _ => wl::region_request_spec(opcode, version),
    Subcompositor => wl::subcompositor_request_spec(opcode, version),
    Subsurface _ => wl::subsurface_request_spec(opcode, version),
    DataDeviceManager => wl::data_device_manager_request_spec(opcode, version),
    DataDevice _ => wl::data_device_request_spec(opcode, version),
    DataSource _ => wl::data_source_request_spec(opcode, version),
    XdgWmBase _ => xdg::wm_base_request_spec(opcode, version),
    XdgPositioner _ => xdg::positioner_request_spec(opcode, version),
    XdgSurface _ => xdg::surface_request_spec(opcode, version),
    XdgToplevel _ => xdg::toplevel_request_spec(opcode, version),
    XdgPopup _ => xdg::popup_request_spec(opcode, version),
  }
}

// Routes an xdg-shell wire object request to its interface dispatcher.
fn dispatch_xdg_object(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  obj: wire::Object,
  call: Call&,
  reader: binary::Reader&,
) -> DispatchResult {
  match obj {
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
    _ => DispatchResult.BadOpcode,
  }
}

// Routes a validated request to its bound interface dispatcher with the resolved entity handle.
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `tx` - Shared transmit byte pool.
// - `state` - Core protocol entity state.
// - `entry` - Bound wire object entry.
// - `call` - Request metadata populated with the resolved handle before dispatch.
// - `reader` - Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult` from the target interface dispatcher.
fn dispatch_object(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  entry: wire::ObjectEntry,
  call: Call&,
  reader: binary::Reader&,
) -> DispatchResult {
  match entry.obj {
    Display => dispatch_display(srv, tx, state, call, reader),
    Registry registry => {
      call.handle = make_handle(registry.slot, registry.gen);
      dispatch_registry(srv, tx, state, call, reader)
    },
    Seat => dispatch_seat(srv, tx, state, call, reader),
    Pointer device => dispatch_pointer(srv, tx, state, call, reader, device.gen),
    Keyboard _ => {
      guard wl::decode_keyboard_release(reader) else { return DispatchResult.BadArgs; }
      wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
      DispatchResult.Ok
    },
    Fixes => dispatch_fixes(srv, tx, state, call, reader),
    Output _ => DispatchResult.BadOpcode,
    Callback => DispatchResult.BadOpcode,
    Compositor => dispatch_compositor(srv, tx, state, call, reader),
    Shm => dispatch_shm(srv, tx, state, call, reader),
    ShmPool pool => {
      call.handle = make_handle(pool.slot, pool.gen);
      dispatch_shm_pool(srv, tx, state, call, reader)
    },
    Buffer buffer => {
      call.handle = make_handle(buffer.slot, buffer.gen);
      dispatch_buffer(srv, tx, state, call, reader)
    },
    Surface surface => {
      call.handle = make_handle(surface.slot, surface.gen);
      dispatch_surface(srv, tx, state, call, reader)
    },
    Region region => {
      call.handle = make_handle(region.slot, region.gen);
      dispatch_region(srv, tx, state, call, reader)
    },
    Subcompositor => dispatch_subcompositor(srv, tx, state, call, reader),
    Subsurface sub => {
      call.handle = make_handle(sub.slot, sub.gen);
      dispatch_subsurface(srv, tx, state, call, reader)
    },
    DataDeviceManager => dispatch_data_device_manager(srv, tx, state, call, reader),
    DataDevice dev => {
      call.handle = make_handle(dev.slot, dev.gen);
      dispatch_data_device(srv, tx, state, call, reader)
    },
    DataSource src => {
      call.handle = make_handle(src.slot, src.gen);
      dispatch_data_source(srv, tx, state, call, reader)
    },
    _ => dispatch_xdg_object(srv, tx, state, entry.obj, call, reader),
  }
}

// Resolves `hdr.object_id` in the wire table, validates the opcode against the object's bound
// version before decoding arguments, and routes `payload` to its interface dispatcher.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `client_slot` — Requesting client slot index.
// - `hdr` — Decoded 8-byte Wayland message header.
// - `payload` — Zero-copy request argument bytes following `hdr`.
//
// **Returns**
//
// `wire::FrameDispatch.NeedFds` if required ancillary FDs have not yet arrived.
// `wire::FrameDispatch.Consumed` if the frame was dispatched or rejected with a protocol error.
fn dispatch_request(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  hdr: wire::Header,
  payload: const u8[:],
) -> wire::FrameDispatch {
  let entry = wire::lookup_object(srv, client_slot, hdr.object_id);

  // consume the frame after posting invalid_object so drain_frames stops on closing
  guard entry else {
    wire::post_error(srv, tx, client_slot, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown object id");
    return wire::FrameDispatch.Consumed;
  }

  var call = Call {
    client_slot: client_slot,
    obj_id: hdr.object_id,
    opcode: hdr.opcode,
    version: entry.version,
    handle: Handle {},
  };

  // validate opcode against the object's bound version before decoding bytes or consuming FDs
  guard request_spec(entry.obj, hdr.opcode, entry.version).valid else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_METHOD, "unknown opcode for interface");
    return wire::FrameDispatch.Consumed;
  }

  log::trace("core", "request") {
    it.int("client", client_slot).uint("object", hdr.object_id).uint("opcode", hdr.opcode).int("bytes", payload.len);
  };

  var reader = binary::reader(payload);
  match dispatch_object(srv, tx, state, entry, call, reader) {
    Ok => if srv.clients[client_slot].paused { wire::FrameDispatch.Yield } else { wire::FrameDispatch.Consumed },
    NeedFds => wire::FrameDispatch.NeedFds,
    BadArgs => {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_METHOD, "malformed request payload");
      wire::FrameDispatch.Consumed
    },
    BadOpcode => {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_METHOD, "unknown opcode for interface");
      wire::FrameDispatch.Consumed
    },
  }
}

// Checks for a pending replacement before consuming a commit from an over-budget client.
//
// **Parameters**
//
// - `srv` — Wire object table.
// - `state` — Owner of pending surface attachments.
// - `slot` — Client sending the request.
// - `hdr` — Header of the next complete frame.
//
// **Returns**
//
// `true` for a surface commit with a staged replacement. Other requests, including
// detach and sync, can still run without copying pixels.
fn pending_shm_copy(srv: wire::Server&, state: State&, slot: i32, hdr: wire::Header) -> bool {
  if hdr.opcode != wl::SURFACE_REQ_COMMIT { return false; }

  let entry = wire::lookup_object(srv, slot, hdr.object_id);
  guard entry else { return false; }

  match entry.obj {
    Surface target => {
      let surface = live_slot(state.surfaces, make_handle(target.slot, target.gen));
      guard surface else { return false; }

      return surface.attachment.kind == AttachmentKind.Replace;
    },
    _ => { return false; },
  }
}

// Dispatches up to `MAX_REQUESTS_PER_DRAIN` complete requests per drain.
// Borrows request payloads zero-copy directly from `rx` while handlers stage replies into `tx`.
//
// **Parameters**
//
// - `srv` — Wire server owning client state and the object table.
// - `rx` — Shared receive byte pool holding unread client frames.
// - `tx` — Shared transmit byte pool receiving generated events.
// - `state` — Core protocol entity state.
// - `client_slot` — Client slot index to drain.
// - `prior_bytes` — Private pixels copied in earlier drains of this client turn.
//
// **Returns**
//
// `true` if a complete or malformed frame remains after reaching the request or copy budget.
fn drain_requests(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  prior_bytes: u64 = 0,
) -> bool {
  let before = state.shm.total_copied_bytes;
  let drained = wire::drain_frames(srv, rx, tx, client_slot, MAX_REQUESTS_PER_DRAIN) {
    wire_srv,
    wire_tx,
    slot,
    hdr,
    payload =>
      let copied = prior_bytes + (state.shm.total_copied_bytes - before);
    if copied >= SHM_BYTES_PER_TURN && pending_shm_copy(wire_srv, state, slot, hdr) {
      wire::FrameDispatch.Yield
    } else {
      dispatch_request(wire_srv, wire_tx, state, slot, hdr, payload)
    }
  };

  return drained == wire::DrainResult.MoreBuffered;
}

// Releases one core protocol entity owned by a disconnecting client.
fn release_client_object(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  obj: wire::Object,
) {
  match obj {
    Surface surface => release_surface(srv, tx, state, make_handle(surface.slot, surface.gen), client_slot, false),
    Region region => release_region(state, make_handle(region.slot, region.gen)),
    Subsurface sub => release_subsurface(srv, tx, state, make_handle(sub.slot, sub.gen), false),
    DataDevice dev => release_slot(
      state.data_devices,
      state.free_data_devices,
      state.live_data_devices,
      make_handle(dev.slot, dev.gen),
    ),
    DataSource src => release_slot(
      state.data_sources,
      state.free_data_sources,
      state.live_data_sources,
      make_handle(src.slot, src.gen),
    ),
    ShmPool pool => release_shm_pool(state, make_handle(pool.slot, pool.gen)),
    Buffer buffer => release_shm_buffer(state, make_handle(buffer.slot, buffer.gen)),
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
    Registry registry => { let _ = release_registry(state, make_handle(registry.slot, registry.gen)); },
    Pointer _ => {},
    Keyboard _ => {},
    Output _ => {},
    Seat,
    Display,
    Fixes,
    Callback,
    Compositor,
    Subcompositor,
    DataDeviceManager,
    Shm => {},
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
  guard client_slot >= 0 && client_slot < srv.clients.len && srv.clients[client_slot].active;

  log::debug("core", "tearing down client") {
    it.int("client", client_slot).int("objects", srv.clients[client_slot].owned_ids.len);
  };

  let grabbing = live_slot(state.popups, state.seat.popup);
  if grabbing && grabbing.client_slot == client_slot { state.seat.popup = Handle {}; }
  for i in srv.clients[client_slot].owned_ids.len {
    let obj_id = srv.clients[client_slot].owned_ids[i];
    let entry = wire::lookup_object(srv, client_slot, obj_id);
    guard entry else { continue; }
    release_client_object(srv, tx, state, client_slot, entry.obj);
  }

  cancel_client_shm_work(state, client_slot);
  disconnect_shm_client(state, client_slot);
  wire::close_client(srv, rx, tx, client_slot);
  // the root and its menus may have been released in any order
  sync_focus(srv, tx, state);
}
