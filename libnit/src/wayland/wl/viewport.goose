// Surface extensions use the surface generation as their lifetime token.
namespace wayland;

fn dispatch_viewporter(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    view::VIEWPORTER_REQ_DESTROY => {
      guard view::decode_viewporter_destroy(reader) else { return DispatchResult.BadArgs; }
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    view::VIEWPORTER_REQ_GET_VIEWPORT => {
      let req, ok = view::decode_viewporter_get_viewport(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let h, found = srv.resolve_object(state, call.client_slot, req.surface, ObjectKind.Surface);
      let surface = state.surfaces.live_slot(h);
      guard found && surface else {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown viewport surface");
        return DispatchResult.Ok;
      }
      guard surface.viewport_id == 0 else {
        post_error(srv, tx, call, view::VIEWPORTER_ERROR_VIEWPORT_EXISTS, "surface already has a viewport");
        return DispatchResult.Ok;
      }

      let obj = server::Object.Viewport { slot: h.slot, gen: h.gen };
      if srv.bind_object(tx, call.client_slot, req.id, obj, call.version) {
        surface.viewport_id = req.id;
      }
    },
    _ => { return DispatchResult.BadOpcode; },
  }
  return DispatchResult.Ok;
}

fn dispatch_viewport(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  let surface = state.surfaces.live_slot(call.handle);
  if call.opcode == view::VIEWPORT_REQ_DESTROY {
    guard view::decode_viewport_destroy(reader) else { return DispatchResult.BadArgs; }

    if surface {
      surface.viewport_id = 0;
      surface.pending_mapping.source = geom::Rect {};
      surface.pending_mapping.destination = geom::Size {};
    }
    srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    return DispatchResult.Ok;
  }

  guard surface else {
    post_error(srv, tx, call, view::VIEWPORT_ERROR_NO_SURFACE, "viewport surface destroyed");
    return DispatchResult.Ok;
  }

  let pending .= surface.pending_mapping;
  match call.opcode {
    view::VIEWPORT_REQ_SET_SOURCE => {
      let r, ok = view::decode_viewport_set_source(reader);
      guard ok else { return DispatchResult.BadArgs; }

      if r.x == -256 && r.y == -256 && r.width == -256 && r.height == -256 {
        pending.source = geom::Rect {};
      } else if r.x >= 0 && r.y >= 0 && r.width > 0 && r.height > 0 {
        pending.source = geom::Rect { x: r.x, y: r.y, width: r.width, height: r.height };
      } else {
        post_error(srv, tx, call, view::VIEWPORT_ERROR_BAD_VALUE, "invalid viewport source");
      }
    },
    view::VIEWPORT_REQ_SET_DESTINATION => {
      let r, ok = view::decode_viewport_set_destination(reader);
      guard ok else { return DispatchResult.BadArgs; }

      if r.width == -1 && r.height == -1 {
        pending.destination = geom::Size {};
      } else if r.width > 0 && r.height > 0 {
        pending.destination = geom::Size { width: r.width, height: r.height };
      } else {
        post_error(srv, tx, call, view::VIEWPORT_ERROR_BAD_VALUE, "invalid viewport destination");
      }
    },
    _ => { return DispatchResult.BadOpcode; },
  }
  return DispatchResult.Ok;
}

// Validate the final state before copying a replacement buffer or changing the visible image.
fn validate_mapping(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  surface: const Surface&,
  pixels: geom::Size,
  size: geom::Size
) -> bool {
  let mapping = surface.pending_mapping;
  let src = mapping.source;
  guard pixels.width == 0 || size.width > 0 else {
    srv.post_error(
      tx,
      surface.client_slot,
      surface.object_id,
      wl::SURFACE_ERROR_INVALID_SIZE,
      "buffer dimensions must be multiples of scale"
    );
    return false;
  }

  if src.width == 0 { return true; }

  if mapping.destination.width == 0 && (src.width % 256 != 0 || src.height % 256 != 0) {
    srv.post_error(
      tx,
      surface.client_slot,
      surface.viewport_id,
      view::VIEWPORT_ERROR_BAD_SIZE,
      "fractional crop without destination"
    );
    return false;
  }

  if pixels.width == 0 { return true; }
  if (src.x as i64) + src.width > (size.width as i64) * 256
    || (src.y as i64) + src.height > (size.height as i64) * 256 {
      srv.post_error(
        tx,
        surface.client_slot,
        surface.viewport_id,
        view::VIEWPORT_ERROR_OUT_OF_BUFFER,
        "crop exceeds buffer"
      );
      return false;
  }
  return true;
}

fn dispatch_fractional_manager(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    frac::FRACTIONAL_SCALE_MANAGER_V1_REQ_DESTROY => {
      guard frac::decode_fractional_scale_manager_v1_destroy(reader) else { return DispatchResult.BadArgs; }
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    frac::FRACTIONAL_SCALE_MANAGER_V1_REQ_GET_FRACTIONAL_SCALE => {
      let req, ok = frac::decode_fractional_scale_manager_v1_get_fractional_scale(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let h, found = srv.resolve_object(state, call.client_slot, req.surface, ObjectKind.Surface);
      let surface = state.surfaces.live_slot(h);
      guard found && surface else {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown scale surface");
        return DispatchResult.Ok;
      }
      guard surface.fractional_id == 0 else {
        post_error(srv, tx, call, frac::FRACTIONAL_SCALE_MANAGER_V1_ERROR_FRACTIONAL_SCALE_EXISTS, "duplicate scale");
        return DispatchResult.Ok;
      }

      let obj = server::Object.FractionalScale { slot: h.slot, gen: h.gen };
      if srv.bind_object(tx, call.client_slot, req.id, obj, call.version) {
        surface.fractional_id = req.id;
        frac::send_fractional_scale_v1_preferred_scale(srv.out_buf, req.id, state.output.scale120);
        srv.queue_events(tx, call.client_slot);
      }
    },
    _ => { return DispatchResult.BadOpcode; },
  }
  return DispatchResult.Ok;
}

fn dispatch_fractional_scale(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  guard frac::decode_fractional_scale_v1_destroy(reader) else { return DispatchResult.BadArgs; }
  let surface = state.surfaces.live_slot(call.handle);
  if surface { surface.fractional_id = 0; }

  srv.destroy_object(tx, call.client_slot, call.obj_id, true);
  return DispatchResult.Ok;
}

// Publish a single output's scale preference independently of client buffer replacement.
//
// **Parameters**
//
// - `srv` owns the clients.
// - `tx` holds outgoing events.
// - `state` owns the logical output and surface bindings.
// - `scale120` gives the scale in units of 1/120 from 120 through 480.
fn set_output_scale(srv: server::Server&, tx: slice_pool<u8>&, state: State&, scale120: u32) {
  guard scale120 >= 120 && scale120 <= 480 && state.output.scale120 != scale120;

  let previous = state.output.scale120 as i64;

  state.output.scale120 = scale120;
  state.desktop.revision += 1;

  if state.output.width > 0 {
    srv.broadcast_output(tx, state.output, OutputChange.Resized);
    srv.refresh_membership(tx, state);
  }

  let seat .= state.seat;
  if seat.inside && !seat.pointer_explicit {
    seat.x = geom::clamp_i32(seat.x * previous / scale120);
    seat.y = geom::clamp_i32(seat.y * previous / scale120);
    srv.finish_pointer_motion(tx, state, seat.pointer.surface, (clock_ns() / 1000000) as! u32);
  }

  for &surface in state.surfaces.items {
    if !surface.active || surface.fractional_id == 0 { continue; }

    frac::send_fractional_scale_v1_preferred_scale(srv.out_buf, surface.fractional_id, scale120);
    srv.queue_events(tx, surface.client_slot);
  }
}
