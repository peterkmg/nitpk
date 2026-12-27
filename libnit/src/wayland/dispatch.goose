// Wire request router and O(client objects) client teardown.
namespace wayland;

import .content;
import .decoration;
import .desktop;
import .desktop_ops;
import .dmabuf.feedback;
import .dmabuf.params;
import .dmabuf.storage;
import .pixels;
import .seat.dispatch;
import .seat.keyboard;
import .seat.pointer;
import .seat.seat;
import .shm.copy;
import .shm.direct;
import .shm.dispatch;
import .shm.image;
import .shm.meta;
import .shm.shm;
import .shm.worker;
import .shm.worker_io;
import .shm.worker_queue;
import .subsurface.cache;
import .subsurface.cache_merge;
import .subsurface.order;
import .subsurface.scene;
import .subsurface.subsurface;
import .subsurface.sync;
import .subsurface.tree;
import .wl.clipboard;
import .wl.commit;
import .wl.data_device;
import .wl.display;
import .wl.fixes;
import .wl.frame;
import .wl.geometry;
import .wl.output;
import .wl.region;
import .wl.repaint;
import .wl.surface;
import .wl.surface_dispatch;
import .wl.viewport;
import .xdg.configure;
import .xdg.decoration;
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
import src.proto.decoration;
import src.proto.dmabuf;
import src.proto.fractional;
import src.proto.viewport;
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
fn request_spec(obj: server::Object, opcode: u16, version: u32) -> wire::RequestSpec {
  match obj {
    Display => wl::display_request_spec(opcode, version),
    Registry _ => wl::registry_request_spec(opcode, version),
    Seat => wl::seat_request_spec(opcode, version),
    Pointer _ => wl::pointer_request_spec(opcode, version),
    Keyboard _ => wl::keyboard_request_spec(opcode, version),
    Fixes => wl::fixes_request_spec(opcode, version),
    Output _ => wl::output_request_spec(opcode, version),
    Callback => wire::RequestSpec {},
    Compositor => wl::compositor_request_spec(opcode, version),
    Dmabuf => dma::dmabuf_v1_request_spec(opcode, version),
    DmaParams _ => dma::buffer_params_v1_request_spec(opcode, version),
    DmaFeedback => dma::dmabuf_feedback_v1_request_spec(opcode, version),
    Shm => wl::shm_request_spec(opcode, version),
    ShmPool _ => wl::shm_pool_request_spec(opcode, version),
    Buffer _ => wl::buffer_request_spec(opcode, version),
    Surface _ => wl::surface_request_spec(opcode, version),
    Region _ => wl::region_request_spec(opcode, version),
    Subcompositor => wl::subcompositor_request_spec(opcode, version),
    Subsurface _ => wl::subsurface_request_spec(opcode, version),
    Viewporter => view::viewporter_request_spec(opcode, version),
    Viewport _ => view::viewport_request_spec(opcode, version),
    FractionalManager => frac::fractional_scale_manager_v1_request_spec(opcode, version),
    FractionalScale _ => frac::fractional_scale_v1_request_spec(opcode, version),
    DecorationManager => decor::decoration_manager_v1_request_spec(opcode, version),
    Decoration _ => decor::toplevel_decoration_v1_request_spec(opcode, version),
    DataDeviceManager => wl::data_device_manager_request_spec(opcode, version),
    DataOffer _ => wl::data_offer_request_spec(opcode, version),
    DataDevice _ => wl::data_device_request_spec(opcode, version),
    DataSource _ => wl::data_source_request_spec(opcode, version),
    XdgWmBase _ => xdg::wm_base_request_spec(opcode, version),
    XdgPositioner _ => xdg::positioner_request_spec(opcode, version),
    XdgSurface _ => xdg::surface_request_spec(opcode, version),
    XdgToplevel _ => xdg::toplevel_request_spec(opcode, version),
    XdgPopup _ => xdg::popup_request_spec(opcode, version),
  }
}

// Extracts the protocol entity handle stored inside a bound wire object, if any.
inline fn object_handle(obj: server::Object) -> ds::Handle {
  return match obj {
    Registry x => ds::Handle { slot: x.slot, gen: x.gen },
    ShmPool x => ds::Handle { slot: x.slot, gen: x.gen },
    DmaParams x => ds::Handle { slot: x.slot, gen: x.gen },
    Buffer x => ds::Handle { slot: x.slot, gen: x.gen },
    Viewport x => ds::Handle { slot: x.slot, gen: x.gen },
    FractionalScale x => ds::Handle { slot: x.slot, gen: x.gen },
    Surface x => ds::Handle { slot: x.slot, gen: x.gen },
    Region x => ds::Handle { slot: x.slot, gen: x.gen },
    Subsurface x => ds::Handle { slot: x.slot, gen: x.gen },
    DataOffer x => ds::Handle { slot: x.slot, gen: x.gen },
    DataDevice x => ds::Handle { slot: x.slot, gen: x.gen },
    DataSource x => ds::Handle { slot: x.slot, gen: x.gen },
    XdgWmBase x => ds::Handle { slot: x.slot, gen: x.gen },
    XdgPositioner x => ds::Handle { slot: x.slot, gen: x.gen },
    XdgSurface x => ds::Handle { slot: x.slot, gen: x.gen },
    Decoration x => ds::Handle { slot: x.slot, gen: x.gen },
    XdgToplevel x => ds::Handle { slot: x.slot, gen: x.gen },
    XdgPopup x => ds::Handle { slot: x.slot, gen: x.gen },
    _ => ds::Handle {},
  };
}

// Translates a protocol dispatcher result into a wire frame-dispatch outcome.
fn finish_dispatch(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  call: Call,
  result: DispatchResult,
) -> server::FrameDispatch {
  return match result {
    Ok => {
      if srv.clients[call.client_slot].paused {
        server::FrameDispatch.Yield
      } else {
        server::FrameDispatch.Consumed
      }
    },
    NeedFds => { server::FrameDispatch.NeedFds },
    BadArgs => {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_METHOD, "malformed request payload");
      server::FrameDispatch.Consumed
    },
    BadOpcode => {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_METHOD, "unknown opcode for interface");
      server::FrameDispatch.Consumed
    },
  };
}

// Stateless destructors still require an exact payload before removing the binding.
fn release_binding(srv: server::Server&, tx: slice_pool<u8>&, call: Call, valid: bool) -> DispatchResult {
  guard valid else { return DispatchResult.BadArgs; }
  srv.destroy_object(tx, call.client_slot, call.obj_id, true);
  return DispatchResult.Ok;
}

// Validates one incoming wire frame and routes it to its bound interface dispatcher.
fn dispatch_request<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  hdr: wire::Header,
  payload: const u8[:],
) -> server::FrameDispatch {
  let entry = srv.lookup_object(client_slot, hdr.object_id);
  guard entry else {
    srv.post_error(tx, client_slot, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown object id");
    return server::FrameDispatch.Consumed;
  }

  let call = Call {
    client_slot: client_slot,
    obj_id: hdr.object_id,
    opcode: hdr.opcode,
    version: entry.version,
    handle: entry.obj.object_handle(),
  };

  guard entry.obj.request_spec(hdr.opcode, entry.version).valid else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_METHOD, "unknown opcode for interface");
    return server::FrameDispatch.Consumed;
  }

  log::trace("wayland", "request") {
    it.int("client", client_slot).uint("object", hdr.object_id).uint("opcode", hdr.opcode).int("bytes", payload.len);
  };

  var reader = binary::reader(payload);
  let result = match entry.obj {
    Display => { srv.dispatch_display(tx, state, call, reader) },
    Registry _ => { srv.dispatch_registry(tx, state, call, reader) },
    Seat => { srv.dispatch_seat(tx, state, call, reader) },
    Pointer device => { srv.dispatch_pointer(tx, state, call, reader, device.gen) },
    Keyboard _ => { srv.release_binding(tx, call, wl::decode_keyboard_release(reader)) },
    Fixes => { srv.dispatch_fixes(tx, state, call, reader) },
    Output _ => { srv.release_binding(tx, call, wl::decode_output_release(reader)) },
    Callback => { DispatchResult.BadOpcode },
    Compositor => { srv.dispatch_compositor(tx, state, call, reader) },
    Dmabuf => { srv.dispatch_dmabuf(tx, state, call, reader) },
    DmaParams _ => { srv.dispatch_dma_params(tx, state, call, reader) },
    DmaFeedback => { srv.release_binding(tx, call, dma::decode_dmabuf_feedback_v1_destroy(reader)) },
    Shm => { srv.dispatch_shm(tx, state, call, reader) },
    ShmPool _ => { srv.dispatch_shm_pool(tx, state, call, reader) },
    Buffer _ => { srv.dispatch_buffer(tx, state, call, reader) },
    Surface _ => { srv.dispatch_surface(tx, state, call, reader, OnWindow) },
    Region _ => { srv.dispatch_region(tx, state, call, reader) },
    Subcompositor => { srv.dispatch_subcompositor(tx, state, call, reader) },
    Subsurface _ => { srv.dispatch_subsurface(tx, state, call, reader) },
    Viewporter => { srv.dispatch_viewporter(tx, state, call, reader) },
    Viewport _ => { srv.dispatch_viewport(tx, state, call, reader) },
    FractionalManager => { srv.dispatch_fractional_manager(tx, state, call, reader) },
    FractionalScale _ => { srv.dispatch_fractional_scale(tx, state, call, reader) },
    DecorationManager => { srv.dispatch_decoration_manager(tx, state, call, reader) },
    Decoration _ => { srv.dispatch_decoration(tx, state, call, reader) },
    DataDeviceManager => { srv.dispatch_data_device_manager(tx, state, call, reader) },
    DataOffer _ => { srv.dispatch_data_offer(tx, state, call, reader) },
    DataDevice _ => { srv.dispatch_data_device(tx, state, call, reader) },
    DataSource _ => { srv.dispatch_data_source(tx, state, call, reader) },
    XdgWmBase _ => { srv.dispatch_wm_base(tx, state, call, reader) },
    XdgPositioner _ => { srv.dispatch_positioner(tx, state, call, reader) },
    XdgSurface _ => { srv.dispatch_xdg_surface(tx, state, call, reader) },
    XdgToplevel _ => { srv.dispatch_toplevel(tx, state, call, reader, OnWindow) },
    XdgPopup _ => { srv.dispatch_popup(tx, state, call, reader) },
  };

  return srv.finish_dispatch(tx, call, result);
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
fn pending_shm_copy(srv: server::Server&, state: State&, slot: i32, hdr: wire::Header) -> bool {
  if hdr.opcode != wl::SURFACE_REQ_COMMIT { return false; }

  let entry = srv.lookup_object(slot, hdr.object_id);
  guard entry else { return false; }

  match entry.obj {
    Surface target => {
      let surface = state.surfaces.live_slot(ds::Handle { slot: target.slot, gen: target.gen });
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
fn drain_requests<OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  prior_bytes: u64 = 0,
) -> bool {
  let before = state.shm.total_copied_bytes;
  let drained = srv.drain_frames(rx, tx, client_slot, MAX_REQUESTS_PER_DRAIN) {
    wire_srv,
    wire_tx,
    slot,
    hdr,
    payload =>
      let copied = prior_bytes + (state.shm.total_copied_bytes - before);
    if copied >= SHM_BYTES_PER_TURN && wire_srv.pending_shm_copy(state, slot, hdr) {
      server::FrameDispatch.Yield
    } else {
      wire_srv.dispatch_request(wire_tx, state, slot, hdr, payload, OnWindow)
    }
  };

  return drained == server::DrainResult.MoreBuffered;
}

// Releases one core protocol entity owned by a disconnecting client, returning any unmapped toplevel.
inline fn release_client_object(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  obj: server::Object,
) -> UnmapRecord {
  let handle = obj.object_handle();

  match obj {
    Surface _ => { return srv.release_surface_raw(tx, state, handle, client_slot, false); },
    Region _ => { let _ = state.release_region(handle); },
    Subsurface _ => { srv.release_subsurface(tx, state, handle, false); },
    DataOffer _ => {},
    DataDevice _ => { state.data_devices.release_slot(handle); },
    DataSource _ => { srv.drop_data_source(tx, state, handle, true); },
    DmaParams _ => { state.drop_dma_params(handle); },
    Dmabuf, DmaFeedback => {},
    ShmPool _ => { let _ = state.release_shm_pool(handle); },
    Buffer _ => { let _ = state.release_buffer(handle); },
    XdgWmBase _ => { state.wm_bases.release_slot(handle); },
    XdgPositioner _ => { state.positioners.release_slot(handle); },
    XdgSurface _ => { state.xdg_surfaces.release_slot(handle); },
    XdgToplevel _ => { state.toplevels.release_slot(handle); },
    XdgPopup _ => { state.popups.release_slot(handle); },
    Registry _ => { let _ = state.release_registry(handle); },
    Pointer _ => {},
    Keyboard _ => {},
    Output _ => {},
    Decoration _ => {},
    Viewport _ => {},
    FractionalScale _ => {},
    Seat,
    Display,
    Fixes,
    Callback,
    Compositor,
    Subcompositor,
    Viewporter,
    FractionalManager,
    DecorationManager,
    DataDeviceManager,
    Shm => {},
  };

  return UnmapRecord {};
}

// Releases all core protocol entities owned by a disconnecting client in `O(client objects)`,
// tears down wire resources, notifies `OnWindow` for each unmapped root toplevel, and syncs focus.
fn disconnect_client<OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
) {
  guard client_slot >= 0 && client_slot < srv.clients.len && srv.clients[client_slot].active;

  log::debug("wayland", "tearing down client") {
    it.int("client", client_slot).int("objects", srv.clients[client_slot].owned_ids.len);
  };

  let grabbing = state.popups.live_slot(state.seat.popup);
  if grabbing && grabbing.client_slot == client_slot { state.seat.popup = ds::Handle {}; }

  // preserve any outer disconnect's [0..base) slice so reentrant callbacks cannot invalidate it
  let base = state.unmapped_scratch.len;
  defer {
    while state.unmapped_scratch.len > base {
      let _ = state.unmapped_scratch.pop();
    }
  }

  for i in srv.clients[client_slot].owned_ids.len {
    let obj_id = srv.clients[client_slot].owned_ids[i];
    let entry = srv.lookup_object(client_slot, obj_id);
    guard entry else { continue; }

    let rec = srv.release_client_object(tx, state, client_slot, entry.obj);
    if rec.toplevel.is_set() {
      state.unmapped_scratch.push(rec);
    }
  }

  state.cancel_dma_wait(client_slot);
  state.cancel_client_shm_work(client_slot);
  state.disconnect_shm_client(client_slot);
  srv.close_client(rx, tx, client_slot);

  let end = state.unmapped_scratch.len;
  for i in base..end {
    srv.emit_unmapped(tx, state, state.unmapped_scratch[i], OnWindow);
  }

  // the root and its menus may have been released in any order
  srv.sync_focus(tx, state);
}
