// Owner-thread end of the nested target exchange.
namespace nested;

import binary;

import .output;
import native.linux;
import src.render.renderer;

// Receives geometry independently of the response to an outstanding image request.
//
// **Parameters**
//
// - `srv` — Child server.
// - `tx` — Child protocol event storage.
// - `state` — Live output and surface identities.
// - `link` — Endpoint with one readable packet.
// - `out` — Renderer receiving redraw requests.
//
// **Returns**
//
// True for a valid packet, false on shutdown or a malformed response.
fn receive_parent(
  srv: wire::Server&, tx: slice_pool<u8>&, state: core::State&, link: Output&, out: render::Renderer&,
) -> bool {
  var packet: u8[MAX_INPUT_BYTES + 1] = [0; MAX_INPUT_BYTES + 1];
  var fds: i32[1] = [-1];
  var count: i32 = 0;
  let size = linux::socket_recv_msg(link.control, packet, fds, count);
  defer linux::close_fd(fds[0]);
  if size >= EVENT_BYTES && size < packet.len { return receive_input(srv, tx, state, packet[..size], fds[0]); }
  if size == 12 {
    core::report_output(srv, tx, state, binary::u32le(packet, 0), binary::u32le(packet, 4), binary::u32le(packet, 8));
    out.redraw = state.output.width != 0;
    return true;
  }
  if size == 1 && packet[0] == 3 {
    out.redraw = true;
    return true;
  }
  guard size == 1 && packet[0] == 1 && link.pending && !link.ready else { return false; }
  link.ready = true;
  return true;
}

// Accepts the acquired image. The worker keeps the device, view and semaphore alive
// until the owner closes its endpoint, even if the parent disappears.
fn accept_image(link: Output&, out: render::Renderer&, state: core::State&) -> bool {
  let lease, found = qpoll<Lease>();
  guard found && lease.index < lease.count else { return false; }
  link.index = lease.index;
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
  guard render::configure_targets(link.device, out, state, config) else { return false; }
  let target .= out.targets[lease.index as i64];
  guard image.image != 0 && image.view != 0 else { return false; }
  guard target.image == 0 || (target.image == image.image && target.view == image.view) else { return false; }
  target.image = image.image;
  target.view = image.view;
  target.layout = image.layout;
  out.signal = lease.signal;
  out.trace.acquisition = lease.trace;
  out.trace_summary.acquire_retries += lease.trace.acq_retries;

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
fn service(
  link: Output&, out: render::Renderer&,
  srv: wire::Server&, tx: slice_pool<u8>&, state: core::State&, rt: runtime::Loop&,
) -> bool {
  if rt.output_event {
    rt.output_event = false;
    if !receive_parent(srv, tx, state, link, out) {
      srv.running = false;
      return true;
    }
  }
  if state.output.width == 0 { return true; }
  if link.ready && link.index < 0 {
    guard accept_image(link, out, state) else { return false; }
  }

  let previous = out.serial;
  let ok = render::service_frame(link.device, out, srv, tx, state, rt) {
    serial => request_target(link, state.output)
  };
  guard ok else { return false; }
  if link.ready && previous != out.serial {
    // a configure may have arrived after we requested this image
    if binary::u32le(link.request, 1) != state.output.width as u32 ||
      binary::u32le(link.request, 5) != state.output.height as u32 { out.redraw = true; }
    link.index = -1;
    link.pending = false;
    link.ready = false;
    return linux::socket_write(link.control, [2 as u8]);
  }
  return true;
}

// Request once and coalesce commits while the worker is waiting for an image.
fn request_target(link: Output&, output: core::OutputState) -> render::Acquisition {
  if link.ready {
    return render::Acquisition {
      index: link.index,
      ..
    };
  }
  if !link.pending {
    link.pending = true;
    let request .= link.request;
    request[0] = 1;
    for i in 4 {
      request[1 + i] = (output.width >> (i * 8)) as! u8;
      request[5 + i] = (output.height >> (i * 8)) as! u8;
    }
    guard linux::socket_write(link.control, request) else {
      return render::Acquisition {
        failed: true,
        ..
      };
    }
  }
  return render::Acquisition {};
}
