// The parent supplies the keymap and authoritative modifier masks.
namespace wayland;

import native.xkbcommon.xkbcommon;
import src.platform.os;

enum KeyboardEvent {
  Enter,
  Leave,
  Key { time: u32, code: u32, value: u32 },
  Mods,
}

const MAP_NAME = "seat-keymap\0";
const XKB_KEYCODE_OFFSET: u32 = 8;
const MAX_EVDEV_KEYCODE: u32 = 0xFFFFFFFF - XKB_KEYCODE_OFFSET;
const MAX_KEYMAP_BYTES: u32 = 4 * 1024 * 1024;

// Releases the retained keymap and its independent XKB state.
//
// **Parameters**
//
// - `seat` owns the installed map, if any.
fn close_keyboard(seat: Seat&) {
  platform::close_fd(seat.map_fd);
  seat.map_fd = -1;
  seat.map_size = 0;
  if seat.xkb_state != 0 { xkb::state_unref(seat.xkb_state); }
  seat.xkb_state = 0;
}

fn apply_modifiers(seat: Seat&, mods: xkb::Modifiers) {
  seat.mods = mods;
  if seat.xkb_state != 0 {
    xkb::update_mask(seat.xkb_state, mods);
  }
}

// Never lend a writable parent file to a child or parse a mutable mapping.
fn install_keymap(seat: Seat&, fd: i32, size: u32) -> bool {
  guard size > 1 && size <= MAX_KEYMAP_BYTES else { return false; }

  var bytes: u8[>..] = [];
  bytes.resize(size as i64, 0);
  guard platform::pread_once(fd, bytes, 0) == size && bytes[bytes.len - 1] == 0 else { return false; }

  let ctx = xkb::context_new(0);
  guard ctx != 0 else { return false; }
  defer xkb::context_unref(ctx);

  let map = xkb::keymap_new_from_buffer(ctx, bytes[0], size - 1, xkb::TEXT_V1, 0);
  guard map != 0 else { return false; }
  defer xkb::keymap_unref(map);

  var copy = platform::create_memfd_sealable(MAP_NAME);
  guard copy >= 0 else { return false; }
  defer platform::close_fd(copy);

  let seals = platform::SEAL_WRITE | platform::SEAL_GROW | platform::SEAL_SHRINK;
  guard platform::pwrite_all(copy, bytes, 0) && platform::add_seals(copy, seals) else { return false; }

  let fresh = xkb::state_new(map);
  guard fresh != 0 else { return false; }

  seat.close_keyboard();
  seat.map_fd = copy;
  copy = -1;
  seat.map_size = size;
  seat.xkb_state = fresh;
  seat.apply_modifiers(seat.mods);

  return true;
}

fn describe_keyboard(srv: server::Server&, tx: slice_pool<u8>&, seat: Seat&, binding: DeviceBinding, map: bool) {
  let slot = binding.slot;
  let id = binding.id;

  if map {
    let fd = platform::dup_fd_cloexec(seat.map_fd, 0);
    guard wl::send_keyboard_keymap(
      srv.out_buf,
      srv.out_fds,
      id,
      wl::KEYBOARD_KEYMAP_FORMAT_XKB_V1,
      fd,
      seat.map_size
    ) else {
      srv.post_error(tx, slot, id, wl::DISPLAY_ERROR_NO_MEMORY, "cannot send keymap");
      return;
    }
  }

  if binding.version >= wl::KEYBOARD_EVT_REPEAT_INFO_SINCE {
    wl::send_keyboard_repeat_info(srv.out_buf, id, seat.rate, seat.delay);
  }

  srv.queue_events(tx, slot);
}

// Sends updated keymap/repeat info to all active `wl_keyboard` bindings owned by `slot`.
fn update_client_keyboards(srv: server::Server&, tx: slice_pool<u8>&, seat: Seat&, slot: i32, map: bool) {
  for id in srv.clients[slot].owned_ids {
    // stop if an earlier send-queue overflow marked this client closing mid-loop
    if srv.clients[slot].closing { break; }

    let entry = srv.lookup_object(slot, id);
    guard entry else { continue; }

    match entry.obj {
      Keyboard device => {
        if device.gen == seat.keyboard_gen {
          srv.describe_keyboard(tx, seat, DeviceBinding { slot: slot, id: id, version: entry.version }, map);
        }
      },
      _ => {},
    }
  }
}

fn update_keyboards(srv: server::Server&, tx: slice_pool<u8>&, seat: Seat&, map: bool) {
  for &client, i in srv.clients {
    if !client.active || client.closing { continue; }
    srv.update_client_keyboards(tx, seat, i as i32, map);
  }
}

fn keyboard_event(srv: server::Server&, seat: const Seat&, id: u32, surface: u32, serial: u32, event: KeyboardEvent) {
  match event {
    Enter => {
      var keys: u8[..MAX_HELD_KEYS * 4] = [];
      for key in seat.keys {
        wire::push_u32le(keys, key);
      }
      wl::send_keyboard_enter(srv.out_buf, id, serial, surface, keys);
    },
    Leave => {
      wl::send_keyboard_leave(srv.out_buf, id, serial, surface);
      return;
    },
    Key key => {
      wl::send_keyboard_key(srv.out_buf, id, serial, key.time, key.code, key.value);
      return;
    },
    Mods => {},
  }

  let m = seat.mods;
  wl::send_keyboard_modifiers(srv.out_buf, id, serial, m.depressed, m.latched, m.locked, m.group);
}

fn send_keyboard(srv: server::Server&, tx: slice_pool<u8>&, state: State&, event: KeyboardEvent) {
  let seat .= state.seat;
  let focus = seat.keyboard;
  let devices .= state.keyboard_devices;
  let surface = srv.focused_surface(state, focus, devices, false);
  guard surface;

  let serial = match event {
    Enter => focus.serial,
    _ => state.allocate_serial()
  };

  let delivered = devices.bindings.len > 0;
  if delivered { seat.clipboard.record_serial(serial); }
  for device in devices.bindings {
    srv.keyboard_event(seat, device.id, surface.object_id, serial, event);
  }

  match event {
    Key key => {
      if key.value == 1 {
        seat.key_serial = if delivered { serial } else { 0 };
        seat.key_code = key.code;
      } else if key.code == seat.key_code {
        seat.key_serial = 0;
      }
    },
    _ => {},
  }

  srv.queue_events(tx, focus.client.slot);
}

fn keyboard_leave(srv: server::Server&, tx: slice_pool<u8>&, state: State&) {
  let seat .= state.seat;
  seat.active = false;

  if seat.popup.is_set() {
    srv.dismiss_grab(tx, state);
  }

  seat.keys.clear();
  seat.apply_modifiers(xkb::Modifiers {});
  if seat.buttons.len > 0 {
    // the parent pointer may remain inside after keyboard focus is lost
    srv.pointer_leave(tx, state);
    seat.inside = true;
  }

  srv.sync_focus(tx, state);
}

// Translates a Linux evdev keycode through the seat's live XKB state, or returns 0 if unavailable.
fn seat_keysym(state: State&, code: u32) -> u32 {
  let seat .= state.seat;
  guard seat.xkb_state != 0 && code <= MAX_EVDEV_KEYCODE else { return 0; }

  return xkb::key_sym(seat.xkb_state, code + XKB_KEYCODE_OFFSET);
}

// Reports whether a NUL-terminated XKB modifier name (e.g. `xkb::LOGO` or `"Mod1\0"`) is active.
fn seat_mod_active(state: State&, mod_name: const u8[:]) -> bool {
  let seat .= state.seat;
  guard seat.xkb_state != 0 && mod_name.len > 0 else { return false; }

  return xkb::mod_active(seat.xkb_state, mod_name[0], xkb::MODS_EFFECTIVE) == 1;
}

// Checks keyboard readiness and key transition value before compositor bindings or delivery run.
fn seat_begin_key(state: State&, value: u32) -> bool {
  let seat .= state.seat;
  return seat.active && seat.xkb_state != 0 && value <= 1;
}

// Dismisses an active grabbing popup and reconciles seat focus.
fn seat_dismiss_popup_grab(srv: server::Server&, tx: slice_pool<u8>&, state: State&) {
  guard state.seat.popup.is_set();
  srv.dismiss_grab(tx, state);
}

// Validates key press/release transitions and delivers `wl_keyboard.key` to the focused surface.
fn seat_deliver_key(srv: server::Server&, tx: slice_pool<u8>&, state: State&, time: u32, code: u32, value: u32) {
  let seat .= state.seat;
  guard seat.keys.transition(code, value == 1);

  srv.send_keyboard(tx, state, KeyboardEvent.Key { time: time, code: code, value: value });
}

// Returns the currently focused keyboard toplevel handle, or an unset `Handle` if none.
fn seat_keyboard_focus_toplevel(state: State&) -> ds::Handle {
  let surface = state.surfaces.live_slot(state.seat.keyboard.surface);
  guard surface else { return ds::Handle {}; }

  return surface.window.toplevel;
}

// Resolves a shortcut using the same normalized symbol as a delivered key.
//
// **Parameters**
//
// - `name` is an XKB keysym name without a terminator.
//
// **Returns**
//
// Lowercase symbol on success, or zero for an unknown or malformed name.
fn key_from_name(name: const u8[:]) -> u32 {
  var bytes = default<u8[platform::PATH_BUF_CAP]>();
  guard platform::terminate_path(name, bytes) else { return 0; }
  return xkb::keysym_to_lower(xkb::keysym_from_name(bytes[0], xkb::CASE_INSENSITIVE));
}

// Normalizes the shifted tab symbol and upper-case letters for modifier-aware bindings.
fn shortcut_symbol(sym: u32) -> u32 {
  if sym == 0xfe20 { return KEY_TAB; }
  return xkb::keysym_to_lower(sym);
}
