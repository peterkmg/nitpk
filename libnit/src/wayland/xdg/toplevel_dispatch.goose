// State-toggle, constraint, parenting, and request dispatch handlers for xdg_toplevel.
namespace wayland;

// Preserve a complete UTF-8 prefix of the validated wire string.
fn store_metadata(dest: u8[..MAX_METADATA_BYTES]&, text: const u8[:]) {
  dest.clear();
  dest.append(wire::utf8_prefix_no_nul(text, MAX_METADATA_BYTES));
}

// Delivers a client maximize or fullscreen request to `OnWindow` and ensures one configure is emitted
// once initial commit is done, avoiding duplicate configures if `OnWindow` already configured this surface.
fn request_toplevel_flag<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  ev: WindowEvent,
) {
  let top = state.toplevels.live_slot(call.handle);
  guard top;

  let xdg_handle = top.xdg_surface;
  let pre_shell = state.xdg_surfaces.live_slot(xdg_handle);
  guard pre_shell;

  let before_seq = pre_shell.configure_seq;

  OnWindow(srv, tx, state, ev);

  let post_top = state.toplevels.live_slot(call.handle);
  let xdg_surface = state.xdg_surfaces.live_slot(xdg_handle);
  guard post_top && xdg_surface && xdg_surface.initial_commit_done;

  if post_top.state_dirty || xdg_surface.configure_seq == before_seq {
    srv.emit_toplevel_configure(tx, state, call.client_slot, xdg_surface, post_top);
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
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  bound: SizeBound,
  size: geom::Size,
) {
  let toplevel = state.toplevels.live_slot(call.handle);
  guard toplevel;

  guard size.width >= 0 && size.height >= 0 else {
    post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_SIZE, "toplevel size bound cannot be negative");
    return;
  }

  match bound {
    Min => { toplevel.pending_limits.minimum = size; },
    Max => { toplevel.pending_limits.maximum = size; },
  }
}

// Validates an `xdg_toplevel.resize` edge bitmask and posts `invalid_resize_edge` on invalid bits.
//
// **Parameters**
//
// - `srv` - Wire server used for error delivery.
// - `tx` - Shared transmit byte pool.
// - `call` - Request metadata targeting the `xdg_toplevel`.
// - `edges` - Client-supplied `xdg_toplevel.resize_edge` enum value.
//
// **Returns**
//
// `true` if `edges` is a valid resize edge enum value, `false` after posting `invalid_resize_edge`.
fn validate_resize_edge(srv: server::Server&, tx: slice_pool<u8>&, call: Call, edges: u32) -> bool {
  match edges {
    xdg::TOPLEVEL_RESIZE_EDGE_NONE,
    xdg::TOPLEVEL_RESIZE_EDGE_TOP,
    xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM,
    xdg::TOPLEVEL_RESIZE_EDGE_LEFT,
    xdg::TOPLEVEL_RESIZE_EDGE_TOP_LEFT,
    xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM_LEFT,
    xdg::TOPLEVEL_RESIZE_EDGE_RIGHT,
    xdg::TOPLEVEL_RESIZE_EDGE_TOP_RIGHT,
    xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT => { return true; },
    _ => {
      post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_RESIZE_EDGE, "invalid resize edge");
      return false;
    },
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
fn set_toplevel_parent(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, parent_obj_id: u32) {
  let top = state.toplevels.live_slot(call.handle);
  guard top;

  if parent_obj_id == 0 {
    top.parent = ds::Handle {};
    return;
  }

  let parent_handle, parent_ok = srv.resolve_object(state, call.client_slot, parent_obj_id, ObjectKind.XdgToplevel);
  guard parent_ok else {
    post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_PARENT, "invalid parent toplevel");
    return;
  }

  // walk the ancestor chain to reject self-parenting or cycles before mutating parent
  var cursor = parent_handle;
  loop {
    let ancestor = state.toplevels.live_slot(cursor);
    if !ancestor { break; }

    guard !cursor.same_handle(call.handle) else {
      post_error(srv, tx, call, xdg::TOPLEVEL_ERROR_INVALID_PARENT, "parent cycle detected");
      return;
    }

    cursor = ancestor.parent;
  }

  // an unmapped parent acts as null, even if it maps again later
  top.parent = if state.is_toplevel_mapped(parent_handle) { parent_handle } else { ds::Handle {} };
}

// Validates an optional `wl_output` argument on `xdg_toplevel.set_fullscreen`.
// Posts `wl_display.invalid_object` against `wl_display` for unknown or non-output IDs, and
// normalizes retired/unavailable output bindings to `0` (no live preferred output).
fn resolve_fullscreen_output(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: const State&,
  call: Call,
  id: u32,
) -> u32, bool {
  if id == 0 { return 0, true; }

  let entry = srv.lookup_object(call.client_slot, id);
  guard entry else {
    srv.post_error(
      tx,
      call.client_slot,
      wire::DISPLAY_ID,
      wl::DISPLAY_ERROR_INVALID_OBJECT,
      "unknown fullscreen output",
    );

    return 0, false;
  }

  match entry.obj {
    Output bound => {
      if state.output.width > 0 && bound.gen == state.output.name {
        return bound.gen, true;
      }

      return 0, true;
    },
    _ => {
      srv.post_error(
        tx,
        call.client_slot,
        wire::DISPLAY_ID,
        wl::DISPLAY_ERROR_INVALID_OBJECT,
        "invalid fullscreen output",
      );

      return 0, false;
    },
  }
}

// Validates seat/serial authority on `xdg_toplevel.show_window_menu` and delivers `WindowMenuRequest`.
fn request_window_menu<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: xdg::ToplevelShowWindowMenu,
) {
  guard srv.owns_input_serial(state, call.client_slot, req.seat, req.serial, call.handle);

  let top = state.toplevels.live_slot(call.handle);
  guard top;
  let shell = state.xdg_surfaces.live_slot(top.xdg_surface);
  guard shell;

  OnWindow(srv, tx, state, WindowEvent.WindowMenuRequest {
    toplevel: call.handle,
    surface: shell.surface,
    x: req.x,
    y: req.y,
  });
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
fn dispatch_toplevel_state<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::TOPLEVEL_REQ_SET_MAXIMIZED => {
      guard xdg::decode_toplevel_set_maximized(reader) else { return DispatchResult.BadArgs; }
      let ev = WindowEvent.MaximizeRequest { toplevel: call.handle, want: true };
      srv.request_toplevel_flag(tx, state, call, ev, OnWindow);
    },
    xdg::TOPLEVEL_REQ_UNSET_MAXIMIZED => {
      guard xdg::decode_toplevel_unset_maximized(reader) else { return DispatchResult.BadArgs; }
      let ev = WindowEvent.MaximizeRequest { toplevel: call.handle, want: false };
      srv.request_toplevel_flag(tx, state, call, ev, OnWindow);
    },
    xdg::TOPLEVEL_REQ_SET_FULLSCREEN => {
      let req, ok = xdg::decode_toplevel_set_fullscreen(reader);
      guard ok else { return DispatchResult.BadArgs; }
      let output, out_ok = srv.resolve_fullscreen_output(tx, state, call, req.output);
      guard out_ok else { return DispatchResult.Ok; }
      let ev = WindowEvent.FullscreenRequest { toplevel: call.handle, want: true, output: output };
      srv.request_toplevel_flag(tx, state, call, ev, OnWindow);
    },
    xdg::TOPLEVEL_REQ_UNSET_FULLSCREEN => {
      guard xdg::decode_toplevel_unset_fullscreen(reader) else { return DispatchResult.BadArgs; }
      let ev = WindowEvent.FullscreenRequest { toplevel: call.handle, want: false, output: 0 };
      srv.request_toplevel_flag(tx, state, call, ev, OnWindow);
    },
    xdg::TOPLEVEL_REQ_SET_TITLE => {
      let req, ok = xdg::decode_toplevel_set_title(reader);
      guard ok else { return DispatchResult.BadArgs; }
      let top = state.toplevels.live_slot(call.handle);
      if top {
        store_metadata(top.title, req.title);
        OnWindow(srv, tx, state, WindowEvent.TitleChanged { toplevel: call.handle });
      }
    },
    xdg::TOPLEVEL_REQ_SET_APP_ID => {
      let req, ok = xdg::decode_toplevel_set_app_id(reader);
      guard ok else { return DispatchResult.BadArgs; }
      let top = state.toplevels.live_slot(call.handle);
      if top {
        store_metadata(top.app_id, req.app_id);
        OnWindow(srv, tx, state, WindowEvent.AppIdChanged { toplevel: call.handle });
      }
    },
    xdg::TOPLEVEL_REQ_SHOW_WINDOW_MENU => {
      let req, ok = xdg::decode_toplevel_show_window_menu(reader);
      guard ok else { return DispatchResult.BadArgs; }
      srv.request_window_menu(tx, state, call, req, OnWindow);
    },
    xdg::TOPLEVEL_REQ_MOVE => {
      let req, ok = xdg::decode_toplevel_move(reader);
      guard ok else { return DispatchResult.BadArgs; }
      srv.request_drag(tx, state, call, xdg::ToplevelResize { seat: req.seat, serial: req.serial, edges: 0 }, OnWindow);
    },
    xdg::TOPLEVEL_REQ_SET_MINIMIZED => {
      guard xdg::decode_toplevel_set_minimized(reader) else { return DispatchResult.BadArgs; }
      OnWindow(srv, tx, state, WindowEvent.MinimizeRequest { toplevel: call.handle });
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
fn dispatch_toplevel<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    xdg::TOPLEVEL_REQ_DESTROY => {
      guard xdg::decode_toplevel_destroy(reader) else { return DispatchResult.BadArgs; }
      srv.destroy_toplevel(tx, state, call, OnWindow);
    },
    xdg::TOPLEVEL_REQ_SET_MIN_SIZE => {
      let req, ok = xdg::decode_toplevel_set_min_size(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.stage_size_limit(tx, state, call, SizeBound.Min, geom::Size { width: req.width, height: req.height });
    },
    xdg::TOPLEVEL_REQ_SET_MAX_SIZE => {
      let req, ok = xdg::decode_toplevel_set_max_size(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.stage_size_limit(tx, state, call, SizeBound.Max, geom::Size { width: req.width, height: req.height });
    },
    xdg::TOPLEVEL_REQ_SET_PARENT => {
      let req, ok = xdg::decode_toplevel_set_parent(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.set_toplevel_parent(tx, state, call, req.parent);
    },
    xdg::TOPLEVEL_REQ_RESIZE => {
      let req, ok = xdg::decode_toplevel_resize(reader);
      guard ok else { return DispatchResult.BadArgs; }

      if srv.validate_resize_edge(tx, call, req.edges) && req.edges != 0 {
        srv.request_drag(tx, state, call, req, OnWindow);
      }
    },
    _ => { return srv.dispatch_toplevel_state(tx, state, call, reader, OnWindow); },
  }

  return DispatchResult.Ok;
}
