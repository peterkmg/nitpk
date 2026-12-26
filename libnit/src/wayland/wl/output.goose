// One nested output. Its global name outlives every resource bound to that generation.
namespace wayland;

const FIRST_OUTPUT: u32 = 32;
const MAX_OUTPUT_DIM: u32 = 0x7FFFFFFF;
const MAX_OUTPUT_META: i64 = 32;

// Zero width marks a removed generation. Keep its identity to reject late reports.
struct OutputState {
  scale120: u32 = 120,
  name: u32 = 0,
  width: i32 = 0,
  height: i32 = 0,
  make: u8[..MAX_OUTPUT_META] = [],
  model: u8[..MAX_OUTPUT_META] = [],
}

// Converts a physical coordinate or 24.8 pointer position to the output's logical grid.
//
// **Parameters**
//
// - `output` owns the current scale.
// - `value` is measured in physical units.
//
// **Returns**
//
// A logical coordinate rounded toward negative infinity.
fn to_logical(output: const OutputState&, value: i32) -> i32 {
  if output.scale120 == 120 { return value; }

  let numerator = (value as i64) * 120;
  let divisor = output.scale120 as i64;
  return geom::clamp_i32((numerator - (if value < 0 { divisor - 1 } else { 0 })) / divisor);
}

// Returns the logical desktop extent, including a partial pixel at the far edge.
//
// **Parameters**
//
// - `output` supplies the mode dimensions and scale.
//
// **Returns**
//
// The logical dimensions available for placement and membership.
fn logical_extent(output: const OutputState&) -> geom::Size {
  return geom::Size { width: -output.to_logical(-output.width), height: -output.to_logical(-output.height) };
}

fn integer_scale(output: const OutputState&) -> i32 {
  return ((output.scale120 + 119) / 120) as i32;
}

enum OutputChange {
  Added,
  Resized,
}

// Configures the advertised `wl_output.geometry` make and model strings (defaults to `"Wayland"` / `"Nested"`).
fn set_output_metadata(state: State&, make: const u8[:], model: const u8[:]) {
  state.output.make.clear();
  state.output.make.append(wire::utf8_prefix_no_nul(make, MAX_OUTPUT_META));
  state.output.model.clear();
  state.output.model.append(wire::utf8_prefix_no_nul(model, MAX_OUTPUT_META));
}

// Sends a complete logical output description. Physical size and refresh are unknown.
fn describe_output(srv: server::Server&, output: const OutputState&, id: u32, version: u32, initial: bool) {
  let make = if output.make.len > 0 { output.make[..] } else { "Wayland" };
  let model = if output.model.len > 0 { output.model[..] } else { "Nested" };

  wl::send_output_geometry(srv.out_buf, id, 0, 0, 0, 0, 0, make, model, wl::OUTPUT_TRANSFORM_NORMAL as i32);
  wl::send_output_mode(srv.out_buf, id, wl::OUTPUT_MODE_CURRENT, output.width, output.height, 0);

  if version >= wl::OUTPUT_EVT_SCALE_SINCE { wl::send_output_scale(srv.out_buf, id, output.integer_scale()); }

  // name is immutable and must be sent exactly once per binding
  if initial && version >= wl::OUTPUT_EVT_NAME_SINCE {
    var name: u8[..16] = [];
    name.append("WL-");
    format(name, output.name - FIRST_OUTPUT + 1);

    var description: u8[..MAX_OUTPUT_META * 2 + 1] = [];
    description.append(make);
    description.push(' ');
    description.append(model);

    wl::send_output_name(srv.out_buf, id, name);
    wl::send_output_description(srv.out_buf, id, description);
  }

  if version >= wl::OUTPUT_EVT_DONE_SINCE { wl::send_output_done(srv.out_buf, id); }
}

// Binds the active generation, replaying membership only to the new resource.
fn bind_output(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: wl::RegistryBind) {
  let output .= state.output;
  guard output.width > 0 && req.name == output.name else {
    srv.bind_tombstoned_global(tx, state, call, req);
    return;
  }

  let id = req.id;
  let version = req.version;
  guard srv.validate_global_bind(tx, call, req, wl::OUTPUT_INTERFACE, wl::OUTPUT_VERSION);

  let obj = server::Object.Output { gen: output.name };
  guard srv.bind_object(tx, call.client_slot, id, obj, version);

  srv.describe_output(output, id, version, true);
  var next = state.desktop.stack.first;
  while next.is_set() {
    let handle = next;
    let member = state.surfaces.live_slot(handle);
    guard member else { break; }

    next = member.window.link.next;

    srv.replay_tree_enter(state, call.client_slot, id, handle, 0);
  }

  srv.queue_events(tx, call.client_slot);
}

// Preferences belong to the surface, even if its owner never binds wl_output.
fn send_preferences(srv: server::Server&, output: const OutputState&, slot: i32, id: u32) {
  let resource = srv.lookup_object(slot, id);
  guard resource;
  guard resource.version >= wl::SURFACE_EVT_PREFERRED_BUFFER_SCALE_SINCE;

  wl::send_surface_preferred_buffer_scale(srv.out_buf, id, output.integer_scale());
  wl::send_surface_preferred_buffer_transform(srv.out_buf, id, wl::OUTPUT_TRANSFORM_NORMAL);
}

// Delivers one crossing to each live binding belonging to the surface owner.
fn send_crossing(srv: server::Server&, tx: slice_pool<u8>&, state: State&, handle: ds::Handle, entered: bool) {
  let surface = state.surfaces.live_slot(handle);
  guard surface;

  let slot = surface.client_slot;
  for id in srv.clients[slot].owned_ids {
    let entry = srv.lookup_object(slot, id);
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

  if entered { srv.send_preferences(state.output, slot, surface.object_id); }
  srv.queue_events(tx, slot);
}

// Report each mapped surface independently, including obscured windows.
fn update_membership(srv: server::Server&, tx: slice_pool<u8>&, state: State&, handle: ds::Handle, win: Window&) {
  let size = state.output.logical_extent();
  let extent = geom::Rect { width: size.width, height: size.height };
  let member = win.visual.intersect(extent).width > 0;
  guard member != win.member;

  win.member = member;
  srv.send_crossing(tx, state, handle, member);
}

fn refresh_membership(srv: server::Server&, tx: slice_pool<u8>&, state: State&) {
  var next = state.desktop.stack.first;
  while next.is_set() {
    let handle = next;
    let surface = state.surfaces.live_slot(handle);
    guard surface else { break; }

    next = surface.window.link.next;
    srv.refresh_tree_membership(tx, state, handle, 0);
  }
}

// Publishes one output addition or resize event for a single client's bound objects.
fn notify_client_output(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  slot: i32,
  output: const OutputState&,
  change: OutputChange,
) {
  for id in srv.clients[slot].owned_ids {
    let entry = srv.lookup_object(slot, id);
    guard entry else { continue; }

    match entry.obj {
      Registry _ => {
        if change == OutputChange.Added {
          wl::send_registry_global(srv.out_buf, id, output.name, wl::OUTPUT_INTERFACE, wl::OUTPUT_VERSION);
        }
      },
      Output bound => {
        if change == OutputChange.Resized && bound.gen == output.name {
          srv.describe_output(output, id, entry.version, false);
        }
      },
      _ => {},
    }
  }

  srv.queue_events(tx, slot);
}

// Publishes registry additions and resizes, skipping inert resources from prior generations.
fn broadcast_output(srv: server::Server&, tx: slice_pool<u8>&, output: const OutputState&, change: OutputChange) {
  for &client, i in srv.clients {
    if !client.active || client.closing { continue; }

    srv.notify_client_output(tx, i as i32, output, change);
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
fn report_output(srv: server::Server&, tx: slice_pool<u8>&, state: State&, name: u32, width: u32, height: u32) {
  let output .= state.output;
  if name < FIRST_OUTPUT || name < output.name { return; }

  if width == 0 && height == 0 {
    if output.name != name || output.width == 0 { return; }

    output.width = 0;
    output.height = 0;

    srv.refresh_membership(tx, state);
    srv.broadcast_global_remove(tx, state, output.name, GlobalKind.Output, wl::OUTPUT_VERSION);

    return;
  }

  guard width > 0 && width <= MAX_OUTPUT_DIM && height > 0 && height <= MAX_OUTPUT_DIM;

  let added = name > output.name;
  if added {
    if output.width > 0 { return; }

    output.name = name;
  } else if output.width == 0 || (width as i32 == output.width && height as i32 == output.height) {
    return;
  }

  output.width = width as i32;
  output.height = height as i32;

  srv.broadcast_output(tx, output, if added { OutputChange.Added } else { OutputChange.Resized });
  srv.refresh_membership(tx, state);
}
