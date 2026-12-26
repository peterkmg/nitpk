// Decoration objects borrow the lifetime and generation of their xdg_toplevel.
namespace wayland;

struct Decoration {
  id: u32 = 0,
  server_side: bool = true,
  awaiting_initial: bool = false,
  sent: bool = false,
  sent_mode: bool = false,
}

// Include the mode in the same configure batch as the size it accompanies.
fn configure_decoration(srv: server::Server&, decoration: Decoration&, server_side: bool) {
  guard decoration.id != 0 && (!decoration.sent || decoration.sent_mode != server_side);

  let mode = if server_side {
    decor::TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE
  } else {
    decor::TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE
  };

  decor::send_toplevel_decoration_v1_configure(srv.out_buf, decoration.id, mode);
  decoration.sent = true;
  decoration.sent_mode = server_side;
  decoration.awaiting_initial = false;
}

fn create_decoration(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: decor::DecorationManagerV1GetToplevelDecoration,
) {
  let handle, ok = srv.resolve_object(state, call.client_slot, req.toplevel, ObjectKind.XdgToplevel);
  let top = state.toplevels.live_slot(handle);
  guard ok && top else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown xdg_toplevel");
    return;
  }

  let shell = state.xdg_surfaces.live_slot(top.xdg_surface);
  guard shell;
  let surface = state.surfaces.live_slot(shell.surface);
  guard surface;

  if top.decoration.id != 0 {
    srv.post_error(
      tx,
      call.client_slot,
      top.decoration.id,
      decor::TOPLEVEL_DECORATION_V1_ERROR_ALREADY_CONSTRUCTED,
      "duplicate decoration"
    );
    return;
  }

  let obj = server::Object.Decoration { slot: handle.slot, gen: handle.gen };
  guard srv.bind_object(tx, call.client_slot, req.id, obj, call.version);

  if call.version == 1 && (surface.image.is_set() || surface.attachment.kind == AttachmentKind.Replace) {
    srv.post_error(
      tx,
      call.client_slot,
      req.id,
      decor::TOPLEVEL_DECORATION_V1_ERROR_UNCONFIGURED_BUFFER,
      "buffer precedes decoration"
    );
    return;
  }

  top.decoration = Decoration { id: req.id, awaiting_initial: call.version == 1, .. };
  if shell.initial_commit_done {
    srv.emit_toplevel_configure(tx, state, call.client_slot, shell, top);
  }
}

fn dispatch_decoration_manager(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    decor::DECORATION_MANAGER_V1_REQ_DESTROY => {
      guard decor::decode_decoration_manager_v1_destroy(reader) else { return DispatchResult.BadArgs; }
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    decor::DECORATION_MANAGER_V1_REQ_GET_TOPLEVEL_DECORATION => {
      let req, ok = decor::decode_decoration_manager_v1_get_toplevel_decoration(reader);
      guard ok else { return DispatchResult.BadArgs; }
      srv.create_decoration(tx, state, call, req);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

fn dispatch_decoration(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  let top = state.toplevels.live_slot(call.handle);
  guard top else { return DispatchResult.BadOpcode; }
  let shell = state.xdg_surfaces.live_slot(top.xdg_surface);
  guard shell else { return DispatchResult.BadOpcode; }

  match call.opcode {
    decor::TOPLEVEL_DECORATION_V1_REQ_DESTROY => {
      guard decor::decode_toplevel_decoration_v1_destroy(reader) else { return DispatchResult.BadArgs; }

      // a v2 replacement before the next commit retains the currently displayed mode
      top.decoration = Decoration {};
      shell.acked_configure.decorated = shell.current_configure.decorated;
      for &event in shell.pending_configures { event.decorated = shell.current_configure.decorated; }
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
      return DispatchResult.Ok;
    },
    decor::TOPLEVEL_DECORATION_V1_REQ_SET_MODE => {
      let req, ok = decor::decode_toplevel_decoration_v1_set_mode(reader);
      guard ok else { return DispatchResult.BadArgs; }

      match req.mode {
        decor::TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE => { top.decoration.server_side = false; },
        decor::TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE => { top.decoration.server_side = true; },
        _ => {
          post_error(srv, tx, call, decor::TOPLEVEL_DECORATION_V1_ERROR_INVALID_MODE, "invalid decoration mode");
          return DispatchResult.Ok;
        },
      }
    },
    decor::TOPLEVEL_DECORATION_V1_REQ_UNSET_MODE => {
      guard decor::decode_toplevel_decoration_v1_unset_mode(reader) else { return DispatchResult.BadArgs; }
      top.decoration.server_side = true;
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  if shell.initial_commit_done {
    srv.emit_toplevel_configure(tx, state, call.client_slot, shell, top);
  }

  return DispatchResult.Ok;
}
