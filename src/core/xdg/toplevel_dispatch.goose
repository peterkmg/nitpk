// State-toggle, constraint, parenting, and request dispatch handlers for xdg_toplevel.
namespace core;

// Preserve a complete UTF-8 prefix of the validated wire string.
fn store_metadata(dest: u8[..256]&, text: const u8[:]) {
  var end = min(text.len, 256);
  while end > 0 && end < text.len && (text[end] & 0xC0) == 0x80 { end -= 1; }
  dest.clear();
  dest.append(text[..end]);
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
  let top = live_slot(state.toplevels, call.handle);
  guard top;

  match flag {
    Maximized => {
      top.requested_maximized = enabled;
    },
    Fullscreen => {
      top.requested_fullscreen = enabled;
    },
  }

  let xdg_handle = top.xdg_surface;
  let xdg_surface = live_slot(state.xdg_surfaces, xdg_handle);
  if xdg_surface && xdg_surface.initial_commit_done {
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
  size: geom::Size,
) {
  let toplevel = live_slot(state.toplevels, call.handle);
  guard toplevel;

  guard size.width >= 0 && size.height >= 0 else {
    post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_SIZE, "toplevel size bound cannot be negative");
    return;
  }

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
  let initial = live_slot(state.toplevels, call.handle);
  guard initial;

  if parent_obj_id == 0 {
    initial.parent = Handle {};
    return;
  }

  let parent_handle, parent_ok = resolve_object(srv, state, call.client_slot, parent_obj_id, ObjectKind.XdgToplevel);
  guard parent_ok else {
    post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_PARENT, "invalid parent toplevel");
    return;
  }

  // walk the ancestor chain to reject self-parenting or cycles before mutating parent
  var cursor = parent_handle;
  loop {
    let ancestor = live_slot(state.toplevels, cursor);
    if !ancestor { break; }

    guard !same_handle(cursor, call.handle) else {
      post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_PARENT, "parent cycle detected");
      return;
    }

    cursor = ancestor.parent;
  }

  // an unmapped parent acts as null, even if it maps again later
  let mapped = is_toplevel_mapped(state, parent_handle);
  let top = live_slot(state.toplevels, call.handle);
  guard top;

  top.parent = if mapped { parent_handle } else { Handle {} };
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
      let req, ok = xdg::decode_toplevel_set_title(reader);
      guard ok else { return DispatchResult.BadArgs; }
      let top = live_slot(state.toplevels, call.handle);
      if top { store_metadata(top.title, req.title); }
    },
    xdg::TOPLEVEL_REQ_SET_APP_ID => {
      let req, ok = xdg::decode_toplevel_set_app_id(reader);
      guard ok else { return DispatchResult.BadArgs; }
      let top = live_slot(state.toplevels, call.handle);
      if top { store_metadata(top.app_id, req.app_id); }
    },
    xdg::TOPLEVEL_REQ_SHOW_WINDOW_MENU => {
      let _, ok = xdg::decode_toplevel_show_window_menu(reader);
      guard ok else { return DispatchResult.BadArgs; }
    },
    xdg::TOPLEVEL_REQ_MOVE => {
      let req, ok = xdg::decode_toplevel_move(reader);
      guard ok else { return DispatchResult.BadArgs; }
      start_drag(srv, tx, state, call, xdg::ToplevelResize {
        seat: req.seat,
        serial: req.serial,
        edges: 0
      });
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

      stage_size_limit(srv, tx, state, call, SizeBound.Min, geom::Size {
        width: req.width,
        height: req.height
      });
    },

    xdg::TOPLEVEL_REQ_SET_MAX_SIZE => {
      let req, ok = xdg::decode_toplevel_set_max_size(reader);
      guard ok else { return DispatchResult.BadArgs; }

      stage_size_limit(srv, tx, state, call, SizeBound.Max, geom::Size {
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
      if req.edges != 0 && !srv.clients[call.client_slot].closing {
        start_drag(srv, tx, state, call, req);
      }
    },

    _ => { return dispatch_toplevel_state(srv, tx, state, call, reader); },
  }

  return DispatchResult.Ok;
}
