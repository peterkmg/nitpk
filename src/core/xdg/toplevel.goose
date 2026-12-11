// Lifecycle, configure emission, constraints, and dispatch for xdg_toplevel.
namespace core;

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
fn push_state_u32le(states: u8[..16]&, value: u32) {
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
  let surf_h, role_ok = check_xdg_role_slot(srv, tx, state, call, SurfaceRole.XdgToplevel);

  // if xdg_surface is stale, already has a role, or surface role conflicts, abort
  guard role_ok;

  let h = peek_next_handle(state.toplevels, state.free_toplevels);

  // if wire object binding fails, error was already posted so return without allocating
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    new_id,
    wire::Object.XdgToplevel { slot: h.slot, gen: h.gen },
    call.version,
  );

  commit_slot(
    state.toplevels,
    state.free_toplevels,
    state.live_toplevels,
    XdgToplevel {
      active: true,
      gen: h.gen,
      client_slot: call.client_slot,
      object_id: new_id,
      xdg_surface: call.handle,
      ..
    },
  );

  state.xdg_surfaces[call.handle.slot].toplevel = h;
  if has_slot(state.surfaces, surf_h) {
    state.surfaces[surf_h.slot].role = SurfaceRole.XdgToplevel;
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
  // if toplevel handle is stale, do nothing
  guard has_slot(state.toplevels, call.handle);

  let xdg_h = state.toplevels[call.handle.slot].xdg_surface;
  let grandparent = state.toplevels[call.handle.slot].parent;

  if has_slot(state.xdg_surfaces, xdg_h) && same_handle(state.xdg_surfaces[xdg_h.slot].toplevel, call.handle) {
    state.xdg_surfaces[xdg_h.slot].toplevel = Handle {};
    reset_xdg_configure_state(state.xdg_surfaces[xdg_h.slot]);
  }

  // reparent direct children to the destroyed toplevel's parent per xdg-shell spec
  for &child in state.toplevels {
    if child.active && same_handle(child.parent, call.handle) {
      child.parent = grandparent;
    }
  }

  release_handle_slot(state.toplevels, state.free_toplevels, state.live_toplevels, call.handle);
  wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
}

// Emits `xdg_toplevel.configure` followed by `xdg_surface.configure`, or defers emission
// when the surface's 64-entry unacked configure serial queue is full.
//
// **Parameters**
//
// - `srv` — Wire server owning the staging buffer.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning serial counter, `xdg_surface`, and `toplevel` pools.
// - `client_slot` — Owning client slot index.
// - `xdg_h` — Validated handle to the owning `xdg_surface`.
// - `top_h` — Validated handle to the attached `xdg_toplevel`.
fn emit_toplevel_configure(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  xdg_h: Handle,
  top_h: Handle,
) {
  let serial, ok = begin_configure(state, xdg_h);

  // if unacked serial queue is full, configure was marked deferred so return
  guard ok;

  var states: u8[..16] = [];
  if state.toplevels[top_h.slot].maximized {
    push_state_u32le(states, xdg::TOPLEVEL_STATE_MAXIMIZED);
  }

  if state.toplevels[top_h.slot].fullscreen {
    push_state_u32le(states, xdg::TOPLEVEL_STATE_FULLSCREEN);
  }

  let top_id = state.toplevels[top_h.slot].object_id;
  xdg::send_toplevel_configure(srv.out_buf, top_id, 0, 0, states);
  finish_configure(srv, tx, state, client_slot, xdg_h, serial);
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
  guard has_slot(state.toplevels, call.handle);

  match flag {
    Maximized => {
      state.toplevels[call.handle.slot].maximized = enabled;
    },
    Fullscreen => {
      state.toplevels[call.handle.slot].fullscreen = enabled;
    },
  }

  let xdg_h = state.toplevels[call.handle.slot].xdg_surface;
  if has_slot(state.xdg_surfaces, xdg_h) && state.xdg_surfaces[xdg_h.slot].initial_commit_done {
    emit_toplevel_configure(srv, tx, state, call.client_slot, xdg_h, call.handle);
  }
}

// Stores a toplevel's minimum or maximum size hints (`0` means unconstrained), posting `invalid_size`
// if either dimension is negative.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the `toplevel` pool.
// - `call` — Request metadata targeting the `xdg_toplevel`.
// - `bound` — Whether to update minimum or maximum size hints.
// - `size` — Requested bound `(width, height)` stored in `Rect.width` and `Rect.height`.
fn set_toplevel_size_bound(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  bound: SizeBound,
  size: Rect,
) {
  // if toplevel handle is stale, do nothing
  guard has_slot(state.toplevels, call.handle);

  // if size hint width or height is negative, post invalid_size error
  guard size.width >= 0 && size.height >= 0 else {
    post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_SIZE, "toplevel size bound cannot be negative");
    return;
  }

  let top .= state.toplevels[call.handle.slot];
  match bound {
    Min => {
      top.min_w = size.width;
      top.min_h = size.height;
    },
    Max => {
      top.max_w = size.width;
      top.max_h = size.height;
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
  guard has_slot(state.toplevels, call.handle);

  if parent_obj_id == 0 {
    state.toplevels[call.handle.slot].parent = Handle {};
    return;
  }

  let entry = wire::lookup_object(srv, call.client_slot, parent_obj_id);

  // if parent object id is unknown, post invalid_parent error
  guard entry else {
    post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_PARENT, "unknown parent toplevel");
    return;
  }

  var parent_h = Handle {};
  match entry.obj {
    XdgToplevel p => {
      parent_h = Handle {
        slot: p.slot,
        gen: p.gen
      };
    },
    _ => {
      post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_PARENT, "parent is not an xdg_toplevel");
      return;
    },
  }

  // walk the ancestor chain to reject self-parenting or cycles before mutating parent
  var cursor = parent_h;
  while has_slot(state.toplevels, cursor) {
    if same_handle(cursor, call.handle) {
      post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_PARENT, "parent cycle detected");
      return;
    }

    cursor = state.toplevels[cursor.slot].parent;
  }

  state.toplevels[call.handle.slot].parent = parent_h;
}

// Decodes and validates no-op metadata and interactive requests on an `xdg_toplevel`.
//
// **Parameters**
//
// - `srv` — Wire server used for error delivery.
// - `tx` — Shared transmit byte pool.
// - `call` — Request metadata targeting the `xdg_toplevel` object.
// - `r` — Payload reader positioned at the request arguments.
fn dispatch_toplevel_meta(srv: wire::Server&, tx: slice_pool<u8>&, call: Call, r: binary::Reader&) {
  match call.opcode {
    xdg::TOPLEVEL_REQ_SET_TITLE => {
      let _, ok = xdg::decode_toplevel_set_title(r);

      // if set_title payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }
    },
    xdg::TOPLEVEL_REQ_SET_APP_ID => {
      let _, ok = xdg::decode_toplevel_set_app_id(r);

      // if set_app_id payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }
    },
    xdg::TOPLEVEL_REQ_SHOW_WINDOW_MENU => {
      let _, ok = xdg::decode_toplevel_show_window_menu(r);

      // if show_window_menu payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }
    },
    xdg::TOPLEVEL_REQ_MOVE => {
      let _, ok = xdg::decode_toplevel_move(r);

      // if move payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }
    },
    xdg::TOPLEVEL_REQ_SET_MINIMIZED => {
      // if trailing payload bytes exist on set_minimized, post invalid_method error
      guard xdg::decode_toplevel_set_minimized(r) else {
        bad_args(srv, tx, call);
        return;
      }
    },
    _ => bad_opcode(srv, tx, call),
  }
}

// Decodes and executes state-toggle requests (`maximized`/`fullscreen`) on an `xdg_toplevel`.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_toplevel` object and entity handle.
// - `r` — Payload reader positioned at the request arguments.
fn dispatch_toplevel_state(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, r: binary::Reader&) {
  match call.opcode {
    xdg::TOPLEVEL_REQ_SET_MAXIMIZED => {
      // if trailing payload bytes exist on set_maximized, post invalid_method error
      guard xdg::decode_toplevel_set_maximized(r) else {
        bad_args(srv, tx, call);
        return;
      }

      set_toplevel_flag(srv, tx, state, call, ToplevelFlag.Maximized, true);
    },
    xdg::TOPLEVEL_REQ_UNSET_MAXIMIZED => {
      // if trailing payload bytes exist on unset_maximized, post invalid_method error
      guard xdg::decode_toplevel_unset_maximized(r) else {
        bad_args(srv, tx, call);
        return;
      }

      set_toplevel_flag(srv, tx, state, call, ToplevelFlag.Maximized, false);
    },
    xdg::TOPLEVEL_REQ_SET_FULLSCREEN => {
      let _, ok = xdg::decode_toplevel_set_fullscreen(r);
      // if set_fullscreen payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      set_toplevel_flag(srv, tx, state, call, ToplevelFlag.Fullscreen, true);
    },
    xdg::TOPLEVEL_REQ_UNSET_FULLSCREEN => {
      // if trailing payload bytes exist on unset_fullscreen, post invalid_method error
      guard xdg::decode_toplevel_unset_fullscreen(r) else {
        bad_args(srv, tx, call);
        return;
      }

      set_toplevel_flag(srv, tx, state, call, ToplevelFlag.Fullscreen, false);
    },
    _ => dispatch_toplevel_meta(srv, tx, call, r),
  }
}

// Decodes and executes `xdg_toplevel` requests (lifecycle, size hints, parent, resize, states).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting the `xdg_toplevel` object and entity handle.
// - `r` — Payload reader positioned at the request arguments.
fn dispatch_toplevel(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, r: binary::Reader&) {
  match call.opcode {
    xdg::TOPLEVEL_REQ_DESTROY => {
      // if trailing payload bytes exist on destroy, post invalid_method error
      guard xdg::decode_toplevel_destroy(r) else {
        bad_args(srv, tx, call);
        return;
      }

      destroy_toplevel(srv, tx, state, call);
    },
    xdg::TOPLEVEL_REQ_SET_MIN_SIZE => {
      let req, ok = xdg::decode_toplevel_set_min_size(r);

      // if set_min_size payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      set_toplevel_size_bound(srv, tx, state, call, SizeBound.Min, Rect {
        width: req.width,
        height: req.height,
        ..
      });
    },
    xdg::TOPLEVEL_REQ_SET_MAX_SIZE => {
      let req, ok = xdg::decode_toplevel_set_max_size(r);
      // if set_max_size payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      set_toplevel_size_bound(srv, tx, state, call, SizeBound.Max, Rect {
        width: req.width,
        height: req.height,
        ..
      });
    },
    xdg::TOPLEVEL_REQ_SET_PARENT => {
      let req, ok = xdg::decode_toplevel_set_parent(r);

      // if set_parent payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      set_toplevel_parent(srv, tx, state, call, req.parent);
    },
    xdg::TOPLEVEL_REQ_RESIZE => {
      let req, ok = xdg::decode_toplevel_resize(r);

      // if resize payload is malformed, post invalid_method error
      guard ok else {
        bad_args(srv, tx, call);
        return;
      }

      validate_resize_edge(srv, tx, call, req.edges);
    },
    _ => dispatch_toplevel_state(srv, tx, state, call, r),
  }
}
