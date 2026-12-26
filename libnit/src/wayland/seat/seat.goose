// One logical seat. Device generations prevent old resources reviving after hotplug.
namespace wayland;

import native.xkbcommon.xkbcommon;

// Consumer-facing XKB keysym and modifier constants so compositors need not import `native.xkbcommon`.
const KEY_ESCAPE: u32 = xkb::ESCAPE;
const KEY_TAB: u32 = xkb::TAB;
const MOD_LOGO = xkb::LOGO;
const MOD_ALT = xkb::ALT;
const MOD_CTRL = xkb::CTRL;
const MOD_SHIFT = xkb::SHIFT;
const MAX_HELD_KEYS: i64 = 128;
const MAX_SEAT_NAME: i64 = 64;

struct Focus {
  surface: ds::Handle = ds::Handle {},
  client: ds::Handle = ds::Handle {},
  serial: u32 = 0,
}

struct DeviceBinding {
  slot: i32,
  id: u32,
  version: u32,
}

// Retain only IDs and versions, never pointers into the resizable object table.
struct FocusDevices {
  client: ds::Handle = ds::Handle {},
  revision: u64 = 0,
  generation: u32 = 0,
  bindings: DeviceBinding[>..] = [],
}

// Validate focus on each delivery and rebuild in owned-ID order after a bind, release or hotplug.
fn focused_surface(
  srv: server::Server&,
  state: State&,
  focus: Focus,
  devices: FocusDevices&,
  pointer: bool
) -> Surface? {
  let surface = state.surfaces.live_slot(focus.surface);
  guard surface else { return null; }
  let slot = focus.client.slot;
  let client = srv.live_client(slot, focus.client.gen);
  guard client && !client.closing else { return null; }

  let gen = if pointer { state.seat.pointer_gen } else { state.seat.keyboard_gen };
  if devices.client.same_handle(focus.client)
    && devices.revision == client.input_revision
    && devices.generation == gen {
      return surface;
  }

  devices.client = focus.client;
  devices.revision = client.input_revision;
  devices.generation = gen;
  devices.bindings.clear();
  for id in client.owned_ids {
    let entry = srv.lookup_object(slot, id);
    guard entry else { continue; }
    let matches = match entry.obj {
      Pointer device => pointer && device.gen == gen,
      Keyboard device => !pointer && device.gen == gen,
      _ => false
    };
    if matches {
      devices.bindings.push(DeviceBinding { slot: slot, id: id, version: entry.version });
    }
  }
  return surface;
}

struct Seat {
  clipboard: Clipboard = Clipboard {},
  // shared seat state
  enabled: bool = false,
  name: u8[..MAX_SEAT_NAME] = [],
  caps: u32 = 0,
  seen: u32 = 0,
  popup: ds::Handle = ds::Handle {},

  // pointer state
  pointer_gen: u32 = 0,
  pointer: Focus = Focus {},
  inside: bool = false,
  x: i32 = 0,
  y: i32 = 0,
  pointer_explicit: bool = false,
  pointer_target: ds::Handle = ds::Handle {},
  pointer_local_x: i32 = 0,
  pointer_local_y: i32 = 0,
  buttons: u32[..MAX_HELD_KEYS] = [],
  button_time: u32 = 0,
  grab_serial: u32 = 0,
  drag: Drag = Drag {},
  cursor: ds::Handle = ds::Handle {},

  // keyboard state
  keyboard_gen: u32 = 0,
  keyboard: Focus = Focus {},
  active: bool = false,
  keys: u32[..MAX_HELD_KEYS] = [],
  key_serial: u32 = 0,
  key_code: u32 = 0,
  map_fd: i32 = -1,
  map_size: u32 = 0,
  xkb_state: u64 = 0,
  mods: xkb::Modifiers = xkb::Modifiers {},
  rate: i32 = 0,
  delay: i32 = 0,
}

// Enables the Wayland seat global and configures its advertised `wl_seat.name` (defaults to `"seat0"`).
fn enable_seat(state: State&, name: const u8[:] = "seat0") {
  state.seat.enabled = true;
  state.seat.name.clear();
  state.seat.name.append(wire::utf8_prefix_no_nul(name, MAX_SEAT_NAME));
}

// Reports whether `focus` belongs to the currently live client generation in `slot`.
inline fn owned_by(focus: Focus, srv: const server::Server&, slot: i32) -> bool {
  return focus.client.slot == slot && slot >= 0 && slot < srv.clients.len && focus.client.gen == srv.clients[slot].gen;
}

// Reports whether `id` in client `slot` is a bound `wl_seat` resource.
fn owns_seat(srv: server::Server&, slot: i32, id: u32) -> bool {
  let obj = srv.lookup_object(slot, id);
  guard obj else { return false; }

  return match obj.obj {
    Seat => true,
    _ => false,
  };
}

// Reports whether client `slot` holds an active pointer press matching `serial`.
fn owns_press(srv: const server::Server&, seat: const Seat&, slot: i32, serial: u32) -> bool {
  return serial != 0
    && serial == seat.grab_serial
    && seat.buttons.len > 0
    && seat.pointer.owned_by(srv, slot);
}

// Checks the seat binding and the toplevel that received the triggering key or press.
fn owns_input_serial(
  srv: server::Server&,
  state: State&,
  slot: i32,
  seat_id: u32,
  serial: u32,
  toplevel: ds::Handle,
) -> bool {
  let seat .= state.seat;
  let key = serial != 0 && serial == seat.key_serial && seat.keyboard.owned_by(srv, slot);
  guard (key || srv.owns_press(seat, slot, serial)) && srv.owns_seat(slot, seat_id) else { return false; }

  let origin = state.surfaces.live_slot(if key { seat.keyboard.surface } else { seat.pointer.surface });
  return origin && origin.window.toplevel.same_handle(toplevel);
}

fn focus_client(srv: server::Server&, state: State&, handle: ds::Handle) -> ds::Handle {
  let surface = state.surfaces.live_slot(handle);
  guard surface
    && surface.window.toplevel.is_set()
    && state.is_surface_visible(handle, surface) else { return ds::Handle {}; }

  let slot = surface.client_slot;
  let client .= srv.clients[slot];
  guard !client.closing && !client.peer_hup else { return ds::Handle {}; }

  return ds::Handle { slot: slot, gen: client.gen };
}

fn focus_target(srv: server::Server&, state: State&, handle: ds::Handle) -> Focus {
  // sending leave may have closed the target client
  let client = srv.focus_client(state, handle);
  guard client.is_set() else { return Focus {}; }

  return Focus { surface: handle, client: client, serial: state.allocate_serial() };
}

// Reconcile both targets after publication, removal or a desktop command.
fn sync_focus(srv: server::Server&, tx: slice_pool<u8>&, state: State&) {
  guard state.seat.enabled;

  srv.sync_pointer(tx, state);

  var target = ds::Handle {};
  if state.seat.active {
    target = state.popup_focus();
    if !target.is_set() {
      let top = state.toplevels.live_slot(state.desktop.focus);
      if top {
        let shell = state.xdg_surfaces.live_slot(top.xdg_surface);
        if shell { target = shell.surface; }
      }
    }
  }

  if target.is_set() && !srv.focus_client(state, target).is_set() { target = ds::Handle {}; }

  let old = state.seat.keyboard.surface;
  if old.same_handle(target) { return; }

  state.seat.key_serial = 0;

  if old.is_set() {
    srv.send_keyboard(tx, state, KeyboardEvent.Leave);
  }

  let previous_client = state.seat.keyboard.client;
  state.seat.keyboard = srv.focus_target(state, target);
  state.seat.clipboard.serials.clear();

  if state.seat.keyboard.surface.is_set() {
    if !previous_client.same_handle(state.seat.keyboard.client) { srv.publish_selection(tx, state); }
    srv.send_keyboard(tx, state, KeyboardEvent.Enter);
  }
}

// Reject duplicates and orphan releases, including those arriving after cancellation.
fn transition(down: u32[..MAX_HELD_KEYS]&, code: u32, pressed: bool) -> bool {
  for held, i in down {
    if held != code { continue; }
    if pressed { return false; }

    let last = down.pop();
    if i < down.len { down[i] = last; }

    return true;
  }

  guard pressed && down.len < MAX_HELD_KEYS else { return false; }

  down.push(code);

  return true;
}

// Sends updated `wl_seat.capabilities` to all `wl_seat` bindings owned by `slot`.
fn send_seat_caps_to_client(srv: server::Server&, tx: slice_pool<u8>&, slot: i32, caps: u32) {
  for id in srv.clients[slot].owned_ids {
    let entry = srv.lookup_object(slot, id);
    guard entry else { continue; }

    match entry.obj {
      Seat => { wl::send_seat_capabilities(srv.out_buf, id, caps) },
      _ => {},
    }
  }

  srv.queue_events(tx, slot);
}

// Advertises available devices after revoking any previous focus and grab.
//
// **Parameters**
//
// - `srv` owns the client bindings.
// - `tx` holds leave events and capability changes.
// - `state` owns the seat and keyboard map.
// - `caps` includes a keyboard only once a valid keymap is installed.
fn set_capabilities(srv: server::Server&, tx: slice_pool<u8>&, state: State&, caps: u32) {
  let seat .= state.seat;
  if caps == seat.caps { return; }

  let changed = caps ^ seat.caps;
  if (changed & wl::SEAT_CAPABILITY_POINTER) != 0 {
    srv.pointer_leave(tx, state);
    seat.pointer_gen = ds::next_gen(seat.pointer_gen);
  }

  if (changed & wl::SEAT_CAPABILITY_KEYBOARD) != 0 {
    if (caps & wl::SEAT_CAPABILITY_KEYBOARD) == 0 {
      srv.keyboard_leave(tx, state);
      seat.close_keyboard();
      seat.rate = 0;
      seat.delay = 0;
    }

    seat.keyboard_gen = ds::next_gen(seat.keyboard_gen);
  }

  seat.caps = caps;
  seat.seen = seat.seen | caps;

  for &client, i in srv.clients {
    if !client.active || client.closing { continue; }
    srv.send_seat_caps_to_client(tx, i as i32, caps);
  }
}
