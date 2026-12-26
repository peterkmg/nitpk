// Lifecycle, configure tracking, role validation, and dispatch for xdg_surface.
namespace wayland;

const MAX_PENDING_CONFIGURES: i64 = 64;

// Core xdg_surface entity storing role handles, configure queue, and window geometry.
struct XdgSurface {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  wm_base: ds::Handle = ds::Handle {},
  surface: ds::Handle = ds::Handle {},
  toplevel: ds::Handle = ds::Handle {},
  popup: ds::Handle = ds::Handle {},
  initial_commit_done: bool = false,
  configure_deferred: bool = false,
  configure_seq: u32 = 0,
  pending_configures: XdgConfigure[..MAX_PENDING_CONFIGURES] = [],
  configure_head: i64 = 0,
  acked_configure: XdgConfigure = XdgConfigure {},
  current_configure: XdgConfigure = XdgConfigure {},
  geometry_changed: bool = false,
  pending_geometry: geom::Rect = geom::Rect {},
  current_geometry: geom::Rect = geom::Rect {},
}

// Reports whether `xdg_surface` has a toplevel or popup handle set.
//
// **Parameters**
//
// - `xdg_surface` — `xdg_surface` entity to inspect.
//
// **Returns**
//
// `true` if `xdg_surface.toplevel` or `xdg_surface.popup` is set.
// `false` if roleless.
fn has_xdg_role(xdg_surface: XdgSurface&) -> bool {
  xdg_surface.toplevel.is_set() || xdg_surface.popup.is_set()
}

// Validates that `call.handle` is a live roleless `xdg_surface` whose `wl_surface` permits `desired`.
// Posts `already_constructed` or `wm_base.role` on conflict so callers can proceed directly to role creation.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `xdg_surface`, `surface`, and `wm_base` pools.
// - `call` — Request metadata targeting the `xdg_surface` receiving a role.
// - `desired` — Role kind (`XdgToplevel` or `XdgPopup`) being constructed.
//
// **Returns**
//
// Underlying `wl_surface` handle and `true` if role construction may proceed, or `(Handle {}, false)` on error.
fn validate_new_role(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  desired: SurfaceRole,
) -> ds::Handle, bool {
  // if xdg_surface handle is stale, abort without posting an error
  let xdg_surface = state.xdg_surfaces.live_slot(call.handle);
  guard xdg_surface else { return ds::Handle {}, false; }

  // if xdg_surface already has a toplevel or popup role, post already_constructed error
  guard !xdg_surface.has_xdg_role() else {
    post_error(srv, tx, call, xdg::SURFACE_ERROR_ALREADY_CONSTRUCTED, "xdg_surface already has a role");
    return ds::Handle {}, false;
  }

  let surface_handle = xdg_surface.surface;
  let surface = state.surfaces.live_slot(surface_handle);
  if surface {
    let existing = surface.role;
    guard existing == SurfaceRole.None || existing == desired else {
      let err_id = state.wm_error_target(call.handle, call.obj_id);
      srv.post_error(
        tx,
        call.client_slot,
        err_id,
        xdg::WM_BASE_ERROR_ROLE,
        "wl_surface already has a different role",
      );

      return ds::Handle {}, false;
    }
  }

  return surface_handle, true;
}

// Reinitializes an `XdgSurface` slot in place without zeroing its inline 64-entry configure queue.
//
// **Parameters**
//
// - `xdg_surface` — Fresh or recycled `XdgSurface` slot to initialize.
// - `gen` — Non-zero generation counter assigned to this slot lifecycle.
// - `client_slot` — Owning client slot index.
// - `object_id` — Bound `xdg_surface` wire object ID.
// - `wm_base` — Parent `xdg_wm_base` handle.
// - `surface_handle` — Underlying `wl_surface` handle.
fn init_xdg_surface_slot(
  xdg_surface: XdgSurface&,
  gen: u32,
  client_slot: i32,
  object_id: u32,
  wm_base: ds::Handle,
  surface_handle: ds::Handle,
) {
  xdg_surface.init_resource(gen, client_slot, object_id);

  xdg_surface.wm_base = wm_base;
  xdg_surface.surface = surface_handle;
  xdg_surface.toplevel = ds::Handle {};
  xdg_surface.popup = ds::Handle {};
  xdg_surface.configure_seq = 0;

  xdg_surface.reset_role_state();
}

// Creates an `xdg_surface` bound to an existing `wl_surface` and links it to its parent `xdg_wm_base`.
// Rejects invalid surfaces, duplicate xdg objects and pending or committed buffers.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `wm_base`, `surface`, and `xdg_surface` pools.
// - `call` — Request metadata targeting the parent `xdg_wm_base`.
// - `req` — Decoded `xdg_wm_base.get_xdg_surface` request carrying `id` and `surface`.
fn create_xdg_surface(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: xdg::WmBaseGetXdgSurface,
) {
  let wm_base = state.wm_bases.live_slot(call.handle);
  guard wm_base;

  let surface_handle, surf_ok = srv.resolve_object(state, call.client_slot, req.surface, ObjectKind.Surface);
  let surface = state.surfaces.live_slot(surface_handle);
  guard surf_ok && surface else {
    post_error(srv, tx, call, xdg::WM_BASE_ERROR_ROLE, "invalid wl_surface");
    return;
  }

  let role_compatible = surface.role == SurfaceRole.None
    || surface.role == SurfaceRole.XdgToplevel
    || surface.role == SurfaceRole.XdgPopup;

  guard role_compatible && !surface.xdg_surface.is_set() else {
    post_error(srv, tx, call, xdg::WM_BASE_ERROR_ROLE, "wl_surface already has an xdg_surface");
    return;
  }

  guard !surface.image.is_set() && !state.shm_buffers.is_live(surface.attachment.buffer) else {
    post_error(srv, tx, call, xdg::WM_BASE_ERROR_INVALID_SURFACE_STATE, "surface already has a buffer");
    return;
  }

  let handle = state.xdg_surfaces.next_handle();

  guard srv.bind_object(tx, call.client_slot, req.id, server::Object.XdgSurface {
    slot: handle.slot, gen: handle.gen
  }, call.version);

  // reuse the configure array in place instead of clearing 64 event records
  state.xdg_surfaces.claim_slot().init_xdg_surface_slot(
    handle.gen,
    call.client_slot,
    req.id,
    call.handle,
    surface_handle,
  );

  surface.xdg_surface = handle;
  wm_base.live_surfaces += 1;
}

// Destroys an `xdg_surface` after verifying its toplevel or popup role object was already destroyed,
// unlinks it from `wl_surface` and `xdg_wm_base`, and removes its wire object entry.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `xdg_surface`, `surface`, and `wm_base` pools.
// - `call` — Request metadata targeting the `xdg_surface` to destroy.
fn destroy_xdg_surface(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  let xdg_surface = state.xdg_surfaces.live_slot(call.handle);
  guard xdg_surface;

  let surface_handle = xdg_surface.surface;
  let wm_handle = xdg_surface.wm_base;

  guard !xdg_surface.has_xdg_role() else {
    post_error(srv, tx, call, xdg::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT, "xdg_surface destroyed before its role object");
    return;
  }

  let surface = state.surfaces.live_slot(surface_handle);
  if surface && surface.xdg_surface.same_handle(call.handle) {
    surface.xdg_surface = ds::Handle {};
  }

  let wm_base = state.wm_bases.live_slot(wm_handle);
  if wm_base && wm_base.live_surfaces > 0 {
    wm_base.live_surfaces -= 1;
  }

  state.xdg_surfaces.release_slot(call.handle);
  srv.destroy_object(tx, call.client_slot, call.obj_id, true);
}

// Stages the visible window geometry rectangle on a role-assigned `xdg_surface`.
// Posts `not_constructed` if no role exists or `invalid_size` if width or height is `<= 0`.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `xdg_surface` pool.
// - `call` — Request metadata targeting the `xdg_surface`.
// - `req` — Decoded `xdg_surface.set_window_geometry` request carrying `x`, `y`, `width`, `height`.
fn stage_window_geometry(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: xdg::SurfaceSetWindowGeometry,
) {
  let xdg_surface = state.xdg_surfaces.live_slot(call.handle);
  guard xdg_surface;

  guard xdg_surface.has_xdg_role() else {
    post_error(srv, tx, call, xdg::SURFACE_ERROR_NOT_CONSTRUCTED, "xdg_surface has no role constructed");
    return;
  }

  guard req.width > 0 && req.height > 0 else {
    post_error(srv, tx, call, xdg::SURFACE_ERROR_INVALID_SIZE, "window geometry width and height must be positive");
    return;
  }

  xdg_surface.geometry_changed = true;
  xdg_surface.pending_geometry = geom::Rect { x: req.x, y: req.y, width: req.width, height: req.height };
}

// Keeps the root surface anchored across acknowledged left/top resizes and subsurface expansion.
fn anchor_toplevel_commit(surface: Surface&, shell: XdgSurface&, geometry: geom::Rect) {
  if shell.current_configure.serial != shell.acked_configure.serial {
    let edges = shell.acked_configure.edges;

    if (edges & xdg::TOPLEVEL_RESIZE_EDGE_LEFT) != 0 {
      surface.window.anchor_x += (surface.window.geometry.width as i64) - geometry.width;
    }

    if (edges & xdg::TOPLEVEL_RESIZE_EDGE_TOP) != 0 {
      surface.window.anchor_y += (surface.window.geometry.height as i64) - geometry.height;
    }
  }

  if shell.pending_geometry.width == 0 && surface.window.toplevel.is_set() {
    surface.window.anchor_x += (geometry.x as i64) - surface.window.geometry.x;
    surface.window.anchor_y += (geometry.y as i64) - surface.window.geometry.y;
  }
}

// Applies a toplevel's limits, mapping, popup follow, and output membership for a committed surface.
fn commit_toplevel_role<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  geometry: geom::Rect,
) {
  let surface = state.surfaces.live_slot(call.handle);
  guard surface;

  let shell = state.xdg_surfaces.live_slot(surface.xdg_surface);
  guard shell;

  let toplevel_handle = shell.toplevel;
  let top = state.toplevels.live_slot(toplevel_handle);
  guard top;

  top.current_limits = top.pending_limits;
  if top.decoration.id == 0 && shell.acked_configure.decorated {
    shell.acked_configure.decorated = false;
    for &event in shell.pending_configures { event.decorated = false; }
  }
  guard surface.image.is_set();

  surface.anchor_toplevel_commit(shell, geometry);

  let initial = state.publish_window(call.handle, toplevel_handle, geometry);
  if shell.acked_configure.decorated || surface.window.frame.outer.width > 0 {
    state.refresh_frame(surface.window, shell.acked_configure.decorated);
  }

  if initial {
    OnWindow(srv, tx, state, WindowEvent.Mapped {
      toplevel: toplevel_handle,
      surface: call.handle,
      geometry: geometry,
    });
  }

  if state.popups.live > 0 {
    srv.follow_popups(tx, state, call.handle);
  }

  let mapped = state.surfaces.live_slot(call.handle);
  if state.output.width > 0 && mapped {
    srv.update_membership(tx, state, call.handle, mapped.window);
  }
}

// Applies the validated role state or restarts the configure handshake on unmap.
fn commit_role<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  geometry: geom::Rect,
  unmap: bool,
) {
  let surface = state.surfaces.live_slot(call.handle);
  guard surface;

  let xdg_handle = surface.xdg_surface;
  let shell = state.xdg_surfaces.live_slot(xdg_handle);
  guard shell;

  let toplevel_handle = shell.toplevel;
  if state.toplevels.is_live(toplevel_handle) {
    if unmap {
      srv.dismiss_popups(tx, state, toplevel_handle);

      let rec = srv.unlink_mapped_window(tx, state, call.handle, true);
      state.unmap_toplevel(toplevel_handle);
      srv.notify_unmapped(tx, state, rec, true, OnWindow);

      return;
    }

    srv.commit_toplevel_role(tx, state, call, geometry, OnWindow);
  } else if shell.popup.is_set() {
    if unmap {
      srv.dismiss_through(tx, state, shell.popup, false);
      return;
    }

    if surface.image.is_set() {
      srv.publish_popup(tx, state, shell.popup, geometry);
    }
  }

  let post_shell = state.xdg_surfaces.live_slot(xdg_handle);
  guard post_shell;

  post_shell.current_geometry = geometry;
  post_shell.geometry_changed = false;
  post_shell.current_configure = post_shell.acked_configure;

  if !post_shell.initial_commit_done && srv.emit_role_configure(tx, state, call.client_slot, xdg_handle) {
    post_shell.initial_commit_done = true;
  }
}

// Decodes and executes `xdg_surface` requests (`destroy`, `get_toplevel`, `get_popup`, geometry, `ack_configure`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_surface` object and entity handle.
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_xdg_surface(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::SURFACE_REQ_DESTROY => {
      guard xdg::decode_surface_destroy(reader) else { return DispatchResult.BadArgs; }
      srv.destroy_xdg_surface(tx, state, call);
    },
    xdg::SURFACE_REQ_GET_TOPLEVEL => {
      let req, ok = xdg::decode_surface_get_toplevel(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.create_toplevel(tx, state, call, req.id);
    },
    xdg::SURFACE_REQ_GET_POPUP => {
      let req, ok = xdg::decode_surface_get_popup(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.create_popup(tx, state, call, req);
    },
    xdg::SURFACE_REQ_SET_WINDOW_GEOMETRY => {
      let req, ok = xdg::decode_surface_set_window_geometry(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.stage_window_geometry(tx, state, call, req);
    },
    xdg::SURFACE_REQ_ACK_CONFIGURE => {
      let req, ok = xdg::decode_surface_ack_configure(reader);
      guard ok else { return DispatchResult.BadArgs; }

      if srv.ack_configure(tx, state, call, req.serial) {
        srv.emit_role_configure(tx, state, call.client_slot, call.handle);
      }
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
