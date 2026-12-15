// Surface construction and configure tracking for in-process xdg-shell clients.
namespace harness;

// Grouped object IDs for a surface and its optional xdg shell wrappers.
struct SurfaceIds {
  wl_id: u32,
  xdg_id: u32 = 0,
  role_id: u32 = 0,
}

// Declarative parameters for creating an `xdg_positioner` and attaching an `xdg_popup`.
struct PopupSpec {
  width: i32 = 100,
  height: i32 = 80,
  set_anchor_rect: bool = true,
  anchor_x: i32 = 0,
  anchor_y: i32 = 0,
  anchor_w: i32 = 50,
  anchor_h: i32 = 30,
  offset_x: i32 = 0,
  offset_y: i32 = 0,
  anchor: u32 = 0,
  gravity: u32 = 0,
  constraint: u32 = 0,
}

// Queues `wl_compositor.create_surface` and `xdg_wm_base.get_xdg_surface` without a role.
//
// **Parameters**
//
// - `session` — Synthetic client session.
//
// **Returns**
//
// Allocated surface and wrapper IDs with no role.
fn create_xdg_surface(session: Session&) -> SurfaceIds {
  let wl_id = alloc_id(session);
  let xdg_id = alloc_id(session);
  track(session, xdg_id, TrackKind.XdgSurface);
  wl_req::req_compositor_create_surface(session.req, session.compositor, wl_id);
  xdg_req::req_wm_base_get_xdg_surface(session.req, session.wm_base, xdg_id, wl_id);
  return SurfaceIds {
    wl_id,
    xdg_id
  };
}

// Queues `xdg_surface.get_toplevel` for an existing roleless `xdg_surface`.
//
// **Parameters**
//
// - `session` — Synthetic client session.
// - `ids` — Surface IDs updated with the new role ID.
fn attach_toplevel(session: Session&, ids: SurfaceIds&) {
  let role_id = alloc_id(session);
  track(session, role_id, TrackKind.Toplevel);
  xdg_req::req_surface_get_toplevel(session.req, ids.xdg_id, role_id);
  ids.role_id = role_id;
}

// Queues `wl_surface`, `xdg_surface`, and `xdg_toplevel` creation in one call.
//
// **Parameters**
//
// - `session` — Synthetic client session.
//
// **Returns**
//
// Allocated surface, wrapper and role IDs.
fn create_toplevel(session: Session&) -> SurfaceIds {
  var ids = create_xdg_surface(session);
  attach_toplevel(session, ids);
  return ids;
}

// Creates a toplevel, performs the initial commit, flushes, and returns its configure serial.
// Generic `C` avoids eager non-local-return checking when a target does not call every helper.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `rx` — Receive byte pool.
// - `tx` — Transmit byte pool.
// - `state` — Protocol state.
// - `session` — Synthetic client session.
//
// **Returns**
//
// Surface IDs and the initial configure serial.
fn create_configured_toplevel<C>(
  t: C&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  session: Session&,
) -> SurfaceIds, u32 {
  let ids = create_toplevel(session);
  wl_req::req_surface_commit(session.req, ids.wl_id);
  t.assert_true(flush(srv, rx, tx, state, session));
  t.assert_false(session.has_error);

  let serial, found = latest_configure_serial(session, ids.xdg_id);
  t.assert_true(found);
  t.assert_ne(0, serial);
  return ids, serial;
}

// Creates a temporary `xdg_positioner` from `spec`, attaches an `xdg_popup` to `ids`, and destroys the positioner.
//
// **Parameters**
//
// - `session` — Synthetic client session.
// - `ids` — Popup surface IDs updated with the new role ID.
// - `parent_xdg_id` — Parent xdg_surface ID.
// - `spec` — Positioner geometry and constraints.
fn attach_popup(session: Session&, ids: SurfaceIds&, parent_xdg_id: u32, spec: PopupSpec) {
  let pos = alloc_id(session);
  xdg_req::req_wm_base_create_positioner(session.req, session.wm_base, pos);
  xdg_req::req_positioner_set_size(session.req, pos, spec.width, spec.height);

  if spec.set_anchor_rect {
    xdg_req::req_positioner_set_anchor_rect(
      session.req,
      pos,
      spec.anchor_x,
      spec.anchor_y,
      spec.anchor_w,
      spec.anchor_h,
    );
  }

  if spec.offset_x != 0 || spec.offset_y != 0 {
    xdg_req::req_positioner_set_offset(session.req, pos, spec.offset_x, spec.offset_y);
  }

  if spec.anchor != 0 {
    xdg_req::req_positioner_set_anchor(session.req, pos, spec.anchor);
  }

  if spec.gravity != 0 {
    xdg_req::req_positioner_set_gravity(session.req, pos, spec.gravity);
  }

  if spec.constraint != 0 {
    xdg_req::req_positioner_set_constraint_adjustment(session.req, pos, spec.constraint);
  }

  let role_id = alloc_id(session);
  track(session, role_id, TrackKind.Popup);
  xdg_req::req_surface_get_popup(session.req, ids.xdg_id, role_id, parent_xdg_id, pos);
  xdg_req::req_positioner_destroy(session.req, pos);
  ids.role_id = role_id;
}

// Returns the most recent `xdg_surface.configure` serial decoded for `xdg_id`.
//
// **Parameters**
//
// - `session` — Synthetic client session.
// - `xdg_id` — Target xdg_surface ID.
//
// **Returns**
//
// Latest matching serial and `true`.
// `(0, false)` if no configure was recorded.
fn latest_configure_serial(session: Session&, xdg_id: u32) -> u32, bool {
  var serial: u32 = 0;
  var found = false;
  for ev in session.xdg_configures {
    if ev.xdg_id == xdg_id {
      serial = ev.serial;
      found = true;
    }
  }

  return serial, found;
}

// Counts how many `xdg_surface.configure` events were decoded for `xdg_id`.
//
// **Parameters**
//
// - `session` — Synthetic client session.
// - `xdg_id` — Target xdg_surface ID.
//
// **Returns**
//
// Number of matching configure events.
fn count_configures(session: Session&, xdg_id: u32) -> i64 {
  var count: i64 = 0;
  for ev in session.xdg_configures {
    if ev.xdg_id == xdg_id {
      count += 1;
    }
  }

  return count;
}
