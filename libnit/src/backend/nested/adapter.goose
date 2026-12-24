// Owner-thread end of the nested target exchange.
namespace nested;

import binary;

import .output;
import src.platform.os;
import src.render.renderer;

// Receives geometry independently of the response to an outstanding image request.
//
// **Parameters**
//
// - `srv` — Child server.
// - `tx` — Child protocol event storage.
// - `state` — Live output and surface identities.
// - `link` — Endpoint with one readable packet.
// - `redraw` — Set when geometry or a swapchain recreate requires a redraw.
//
// **Returns**
//
// True for a valid packet, false on shutdown or a malformed response.
fn receive_parent<OnInput>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  link: Output&,
  redraw: bool&,
) -> bool {
  var packet = default<u8[MAX_INPUT_BYTES + 1]>();
  var fds: i32[1] = [-1];
  var count: i32 = 0;
  let size = platform::socket_recv_msg(link.control, packet, fds, count);
  defer platform::close_fd(fds[0]);
  if size >= EVENT_BYTES && size < packet.len {
    return srv.receive_input(tx, state, packet[..size], fds[0], OnInput);
  }
  if size == CTRL_EXTENT_BYTES {
    wayland::report_output(
      srv,
      tx,
      state,
      binary::u32le(packet, 0),
      binary::u32le(packet, 4),
      binary::u32le(packet, 8),
    );
    redraw = state.output.width != 0;
    return true;
  }
  if size == 1 && packet[0] == CTRL_REDRAW_NEEDED {
    redraw = true;
    return true;
  }
  guard size == 1 && packet[0] == CTRL_TARGET_READY && link.target == TargetState.Pending else { return false; }
  link.target = TargetState.Arrived;
  return true;
}

// Accepts the acquired image. The worker keeps the device, view and semaphore alive
// until the owner closes its endpoint, even if the parent disappears.
fn accept_image(link: Output&, out: render::Renderer&, state: wayland::State&) -> bool {
  let lease, found = qpoll<Lease>();
  guard found && lease.index < lease.count else { return false; }

  let image = lease.target;
  if !out.active {
    let borrowed, available = qpoll<render::Device>();
    guard available else { return false; }
    link.device = borrowed;
  }

  let config = render::TargetSet {
    generation: lease.generation,
    count: lease.count,
    width: image.width,
    height: image.height,
    format: lease.format,
  };
  guard link.device.configure_targets(out, state, config) else { return false; }

  let target .= out.targets[lease.index as i64];
  guard image.image != 0 && image.view != 0 else { return false; }
  guard target.image == 0 || (target.image == image.image && target.view == image.view) else { return false; }

  target.image = image.image;
  target.view = image.view;
  target.layout = image.layout;
  out.signal = lease.signal;
  out.trace.acquisition = lease.trace;
  out.trace_summary.acquire_retries += lease.trace.acq_retries;
  link.index = lease.index;
  link.target = TargetState.Ready;

  // the desktop may have changed while the request was pending
  out.redraw = true;
  return true;
}

// Drives acquisition and presentation without waiting on the parent in child dispatch.
//
// **Parameters**
//
// - `link` — Single outstanding request and response.
// - `out` — Common renderer.
// - `srv` — Child server.
// - `tx` — Client reply storage.
// - `state` — Committed scene state.
// - `rt` — Repaint and completion state.
//
// **Returns**
//
// True for idle, pending or submitted frames, false on a failed handoff or rendering error.
fn service<OnInput>(
  link: Output&,
  out: render::Renderer&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
) -> bool {
  if rt.output_event {
    rt.output_event = false;

    if !srv.receive_parent(tx, state, link, out.redraw, OnInput) {
      srv.running = false;
      return true;
    }
  }

  if state.output.width == 0 { return true; }
  if link.target == TargetState.Arrived && !link.accept_image(out, state) { return false; }

  let previous = out.serial;
  let ok = link.device.service_frame(out, srv, tx, state, rt) {
    serial => link.request_target(state.output)
  };

  guard ok else { return false; }

  if previous != out.serial {
    // a configure may have arrived after we requested this image
    if binary::u32le(link.request, 1) != state.output.width as u32
      || binary::u32le(link.request, 5) != state.output.height as u32 {
        out.redraw = true;
    }

    link.index = -1;
    link.target = TargetState.Idle;

    return platform::socket_write(link.control, [CTRL_PRESENT_SUBMIT]);
  }

  return true;
}

// Request once and coalesce commits while the worker is waiting for an image.
fn request_target(link: Output&, output: wayland::OutputState) -> render::Acquisition {
  if link.target == TargetState.Ready {
    return render::Acquisition { index: link.index, .. };
  }

  if link.target == TargetState.Idle {
    link.target = TargetState.Pending;

    let request .= link.request;
    request[0] = CTRL_REQUEST_TARGET;

    for i in 4 {
      request[1 + i] = (output.width >> (i * 8)) as! u8;
      request[5 + i] = (output.height >> (i * 8)) as! u8;
    }

    guard platform::socket_write(link.control, request) else {
      return render::Acquisition { failed: true, .. };
    }
  }

  return render::Acquisition {};
}
