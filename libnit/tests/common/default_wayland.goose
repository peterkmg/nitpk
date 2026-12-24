// Test-only default stacking WM adapters for internal protocol, Linux, and Vulkan tests.
namespace wayland;

import slice_pool;

import src.ds.handle;
import src.server.lifecycle;
import src.wayland.desktop;
import src.wayland.dispatch;
import src.wayland.seat.keyboard;
import src.wayland.seat.pointer;
import src.wayland.state;
import src.wayland.xdg.interactive;
import src.wayland.xdg.toplevel;
import src.wire.codec;

// Default stacking lifecycle and request handler for internal protocol tests.
fn default_window_event(srv: server::Server&, tx: slice_pool<u8>&, state: State&, ev: WindowEvent) {
  match ev {
    Mapped mapped => { state.desktop.focus = mapped.toplevel; },
    Unmapped unmapped => {
      if unmapped.was_focused {
        state.desktop.focus = state.top_toplevel();
      }
    },
    MoveRequest m => {
      if !state.is_toplevel_maximized(m.toplevel) && !state.is_toplevel_fullscreen(m.toplevel) {
        let _ = srv.accept_interactive_drag(tx, state, m.toplevel, 0);
      }
    },
    ResizeRequest r => {
      if !state.is_toplevel_maximized(r.toplevel) && !state.is_toplevel_fullscreen(r.toplevel) {
        let _ = srv.accept_interactive_drag(tx, state, r.toplevel, r.edges);
      }
    },
    MaximizeRequest m => {
      if m.want { state.cancel_toplevel_resize(m.toplevel); }
      state.set_toplevel_maximized(m.toplevel, m.want);
    },
    FullscreenRequest f => {
      if f.want { state.cancel_toplevel_resize(f.toplevel); }
      state.set_toplevel_fullscreen(f.toplevel, f.want);
    },
    MinimizeRequest _ => {},
    WindowMenuRequest _ => {},
    TitleChanged _ => {},
    AppIdChanged _ => {},
  }
}

fn dispatch_request(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  hdr: wire::Header,
  payload: const u8[:],
) -> server::FrameDispatch {
  return srv.dispatch_request(tx, state, client_slot, hdr, payload, default_window_event);
}

fn drain_requests(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  prior_bytes: u64 = 0,
) -> bool {
  return srv.drain_requests(rx, tx, state, client_slot, prior_bytes, default_window_event);
}

fn disconnect_client(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
) {
  srv.disconnect_client(rx, tx, state, client_slot, default_window_event);
}

// Default stacking click-to-raise-and-focus pointer button delivery for internal tests.
fn pointer_button(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  time: u32,
  button: u32,
  value: u32,
) {
  let ready = srv.seat_begin_button(tx, state, time, button, value);
  guard ready.deliver;

  if ready.first_press && !ready.popup_grab {
    if !srv.raise_window(tx, state, ready.toplevel, false) || !srv.set_focus(tx, state, ready.toplevel, false) {
      state.seat_cancel_buttons();
      return;
    }
    srv.commit_desktop(tx, state);
  }

  srv.seat_deliver_button(tx, state, time, button, value);
}

// Default keyboard delivery with Escape popup dismissal for internal tests.
fn keyboard_key(srv: server::Server&, tx: slice_pool<u8>&, state: State&, time: u32, code: u32, value: u32) {
  guard state.seat_begin_key(value);
  if value == 1 && state.seat.popup.is_set() && state.seat_keysym(code) == KEY_ESCAPE {
    srv.seat_dismiss_popup_grab(tx, state);
    return;
  }
  srv.seat_deliver_key(tx, state, time, code, value);
}
