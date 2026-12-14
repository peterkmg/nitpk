// Lifecycle, configure emission, constraints, and dispatch for xdg_toplevel.
namespace core;

// Double-buffered toplevel hints. A zero component leaves that dimension unconstrained.
struct SizeLimits {
  minimum: Size = Size {},
  maximum: Size = Size {},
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

  commit_slot(
    state.toplevels,
    state.free_toplevels,
    state.live_toplevels,
    XdgToplevel {
      active: true,
      gen: handle.gen,
      client_slot: call.client_slot,
      object_id: new_id,
      xdg_surface: call.handle,
      ..
    },
  );

  state.xdg_surfaces[call.handle.slot].toplevel = handle;
  if is_live(state.surfaces, surface_handle) {
    state.surfaces[surface_handle.slot].role = SurfaceRole.XdgToplevel;
  }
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
  guard is_live(state.toplevels, handle) else { return false; }
  let shell = state.toplevels[handle.slot].xdg_surface;
  guard is_live(state.xdg_surfaces, shell) else { return false; }
  let surface = state.xdg_surfaces[shell.slot].surface;
  return is_live(state.surfaces, surface) && is_live(state.shm_images, state.surfaces[surface.slot].image);
}

// Discards role attributes and moves direct children to their next ancestor.
//
// **Parameters**
//
// - `state` — Owner of the role and surface pools.
// - `handle` — Live toplevel being unmapped or destroyed.
fn unmap_toplevel(state: State&, handle: Handle) {
  let parent = state.toplevels[handle.slot].parent;
  for &child in state.toplevels {
    if child.active && same_handle(child.parent, handle) {
      child.parent = parent;
    }
  }

  let top .= state.toplevels[handle.slot];
  top.parent = Handle {};
  top.pending_limits = SizeLimits {};
  top.current_limits = SizeLimits {};
  top.requested_maximized = false;
  top.requested_fullscreen = false;
  reset_role_state(state.xdg_surfaces[top.xdg_surface.slot]);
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
  // if toplevel handle is stale, do nothing
  guard is_live(state.toplevels, call.handle);

  let xdg_handle = state.toplevels[call.handle.slot].xdg_surface;

  if is_live(state.xdg_surfaces, xdg_handle)
    && same_handle(state.xdg_surfaces[xdg_handle.slot].toplevel, call.handle)
  {
    unmap_toplevel(state, call.handle);
    clear_surface_content(state, state.xdg_surfaces[xdg_handle.slot].surface);
    state.xdg_surfaces[xdg_handle.slot].toplevel = Handle {};
  }

  release_slot(state.toplevels, state.free_toplevels, state.live_toplevels, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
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
  let configure = XdgConfigure {
    maximized: state.toplevels[toplevel_handle.slot].requested_maximized,
    fullscreen: state.toplevels[toplevel_handle.slot].requested_fullscreen,
    ..
  };
  let serial, ok = begin_configure(state, xdg_handle, configure);

  // if unacked serial queue is full, configure was marked deferred so return
  guard ok;

  var states: u8[..16] = [];
  if configure.maximized {
    append_toplevel_state(states, xdg::TOPLEVEL_STATE_MAXIMIZED);
  }

  if configure.fullscreen {
    append_toplevel_state(states, xdg::TOPLEVEL_STATE_FULLSCREEN);
  }

  let toplevel_id = state.toplevels[toplevel_handle.slot].object_id;
  xdg::send_toplevel_configure(srv.out_buf, toplevel_id, configure.rect.width, configure.rect.height, states);
  finish_configure(srv, tx, state, client_slot, xdg_handle, serial);
}

// Updates a toplevel's maximized or fullscreen flag and emits a configure once initial commit is done.
//
// **Parameters**
//
// - `srv` — Wire server owning the staging buffer.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning `toplevel` and `xdg_surface` pools.
// - `call` — Request metadata targeting the `xdg_toplevel`.
// - `flag` — Which state flag (`Maximized` or `Fullscreen`) to update.
// - `enabled` — Desired boolean state for `flag`.
fn set_toplevel_flag(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  flag: ToplevelFlag,
  enabled: bool,
) {
  // if toplevel handle is stale, do nothing
  guard is_live(state.toplevels, call.handle);

  match flag {
    Maximized => {
      state.toplevels[call.handle.slot].requested_maximized = enabled;
    },
    Fullscreen => {
      state.toplevels[call.handle.slot].requested_fullscreen = enabled;
    },
  }

  let xdg_handle = state.toplevels[call.handle.slot].xdg_surface;
  if is_live(state.xdg_surfaces, xdg_handle) && state.xdg_surfaces[xdg_handle.slot].initial_commit_done {
    emit_toplevel_configure(srv, tx, state, call.client_slot, xdg_handle, call.handle);
  }
}

// Stages a toplevel's minimum or maximum size hints (`0` means unconstrained), posting `invalid_size`
// if either dimension is negative.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `toplevel` pool.
// - `call` — Request metadata targeting the `xdg_toplevel`.
// - `bound` — Whether to update minimum or maximum size hints.
// - `size` — Requested width/height bound.
fn stage_size_limit(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  bound: SizeBound,
  size: Size,
) {
  // if toplevel handle is stale, do nothing
  guard is_live(state.toplevels, call.handle);

  // if size hint width or height is negative, post invalid_size error
  guard size.width >= 0 && size.height >= 0 else {
    post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_SIZE, "toplevel size bound cannot be negative");
    return;
  }

  let toplevel .= state.toplevels[call.handle.slot];
  match bound {
    Min => {
      toplevel.pending_limits.minimum = size;
    },
    Max => {
      toplevel.pending_limits.maximum = size;
    },
  }
}

// Validates an `xdg_toplevel.resize` edge bitmask and posts `invalid_resize_edge` on invalid bits.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `call` — Request metadata targeting the `xdg_toplevel`.
// - `edges` — Client-supplied `xdg_toplevel.resize_edge` enum value.
fn validate_resize_edge(srv: wire::Server&, tx: slice_pool<u8>&, call: Call, edges: u32) {
  match edges {
    xdg::TOPLEVEL_RESIZE_EDGE_NONE,
    xdg::TOPLEVEL_RESIZE_EDGE_TOP,
    xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM,
    xdg::TOPLEVEL_RESIZE_EDGE_LEFT,
    xdg::TOPLEVEL_RESIZE_EDGE_TOP_LEFT,
    xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM_LEFT,
    xdg::TOPLEVEL_RESIZE_EDGE_RIGHT,
    xdg::TOPLEVEL_RESIZE_EDGE_TOP_RIGHT,
    xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT => {},
    _ => post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_RESIZE_EDGE, "invalid resize edge"),
  }
}

// Sets or clears a toplevel's transient parent after verifying object type and ancestor acyclicity.
// Posts `invalid_parent` on unknown objects, non-toplevels, self-parenting, or ancestor cycles.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `toplevel` pool.
// - `call` — Request metadata targeting the child `xdg_toplevel`.
// - `parent_obj_id` — Wayland object ID of the parent `xdg_toplevel` (`0` clears parent).
fn set_toplevel_parent(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, parent_obj_id: u32) {
  // if toplevel handle is stale, do nothing
  guard is_live(state.toplevels, call.handle);

  if parent_obj_id == 0 {
    state.toplevels[call.handle.slot].parent = Handle {};
    return;
  }

  let parent_handle, parent_ok = resolve_object(srv, state, call.client_slot, parent_obj_id, ObjectKind.XdgToplevel);

  // if parent object id is unknown, wrong type, or defunct, post invalid_parent error
  guard parent_ok else {
    post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_PARENT, "invalid parent toplevel");
    return;
  }

  // walk the ancestor chain to reject self-parenting or cycles before mutating parent
  var cursor = parent_handle;
  while is_live(state.toplevels, cursor) {
    if same_handle(cursor, call.handle) {
      post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_PARENT, "parent cycle detected");
      return;
    }

    cursor = state.toplevels[cursor.slot].parent;
  }

  // an unmapped parent acts as null, even if it maps again later
  state.toplevels[call.handle.slot].parent = if is_toplevel_mapped(state, parent_handle) {
    parent_handle
  } else {
    Handle {}
  };
}

// Decodes and executes state-toggle and metadata requests on an `xdg_toplevel`.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_toplevel` object and entity handle.
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_toplevel_state(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::TOPLEVEL_REQ_SET_MAXIMIZED => {
      guard xdg::decode_toplevel_set_maximized(reader) else { return DispatchResult.BadArgs; }
      set_toplevel_flag(srv, tx, state, call, ToplevelFlag.Maximized, true);
    },
    xdg::TOPLEVEL_REQ_UNSET_MAXIMIZED => {
      guard xdg::decode_toplevel_unset_maximized(reader) else { return DispatchResult.BadArgs; }
      set_toplevel_flag(srv, tx, state, call, ToplevelFlag.Maximized, false);
    },
    xdg::TOPLEVEL_REQ_SET_FULLSCREEN => {
      let _, ok = xdg::decode_toplevel_set_fullscreen(reader);
      guard ok else { return DispatchResult.BadArgs; }
      set_toplevel_flag(srv, tx, state, call, ToplevelFlag.Fullscreen, true);
    },
    xdg::TOPLEVEL_REQ_UNSET_FULLSCREEN => {
      guard xdg::decode_toplevel_unset_fullscreen(reader) else { return DispatchResult.BadArgs; }
      set_toplevel_flag(srv, tx, state, call, ToplevelFlag.Fullscreen, false);
    },
    xdg::TOPLEVEL_REQ_SET_TITLE => {
      let _, ok = xdg::decode_toplevel_set_title(reader);
      guard ok else { return DispatchResult.BadArgs; }
    },
    xdg::TOPLEVEL_REQ_SET_APP_ID => {
      let _, ok = xdg::decode_toplevel_set_app_id(reader);
      guard ok else { return DispatchResult.BadArgs; }
    },
    xdg::TOPLEVEL_REQ_SHOW_WINDOW_MENU => {
      let _, ok = xdg::decode_toplevel_show_window_menu(reader);
      guard ok else { return DispatchResult.BadArgs; }
    },
    xdg::TOPLEVEL_REQ_MOVE => {
      let _, ok = xdg::decode_toplevel_move(reader);
      guard ok else { return DispatchResult.BadArgs; }
    },
    xdg::TOPLEVEL_REQ_SET_MINIMIZED => {
      guard xdg::decode_toplevel_set_minimized(reader) else { return DispatchResult.BadArgs; }
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Decodes and executes `xdg_toplevel` requests (lifecycle, size hints, parent, resize, states).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_toplevel` object and entity handle.
// - `reader` — Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_toplevel(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::TOPLEVEL_REQ_DESTROY => {
      guard xdg::decode_toplevel_destroy(reader) else { return DispatchResult.BadArgs; }
      destroy_toplevel(srv, tx, state, call);
    },
    xdg::TOPLEVEL_REQ_SET_MIN_SIZE => {
      let req, ok = xdg::decode_toplevel_set_min_size(reader);
      guard ok else { return DispatchResult.BadArgs; }
      stage_size_limit(srv, tx, state, call, SizeBound.Min, Size {
        width: req.width,
        height: req.height
      });
    },
    xdg::TOPLEVEL_REQ_SET_MAX_SIZE => {
      let req, ok = xdg::decode_toplevel_set_max_size(reader);
      guard ok else { return DispatchResult.BadArgs; }
      stage_size_limit(srv, tx, state, call, SizeBound.Max, Size {
        width: req.width,
        height: req.height
      });
    },
    xdg::TOPLEVEL_REQ_SET_PARENT => {
      let req, ok = xdg::decode_toplevel_set_parent(reader);
      guard ok else { return DispatchResult.BadArgs; }
      set_toplevel_parent(srv, tx, state, call, req.parent);
    },
    xdg::TOPLEVEL_REQ_RESIZE => {
      let req, ok = xdg::decode_toplevel_resize(reader);
      guard ok else { return DispatchResult.BadArgs; }
      validate_resize_edge(srv, tx, call, req.edges);
    },
    _ => { return dispatch_toplevel_state(srv, tx, state, call, reader); },
  }

  return DispatchResult.Ok;
}
