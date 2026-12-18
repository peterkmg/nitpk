// One logical seat. Device generations prevent old resources reviving after hotplug.
namespace core;

import native.xkbcommon.xkbcommon;

struct Focus {
  surface: Handle = Handle {},
  client: Handle = Handle {},
  serial: u32 = 0,
}

struct Seat {
  enabled: bool = false,
  caps: u32 = 0,
  seen: u32 = 0,
  pointer_gen: u32 = 0,
  keyboard_gen: u32 = 0,
  pointer: Focus = Focus {},
  keyboard: Focus = Focus {},
  inside: bool = false,
  active: bool = false,
  x: i32 = 0,
  y: i32 = 0,
  buttons: u32[..128] = [],
  grab_serial: u32 = 0,
  drag: Drag = Drag {},
  popup: Handle = Handle {},
  key_serial: u32 = 0,
  key_code: u32 = 0,
  button_time: u32 = 0,
  cursor: Handle = Handle {},
  keys: u32[..128] = [],
  map_fd: i32 = -1,
  map_size: u32 = 0,
  xkb_state: u64 = 0,
  mods: xkb::Modifiers = xkb::Modifiers {},
  rate: i32 = 0,
  delay: i32 = 0,
}

fn focus_target(srv: wire::Server&, state: State&, handle: Handle) -> Focus {
  let surface = live_slot(state.surfaces, handle);
  guard surface && is_set(surface.window.toplevel) && is_surface_visible(state, handle) else { return Focus {}; }
  let slot = surface.client_slot;
  let client .= srv.clients[slot];
  guard !client.closing && !client.peer_hup else { return Focus {}; }
  return Focus {
    surface: handle,
    client: make_handle(slot, client.gen),
    serial: allocate_serial(state)
  };
}

// Reconcile both targets after publication, removal or a desktop command.
fn sync_focus(srv: wire::Server&, tx: slice_pool<u8>&, state: State&) {
  guard state.seat.enabled;
  sync_pointer(srv, tx, state);
  var target = Handle {};
  if state.seat.active {
    target = popup_focus(state);
    let top = live_slot(state.toplevels, state.desktop.focus);
    if top && !is_set(target) {
      let shell = live_slot(state.xdg_surfaces, top.xdg_surface);
      if shell { target = shell.surface; }
    }
  }
  let old = state.seat.keyboard.surface;
  if old.slot == target.slot && old.gen == target.gen { return; }
  state.seat.key_serial = 0;
  if is_set(old) { send_keyboard(srv, tx, state, KeyboardEvent.Leave); }
  state.seat.keyboard = focus_target(srv, state, target);
  if is_set(state.seat.keyboard.surface) { send_keyboard(srv, tx, state, KeyboardEvent.Enter); }
}

// Reject duplicates and orphan releases, including those arriving after cancellation.
fn transition(down: u32[..128]&, code: u32, pressed: bool) -> bool {
  for held, i in down {
    if held != code { continue; }
    if pressed { return false; }
    let last = down.pop();
    if i < down.len { down[i] = last; }
    return true;
  }
  guard pressed && down.len < 128 else { return false; }
  down.push(code);
  return true;
}

// Advertises available devices after revoking any previous focus and grab.
//
// **Parameters**
//
// - `srv` owns the client bindings.
// - `tx` holds leave events and capability changes.
// - `state` owns the seat and keyboard map.
// - `caps` includes a keyboard only once a valid keymap is installed.
fn set_capabilities(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, caps: u32) {
  let seat .= state.seat;
  if caps == seat.caps { return; }
  let changed = caps ^ seat.caps;
  if (changed & wl::SEAT_CAPABILITY_POINTER) != 0 {
    pointer_leave(srv, tx, state);
    seat.pointer_gen = next_gen(seat.pointer_gen);
  }
  if (changed & wl::SEAT_CAPABILITY_KEYBOARD) != 0 {
    if (caps & wl::SEAT_CAPABILITY_KEYBOARD) == 0 {
      keyboard_leave(srv, tx, state);
      close_keyboard(seat);
      seat.rate = 0;
      seat.delay = 0;
    }
    seat.keyboard_gen = next_gen(seat.keyboard_gen);
  }
  seat.caps = caps;
  seat.seen = seat.seen | caps;
  for &client, i in srv.clients {
    if !client.active || client.closing { continue; }
    let slot = i as i32;
    for id in client.owned_ids {
      let entry = wire::lookup_object(srv, slot, id);
      guard entry else { continue; }
      match entry.obj {
        Seat => wl::send_seat_capabilities(srv.out_buf, id, caps),
        _ => {},
      }
    }
    wire::queue_events(srv, tx, slot);
  }
}
