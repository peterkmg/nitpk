// One nested output. Its global name outlives every resource bound to that generation.
namespace core;

const FIRST_OUTPUT: u32 = 6;

// Zero width marks a removed generation. Keep its identity to reject late reports.
struct OutputState {
  name: u32 = 0,
  width: i32 = 0,
  height: i32 = 0,
}

// Sends a complete logical output description. Physical size and refresh are unknown.
fn describe_output(srv: wire::Server&, output: const OutputState&, id: u32, version: u32) {
  wl::send_output_geometry(srv.out_buf, id, 0, 0, 0, 0, 0, "Wayland", "Nested", 0);
  wl::send_output_mode(srv.out_buf, id, wl::OUTPUT_MODE_CURRENT, output.width, output.height, 0);

  if version >= wl::OUTPUT_EVT_SCALE_SINCE { wl::send_output_scale(srv.out_buf, id, 1); }
  if version >= wl::OUTPUT_EVT_DONE_SINCE { wl::send_output_done(srv.out_buf, id); }
}

// Binds the active generation, replaying membership only to the new resource.
fn bind_output(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: wl::RegistryBind) {
  let output .= state.output;
  guard output.width > 0 && req.name == output.name else {
    bind_tombstoned_global(srv, tx, state, call, req);
    return;
  }

  let id = req.id;
  let version = req.version;
  guard validate_global_bind(srv, tx, call, req, wl::OUTPUT_INTERFACE, wl::OUTPUT_VERSION);
  let obj = wire::Object.Output {
    gen: output.name
  };
  guard wire::bind_object(srv, tx, call.client_slot, id, obj, version);

  describe_output(srv, output, id, version);
  var next = state.desktop.bottom;
  while is_set(next) {
    let member = live_slot(state.surfaces, next);
    guard member else { break; }
    next = member.window.above;
    if member.window.member && member.client_slot == call.client_slot {
      wl::send_surface_enter(srv.out_buf, member.object_id, id);
    }
  }
  wire::queue_events(srv, tx, call.client_slot);
}

// Delivers one crossing to each live binding belonging to the surface owner.
fn send_crossing(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, handle: Handle, entered: bool) {
  let surface = live_slot(state.surfaces, handle);
  guard surface;

  let slot = surface.client_slot;
  for id in srv.clients[slot].owned_ids {
    let entry = wire::lookup_object(srv, slot, id);
    guard entry else { continue; }

    match entry.obj {
      Output bound => {
        if bound.gen != state.output.name { continue; }
        if entered {
          wl::send_surface_enter(srv.out_buf, surface.object_id, id);
        } else {
          wl::send_surface_leave(srv.out_buf, surface.object_id, id);
        }
      },
      _ => {},
    }
  }

  wire::queue_events(srv, tx, slot);
}

// Report each mapped surface independently, including obscured windows.
fn update_membership(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, handle: Handle, win: Window&) {
  let extent = geom::rect(0, 0, state.output.width, state.output.height);
  let member = geom::intersect(win.visual, extent).width > 0;
  if member == win.member { return; }
  win.member = member;
  send_crossing(srv, tx, state, handle, member);
}

fn refresh_membership(srv: wire::Server&, tx: slice_pool<u8>&, state: State&) {
  var next = state.desktop.bottom;
  while is_set(next) {
    let surface = live_slot(state.surfaces, next);
    guard surface else { break; }
    update_membership(srv, tx, state, next, surface.window);
    next = surface.window.above;
  }
}

enum OutputChange {
  Added,
  Resized,
}

// Publishes registry additions and resizes, skipping inert resources from prior generations.
fn broadcast_output(srv: wire::Server&, tx: slice_pool<u8>&, output: const OutputState&, change: OutputChange) {
  for &client, i in srv.clients {
    if !client.active || client.closing { continue; }

    let slot = i as i32;
    for id in client.owned_ids {
      let entry = wire::lookup_object(srv, slot, id);
      guard entry else { continue; }

      match entry.obj {
        Registry _ => {
          if change == OutputChange.Added {
            wl::send_registry_global(srv.out_buf, id, output.name, wl::OUTPUT_INTERFACE, wl::OUTPUT_VERSION);
          }
        },
        Output bound => {
          if change == OutputChange.Resized && bound.gen == output.name {
            describe_output(srv, output, id, entry.version);
          }
        },
        _ => {},
      }
    }

    wire::queue_events(srv, tx, slot);
  }
}

// Applies one ordered report. A zero pair retires only the named generation.
//
// **Parameters**
//
// - `srv` - Clients and bound resources.
// - `tx` - Client event storage.
// - `state` - Protocol owner.
// - `name` - Monotonic global name assigned to this output lifetime.
// - `width` - Configured pixel width.
// - `height` - Configured pixel height.
fn report_output(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, name: u32, width: u32, height: u32) {
  let output .= state.output;
  if name < FIRST_OUTPUT || name < output.name { return; }

  if width == 0 && height == 0 {
    if output.name != name || output.width == 0 { return; }
    output.width = 0;
    refresh_membership(srv, tx, state);
    broadcast_global_remove(srv, tx, state, output.name, GlobalKind.Output, wl::OUTPUT_VERSION);
    state.output = OutputState {
      name: name
    };
    return;
  }

  guard width > 0 && width <= 0x7FFFFFFF && height > 0 && height <= 0x7FFFFFFF;
  let added = name > output.name;
  if added {
    if output.width > 0 { return; }
    output.name = name;
  } else if output.width == 0 || (width as i32 == output.width && height as i32 == output.height) {
    return;
  }

  output.width = width as i32;
  output.height = height as i32;
  broadcast_output(srv, tx, output, if added { OutputChange.Added } else { OutputChange.Resized });
  refresh_membership(srv, tx, state);
}
