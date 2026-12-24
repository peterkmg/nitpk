// Parent display owner and the child endpoint of the nested control socket.
namespace nested;

import binary;
import os;

import .presentation;
import .window;
import src.render.renderer;
import src.wire.codec;

const SHUTDOWN_GRACE_MS: i64 = 1000;
const MAX_OUTPUT_NAME: u32 = 0xFFFFFFFF;
const DEFAULT_WIDTH: u32 = 700;
const DEFAULT_HEIGHT: u32 = 500;
const TITLE_CAP: i64 = 64;

// Process-wide exclusivity guard for Goose's flat typed nested handoff queues.
var nested_session_active: bool = false;

// Caller-supplied startup options for `nested::start`.
struct StartOptions {
  title: const u8[:] = "libnit",
  initial_width: u32 = DEFAULT_WIDTH,
  initial_height: u32 = DEFAULT_HEIGHT,
  calibrate: bool = true,
}

// Startup metadata handed to the nested parent worker thread.
struct LaunchConfig {
  width: u32 = DEFAULT_WIDTH,
  height: u32 = DEFAULT_HEIGHT,
  calibrate: bool = true,
  title: u8[TITLE_CAP] = default<u8[TITLE_CAP]>(),
}

// Owner-side lifecycle of a single nested swapchain image request.
enum TargetState {
  Idle,
  Pending,
  Arrived,
  Ready,
}

// Main thread's endpoint. Closing the socket wakes a sleeping worker and vice versa.
struct Output {
  name: u32 = 0,
  device: render::Device = render::Device {},
  control: i32 = -1,
  interrupt: i32 = -1,
  worker: i64 = -1,
  index: i64 = -1,
  target: TargetState = TargetState.Idle,
  request: u8[9] = default<u8[9]>(),
}

// Terminal status sent by the single parent worker.
struct WorkerResult {
  success: bool,
}

// Only the acquired attachment and its synchronization contract cross threads.
struct Lease {
  target: Attachment,
  generation: u64,
  count: i64,
  index: u32,
  format: i32,
  signal: u64,
  trace: render::AcquisitionTrace,
}

// Writes one bounded control packet. The single parent connection owns one output generation.
//
// **Parameters**
//
// - `fd` - Worker end of the sequenced packet socket.
// - `name` - Output generation independent of the parent proxy.
// - `width` - Configured pixel width or zero for loss.
// - `height` - Configured pixel height or zero for loss.
//
// **Returns**
//
// `true` for a sent packet and `false` on channel failure.
fn send_extent(fd: i32, name: u32, width: u32, height: u32) -> bool {
  var packet: u8[>..] = [];

  binary::write_u32le(packet, name);
  binary::write_u32le(packet, width);
  binary::write_u32le(packet, height);

  return platform::socket_write(fd, packet);
}

// Runs parent dispatch and handles requests for writable images.
//
// **Parameters**
//
// - `fd` — Connected display descriptor transferred to libwayland.
// - `stop` — Worker end of the shutdown socket.
// - `name` - Global name for this connection lifetime.
//
// **Returns**
//
// `true` on window close or local shutdown, `false` on parent or driver failure.
fn run_output(fd: i32, stop: i32, name: u32, cfg: const LaunchConfig&) -> bool {
  var window = Window {
    output_name: name,
    control: stop,
    display: parent::connect_fd(fd),
    width: if cfg.width > 0 { cfg.width } else { DEFAULT_WIDTH },
    height: if cfg.height > 0 { cfg.height } else { DEFAULT_HEIGHT },
    calibrate: cfg.calibrate,
    title: cfg.title,
  };

  guard window.display != 0 else { return false; }
  defer window.close_window();

  let epfd = platform::poll_create();
  guard epfd >= 0 else { return false; }
  defer platform::close_fd(epfd);

  guard platform::poll_add(epfd, fd, window.display_events, TAG_DISPLAY)
    && platform::poll_add(epfd, stop, 0, TAG_STOP) else { return false; }

  window.registry = parent::registry(window.display);
  window.callback = parent::sync(window.display);

  guard window.registry != 0 && window.callback != 0 else { return false; }

  // the first configure establishes the surface and its initial extent
  guard window.wait_for_redraw(epfd, fd) else { return false; }

  if window.closed { return true; }

  return window.draw_window(epfd, fd, stop);
}

// Keep dispatching the default Wayland queue while WSI waits on its own queues.
// Only the presenter reads requests. Both writers send complete sequenced packets.
fn draw_window(window: Window&, epfd: i32, fd: i32, control: i32) -> bool {
  let thread = thread_spawn(presentation_worker, window.display, window.surface, control, window.calibrate);
  var ok = true;

  while !window.closed {
    if window.configured {
      window.configured = false;
      if !send_extent(control, window.output_name, window.width, window.height) { break; }
    }

    window.redraw = false;
    if !window.wait_for_redraw(epfd, fd) {
      ok = false;
      break;
    }
  }

  let _ = send_extent(control, window.output_name, 0, 0);
  let _ = platform::shutdown_write(control);

  thread_wait(thread);

  let result = qget<PresentationResult>();
  return ok && result.success;
}

// Reports the terminal status before waking the server.
//
// **Parameters**
//
// - `fd` — Parent Wayland connection.
// - `stop` — Shutdown socket owned by the worker.
// - `name` - Global name assigned by the owner.
thread_fn worker(fd: i32, stop: i32, name: u32) {
  defer platform::close_fd(stop);

  let cfg = qget<LaunchConfig>();

  let ok = run_output(fd, stop, name, cfg);
  if !ok {
    log::error("nested", "parent connection or presentation failed");
  }

  qput(WorkerResult { success: ok });
}

// Starts a worker with exclusive ownership of the connected parent socket.
// Callers running Vulkan nested should sanitize `WAYLAND_SOCKET` / `WAYLAND_DISPLAY`
// before calling `start` so implicit Vulkan layers cannot block on a second parent connection.
//
// **Parameters**
//
// - `output` — Empty main thread endpoint.
// - `fd` — Connected display descriptor, consumed on success.
// - `epfd` — Child server epoll instance.
// - `tag` — Reserved tag for worker readiness and shutdown.
// - `opts` — Window title, initial fallback extent, and GPU calibration setting.
//
// **Returns**
//
// `true` once the worker owns the display, `false` if setup failed.
fn start(
  output: Output&,
  fd: i32,
  epfd: i32,
  tag: u64,
  opts: StartOptions = StartOptions {},
) -> bool {
  // enforce one active nested session process-wide and never reuse a retired global name
  guard !nested_session_active && output.control < 0 && output.worker < 0 && output.name < MAX_OUTPUT_NAME else {
    return false;
  }

  var pair: i32[2] = [-1; 2];
  guard platform::seqpacket_pair(pair) else {
    log::error("nested", "failed to create nested control socketpair");
    return false;
  }

  // retain a stable descriptor to wake a driver blocked on a private Wayland queue
  let interrupt = platform::dup_fd_cloexec(fd, 0);

  guard interrupt >= 0 && platform::poll_add(epfd, pair[0], platform::POLL_IN, tag) else {
    log::error("nested", "failed to register nested worker channel with epoll");

    platform::close_fd(interrupt);
    platform::close_fd(pair[0]);
    platform::close_fd(pair[1]);

    return false;
  }

  var launch = LaunchConfig { width: opts.initial_width, height: opts.initial_height, calibrate: opts.calibrate, .. };

  let safe_title = wire::utf8_prefix_no_nul(opts.title, TITLE_CAP - 1);

  for i in safe_title.len {
    launch.title[i] = safe_title[i];
  }

  qlimit<LaunchConfig>(1);
  qlimit<Lease>(1);
  qlimit<render::Device>(1);
  qlimit<DeviceRetirement>(1);

  guard qput(launch) else {
    log::error("nested", "failed to queue nested launch configuration");

    let _ = platform::poll_del(epfd, pair[0]);
    platform::close_fd(interrupt);
    platform::close_fd(pair[0]);
    platform::close_fd(pair[1]);

    return false;
  }

  nested_session_active = true;
  output.index = -1;
  output.target = TargetState.Idle;
  output.interrupt = interrupt;
  output.control = pair[0];
  output.name = if output.name == 0 { wayland::FIRST_OUTPUT } else { output.name + 1 };
  output.worker = thread_spawn(worker, fd, pair[1], output.name);

  return true;
}

// Wakes the parent worker and collects its result.
//
// **Parameters**
//
// - `output` — Main thread endpoint, including an unused headless endpoint.
// - `device_retired` — When `false`, instructs the presenter to preserve its Vulkan device.
//
// **Returns**
//
// `true` for headless mode or clean shutdown, `false` after a parent or retirement failure.
fn stop(output: Output&, device_retired: bool = true) -> bool {
  // headless mode never starts a worker thread
  if output.control < 0 { return true; }

  let _, _ = qpoll<DeviceRetirement>();
  let published = qput(DeviceRetirement { retired: device_retired });
  if !published {
    log::error("nested", "failed to publish device retirement status");
  }

  platform::close_fd(output.control);
  output.control = -1;

  let result, finished = qget<WorkerResult>(SHUTDOWN_GRACE_MS);
  if !finished {
    log::warn("nested", "interrupting stalled parent during shutdown");
    platform::shutdown_both(output.interrupt);
  }

  platform::close_fd(output.interrupt);
  output.interrupt = -1;

  if output.worker >= 0 {
    thread_wait(output.worker);
    output.worker = -1;
  }

  output.index = -1;
  output.target = TargetState.Idle;
  output.device = render::Device {};

  // shutdown may precede delivery of the launch config, device, retirement, or last target
  let _, _ = qpoll<LaunchConfig>();
  let _, _ = qpoll<Lease>();
  let _, _ = qpoll<render::Device>();
  let _, _ = qpoll<DeviceRetirement>();

  nested_session_active = false;

  let ok = if finished { result.success } else { qget<WorkerResult>().success };
  return ok && published && device_retired;
}
