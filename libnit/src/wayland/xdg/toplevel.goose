// Types, lifecycle, mapping, and configure emission for xdg_toplevel.
namespace wayland;

const MAX_METADATA_BYTES: i64 = 256;
const MAX_TOPLEVEL_STATE_BYTES: i64 = 16;

// Double-buffered toplevel hints. A zero component leaves that dimension unconstrained.
struct SizeLimits {
  minimum: geom::Size = geom::Size {},
  maximum: geom::Size = geom::Size {},
}

// Selects which toplevel size hint bound is updated.
enum SizeBound {
  Min,
  Max,
}

// Core xdg_toplevel entity storing parent linkage, size hints, and requested window states.
struct XdgToplevel {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  xdg_surface: ds::Handle = ds::Handle {},
  parent: ds::Handle = ds::Handle {},
  title: u8[..MAX_METADATA_BYTES] = [],
  app_id: u8[..MAX_METADATA_BYTES] = [],
  pending_limits: SizeLimits = SizeLimits {},
  current_limits: SizeLimits = SizeLimits {},
  maximized: bool = false,
  fullscreen: bool = false,
  state_dirty: bool = false,
  requested_size: geom::Size = geom::Size {},
  resize: Resize = Resize {},
  decoration: Decoration = Decoration {},
  last_popup: ds::Handle = ds::Handle {},
}

// Clears the role attributes on unmap and before reusing a toplevel slot.
fn reset_toplevel_attributes(top: XdgToplevel&) {
  top.title.clear();
  top.app_id.clear();
  top.parent = ds::Handle {};
  top.pending_limits = SizeLimits {};
  top.current_limits = SizeLimits {};
  top.maximized = false;
  top.fullscreen = false;
  top.state_dirty = false;
  top.requested_size = geom::Size {};
  top.resize = Resize {};
  top.last_popup = ds::Handle {};
}

// Constructs an `xdg_toplevel` role object on `call.handle`, enforcing single-role construction
// and permanent `wl_surface` role assignment.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `xdg_surface`, `surface`, and `toplevel` pools.
// - `call` — Request metadata targeting the parent `xdg_surface`.
// - `new_id` — Newly allocated client object ID for `xdg_toplevel`.
fn create_toplevel(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_id: u32) {
  let surface_handle, role_ok = srv.validate_new_role(tx, state, call, SurfaceRole.XdgToplevel);

  // if xdg_surface is stale, already has a role, or surface role conflicts, abort
  guard role_ok;

  let handle = state.toplevels.next_handle();

  guard srv.bind_object(tx, call.client_slot, new_id, server::Object.XdgToplevel {
    slot: handle.slot, gen: handle.gen
  }, call.version);

  let top .= state.toplevels.claim_slot();
  top.init_resource(handle.gen, call.client_slot, new_id);
  top.xdg_surface = call.handle;
  top.decoration = Decoration {};
  top.reset_toplevel_attributes();

  let xdg_surface = state.xdg_surfaces.live_slot(call.handle);
  if xdg_surface {
    xdg_surface.toplevel = handle;
  }

  let surface = state.surfaces.live_slot(surface_handle);
  if surface {
    surface.role = SurfaceRole.XdgToplevel;
  }

  log::debug("wayland", "created toplevel") {
    it.int("client", call.client_slot)
      .uint("object", new_id)
      .int("surface", surface_handle.slot);
  };
}

// Checks mapping independently of output visibility.
//
// **Parameters**
//
// - `state` — Owner of the role, surface and image pools.
// - `handle` — Toplevel to inspect.
//
// **Returns**
//
// `true` for a live role with committed content.
// `false` for a stale or unmapped role.
fn is_toplevel_mapped(state: State&, handle: ds::Handle) -> bool {
  let top = state.toplevels.live_slot(handle);
  guard top else { return false; }

  let shell = state.xdg_surfaces.live_slot(top.xdg_surface);
  guard shell else { return false; }

  let surface = state.surfaces.live_slot(shell.surface);
  guard surface else { return false; }

  return state.shm_images.is_live(surface.image);
}

// Discards role attributes and moves direct children to their next ancestor.
//
// **Parameters**
//
// - `state` — Owner of the role and surface pools.
// - `handle` — Live toplevel being unmapped or destroyed.
fn unmap_toplevel(state: State&, handle: ds::Handle) {
  let top = state.toplevels.live_slot(handle);
  guard top;

  let parent = top.parent;
  for &child in state.toplevels.items {
    if child.active && child.parent.same_handle(handle) {
      child.parent = parent;
    }
  }

  top.reset_toplevel_attributes();
  top.decoration.sent = false;

  let xdg_surface = state.xdg_surfaces.live_slot(top.xdg_surface);
  if xdg_surface {
    xdg_surface.reset_role_state();
  }
}

// Destroys an `xdg_toplevel`, resets its `xdg_surface` configure state, reparents direct child
// toplevels to its parent per xdg-shell spec, and removes its wire object entry.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `toplevel` and `xdg_surface` pools.
// - `call` — Request metadata targeting the `xdg_toplevel` to destroy.
fn destroy_toplevel<OnWindow>(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  let top = state.toplevels.live_slot(call.handle);
  guard top;
  if top.decoration.id != 0 {
    srv.post_error(
      tx,
      call.client_slot,
      top.decoration.id,
      decor::TOPLEVEL_DECORATION_V1_ERROR_ORPHANED,
      "destroy decoration first"
    );
    return;
  }

  let xdg_surface = state.xdg_surfaces.live_slot(top.xdg_surface);
  var rec = UnmapRecord {};
  if xdg_surface && xdg_surface.toplevel.same_handle(call.handle) {
    let surface_handle = xdg_surface.surface;

    srv.dismiss_popups(tx, state, call.handle);

    rec = srv.unlink_mapped_window(tx, state, surface_handle, true);
    state.unmap_toplevel(call.handle);
    state.clear_surface_content(surface_handle);

    xdg_surface.toplevel = ds::Handle {};
  }

  state.toplevels.release_slot(call.handle);
  srv.destroy_object(tx, call.client_slot, call.obj_id, true);
  srv.notify_unmapped(tx, state, rec, true, OnWindow);

  log::debug("wayland", "destroyed toplevel") {
    it.int("client", call.client_slot)
      .uint("object", call.obj_id);
  };
}

// Reports whether a live toplevel currently has the compositor-approved maximized state.
fn is_toplevel_maximized(state: State&, toplevel_handle: ds::Handle) -> bool {
  let top = state.toplevels.live_slot(toplevel_handle);
  return top != null && top.maximized;
}

// Reports whether a live toplevel currently has the compositor-approved fullscreen state.
fn is_toplevel_fullscreen(state: State&, toplevel_handle: ds::Handle) -> bool {
  let top = state.toplevels.live_slot(toplevel_handle);
  return top != null && top.fullscreen;
}

// Checks the compositor-approved maximized and fullscreen flags with one lookup.
//
// **Parameters**
//
// - `state` owns the toplevel pool.
// - `handle` identifies the requested toplevel.
//
// **Returns**
//
// True if either flag is set, false for a stale handle or a window with neither flag.
fn is_toplevel_maximized_or_fullscreen(state: State&, handle: ds::Handle) -> bool {
  let top = state.toplevels.live_slot(handle);
  return top != null && (top.maximized || top.fullscreen);
}

// Reports whether a live toplevel currently has an active interactive resize.
fn is_toplevel_resizing(state: State&, toplevel_handle: ds::Handle) -> bool {
  let top = state.toplevels.live_slot(toplevel_handle);
  return top != null && top.resize.active;
}

// Clears any active or deferred interactive resize state on `toplevel_handle` and cancels its resize drag.
fn cancel_toplevel_resize(state: State&, toplevel_handle: ds::Handle) {
  let top = state.toplevels.live_slot(toplevel_handle);
  guard top;

  let xdg_surface = state.xdg_surfaces.live_slot(top.xdg_surface);
  if xdg_surface && state.seat.drag.surface.same_handle(xdg_surface.surface) && state.seat.drag.edges != 0 {
    state.seat.drag = Drag {};
    state.seat.buttons.clear();
  }

  top.resize = Resize {};
}

// Sets the compositor-approved maximized state on a live toplevel (emitted on the next configure).
// Call `cancel_toplevel_resize` explicitly if your policy ends interactive resizes on maximize.
fn set_toplevel_maximized(state: State&, toplevel_handle: ds::Handle, maximized: bool) {
  let top = state.toplevels.live_slot(toplevel_handle);
  if top {
    top.maximized = maximized;
    top.state_dirty = true;
  }
}

// Sets the compositor-approved fullscreen state on a live toplevel (emitted on the next configure).
// Call `cancel_toplevel_resize` explicitly if your policy ends interactive resizes on fullscreen.
fn set_toplevel_fullscreen(state: State&, toplevel_handle: ds::Handle, fullscreen: bool) {
  let top = state.toplevels.live_slot(toplevel_handle);
  if top {
    top.fullscreen = fullscreen;
    top.state_dirty = true;
  }
}

// Emits `xdg_toplevel.configure` followed by `xdg_surface.configure`, or defers emission
// when the surface's unacked configure serial queue is full.
//
// **Parameters**
//
// - `srv` — Wire server owning the staging buffer.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning serial counter, `xdg_surface`, and `toplevel` pools.
// - `client_slot` — Owning client slot index.
// - `shell` owns the configure queue.
// - `top` is the live role attached to that surface.
fn emit_toplevel_configure(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  shell: XdgSurface&,
  top: XdgToplevel&,
) {
  let rect = if top.resize.active || top.resize.rect.width > 0 || top.resize.rect.height > 0 {
    top.resize.rect
  } else {
    geom::Rect { width: top.requested_size.width, height: top.requested_size.height }
  };

  let configure = XdgConfigure {
    rect: rect,
    decorated: top.decoration.id != 0 && top.decoration.server_side && !top.fullscreen,
    edges: top.resize.edges,
    resizing: top.resize.active,
    maximized: top.maximized,
    fullscreen: top.fullscreen,
    ..
  };

  let serial, ok = state.begin_configure(shell, configure);
  top.state_dirty = false;
  guard ok;

  var states: u8[..MAX_TOPLEVEL_STATE_BYTES] = [];
  if configure.resizing { wire::push_u32le(states, xdg::TOPLEVEL_STATE_RESIZING); }
  if configure.maximized { wire::push_u32le(states, xdg::TOPLEVEL_STATE_MAXIMIZED); }
  if configure.fullscreen { wire::push_u32le(states, xdg::TOPLEVEL_STATE_FULLSCREEN); }

  srv.configure_decoration(top.decoration, configure.decorated);
  xdg::send_toplevel_configure(srv.out_buf, top.object_id, configure.rect.width, configure.rect.height, states);
  srv.finish_configure(tx, client_slot, shell.object_id, serial);

  if !configure.resizing { top.resize = Resize {}; }
}

// Records a compositor-requested configure size on `toplevel_handle` and emits (or defers) a configure.
// Call `cancel_toplevel_resize` first if an active interactive resize should be aborted.
fn configure_toplevel_size(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  toplevel_handle: ds::Handle,
  width: i32,
  height: i32,
) -> bool {
  guard width >= 0 && height >= 0 else { return false; }

  let top = state.toplevels.live_slot(toplevel_handle);
  guard top && !srv.clients[top.client_slot].closing && !srv.clients[top.client_slot].peer_hup else {
    return false;
  }

  let xdg_handle = top.xdg_surface;
  let shell = state.xdg_surfaces.live_slot(xdg_handle);
  guard shell else { return false; }

  if !top.resize.active { top.resize = Resize {}; }

  top.requested_size = geom::Size { width: width, height: height };

  if shell.initial_commit_done {
    srv.emit_toplevel_configure(tx, state, top.client_slot, shell, top);
  }

  return true;
}
