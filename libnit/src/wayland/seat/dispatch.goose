// Device resources outlive their seat binding but never a capability generation.
namespace wayland;

fn bind_seat(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: wl::RegistryBind) {
  guard state.seat.enabled else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown global binding");
    return;
  }

  let id = req.id;
  let version = req.version;
  guard srv.validate_global_bind(tx, call, req, wl::SEAT_INTERFACE, wl::SEAT_VERSION) else { return; }

  if srv.bind_object(tx, call.client_slot, id, server::Object.Seat, version) {
    if version >= wl::SEAT_EVT_NAME_SINCE {
      let seat_name = if state.seat.name.len > 0 { state.seat.name[..] } else { "seat0" };
      wl::send_seat_name(srv.out_buf, id, seat_name);
    }

    wl::send_seat_capabilities(srv.out_buf, id, state.seat.caps);
    srv.queue_events(tx, call.client_slot);
  }
}

// Binds a new `wl_pointer` resource and sends initial `enter` if the client currently owns pointer focus.
fn bind_seat_pointer(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  new_id: u32,
) {
  let seat .= state.seat;
  let slot = call.client_slot;
  let obj = server::Object.Pointer { gen: seat.pointer_gen };
  guard srv.bind_object(tx, slot, new_id, obj, call.version) && seat.pointer.owned_by(srv, slot);

  let surface = state.surfaces.live_slot(seat.pointer.surface);
  guard surface;

  let binding: DeviceBinding[1] = [DeviceBinding { slot: slot, id: new_id, version: call.version }];
  srv.pointer_events(seat, surface, binding, PointerEvent.Enter);
  srv.queue_events(tx, slot);
}

// Binds a new `wl_keyboard` resource, sends keymap/repeat info, and enters if focused.
fn bind_seat_keyboard(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  new_id: u32,
) {
  let seat .= state.seat;
  let slot = call.client_slot;
  let obj = server::Object.Keyboard { gen: seat.keyboard_gen };
  guard srv.bind_object(tx, slot, new_id, obj, call.version) && seat.map_fd >= 0;

  srv.describe_keyboard(tx, seat, DeviceBinding { slot: slot, id: new_id, version: call.version }, true);
  guard !srv.clients[slot].closing && seat.keyboard.owned_by(srv, slot);

  let surface = state.surfaces.live_slot(seat.keyboard.surface);
  guard surface;

  let serial = state.allocate_serial();
  seat.clipboard.record_serial(serial);
  srv.keyboard_event(seat, new_id, surface.object_id, serial, KeyboardEvent.Enter);
  srv.queue_events(tx, slot);
}

fn dispatch_seat(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  let seen = state.seat.seen;
  match call.opcode {
    wl::SEAT_REQ_RELEASE => {
      guard wl::decode_seat_release(reader) else { return DispatchResult.BadArgs; }
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    wl::SEAT_REQ_GET_POINTER => {
      let req, ok = wl::decode_seat_get_pointer(reader);
      guard ok else { return DispatchResult.BadArgs; }

      if (seen & wl::SEAT_CAPABILITY_POINTER) != 0 {
        srv.bind_seat_pointer(tx, state, call, req.id);
      } else {
        post_error(srv, tx, call, wl::SEAT_ERROR_MISSING_CAPABILITY, "seat never had this device");
      }
    },
    wl::SEAT_REQ_GET_KEYBOARD => {
      let req, ok = wl::decode_seat_get_keyboard(reader);
      guard ok else { return DispatchResult.BadArgs; }

      if (seen & wl::SEAT_CAPABILITY_KEYBOARD) != 0 {
        srv.bind_seat_keyboard(tx, state, call, req.id);
      } else {
        post_error(srv, tx, call, wl::SEAT_ERROR_MISSING_CAPABILITY, "seat never had this device");
      }
    },
    wl::SEAT_REQ_GET_TOUCH => {
      let _, ok = wl::decode_seat_get_touch(reader);
      guard ok else { return DispatchResult.BadArgs; }

      post_error(srv, tx, call, wl::SEAT_ERROR_MISSING_CAPABILITY, "seat never had this device");
    },
    _ => { return DispatchResult.BadOpcode; },
  }
  return DispatchResult.Ok;
}

fn dispatch_pointer(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
  gen: u32,
) -> DispatchResult {
  match call.opcode {
    wl::POINTER_REQ_RELEASE => {
      guard wl::decode_pointer_release(reader) else { return DispatchResult.BadArgs; }
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    wl::POINTER_REQ_SET_CURSOR => {
      let req, ok = wl::decode_pointer_set_cursor(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let seat .= state.seat;
      let focus = seat.pointer;
      guard gen == seat.pointer_gen && focus.serial == req.serial && focus.owned_by(srv, call.client_slot) else {
        return DispatchResult.Ok;
      }

      if req.surface == 0 {
        seat.cursor = ds::Handle {};
        return DispatchResult.Ok;
      }

      let handle, valid = srv.resolve_object(state, call.client_slot, req.surface, ObjectKind.Surface);
      let surface = state.surfaces.live_slot(handle);
      guard valid && surface else {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid cursor surface");
        return DispatchResult.Ok;
      }

      guard (surface.role == SurfaceRole.None || surface.role == SurfaceRole.Cursor)
        && !surface.xdg_surface.is_set() else {
          post_error(srv, tx, call, wl::POINTER_ERROR_ROLE, "cursor surface already has a role");
          return DispatchResult.Ok;
      }

      surface.role = SurfaceRole.Cursor;
      seat.cursor = handle;
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
