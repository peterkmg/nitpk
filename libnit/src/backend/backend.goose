// Compile-time-specialized backend data shapes and zero-branch lifecycle/service operations.
// Each concrete backend (`Headless`, `Offscreen`, `Nested`) carries only its own state and overloads
// `prepare` -> `open` -> `service` -> `close` so the event loop carries zero runtime backend branches.
namespace backend;

import slice_pool;

import .events;
import .nested.adapter;
import .offscreen;
import src.log.log;
import src.platform.os;
import src.reactor.event_loop;
import src.render.renderer;
import src.server.lifecycle;
import src.wayland.state;

// Output backend kind selected by CLI/configuration before compile-time session dispatch.
enum BackendType {
  Headless,
  Offscreen,
  Nested,
}

// Parameters for preparing and opening a backend instance.
struct BackendConfig {
  display: const u8[:] = "",
  offscreen_width: u32 = 0,
  offscreen_height: u32 = 0,
  title: const u8[:] = "libnit",
  initial_width: u32 = nested::DEFAULT_WIDTH,
  initial_height: u32 = nested::DEFAULT_HEIGHT,
  output_make: const u8[:] = "Wayland",
  output_model: const u8[:] = "Nested",
  clear_color: f32[4] = [0.0, 0.0, 0.0, 1.0],
  gpu_calibration: bool = true,
}

// Placeholder renderer state for non-graphical (`Headless`) sessions so no Vulkan state lives on the stack.
struct NoRenderer {}

// Concrete state for a headless Wayland protocol server (no GPU device or nested worker).
struct Headless {
  open: bool = false,
}

// Concrete state for an offscreen Vulkan 1.4 backend (owns one standalone graphics/DMA device).
struct Offscreen {
  open: bool = false,
  device: render::Device = render::Device {},
}

// Concrete state for a nested Wayland output backend (owns parent connection FD and worker endpoint).
struct Nested {
  open: bool = false,
  parent_fd: i32 = -1,
  output: nested::Output = nested::Output {},
}

// Validates that `cfg` matches a headless session.
fn prepare(b: Headless&, cfg: const BackendConfig&, runtime_dir: const u8[:]) -> bool {
  return !b.open && cfg.display.len == 0 && cfg.offscreen_width == 0 && cfg.offscreen_height == 0;
}

// Validates that `cfg` carries a non-zero offscreen extent.
fn prepare(b: Offscreen&, cfg: const BackendConfig&, runtime_dir: const u8[:]) -> bool {
  return !b.open && cfg.display.len == 0 && cfg.offscreen_width > 0 && cfg.offscreen_height > 0;
}

// Connects to the parent Wayland display before the child server binds its own socket.
fn prepare(b: Nested&, cfg: const BackendConfig&, runtime_dir: const u8[:]) -> bool {
  guard !b.open && b.parent_fd < 0 else { return false; }
  guard cfg.display.len > 0 && cfg.offscreen_width == 0 && cfg.offscreen_height == 0 else {
    return false;
  }

  let fd = nested::connect_display(runtime_dir, cfg.display);
  guard fd >= 0 else {
    log::error("nested", "failed to connect to parent display");
    return false;
  }

  b.parent_fd = fd;

  return true;
}

// Releases any unconsumed preparation resources on early startup failure (no-op for Headless).
inline fn cleanup_prepared(b: Headless&) {}

// Releases any unconsumed preparation resources on early startup failure (no-op for Offscreen).
inline fn cleanup_prepared(b: Offscreen&) {}

// Closes an unconsumed parent Wayland connection FD on early startup failure.
inline fn cleanup_prepared(b: Nested&) {
  if b.parent_fd >= 0 {
    platform::close_fd(b.parent_fd);
    b.parent_fd = -1;
  }
}

// Opens a headless backend without initializing Vulkan or SHM targets.
fn open(
  b: Headless&,
  renderer: NoRenderer&,
  srv: server::Server&,
  state: wayland::State&,
  cfg: const BackendConfig&,
) -> bool {
  guard !b.open else { return false; }

  state.set_output_metadata(cfg.output_make, cfg.output_model);
  b.open = true;

  return true;
}

// Opens the standalone Vulkan 1.4 device and offscreen render targets.
fn open(
  b: Offscreen&,
  renderer: render::Renderer&,
  srv: server::Server&,
  state: wayland::State&,
  cfg: const BackendConfig&,
) -> bool {
  guard !b.open else { return false; }

  renderer.clear_color = cfg.clear_color;
  state.set_output_metadata(cfg.output_make, cfg.output_model);

  guard b.device.open_render_device(true, 0, 0, cfg.gpu_calibration) else { return false; }

  guard b.device.open_offscreen(renderer, state, cfg.offscreen_width, cfg.offscreen_height) else {
    b.device.close_device();
    return false;
  }

  b.open = true;

  return true;
}

// Transfers the prepared parent display FD to the nested output worker thread.
fn open(
  b: Nested&,
  renderer: render::Renderer&,
  srv: server::Server&,
  state: wayland::State&,
  cfg: const BackendConfig&,
) -> bool {
  guard !b.open && b.parent_fd >= 0 else { return false; }

  renderer.clear_color = cfg.clear_color;
  state.set_output_metadata(cfg.output_make, cfg.output_model);

  let fd = b.parent_fd;
  if b.output.name < state.output.name {
    b.output.name = state.output.name;
  }

  let opts = nested::StartOptions {
    title: cfg.title,
    initial_width: cfg.initial_width,
    initial_height: cfg.initial_height,
    calibrate: cfg.gpu_calibration,
  };

  guard b.output.start(fd, srv.epfd, server::TAG_PARENT, opts) else {
    log::error("nested", "failed to start parent output worker");
    return false;
  }

  b.parent_fd = -1;
  b.open = true;

  return true;
}

// Services one event-loop turn for `Headless` (compile-time no-op).
inline fn service<OnInput>(
  b: Headless&,
  renderer: NoRenderer&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
) -> bool {
  return true;
}

// Services one event-loop turn for `Offscreen` directly without nested or headless branching.
inline fn service<OnInput>(
  b: Offscreen&,
  renderer: render::Renderer&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
) -> bool {
  return b.device.service_offscreen(renderer, srv, tx, state, rt);
}

// Services one event-loop turn for `Nested` directly with compile-time-specialized `OnInput`.
inline fn service<OnInput>(
  b: Nested&,
  renderer: render::Renderer&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
) -> bool {
  return b.output.service(renderer, srv, tx, state, rt, OnInput);
}

// Idempotently closes a `Headless` backend.
fn close(
  b: Headless&,
  renderer: NoRenderer&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) -> bool {
  b.open = false;
  return true;
}

// Idempotently closes an `Offscreen` renderer and its standalone Vulkan device.
fn close(
  b: Offscreen&,
  renderer: render::Renderer&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) -> bool {
  guard b.open || renderer.active else { return true; }

  b.open = false;

  var retired = true;
  if renderer.active {
    retired = b.device.close_renderer_checked(renderer, srv.epfd, state);
  }

  if retired {
    b.device.close_device();
  } else {
    log::error("backend", "preserving offscreen Vulkan device after unconfirmed renderer retirement");
  }

  return retired;
}

// Idempotently closes a `Nested` renderer, stops the parent worker, and retires any active output global.
fn close(
  b: Nested&,
  renderer: render::Renderer&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) -> bool {
  b.cleanup_prepared();

  guard b.open || renderer.active else { return true; }

  b.open = false;

  var retired = true;
  if renderer.active {
    retired = b.output.device.close_renderer_checked(renderer, srv.epfd, state);
  }

  let stopped = b.output.stop(retired);

  if state.output.width > 0 {
    wayland::report_output(srv, tx, state, state.output.name, 0, 0);
  }

  return retired && stopped;
}
