// Pointer coordinates remain 24.8 fixed point until the desktop hit test.
namespace wayland;

// Scale factor and fractional shift for Wayland 24.8 signed fixed-point coordinates.
const WL_FIXED_SCALE: i64 = 256;
const WL_FIXED_BITS: i32 = 8;

enum PointerEvent {
  Enter,
  Leave { serial: u32 },
  Motion { time: u32 },
  Button { serial: u32, time: u32, button: u32, value: u32 },
  Axis { time: u32, axis: u32, value: i32 },
  Stop { time: u32, axis: u32 },
  Source { source: u32 },
  Discrete { axis: u32, steps: i32 },
  Frame,
}

// Result of enforcing drag, popup-grab, and button-transition invariants before compositor click policy.
struct ButtonReady {
  deliver: bool = false,
  first_press: bool = false,
  popup_grab: bool = false,
  toplevel: ds::Handle = ds::Handle {},
}

struct Motion {
  x: i32,
  y: i32,
  time: u32,
  enter: bool,
}

// Surface-targeted pointer motion with explicit 24.8 surface-local coordinates.
struct SurfaceMotion {
  target: ds::Handle = ds::Handle {},
  sx256: i32 = 0,
  sy256: i32 = 0,
  time: u32 = 0,
}

fn pointer_position(seat: const Seat&, surface: const Surface&) -> i32, i32 {
  if seat.pointer_explicit { return seat.pointer_local_x, seat.pointer_local_y; }

  let x = geom::clamp_i32(seat.x - surface.window.visual.x * WL_FIXED_SCALE);
  let y = geom::clamp_i32(seat.y - surface.window.visual.y * WL_FIXED_SCALE);
  return x, y;
}

fn finish_pointer_frame(srv: server::Server&, device: DeviceBinding) {
  if device.version >= wl::POINTER_EVT_FRAME_SINCE {
    wl::send_pointer_frame(srv.out_buf, device.id);
  }
}

// Select the event once and keep each immediate frame next to its event on the wire.
fn pointer_events(
  srv: server::Server&,
  seat: const Seat&,
  surface: const Surface&,
  bindings: const DeviceBinding[:],
  event: PointerEvent,
) {
  match event {
    Enter => {
      let x, y = seat.pointer_position(surface);
      for device in bindings {
        wl::send_pointer_enter(srv.out_buf, device.id, seat.pointer.serial, surface.object_id, x, y);
        srv.finish_pointer_frame(device);
      }
    },
    Leave leave => {
      for device in bindings {
        wl::send_pointer_leave(srv.out_buf, device.id, leave.serial, surface.object_id);
        srv.finish_pointer_frame(device);
      }
    },
    Motion move => {
      let x, y = seat.pointer_position(surface);
      for device in bindings {
        wl::send_pointer_motion(srv.out_buf, device.id, move.time, x, y);
        srv.finish_pointer_frame(device);
      }
    },
    Button press => {
      for device in bindings {
        wl::send_pointer_button(srv.out_buf, device.id, press.serial, press.time, press.button, press.value);
        srv.finish_pointer_frame(device);
      }
    },
    Axis scroll => {
      for device in bindings {
        wl::send_pointer_axis(srv.out_buf, device.id, scroll.time, scroll.axis, scroll.value);
      }
    },
    Stop stop => {
      for device in bindings {
        if device.version < wl::POINTER_EVT_FRAME_SINCE { continue; }
        wl::send_pointer_axis_stop(srv.out_buf, device.id, stop.time, stop.axis);
      }
    },
    Source src => {
      for device in bindings {
        if device.version < wl::POINTER_EVT_FRAME_SINCE { continue; }
        wl::send_pointer_axis_source(srv.out_buf, device.id, src.source);
      }
    },
    Discrete step => {
      for device in bindings {
        if device.version < wl::POINTER_EVT_FRAME_SINCE { continue; }
        wl::send_pointer_axis_discrete(srv.out_buf, device.id, step.axis, step.steps);
      }
    },
    Frame => {
      for device in bindings { srv.finish_pointer_frame(device); }
    },
  }
}

fn send_pointer(srv: server::Server&, tx: slice_pool<u8>&, state: State&, event: PointerEvent) {
  let seat .= state.seat;
  let focus = seat.pointer;
  let devices .= state.pointer_devices;
  let surface = srv.focused_surface(state, focus, devices, true);
  guard surface;

  let delivered = devices.bindings.len > 0;
  srv.pointer_events(seat, surface, devices.bindings, event);

  match event {
    Button press => {
      if delivered && seat.keyboard.client.same_handle(focus.client) {
        seat.clipboard.record_serial(press.serial);
      }
      if press.value == 1 && seat.buttons.len == 1 {
        seat.grab_serial = if delivered { press.serial } else { 0 };
      }
    },
    _ => {},
  }

  srv.queue_events(tx, focus.client.slot);
}

// Switches pointer focus to `target`, releasing any implicit button grabs on the previous surface.
fn switch_pointer_focus(srv: server::Server&, tx: slice_pool<u8>&, state: State&, target: ds::Handle) {
  let seat .= state.seat;
  let old = seat.pointer.surface;
  if old.is_set() {
    // finish the old client's implicit grab before switching targets
    for button in seat.buttons {
      srv.send_pointer(tx, state, PointerEvent.Button {
        serial: state.allocate_serial(),
        time: seat.button_time,
        button: button,
        value: 0
      });
    }

    srv.send_pointer(tx, state, PointerEvent.Leave { serial: state.allocate_serial() });
  }

  seat.buttons.clear();
  seat.grab_serial = 0;
  seat.cursor = ds::Handle {};
  seat.pointer = srv.focus_target(state, target);
  if seat.pointer.surface.is_set() {
    srv.send_pointer(tx, state, PointerEvent.Enter);
  }
}

// Resolves the eligible pointer target using either compositor-selected explicit targeting or
// desktop hit testing, applying active popup-grab client restrictions in both modes.
fn resolve_pointer_target(srv: server::Server&, state: State&) -> ds::Handle {
  let seat .= state.seat;
  guard seat.inside else { return ds::Handle {}; }

  var target = if seat.pointer_explicit {
    if srv.focus_client(state, seat.pointer_target).is_set() {
      seat.pointer_target
    } else {
      ds::Handle {}
    }
  } else {
    srv.hit_test(state, seat.x >> WL_FIXED_BITS, seat.y >> WL_FIXED_BITS).surface
  };

  let popup = state.popups.live_slot(seat.popup);
  if !popup { return target; }

  let candidate = state.surfaces.live_slot(target);
  if candidate && candidate.client_slot != popup.client_slot {
    target = ds::Handle {};
  }

  return target;
}

fn sync_pointer(srv: server::Server&, tx: slice_pool<u8>&, state: State&) {
  let seat .= state.seat;
  if seat.drag.surface.is_set() { return; }

  let old = seat.pointer.surface;
  if seat.buttons.len > 0 && seat.inside && srv.focus_client(state, old).is_set() { return; }

  let target = srv.resolve_pointer_target(state);
  if old.same_handle(target) { return; }

  srv.switch_pointer_focus(tx, state, target);
}

fn pointer_leave(srv: server::Server&, tx: slice_pool<u8>&, state: State&) {
  state.seat.inside = false;
  state.seat.pointer_explicit = false;
  state.seat.pointer_target = ds::Handle {};

  if state.seat.drag.surface.is_set() {
    srv.finish_drag(tx, state);
  }

  if state.seat.popup.is_set() {
    srv.dismiss_grab(tx, state);
  }

  srv.sync_pointer(tx, state);
}

// Finishes a pointer coordinate update by advancing an active drag or reconciling focus and motion.
fn finish_pointer_motion(srv: server::Server&, tx: slice_pool<u8>&, state: State&, old: ds::Handle, time: u32) {
  if state.seat.drag.surface.is_set() {
    srv.drag_motion(tx, state);
    return;
  }

  srv.sync_pointer(tx, state);

  if old.same_handle(state.seat.pointer.surface) {
    srv.send_pointer(tx, state, PointerEvent.Motion { time: time });
  }
}

fn pointer_motion(srv: server::Server&, tx: slice_pool<u8>&, state: State&, move: Motion) {
  let seat .= state.seat;
  guard (seat.caps & wl::SEAT_CAPABILITY_POINTER) != 0 && (move.enter || seat.inside);

  let old = seat.pointer.surface;

  seat.inside = true;
  seat.pointer_explicit = false;
  seat.pointer_target = ds::Handle {};
  seat.x = move.x;
  seat.y = move.y;

  srv.finish_pointer_motion(tx, state, old, move.time);
}

// Delivers pointer motion (and enter/leave transitions) to a compositor-chosen surface using explicit
// 24.8 surface-local coordinates, preserving that target across button delivery and focus sync without
// running desktop-space `hit_test`.
fn seat_deliver_surface_motion(srv: server::Server&, tx: slice_pool<u8>&, state: State&, move: SurfaceMotion) {
  let seat .= state.seat;
  guard (seat.caps & wl::SEAT_CAPABILITY_POINTER) != 0;

  let old = seat.pointer.surface;

  seat.inside = true;
  seat.pointer_explicit = true;
  seat.pointer_target = move.target;
  seat.pointer_local_x = move.sx256;
  seat.pointer_local_y = move.sy256;

  let candidate = state.surfaces.live_slot(move.target);
  if candidate {
    seat.x = geom::clamp_i32(candidate.window.visual.x * WL_FIXED_SCALE + move.sx256);
    seat.y = geom::clamp_i32(candidate.window.visual.y * WL_FIXED_SCALE + move.sy256);
  }

  srv.finish_pointer_motion(tx, state, old, move.time);
}

// Enforces active drag completion, outside popup dismissal, and valid button transitions.
// Returns `deliver == true` when the compositor may apply click policy and deliver the button.
fn seat_begin_button(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  time: u32,
  button: u32,
  value: u32,
) -> ButtonReady {
  let seat .= state.seat;
  if seat.drag.surface.is_set() {
    guard value <= 1 && seat.buttons.transition(button, value == 1) else { return ButtonReady {}; }

    if seat.buttons.len == 0 {
      srv.finish_drag(tx, state);
      srv.sync_pointer(tx, state);
    }

    return ButtonReady {};
  }

  srv.sync_pointer(tx, state);

  if value == 1 && seat.popup.is_set() && !seat.pointer.surface.is_set() {
    srv.dismiss_grab(tx, state);
    return ButtonReady {};
  }

  let surface = state.surfaces.live_slot(seat.pointer.surface);
  guard surface && value <= 1 && seat.buttons.transition(button, value == 1) else { return ButtonReady {}; }

  seat.button_time = time;

  return ButtonReady {
    deliver: true,
    first_press: value == 1 && seat.buttons.len == 1,
    popup_grab: seat.popup.is_set(),
    toplevel: surface.window.toplevel,
  };
}

// Delivers a validated pointer button transition to the focused surface and reconciles grab release.
fn seat_deliver_button(srv: server::Server&, tx: slice_pool<u8>&, state: State&, time: u32, button: u32, value: u32) {
  let serial = state.allocate_serial();

  srv.send_pointer(tx, state, PointerEvent.Button { serial: serial, time: time, button: button, value: value });

  if state.seat.buttons.len == 0 {
    state.seat.grab_serial = 0;
    srv.sync_pointer(tx, state);
  }
}

// Clears tracked pressed buttons when a compositor aborts delivery after a failed click action.
fn seat_cancel_buttons(state: State&) {
  state.seat.buttons.clear();
}
