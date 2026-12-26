// Translate one parent seat. No parent serial or proxy is valid in a child connection.
namespace nested;

import binary;

import native.wayland.wayland_client;
import native.xkbcommon.xkbcommon;
import src.backend.events;
import src.platform.os;
import src.wayland.dispatch;

const EVENT_BYTES: i64 = 20;
const SCROLL_PART_BYTES: i64 = 16;
const MAX_SCROLL_PARTS: i64 = 16;
const MAX_ENTER_KEYS: i64 = 128;
const MAX_ENTER_KEY_BYTES: u32 = (MAX_ENTER_KEYS * 4) as u32;
const MAX_INPUT_BYTES: i64 = EVENT_BYTES + MAX_ENTER_KEYS * 4;

struct Devices {
  name: u32 = 0,
  version: u32 = 0,
  seat: u64 = 0,
  pointer: u64 = 0,
  keyboard: u64 = 0,
  scroll: parent::Event[..MAX_SCROLL_PARTS] = [],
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
    defer platform::close_fd(event.width);
    return platform::socket_send_msg(window.control, packet, [event.width]) == packet.len;
  }

  if event.kind == parent::KEYBOARD_ENTER {
    guard event.extra <= MAX_ENTER_KEY_BYTES && event.extra % 4 == 0 else { return false; }

    var keys = default<u32[MAX_ENTER_KEYS]>();
    parent::enter_keys(keys[0]);

    for i in (event.extra / 4) as i64 {
      binary::write_u32le(packet, keys[i]);
    }
  }

  return platform::socket_write(window.control, packet);
}

fn flush_motion(window: Window&) -> bool {
  let motion = window.devices.motion;
  window.devices.motion.kind = 0;

  return motion.kind == 0 || window.forward(motion);
}

fn change_devices(window: Window&, caps: u32) -> bool {
  let d .= window.devices;
  if (caps & wl::SEAT_CAPABILITY_POINTER) != 0 {
    if d.pointer == 0 {
      d.pointer = parent::pointer(d.seat);
    }

    guard d.pointer != 0 else { return false; }
  } else if d.pointer != 0 {
    if d.version >= 3 {
      parent::release_pointer(d.pointer);
    } else {
      parent::destroy(d.pointer);
    }

    d.pointer = 0;
    d.scroll.clear();
  }

  if (caps & wl::SEAT_CAPABILITY_KEYBOARD) != 0 {
    if d.keyboard == 0 {
      d.keyboard = parent::keyboard(d.seat);
    }

    guard d.keyboard != 0 else { return false; }
  } else if d.keyboard != 0 {
    if d.version >= 3 {
      parent::release_keyboard(d.keyboard);
    } else {
      parent::destroy(d.keyboard);
    }

    d.keyboard = 0;
  }

  return window.forward(parent::Event { kind: parent::CAPS, serial: caps, .. });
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

      guard window.change_devices(0) else { return false; }

      if d.version >= 5 {
        parent::release_seat(d.seat);
      } else {
        parent::destroy(d.seat);
      }

      d.seat = 0;

      return true;
    },
    parent::CAPS => {
      return window.change_devices(event.serial);
    },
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
      guard d.scroll.len < MAX_SCROLL_PARTS else { return false; }

      d.scroll.push(event);

      if d.version >= 5 { return true; }

      return window.forward(parent::Event { kind: parent::FRAME, .. });
    },
    _ => {},
  }

  return window.forward(event);
}

// Advertise the keyboard only after installing a usable keymap.
fn receive_keymap(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  fd: i32,
  format: u32,
  size: u32,
) {
  let seat .= state.seat;
  let keyboard = wl::SEAT_CAPABILITY_KEYBOARD;

  if format != wl::KEYBOARD_KEYMAP_FORMAT_XKB_V1 || !seat.install_keymap(fd, size) {
    log::warn("nested", "unavailable parent keymap");
    wayland::set_capabilities(srv, tx, state, seat.caps & ~keyboard);
  } else {
    wayland::set_capabilities(srv, tx, state, seat.caps | keyboard);
    wayland::update_keyboards(srv, tx, seat, true);
  }
}

// Restore held keys before publishing the new keyboard focus.
fn receive_keyboard_enter(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  packet: const u8[:],
  extra: u32,
) -> bool {
  let seat .= state.seat;
  guard extra <= MAX_ENTER_KEY_BYTES && packet.len == EVENT_BYTES + extra && extra % 4 == 0 else { return false; }

  if seat.map_fd < 0 { return true; }

  seat.active = true;
  seat.keys.clear();

  for i in (extra / 4) as i64 {
    let _ = wayland::transition(seat.keys, binary::u32le(packet, EVENT_BYTES + i * 4), true);
  }

  wayland::sync_focus(srv, tx, state);

  return true;
}

// Only the active keyboard may update the client's modifier state.
fn receive_modifiers(srv: server::Server&, tx: slice_pool<u8>&, state: wayland::State&, mods: xkb::Modifiers) {
  guard state.seat.active;

  state.seat.apply_modifiers(mods);
  wayland::send_keyboard(srv, tx, state, wayland::KeyboardEvent.Mods);
}

// Decode the private packet only on the dispatch thread. Device loss revokes
// bindings before another map or focus can be published.
// Pointer and keyboard events flow to the compositor's compile-time `OnInput` handler.
fn receive_input<OnInput>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  packet: const u8[:],
  fd: i32,
) -> bool {
  guard packet.len >= EVENT_BYTES else { return false; }

  let kind = binary::u32le(packet, 0);
  let seat .= state.seat;

  match kind {
    parent::CAPS => {
      let caps = binary::u32le(packet, 4);
      let keyboard = wl::SEAT_CAPABILITY_KEYBOARD;
      wayland::set_capabilities(srv, tx, state, caps & (wl::SEAT_CAPABILITY_POINTER | (seat.caps & keyboard)));
    },
    parent::KEYMAP => {
      let format = binary::u32le(packet, 4);
      let size = binary::u32le(packet, 16);
      srv.receive_keymap(tx, state, fd, format, size);
    },
    parent::REPEAT => {
      seat.rate = max(0, binary::u32le(packet, 8) as! i32);
      seat.delay = max(0, binary::u32le(packet, 12) as! i32);
      wayland::update_keyboards(srv, tx, seat, false);
    },
    parent::KEYBOARD_ENTER => {
      return srv.receive_keyboard_enter(tx, state, packet, binary::u32le(packet, 16));
    },
    parent::KEYBOARD_LEAVE => { wayland::keyboard_leave(srv, tx, state) },
    parent::KEY => {
      OnInput(srv, tx, state, backend::InputEvent.Key {
        time: binary::u32le(packet, 4),
        code: binary::u32le(packet, 8),
        value: binary::u32le(packet, 12),
      });
    },
    parent::MODIFIERS => {
      srv.receive_modifiers(tx, state, xkb::Modifiers {
        depressed: binary::u32le(packet, 4),
        latched: binary::u32le(packet, 8),
        locked: binary::u32le(packet, 12),
        group: binary::u32le(packet, 16),
      });
    },
    parent::POINTER_ENTER,
    parent::MOTION => {
      OnInput(srv, tx, state, backend::InputEvent.PointerMotion {
        x: state.output.to_logical(binary::u32le(packet, 8) as! i32),
        y: state.output.to_logical(binary::u32le(packet, 12) as! i32),
        time: binary::u32le(packet, 4),
        enter: kind == parent::POINTER_ENTER,
      });
    },
    parent::POINTER_LEAVE => { OnInput(srv, tx, state, backend::InputEvent.PointerLeave) },
    parent::BUTTON => {
      OnInput(srv, tx, state, backend::InputEvent.PointerButton {
        time: binary::u32le(packet, 4),
        button: binary::u32le(packet, 8),
        value: binary::u32le(packet, 12),
      });
    },
    parent::FRAME => { return srv.receive_scroll(tx, state, packet[EVENT_BYTES..], OnInput); },
    _ => { return false; },
  }

  return true;
}

fn receive_scroll<OnInput>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  parts: const u8[:],
) -> bool {
  guard parts.len > 0 && parts.len % SCROLL_PART_BYTES == 0 else { return false; }

  for i in (parts.len / SCROLL_PART_BYTES) {
    let pos = i * SCROLL_PART_BYTES;
    let part_kind = binary::u32le(parts, pos);
    let event: backend::InputEvent = match part_kind {
      parent::SOURCE => {
        backend::InputEvent.PointerAxisSource {
          source: binary::u32le(parts, pos + 4),
        }
      },
      parent::AXIS => {
        backend::InputEvent.PointerAxis {
          time: binary::u32le(parts, pos + 4),
          axis: binary::u32le(parts, pos + 8),
          value: binary::u32le(parts, pos + 12) as! i32,
        }
      },
      parent::DISCRETE => {
        backend::InputEvent.PointerAxisDiscrete {
          axis: binary::u32le(parts, pos + 8),
          steps: binary::u32le(parts, pos + 12) as! i32,
        }
      },
      parent::STOP => {
        backend::InputEvent.PointerAxisStop {
          time: binary::u32le(parts, pos + 4),
          axis: binary::u32le(parts, pos + 8),
        }
      },
      _ => { return false; },
    };

    OnInput(srv, tx, state, event);
  }

  OnInput(srv, tx, state, backend::InputEvent.PointerFrame);

  return true;
}
