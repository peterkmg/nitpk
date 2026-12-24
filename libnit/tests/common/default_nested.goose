// Test-only default nested adapter wrappers using the stacking test WM input handlers.
namespace nested;

import slice_pool;

import src.backend.events;
import src.backend.nested.adapter;
import src.backend.nested.input;
import src.backend.nested.output;
import src.reactor.scheduler;
import src.render.renderer;
import src.server.lifecycle;
import src.wayland.state;
import tests.common.default_wayland;

fn default_input(srv: server::Server&, tx: slice_pool<u8>&, state: wayland::State&, ev: backend::InputEvent) {
  match ev {
    PointerMotion m => wayland::pointer_motion(srv, tx, state, wayland::Motion {
      x: m.x, y: m.y, time: m.time, enter: m.enter
    }),
    PointerLeave => wayland::pointer_leave(srv, tx, state),
    PointerButton b => wayland::pointer_button(srv, tx, state, b.time, b.button, b.value),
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
    Key k => wayland::keyboard_key(srv, tx, state, k.time, k.code, k.value),
  }
}

fn receive_input(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  packet: const u8[:],
  fd: i32,
) -> bool {
  return srv.receive_input(tx, state, packet, fd, default_input);
}

fn receive_parent(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  link: Output&,
  redraw: bool&,
) -> bool {
  return srv.receive_parent(tx, state, link, redraw, default_input);
}

fn service(
  link: Output&,
  out: render::Renderer&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
) -> bool {
  return link.service(out, srv, tx, state, rt, default_input);
}
