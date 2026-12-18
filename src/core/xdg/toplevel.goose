// Types, lifecycle, mapping, and configure emission for xdg_toplevel.
namespace core;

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

// Selects which boolean toplevel state flag is toggled by a client request.
enum ToplevelFlag {
  Maximized,
  Fullscreen,
}

// Appends a little-endian `u32` state enum into a stack-allocated `xdg_toplevel` states buffer.
//
// **Parameters**
//
// - `states` — Fixed-capacity byte array passed to `xdg::send_toplevel_configure`.
// - `value` — `xdg_toplevel.state` enum constant to serialize.
fn append_toplevel_state(states: u8[..16]&, value: u32) {
  states.push(value as! u8);
  states.push((value >> 8) as! u8);
  states.push((value >> 16) as! u8);
  states.push((value >> 24) as! u8);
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
fn create_toplevel(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_id: u32) {
  let surface_handle, role_ok = validate_new_role(srv, tx, state, call, SurfaceRole.XdgToplevel);

  // if xdg_surface is stale, already has a role, or surface role conflicts, abort
  guard role_ok;

  let handle = next_handle(state.toplevels, state.free_toplevels);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    new_id,
    wire::Object.XdgToplevel { slot: handle.slot, gen: handle.gen },
    call.version,
  );

  if state.free_toplevels.len > 0 {
    let _ = state.free_toplevels.pop();
  } else {
    state.toplevels.push(XdgToplevel {});
  }
  state.live_toplevels += 1;
  let top .= state.toplevels[handle.slot];
  top.active = true;
  top.gen = handle.gen;
  top.client_slot = call.client_slot;
  top.object_id = new_id;
  top.xdg_surface = call.handle;
  top.title.clear();
  top.app_id.clear();
  top.parent = Handle {};
  top.pending_limits = SizeLimits {};
  top.current_limits = SizeLimits {};
  top.requested_maximized = false;
  top.requested_fullscreen = false;
  top.resize = Resize {};
  top.last_popup = Handle {};

  let xdg_surface = live_slot(state.xdg_surfaces, call.handle);
  if xdg_surface {
    xdg_surface.toplevel = handle;
  }

  let surface = live_slot(state.surfaces, surface_handle);
  if surface {
    surface.role = SurfaceRole.XdgToplevel;
  }

  log::debug("core", "created toplevel") {
    it.int("client", call.client_slot).uint("object", new_id).int("surface", surface_handle.slot);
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
fn is_toplevel_mapped(state: State&, handle: Handle) -> bool {
  let top = live_slot(state.toplevels, handle);
  guard top else { return false; }

  let shell = live_slot(state.xdg_surfaces, top.xdg_surface);
  guard shell else { return false; }

  let surface = live_slot(state.surfaces, shell.surface);
  guard surface else { return false; }

  return is_live(state.shm_images, surface.image);
}

// Discards role attributes and moves direct children to their next ancestor.
//
// **Parameters**
//
// - `state` — Owner of the role and surface pools.
// - `handle` — Live toplevel being unmapped or destroyed.
fn unmap_toplevel(state: State&, handle: Handle) {
  let initial = live_slot(state.toplevels, handle);
  guard initial;

  let parent = initial.parent;
  for &child in state.toplevels {
    if child.active && same_handle(child.parent, handle) {
      child.parent = parent;
    }
  }

  let top = live_slot(state.toplevels, handle);
  guard top;

  top.title.clear();
  top.app_id.clear();
  top.parent = Handle {};
  top.pending_limits = SizeLimits {};
  top.current_limits = SizeLimits {};
  top.requested_maximized = false;
  top.requested_fullscreen = false;
  top.resize = Resize {};
  top.last_popup = Handle {};

  let xdg_surface = live_slot(state.xdg_surfaces, top.xdg_surface);
  if xdg_surface {
    reset_role_state(xdg_surface);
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
fn destroy_toplevel(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  let top = live_slot(state.toplevels, call.handle);
  guard top;

  let xdg_handle = top.xdg_surface;
  let xdg_surface = live_slot(state.xdg_surfaces, xdg_handle);
  if xdg_surface && same_handle(xdg_surface.toplevel, call.handle) {
    let surface_handle = xdg_surface.surface;
    dismiss_popups(srv, tx, state, call.handle);
    forget_window(srv, tx, state, surface_handle, true);
    unmap_toplevel(state, call.handle);
    clear_surface_content(state, surface_handle);

    let cleared = live_slot(state.xdg_surfaces, xdg_handle);
    if cleared {
      cleared.toplevel = Handle {};
    }
  }

  release_slot(state.toplevels, state.free_toplevels, state.live_toplevels, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);

  log::debug("core", "destroyed toplevel") {
    it.int("client", call.client_slot).uint("object", call.obj_id);
  };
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
// - `xdg_handle` — Validated handle to the owning `xdg_surface`.
// - `toplevel_handle` — Validated handle to the attached `xdg_toplevel`.
fn emit_toplevel_configure(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  xdg_handle: Handle,
  toplevel_handle: Handle,
) {
  let top = live_slot(state.toplevels, toplevel_handle);
  guard top;

  let toplevel_id = top.object_id;
  let configure = XdgConfigure {
    rect: top.resize.rect,
    edges: top.resize.edges,
    resizing: top.resize.active,
    maximized: top.requested_maximized,
    fullscreen: top.requested_fullscreen,
    ..
  };
  let serial, ok = begin_configure(state, xdg_handle, configure);

  // if unacked serial queue is full, configure was marked deferred so return
  guard ok;

  var states: u8[..16] = [];
  if configure.resizing { append_toplevel_state(states, xdg::TOPLEVEL_STATE_RESIZING); }
  if configure.maximized {
    append_toplevel_state(states, xdg::TOPLEVEL_STATE_MAXIMIZED);
  }

  if configure.fullscreen {
    append_toplevel_state(states, xdg::TOPLEVEL_STATE_FULLSCREEN);
  }

  xdg::send_toplevel_configure(srv.out_buf, toplevel_id, configure.rect.width, configure.rect.height, states);
  finish_configure(srv, tx, state, client_slot, xdg_handle, serial);
  if !configure.resizing { top.resize = Resize {}; }
}
