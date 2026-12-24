// Test-only default runtime event-loop wrappers using the stacking test WM handler.
namespace reactor;

import slice_pool;

import src.reactor.client_io;
import src.reactor.event_loop;
import src.reactor.scheduler;
import src.server.lifecycle;
import src.wayland.state;
import tests.common.default_wayland;

fn tick(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: Loop&,
) -> bool {
  return srv.tick(rx, tx, state, rt, wayland::default_window_event);
}

fn handle_client_event<DrainRequests>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  ev: ClientEvent,
) {
  srv.handle_client_event(rx, tx, state, ev, DrainRequests, wayland::default_window_event);
}

fn step<DrainRequests, ServiceOutput>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: Loop&,
) -> bool {
  return srv.step(
    rx,
    tx,
    state,
    rt,
    DrainRequests,
    wayland::default_window_event,
    ignore_user_fd,
    ServiceOutput,
  );
}

fn step<DrainRequests>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: Loop&,
) -> bool {
  return srv.step(rx, tx, state, rt, DrainRequests) {
    s,
    st,
    loop_rt => true
  };
}
