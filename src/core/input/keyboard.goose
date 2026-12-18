// The parent supplies the keymap and authoritative modifier masks.
namespace core;

import binary;

import native.linux;
import native.xkbcommon.xkbcommon;

enum KeyboardEvent {
  Enter,
  Leave,
  Key {
    time: u32,
    code: u32,
    value: u32
  },
  Mods,
}

const MAP_NAME = "seat-keymap\0";

// Releases the retained keymap and its independent XKB state.
//
// **Parameters**
//
// - `seat` owns the installed map, if any.
fn close_keyboard(seat: Seat&) {
  linux::close_fd(seat.map_fd);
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
  guard size > 1 && size <= 4 * 1024 * 1024 else { return false; }
  var bytes: u8[>..] = [];
  bytes.resize(size as i64, 0);
  guard linux::pread_once(fd, bytes, 0) == size && bytes[bytes.len - 1] == 0 else { return false; }
  let ctx = xkb::context_new(0);
  guard ctx != 0 else { return false; }
  defer xkb::context_unref(ctx);
  let map = xkb::keymap_new_from_buffer(ctx, bytes[0], size - 1, xkb::TEXT_V1, 0);
  guard map != 0 else { return false; }
  defer xkb::keymap_unref(map);

  let copy = linux::memfd_create(MAP_NAME[0], linux::MFD_CLOEXEC | linux::MFD_ALLOW_SEALING);
  guard copy >= 0 else { return false; }
  let seals = linux::F_SEAL_WRITE | linux::F_SEAL_GROW | linux::F_SEAL_SHRINK;
  guard linux::pwrite_all(copy, bytes, 0) && linux::add_seals(copy, seals) == 0 else {
    linux::close_fd(copy);
    return false;
  }
  let fresh = xkb::state_new(map);
  guard fresh != 0 else {
    linux::close_fd(copy);
    return false;
  }

  close_keyboard(seat);
  seat.map_fd = copy;
  seat.map_size = size;
  seat.xkb_state = fresh;
  apply_modifiers(seat, seat.mods);
  return true;
}

struct DeviceBinding {
  slot: i32,
  id: u32,
  version: u32,
}

fn describe_keyboard(srv: wire::Server&, tx: slice_pool<u8>&, seat: Seat&, binding: DeviceBinding, map: bool) {
  let slot = binding.slot;
  let id = binding.id;
  if map {
    let fd = linux::dup_fd_cloexec(seat.map_fd, 0);
    guard wl::send_keyboard_keymap(srv.out_buf, srv.out_fds, id,
      wl::KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, seat.map_size) else {
        wire::post_error(srv, tx, slot, id, wl::DISPLAY_ERROR_NO_MEMORY, "cannot send keymap");
        return;
      }
  }
  if binding.version >= wl::KEYBOARD_EVT_REPEAT_INFO_SINCE {
    wl::send_keyboard_repeat_info(srv.out_buf, id, seat.rate, seat.delay);
  }
  wire::queue_events(srv, tx, slot);
}

fn update_keyboards(srv: wire::Server&, tx: slice_pool<u8>&, seat: Seat&, map: bool) {
  for &client, i in srv.clients {
    if !client.active || client.closing { continue; }
    for id in client.owned_ids {
      let entry = wire::lookup_object(srv, i as i32, id);
      guard entry else { continue; }
      match entry.obj {
        Keyboard device => {
          if device.gen == seat.keyboard_gen && !client.closing {
            describe_keyboard(srv, tx, seat, DeviceBinding {
              slot: i as i32,
              id: id,
              version: entry.version
            }, map);
          }
        },
        _ => {},
      }
    }
  }
}

fn keyboard_event(srv: wire::Server&, seat: Seat&, id: u32, surface: u32, serial: u32, event: KeyboardEvent) {
  match event {
    Enter => {
      var keys: u8[>..] = [];
      for key in seat.keys { binary::write_u32le(keys, key); }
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

fn send_keyboard(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, event: KeyboardEvent) {
  let seat .= state.seat;
  let focus = seat.keyboard;
  let surface = live_slot(state.surfaces, focus.surface);
  guard surface;
  let slot = focus.client.slot;
  let client = wire::live_client(srv, slot, focus.client.gen);
  guard client && !client.closing;
  let serial = match event {
    Enter => focus.serial,
    _ => allocate_serial(state)
  };
  var delivered = false;
  for id in client.owned_ids {
    let entry = wire::lookup_object(srv, slot, id);
    guard entry else { continue; }
    match entry.obj {
      Keyboard device => {
        if device.gen == seat.keyboard_gen {
          keyboard_event(srv, seat, id, surface.object_id, serial, event);
          delivered = true;
        }
      },
      _ => {},
    }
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
  wire::queue_events(srv, tx, slot);
}

fn keyboard_leave(srv: wire::Server&, tx: slice_pool<u8>&, state: State&) {
  let seat .= state.seat;
  seat.active = false;
  if is_set(seat.popup) { dismiss_grab(srv, tx, state); }
  seat.keys.clear();
  apply_modifiers(seat, xkb::Modifiers {});
  if seat.buttons.len > 0 {
    // the parent pointer may remain inside after keyboard focus is lost
    pointer_leave(srv, tx, state);
    seat.inside = true;
  }
  sync_focus(srv, tx, state);
}

// Walk down the committed stack, wrapping at the bottom without restacking.
fn cycle_focus(srv: wire::Server&, tx: slice_pool<u8>&, state: State&) {
  let current = live_slot(state.surfaces, state.seat.keyboard.surface);
  guard current;
  var next = current.window.below;
  loop {
    if !is_set(next) { next = state.desktop.top; }
    if same_handle(next, state.seat.keyboard.surface) { return; }
    let surface = live_slot(state.surfaces, next);
    guard surface else { return; }
    if surface.role == SurfaceRole.XdgPopup {
      next = surface.window.below;
      continue;
    }
    if apply_command(srv, tx, state, Command {
      target: surface.window.toplevel, revision: state.desktop.revision, action: Action.Focus
    }) {
      return;
    }
    next = surface.window.below;
  }
}

fn keyboard_key(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, time: u32, code: u32, value: u32) {
  let seat .= state.seat;
  guard seat.active && seat.xkb_state != 0 && value <= 1;
  if value == 1 && is_set(seat.popup) && code <= 0xfffffff7 && xkb::key_sym(seat.xkb_state, code + 8) == xkb::ESCAPE {
    dismiss_grab(srv, tx, state);
    return;
  }
  if value == 1 && !is_set(seat.popup) && code <= 0xfffffff7 && xkb::key_sym(seat.xkb_state, code + 8) == xkb::TAB &&
    xkb::mod_active(seat.xkb_state, xkb::LOGO[0], xkb::MODS_EFFECTIVE) == 1 {
      // the consumed press never joins the held list, so its release is suppressed too
      cycle_focus(srv, tx, state);
      return;
  }
  guard transition(seat.keys, code, value == 1);
  send_keyboard(srv, tx, state, KeyboardEvent.Key {
    time: time,
    code: code,
    value: value
  });
}
