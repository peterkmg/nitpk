// One outstanding handoff between child dispatch and the nested output worker.
namespace runtime;

import os;

import src.geom.geom;
import src.scene.latch;

// A credit covers one update. The worker returns it after queueing presentation.
struct Handoff {
  control: i32 = -1,
  ready: bool = false,
  limits: scene::Limits = scene::Limits {},
  last: scene::Snapshot = scene::Snapshot {},
  repaint: core::Repaint = core::Repaint {},
}

// Accepts the initial capability report or a credit for the last update.
//
// **Parameters**
//
// - `link` — Server endpoint with a readable control socket.
//
// **Returns**
//
// `true` for one credit.
// `false` on worker exit or a broken channel.
fn accept_credit(link: Handoff&) -> bool {
  var signal: u8[1] = [0];

  // reject worker EOF/error or a duplicate credit while one is already unspent
  guard linux::socket_read(link.control, signal) == 1 && !link.ready else { return false; }

  if link.limits.width == 0 {
    let limits, found = qpoll<scene::Limits>();
    guard found else { return false; }

    link.limits = limits;
    log::debug("nested", "received texture limits") {
      it.uint("max_width", limits.width).uint("max_height", limits.height);
    };
  }

  link.ready = true;
  link.repaint.surface = link.last.surface;
  link.repaint.commit = link.last.commit;

  return true;
}

// Keeps the selected toplevel until unmap, then takes the first available mapping.
//
// **Parameters**
//
// - `srv` — Active connections.
// - `state` — Current protocol objects.
// - `last` — Previously selected surface generation.
//
// **Returns**
//
// A mapped toplevel handle, or an empty handle when the output should be cleared.
fn select_surface(srv: wire::Server&, state: core::State&, last: core::Handle) -> core::Handle {
  if core::is_surface_visible(state, last) {
    let current = core::live_slot(state.surfaces, last);
    if current && !srv.clients[current.client_slot].closing {
      return last;
    }
  }

  if state.live_shm_images > 0 {
    for &surface, slot in state.surfaces {
      if !surface.active || surface.role != core::SurfaceRole.XdgToplevel || srv.clients[surface.client_slot].closing {
        continue;
      }

      let handle = core::make_handle(slot as i32, surface.gen);
      if core::is_surface_visible(state, handle) { return handle; }
    }
  }

  return core::Handle {};
}

// Captures commit and queue-copy stage timings onto an outgoing scene update and resets
// the surface's unlatched replacement counter.
//
// **Parameters**
//
// - `current` — Latched live surface.
// - `latched` — Monotonic latch timestamp.
// - `qcopy_ns` — Duration of pixel and damage copying into the worker update.
//
// **Returns**
//
// Populated `scene::HandoffTrace` ready for worker dequeue correlation.
fn build_handoff_trace(current: core::Surface&, latched: i64, qcopy_ns: i64) -> scene::HandoffTrace {
  let replaced = if current.unlatched_commits > 1 { current.unlatched_commits - 1 } else { 0 };
  current.unlatched_commits = 0;

  return scene::HandoffTrace {
    active: true,
    is_clear: false,
    commit: current.trace,
    replaced: replaced,
    latch_ns: latched,
    qcopy_ns: qcopy_ns,
    enqueue_ns: 0,
  };
}

// Populates `update` with pixels, damage, and optional handoff trace for a latched surface.
//
// **Parameters**
//
// - `state` — Core state owning SHM images and pixel storage.
// - `current` — Latched live surface owning current damage and commit trace.
// - `snapshot` — Newly latched surface snapshot.
// - `last_image` — Previously handed-off image handle used to skip unchanged copies.
// - `latched` — Monotonic latch timestamp (`0` when tracing and debug logging are off).
// - `update` — Outgoing worker update populated in place.
fn fill_scene_update(
  state: core::State&,
  current: core::Surface&,
  snapshot: const scene::Snapshot&,
  last_image: core::Handle,
  latched: i64,
  update: scene::Update&,
) {
  let tracing = log::frame_trace_enabled();
  let qcopy_start = if tracing { clock_ns() } else { 0 };
  update.snapshot = snapshot;
  if !core::same_handle(snapshot.image, last_image) {
    let img = core::live_slot(state.shm_images, snapshot.image);
    if img {
      update.format = img.format;
      let _ = core::append_shm_image_bytes(state, snapshot.image, update.bytes);
    }
  }

  if !geom::copy_region(update.damage, current.current.damage) {
    // a missed delta must damage the entire footprint even on the same image
    update.full = true;
    log::warn("nested", "damage copy failed; forcing full redraw") {
      it.int("slot", snapshot.surface.slot).uint("commit", snapshot.commit);
    };
  }

  if tracing {
    update.trace = build_handoff_trace(current, latched, clock_ns() - qcopy_start);
  }
}

// Copies a new revision only with capacity, leaving later commits in protocol storage.
//
// **Parameters**
//
// - `srv` — Active connections.
// - `tx` — Output pool for client-local resource errors.
// - `state` — Committed child surfaces.
// - `link` — Server endpoint and last handed-off revision.
//
// **Returns**
//
// `true` for normal progress, backpressure or unchanged content.
// `false` on a broken worker channel.
fn send_scene(srv: wire::Server&, tx: slice_pool<u8>&, state: core::State&, link: Handoff&) -> bool {
  // headless mode and worker backpressure are normal no-op turns
  if !link.ready { return true; }

  let surface = select_surface(srv, state, link.last.surface);
  var update = scene::Update {};
  var latched: i64 = 0;
  let tracing = log::frame_trace_enabled();

  if core::is_set(surface) {
    if tracing || log::enabled(log::Level.Debug) { latched = clock_ns(); }
    let snapshot = scene::latch(state, surface, link.last);
    if !core::is_set(snapshot.image) { return true; }
    defer core::release_shm_image(state, snapshot.image);

    let img = core::live_slot(state.shm_images, snapshot.image);
    guard img else { return true; }

    let img_width = img.width as u32;
    let img_height = img.height as u32;

    let current = core::live_slot(state.surfaces, surface);
    guard current else { return true; }

    // fail only the offending client; return true because the worker channel stays healthy
    guard img_width <= link.limits.width && img_height <= link.limits.height else {
      wire::post_error(
        srv,
        tx,
        current.client_slot,
        wire::DISPLAY_ID,
        wl::DISPLAY_ERROR_NO_MEMORY,
        "SHM exceeds texture limits",
      );
      return true;
    }

    fill_scene_update(state, current, snapshot, link.last.image, latched, update);
  } else if !core::is_set(link.last.surface) {
    return true;
  } else if tracing {
    latched = clock_ns();
    update.trace = scene::HandoffTrace {
      active: true,
      is_clear: true,
      latch_ns: latched,
      ..
    };
  }

  log::debug("nested", "latch") {
    it.int("slot", surface.slot).uint("gen", surface.gen).uint("commit", update.snapshot.commit);
    if latched != 0 { it.int("at_ns", latched); }
    it.int("bytes", update.bytes.len);
  };
  if tracing { update.trace.enqueue_ns = clock_ns(); }

  // ownership of the cloned region passes with the message; release it locally on failure
  guard qput(update) else {
    log::error("nested", "failed to enqueue scene update") {
      it.int("slot", surface.slot);
    };
    geom::clear_region(update.damage);
    return false;
  }

  link.ready = false;
  link.last = update.snapshot;
  return linux::socket_write(link.control, [1 as u8]);
}
