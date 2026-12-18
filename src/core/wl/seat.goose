// Device resources outlive their seat binding but never a capability generation.
namespace core;

fn bind_seat(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: wl::RegistryBind) {
  guard state.seat.enabled else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown global binding");
    return;
  }
  let id = req.id;
  let version = req.version;
  guard validate_global_bind(srv, tx, call, req, wl::SEAT_INTERFACE, wl::SEAT_VERSION) else { return; }
  if wire::bind_object(srv, tx, call.client_slot, id, wire::Object.Seat, version) {
    if version >= wl::SEAT_EVT_NAME_SINCE { wl::send_seat_name(srv.out_buf, id, "nested"); }
    wl::send_seat_capabilities(srv.out_buf, id, state.seat.caps);
    wire::queue_events(srv, tx, call.client_slot);
  }
}

fn dispatch_seat(
  srv: wire::Server&, tx: slice_pool<u8>&, state: State&,
  call: Call, reader: binary::Reader&,
) -> DispatchResult {
  let seat .= state.seat;
  let slot = call.client_slot;
  let version = call.version;
  match call.opcode {
    wl::SEAT_REQ_RELEASE => {
      guard wl::decode_seat_release(reader) else { return DispatchResult.BadArgs; }
      wire::destroy_object(srv, tx, slot, call.obj_id, true);
      return DispatchResult.Ok;
    },
    wl::SEAT_REQ_GET_POINTER => {
      let req, ok = wl::decode_seat_get_pointer(reader);
      guard ok else { return DispatchResult.BadArgs; }
      if (seat.seen & wl::SEAT_CAPABILITY_POINTER) != 0 {
        let obj = wire::Object.Pointer {
          gen: seat.pointer_gen
        };
        if wire::bind_object(srv, tx, slot, req.id, obj, version) && seat.pointer.client.slot == slot {
          let surface = live_slot(state.surfaces, seat.pointer.surface);
          if surface {
            pointer_event(srv, seat, surface, req.id, version, PointerEvent.Enter);
            wire::queue_events(srv, tx, slot);
          }
        }
        return DispatchResult.Ok;
      }
    },
    wl::SEAT_REQ_GET_KEYBOARD => {
      let req, ok = wl::decode_seat_get_keyboard(reader);
      guard ok else { return DispatchResult.BadArgs; }
      if (seat.seen & wl::SEAT_CAPABILITY_KEYBOARD) != 0 {
        let obj = wire::Object.Keyboard {
          gen: seat.keyboard_gen
        };
        if wire::bind_object(srv, tx, slot, req.id, obj, version) && seat.map_fd >= 0 {
          describe_keyboard(srv, tx, seat, DeviceBinding {
            slot: slot,
            id: req.id,
            version: version
          }, true);
          let surface = live_slot(state.surfaces, seat.keyboard.surface);
          if surface && seat.keyboard.client.slot == slot {
            keyboard_event(srv, seat, req.id, surface.object_id, allocate_serial(state), KeyboardEvent.Enter);
            wire::queue_events(srv, tx, slot);
          }
        }
        return DispatchResult.Ok;
      }
    },
    wl::SEAT_REQ_GET_TOUCH => {
      let _, ok = wl::decode_seat_get_touch(reader);
      guard ok else { return DispatchResult.BadArgs; }
    },
    _ => { return DispatchResult.BadOpcode; },
  }
  post_error(srv, tx, call, wl::SEAT_ERROR_MISSING_CAPABILITY, "seat never had this device");
  return DispatchResult.Ok;
}

fn dispatch_pointer(
  srv: wire::Server&, tx: slice_pool<u8>&, state: State&,
  call: Call, reader: binary::Reader&, gen: u32,
) -> DispatchResult {
  if call.opcode == wl::POINTER_REQ_RELEASE {
    guard wl::decode_pointer_release(reader) else { return DispatchResult.BadArgs; }
    wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
    return DispatchResult.Ok;
  }
  let req, ok = wl::decode_pointer_set_cursor(reader);
  guard ok else { return DispatchResult.BadArgs; }
  let seat .= state.seat;
  let focus = seat.pointer;
  guard gen == seat.pointer_gen && focus.serial == req.serial && focus.client.slot == call.client_slot &&
    focus.client.gen == srv.clients[call.client_slot].gen else { return DispatchResult.Ok; }
  if req.surface == 0 {
    seat.cursor = Handle {};
    return DispatchResult.Ok;
  }
  let handle, valid = resolve_object(srv, state, call.client_slot, req.surface, ObjectKind.Surface);
  let surface = live_slot(state.surfaces, handle);
  guard valid && surface else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid cursor surface");
    return DispatchResult.Ok;
  }
  guard (surface.role == SurfaceRole.None || surface.role == SurfaceRole.Cursor) &&
    !is_set(surface.xdg_surface) else {
      post_error(srv, tx, call, wl::POINTER_ERROR_ROLE, "cursor surface already has a role");
      return DispatchResult.Ok;
  }
  surface.role = SurfaceRole.Cursor;
  seat.cursor = handle;
  return DispatchResult.Ok;
}
