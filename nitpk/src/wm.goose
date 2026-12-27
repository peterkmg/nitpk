// Default stacking window-management state and event handlers for nitpk.
namespace wm;

import slice_pool;

import libnit;
import src.config.model;
import src.titles.cache;

// Runtime compositor state (ready for live-reloaded TOML bindings, rules, workspaces, and IPC).
root struct Nitpk {
  raise_on_click: bool = true,
  focus_on_map: bool = true,
  refocus_top: bool = true,
  metadata: u64 = 0,
  titles: titles::Cache = titles::Cache {},
  active: config::Active = config::Active {},
}

// Keep the shell's plain frame dimensions independent of protocol negotiation.
fn apply_style(nit: Nitpk&, srv: server::Server&, tx: slice_pool<u8>&, state: wayland::State&) {
  wayland::set_output_scale(srv, tx, state, nit.active.settings.scale120);
  let style = wayland::FrameStyle { title: 32, border: nit.active.settings.border_width, rgb: 0x203040 };
  wayland::set_frame_style(srv, tx, state, style);
}

// Position only on initial mapping, before the toolkit publishes the map transaction.
fn place_new_window(nit: Nitpk&, state: wayland::State&, handle: ds::Handle) {
  let top = state.toplevels.live_slot(handle);
  guard top;
  let placement, matched = nit.active.settings.placement(top.app_id);
  let surface = state.live_window_surface(handle);
  guard surface;
  let framed = surface.window.frame.outer.width > 0;
  if !matched && !framed { return; }
  let left = if framed { state.frame_style.border } else { 0 };
  let title = if framed { state.frame_style.title } else { 0 };

  let geometry = state.window_geometry(handle);
  guard geometry;
  if matched && placement == config::Placement.Center {
    guard state.output.width > 0 && state.output.height > 0 else { return; }
    let size = state.output.logical_extent();
    let x = (size.width - geometry.width) / 2;
    let y = (size.height - geometry.height + title - left) / 2;
    let _ = state.place_toplevel(handle, x, y);
  } else {
    let _ = state.place_toplevel(handle, left, title);
  }
}

fn shortcut(state: wayland::State&, sym: u32) -> config::Chord {
  var mods: u8 = 0;
  if state.seat_mod_active(wayland::MOD_LOGO) { mods |= config::LOGO; }
  if state.seat_mod_active("Mod1\0") { mods |= config::ALT; }
  if state.seat_mod_active("Control\0") { mods |= config::CTRL; }
  if state.seat_mod_active("Shift\0") { mods |= config::SHIFT; }
  return config::Chord { mods: mods, sym: wayland::shortcut_symbol(sym) };
}

// Walks keyboard focus down the committed stack, wrapping at the bottom without restacking
// and skipping ineligible (hidden or closing) windows.
fn cycle_focus(srv: server::Server&, tx: slice_pool<u8>&, state: wayland::State&) {
  let focused = state.seat_keyboard_focus_toplevel();
  guard focused.is_set();

  var seen_focused = false;
  state.visit_toplevels_top_down() {
    win =>
      if seen_focused {
        if wayland::set_focus(srv, tx, state, win) { return; }
    } else if win.same_handle(focused) {
      seen_focused = true;
    }
  };

  state.visit_toplevels_top_down() {
    win =>
      if win.same_handle(focused) { return; }
    if wayland::set_focus(srv, tx, state, win) { return; }
  };
}

// Keep maximized and fullscreen windows fixed for both move and resize requests.
fn begin_drag(srv: server::Server&, tx: slice_pool<u8>&, state: wayland::State&, toplevel: ds::Handle, edges: u32) {
  guard !state.is_toplevel_maximized_or_fullscreen(toplevel);
  let _ = wayland::accept_interactive_drag(srv, tx, state, toplevel, edges);
}

// Applies nitpk stacking policy on toplevel lifecycle and client request events.
fn on_window(
  nit: Nitpk&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  ev: wayland::WindowEvent,
) {
  guard srv.running;

  match ev {
    Mapped m => {
      if nit.active.settings.rules.len > 0 || state.frame_style.title > 0 {
        nit.place_new_window(state, m.toplevel);
      }
      if nit.focus_on_map {
        state.desktop.focus = m.toplevel;
      }
    },
    Unmapped u => {
      if u.was_focused && nit.refocus_top {
        state.desktop.focus = state.top_toplevel();
      }
    },
    MoveRequest m => { begin_drag(srv, tx, state, m.toplevel, 0); },
    ResizeRequest r => { begin_drag(srv, tx, state, r.toplevel, r.edges); },
    MaximizeRequest m => {
      if m.want {
        state.cancel_toplevel_resize(m.toplevel);
      }

      state.set_toplevel_maximized(m.toplevel, m.want);
    },
    FullscreenRequest f => {
      if f.want {
        state.cancel_toplevel_resize(f.toplevel);
      }

      state.set_toplevel_fullscreen(f.toplevel, f.want);
    },
    MinimizeRequest _ => {},
    WindowMenuRequest _ => {},
    TitleChanged, AppIdChanged => { nit.metadata += 1; },
  }
}

// Consume title and border presses locally, without sending client pointer events.
fn press_frame(nit: Nitpk&, srv: server::Server&, tx: slice_pool<u8>&, state: wayland::State&, button: u32) {
  let seat .= state.seat;
  guard seat.inside && !seat.pointer_explicit && !seat.popup.is_set() && seat.buttons.len == 0;
  let hit = wayland::hit_test(srv, state, seat.x >> 8, seat.y >> 8);
  guard hit.frame;

  if nit.raise_on_click { let _ = wayland::raise_window(srv, tx, state, hit.target, false); }
  let _ = wayland::set_focus(srv, tx, state, hit.target, false);
  wayland::commit_desktop(srv, tx, state);

  guard !state.is_toplevel_maximized_or_fullscreen(hit.target) && wayland::transition(seat.buttons, button, true);
  if !wayland::start_drag(srv, tx, state, hit.target, hit.edges) { state.seat_cancel_buttons(); }
}

// Raises and focuses (or focuses alone) on an eligible first press, then delivers the button event.
fn on_button(
  nit: Nitpk&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  ev: backend::PointerButton,
) {
  let popup_grab = state.seat.popup.is_set();
  let ready = wayland::seat_begin_button(srv, tx, state, ev.time, ev.button, ev.value);
  if !ready.deliver {
    if !popup_grab && ev.value == 1 && ev.button == 0x110 { nit.press_frame(srv, tx, state, ev.button); }
    return;
  }

  if ready.first_press && !ready.popup_grab {
    let raise_ok = !nit.raise_on_click || wayland::raise_window(srv, tx, state, ready.toplevel, false);

    if !raise_ok || !wayland::set_focus(srv, tx, state, ready.toplevel, false) {
      state.seat_cancel_buttons();
      return;
    }

    wayland::commit_desktop(srv, tx, state);
  }

  wayland::seat_deliver_button(srv, tx, state, ev.time, ev.button, ev.value);
}

// Handles Escape popup dismissal and Super+Tab focus cycling, forwarding all other key transitions.
fn on_key(
  nit: Nitpk&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  ev: backend::KeyEvent,
) {
  guard state.seat_begin_key(ev.value);

  if ev.pressed() {
    let sym = state.seat_keysym(ev.code);
    if state.seat.popup.is_set() && sym == wayland::KEY_ESCAPE {
      wayland::seat_dismiss_popup_grab(srv, tx, state);
      return;
    }
    if !state.seat.popup.is_set() {
      // a consumed press never joins the held list, so its release is suppressed too
      match nit.active.settings.resolve(state.shortcut(sym)) {
        FocusNext => {
          srv.cycle_focus(tx, state);
          return;
        },
        Close => {
          let target = state.seat_keyboard_focus_toplevel();
          let _ = wayland::request_close(srv, tx, state, target);
          return;
        },
        Unbind => {},
      }
    }
  }
  wayland::seat_deliver_key(srv, tx, state, ev.time, ev.code, ev.value);
}

// Routes backend input events through nitpk's pointer, scroll, and keyboard policies.
fn on_input(
  nit: Nitpk&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  ev: backend::InputEvent,
) {
  match ev {
    PointerMotion m => wayland::pointer_motion(srv, tx, state, wayland::Motion {
      x: m.x, y: m.y, time: m.time, enter: m.enter
    }),
    PointerLeave => wayland::pointer_leave(srv, tx, state),
    PointerButton b => nit.on_button(srv, tx, state, backend::PointerButton {
      time: b.time, button: b.button, value: b.value
    }),
    PointerAxis a => wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Axis {
      time: a.time, axis: a.axis, value: a.value
    }),
    PointerAxisSource s => wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Source { source: s.source }),
    PointerAxisDiscrete d => wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Discrete {
      axis: d.axis, steps: d.steps
    }),
    PointerAxisStop s => wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Stop {
      time: s.time, axis: s.axis
    }),
    PointerFrame => wayland::send_pointer(srv, tx, state, wayland::PointerEvent.Frame),
    Key k => nit.on_key(srv, tx, state, backend::KeyEvent { time: k.time, code: k.code, value: k.value }),
  }
}
