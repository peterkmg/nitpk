// Pointer coordinates remain 24.8 fixed point until the desktop hit test.
namespace core;

enum PointerEvent {
  Enter,
  Leave {
    serial: u32
  },
  Motion {
    time: u32
  },
  Button {
    serial: u32,
    time: u32,
    button: u32,
    value: u32
  },
  Axis {
    time: u32,
    axis: u32,
    value: i32
  },
  Stop {
    time: u32,
    axis: u32
  },
  Source {
    source: u32
  },
  Discrete {
    axis: u32,
    steps: i32
  },
  Frame,
}

fn pointer_event(srv: wire::Server&, seat: Seat&, surface: Surface&, id: u32, version: u32, event: PointerEvent) {
  let x = geom::clamp_i32(seat.x - (surface.window.visual.x as i64) * 256);
  let y = geom::clamp_i32(seat.y - (surface.window.visual.y as i64) * 256);
  let framed = version >= wl::POINTER_EVT_FRAME_SINCE;
  match event {
    Enter => wl::send_pointer_enter(srv.out_buf, id, seat.pointer.serial, surface.object_id, x, y),
    Leave leave => wl::send_pointer_leave(srv.out_buf, id, leave.serial, surface.object_id),
    Motion move => wl::send_pointer_motion(srv.out_buf, id, move.time, x, y),
    Button press => {
      if press.value == 1 && seat.buttons.len == 1 { seat.grab_serial = press.serial; }
      wl::send_pointer_button(srv.out_buf, id, press.serial, press.time, press.button, press.value);
    },
    Axis scroll => {
      wl::send_pointer_axis(srv.out_buf, id, scroll.time, scroll.axis, scroll.value);
      return;
    },
    Stop stop => {
      if framed { wl::send_pointer_axis_stop(srv.out_buf, id, stop.time, stop.axis); }
      return;
    },
    Source src => {
      if framed { wl::send_pointer_axis_source(srv.out_buf, id, src.source); }
      return;
    },
    Discrete step => {
      if framed { wl::send_pointer_axis_discrete(srv.out_buf, id, step.axis, step.steps); }
      return;
    },
    Frame => {},
  }
  if framed { wl::send_pointer_frame(srv.out_buf, id); }
}

fn send_pointer(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, event: PointerEvent) {
  let seat .= state.seat;
  let focus = seat.pointer;
  let surface = live_slot(state.surfaces, focus.surface);
  guard surface;
  let slot = focus.client.slot;
  let client = wire::live_client(srv, slot, focus.client.gen);
  guard client && !client.closing;
  for id in client.owned_ids {
    let entry = wire::lookup_object(srv, slot, id);
    guard entry else { continue; }
    match entry.obj {
      Pointer device => {
        if device.gen == seat.pointer_gen {
          pointer_event(srv, seat, surface, id, entry.version, event);
        }
      },
      _ => {},
    }
  }
  wire::queue_events(srv, tx, slot);
}

fn sync_pointer(srv: wire::Server&, tx: slice_pool<u8>&, state: State&) {
  let seat .= state.seat;
  if is_set(seat.drag.surface) { return; }
  let old = seat.pointer.surface;
  if seat.buttons.len > 0 && seat.inside {
    let held = live_slot(state.surfaces, old);
    if held && is_set(held.window.toplevel) && is_surface_visible(state, old) &&
      !srv.clients[held.client_slot].closing {
        return;
    }
  }
  var target = Handle {};
  if seat.inside { target = hit_test(srv, state, seat.x >> 8, seat.y >> 8).surface; }
  let popup = live_slot(state.popups, seat.popup);
  let candidate = live_slot(state.surfaces, target);
  if popup && candidate && candidate.client_slot != popup.client_slot { target = Handle {}; }
  if old.slot == target.slot && old.gen == target.gen { return; }
  if is_set(old) {
    // finish the old client's implicit grab before switching targets
    for button in seat.buttons {
      send_pointer(srv, tx, state, PointerEvent.Button {
        serial: allocate_serial(state),
        time: seat.button_time,
        button: button,
        value: 0
      });
    }
    send_pointer(srv, tx, state, PointerEvent.Leave {
      serial: allocate_serial(state)
    });
  }
  seat.buttons.clear();
  seat.grab_serial = 0;
  seat.cursor = Handle {};
  seat.pointer = focus_target(srv, state, target);
  if is_set(seat.pointer.surface) { send_pointer(srv, tx, state, PointerEvent.Enter); }
}

fn pointer_leave(srv: wire::Server&, tx: slice_pool<u8>&, state: State&) {
  state.seat.inside = false;
  if is_set(state.seat.drag.surface) { finish_drag(srv, tx, state); }
  if is_set(state.seat.popup) { dismiss_grab(srv, tx, state); }
  sync_pointer(srv, tx, state);
}

struct Motion {
  x: i32,
  y: i32,
  time: u32,
  enter: bool,
}

fn pointer_motion(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, move: Motion) {
  let seat .= state.seat;
  guard (seat.caps & wl::SEAT_CAPABILITY_POINTER) != 0 && (move.enter || seat.inside);
  let old = seat.pointer.surface;
  seat.inside = true;
  seat.x = move.x;
  seat.y = move.y;
  if is_set(seat.drag.surface) {
    drag_motion(srv, tx, state);
    return;
  }
  sync_pointer(srv, tx, state);
  if same_handle(old, seat.pointer.surface) {
    send_pointer(srv, tx, state, PointerEvent.Motion {
      time: move.time
    });
  }
}

fn pointer_button(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, time: u32, button: u32, value: u32) {
  let seat .= state.seat;
  if is_set(seat.drag.surface) {
    guard value <= 1 && transition(seat.buttons, button, value == 1);
    if seat.buttons.len == 0 {
      finish_drag(srv, tx, state);
      sync_pointer(srv, tx, state);
    }
    return;
  }
  sync_pointer(srv, tx, state);
  if value == 1 && is_set(seat.popup) && !is_set(seat.pointer.surface) {
    dismiss_grab(srv, tx, state);
    return;
  }
  let surface = live_slot(state.surfaces, seat.pointer.surface);
  guard surface && value <= 1 && transition(seat.buttons, button, value == 1);
  seat.button_time = time;
  let first = value == 1 && seat.buttons.len == 1;
  if first && !is_set(seat.popup) {
    let cmd = Command {
      revision: state.desktop.revision,
      target: surface.window.toplevel,
      action: Action.Raise
    };
    if !apply_command(srv, tx, state, cmd) {
      seat.buttons.clear();
      return;
    }
  }
  let serial = allocate_serial(state);
  send_pointer(srv, tx, state, PointerEvent.Button {
    serial: serial,
    time: time,
    button: button,
    value: value
  });
  if seat.buttons.len == 0 {
    seat.grab_serial = 0;
    sync_pointer(srv, tx, state);
  }
}
