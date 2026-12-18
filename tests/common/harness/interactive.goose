// Synthetic pointer bindings, real SHM buffers and grabbing popup requests.
namespace harness;

import slice_pool;

import .harness;
import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.server;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn bind_pointer(t: goosetest::Test&, srv: wire::Server&, rx: slice_pool<u8>&, tx: slice_pool<u8>&,
  state: core::State&, s: Session&) -> u32 {
    srv.allow_client_fds = true;
    state.seat.enabled = true;
    core::set_capabilities(srv, tx, state, wl::SEAT_CAPABILITY_POINTER);
    open_session(t, srv, rx, tx, state, s);
    let id = alloc_id(s);
    let ptr = alloc_id(s);
    track(s, id, TrackKind.Seat);
    track(s, ptr, TrackKind.Pointer);
    wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_SEAT, wl::SEAT_INTERFACE, 1, id);
    wl_req::req_seat_get_pointer(s.req, id, ptr);
    t.assert_true(flush(srv, rx, tx, state, s));
    return id;
  }

fn motion(srv: wire::Server&, tx: slice_pool<u8>&, state: core::State&, x: i32, y: i32) {
  core::pointer_motion(srv, tx, state, core::Motion {
    x: x * 256,
    y: y * 256,
    time: 1,
    enter: !state.seat.inside
  });
}

fn sized_buffer(t: goosetest::Test&, srv: wire::Server&, s: Session&, w: i32, h: i32) -> u32 {
  let size = w * h * 4;
  let fd = os_fd::make_memfd(t, size);
  defer linux::close_fd(fd);
  let pool = stage_shm_pool(t, srv, s, fd, size);
  let id = alloc_id(s);
  track(s, id, TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(s.req, pool, id, 0, w, h, w * 4, wl::SHM_FORMAT_XRGB8888);
  return id;
}

struct Menu {
  ids: SurfaceIds,
  buf: u32,
}

fn menu(t: goosetest::Test&, srv: wire::Server&, s: Session&, parent: u32, seat: u32) -> Menu {
  var ids = create_xdg_surface(s);
  attach_popup(s, ids, parent, PopupSpec {
    width: 2,
    height: 2,
    anchor_w: 2,
    anchor_h: 2,
    anchor: xdg::POSITIONER_ANCHOR_BOTTOM_RIGHT,
    gravity: xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT,
    constraint: xdg::POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_X | xdg::POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_Y,
    ..
  });
  xdg_req::req_popup_grab(s.req, ids.role_id, seat, s.press_serial);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  return Menu {
    ids: ids,
    buf: sized_buffer(t, srv, s, 2, 2)
  };
}

fn map_menu(
  srv: wire::Server&, rx: slice_pool<u8>&, tx: slice_pool<u8>&,
  state: core::State&, s: Session&, item: Menu,
) -> bool {
  guard flush(srv, rx, tx, state, s) else { return false; }
  let serial, ok = latest_configure_serial(s, item.ids.xdg_id);
  guard ok else { return false; }
  xdg_req::req_surface_ack_configure(s.req, item.ids.xdg_id, serial);
  wl_req::req_surface_attach(s.req, item.ids.wl_id, item.buf, 0, 0);
  wl_req::req_surface_commit(s.req, item.ids.wl_id);
  return flush(srv, rx, tx, state, s) && !s.has_error;
}
