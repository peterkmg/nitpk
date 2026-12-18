// Translate one parent seat. No parent serial or proxy is valid in a child connection.
namespace nested;

import binary;

import native.linux;
import native.wayland.wayland_client;
import native.xkbcommon.xkbcommon;
import src.core.dispatch;

const EVENT_BYTES: i64 = 20;
const MAX_INPUT_BYTES: i64 = EVENT_BYTES + 128 * 4;

struct Devices {
  name: u32 = 0,
  version: u32 = 0,
  seat: u64 = 0,
  pointer: u64 = 0,
  keyboard: u64 = 0,
  scroll: parent::Event[..16] = [],
  motion: parent::Event = parent::Event {},
  packet: u8[>..] = [],
}

// The packet socket bounds traffic. Transfer keymaps as rights so unread FDs
// are reclaimed by the kernel on shutdown, even before the first configure.
fn forward(window: Window&, event: parent::Event) -> bool {
  let packet .= window.devices.packet;
  packet.clear();
  binary::write_u32le(packet, event.kind);
  binary::write_u32le(packet, event.serial);
  binary::write_u32le(packet, event.width as! u32);
  binary::write_u32le(packet, event.height as! u32);
  binary::write_u32le(packet, event.extra);

  if event.kind == parent::FRAME {
    // one dispatch turn must deliver the entire scroll frame to the same target
    for part in window.devices.scroll {
      binary::write_u32le(packet, part.kind);
      binary::write_u32le(packet, part.serial);
      binary::write_i32le(packet, part.width);
      binary::write_i32le(packet, part.height);
    }
    window.devices.scroll.clear();
  }

  if event.kind == parent::KEYMAP {
    defer linux::close_fd(event.width);
    return linux::socket_send_msg(window.control, packet, [event.width]) == packet.len;
  }
  if event.kind == parent::KEYBOARD_ENTER {
    guard event.extra <= 512 && event.extra % 4 == 0 else { return false; }
    var keys: u32[128] = [0; 128];
    parent::enter_keys(keys[0]);
    for i in(event.extra / 4) as i64 { binary::write_u32le(packet, keys[i]); }
  }
  return linux::socket_write(window.control, packet);
}

fn flush_motion(window: Window&) -> bool {
  let motion = window.devices.motion;
  window.devices.motion.kind = 0;
  return motion.kind == 0 || forward(window, motion);
}

fn change_devices(window: Window&, caps: u32) -> bool {
  let d .= window.devices;
  if (caps & wl::SEAT_CAPABILITY_POINTER) != 0 {
    if d.pointer == 0 { d.pointer = parent::pointer(d.seat); }
    guard d.pointer != 0 else { return false; }
  } else if d.pointer != 0 {
    if d.version >= 3 { parent::release_pointer(d.pointer); } else { parent::destroy(d.pointer); }
    d.pointer = 0;
    d.scroll.clear();
  }
  if (caps & wl::SEAT_CAPABILITY_KEYBOARD) != 0 {
    if d.keyboard == 0 { d.keyboard = parent::keyboard(d.seat); }
    guard d.keyboard != 0 else { return false; }
  } else if d.keyboard != 0 {
    if d.version >= 3 { parent::release_keyboard(d.keyboard); } else { parent::destroy(d.keyboard); }
    d.keyboard = 0;
  }
  return forward(window, parent::Event {
    kind: parent::CAPS,
    serial: caps,
    ..
  });
}

fn parent_input(window: Window&, event: parent::Event) -> bool {
  let d .= window.devices;
  match event.kind {
    parent::SEAT => {
      if d.seat != 0 { return true; }
      d.name = event.serial;
      d.version = min(event.extra, wl::SEAT_VERSION);
      d.seat = parent::seat(window.registry, d.name, d.version);
      return d.seat != 0;
    },
    parent::REMOVED => {
      if d.seat == 0 || d.name != event.serial { return true; }
      guard change_devices(window, 0) else { return false; }
      if d.version >= 5 { parent::release_seat(d.seat); } else { parent::destroy(d.seat); }
      d.seat = 0;
      return true;
    },
    parent::CAPS => { return change_devices(window, event.serial); },
    parent::MOTION => {
      d.motion = event;
      return true;
    },
    parent::FRAME => {
      if d.scroll.len == 0 { return true; }
    },
    parent::AXIS,
    parent::STOP,
    parent::SOURCE,
    parent::DISCRETE => {
      guard d.scroll.len < 16 else { return false; }
      d.scroll.push(event);
      if d.version >= 5 { return true; }
      return forward(window, parent::Event {
        kind: parent::FRAME,
        ..
      });
    },
    _ => {},
  }
  return forward(window, event);
}

// Decode the private packet only on the dispatch thread. Device loss revokes
// bindings before another map or focus can be published.
fn receive_input(srv: wire::Server&, tx: slice_pool<u8>&, state: core::State&, packet: const u8[:], fd: i32) -> bool {
  guard packet.len >= EVENT_BYTES else { return false; }
  let kind = binary::u32le(packet, 0);
  let a = binary::u32le(packet, 4);
  let b = binary::u32le(packet, 8);
  let c = binary::u32le(packet, 12);
  let extra = binary::u32le(packet, 16);
  let seat .= state.seat;
  let keyboard = wl::SEAT_CAPABILITY_KEYBOARD;
  let pointer = wl::SEAT_CAPABILITY_POINTER;
  match kind {
    parent::CAPS => core::set_capabilities(srv, tx, state, a & (pointer | (seat.caps & keyboard))),
    parent::KEYMAP => {
      if a != wl::KEYBOARD_KEYMAP_FORMAT_XKB_V1 || !core::install_keymap(seat, fd, extra) {
        log::warn("nested", "unavailable parent keymap");
        core::set_capabilities(srv, tx, state, seat.caps & ~keyboard);
      } else {
        core::set_capabilities(srv, tx, state, seat.caps | keyboard);
        core::update_keyboards(srv, tx, seat, true);
      }
    },
    parent::REPEAT => {
      seat.rate = max(0, b as! i32);
      seat.delay = max(0, c as! i32);
      core::update_keyboards(srv, tx, seat, false);
    },
    parent::KEYBOARD_ENTER => {
      guard extra <= 512 && packet.len == EVENT_BYTES + extra && extra % 4 == 0 else { return false; }
      if seat.map_fd < 0 { return true; }
      seat.active = true;
      seat.keys.clear();
      for i in(extra / 4) as i64 {
        let _ = core::transition(seat.keys, binary::u32le(packet, EVENT_BYTES + i * 4), true);
      }
      core::sync_focus(srv, tx, state);
    },
    parent::KEYBOARD_LEAVE => core::keyboard_leave(srv, tx, state),
    parent::KEY => core::keyboard_key(srv, tx, state, a, b, c),
    parent::MODIFIERS => {
      if seat.active {
        core::apply_modifiers(seat, xkb::Modifiers {
          depressed: a,
          latched: b,
          locked: c,
          group: extra
        });
        core::send_keyboard(srv, tx, state, core::KeyboardEvent.Mods);
      }
    },
    parent::POINTER_ENTER,
    parent::MOTION => core::pointer_motion(srv, tx, state, core::Motion {
      x: b as! i32, y: c as! i32, time: a, enter: kind == parent::POINTER_ENTER
    }),
    parent::POINTER_LEAVE => core::pointer_leave(srv, tx, state),
    parent::BUTTON => core::pointer_button(srv, tx, state, a, b, c),
    parent::FRAME => { return receive_scroll(srv, tx, state, packet[EVENT_BYTES..]); },
    _ => { return false; },
  }
  return true;
}

fn receive_scroll(srv: wire::Server&, tx: slice_pool<u8>&, state: core::State&, parts: const u8[:]) -> bool {
  guard parts.len > 0 && parts.len % 16 == 0 else { return false; }

  for i in(parts.len / 16) {
    let pos = i * 16;
    let time = binary::u32le(parts, pos + 4);
    let axis = binary::u32le(parts, pos + 8);
    let value = binary::u32le(parts, pos + 12) as! i32;
    let event: core::PointerEvent = match binary::u32le(parts, pos) {
      parent::SOURCE => core::PointerEvent.Source { source: time },
      parent::AXIS => core::PointerEvent.Axis { time: time, axis: axis, value: value },
      parent::DISCRETE => core::PointerEvent.Discrete { axis: axis, steps: value },
      parent::STOP => core::PointerEvent.Stop { time: time, axis: axis },
      _ => { return false; },
    };
    core::send_pointer(srv, tx, state, event);
  }

  core::send_pointer(srv, tx, state, core::PointerEvent.Frame);
  return true;
}
