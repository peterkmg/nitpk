// Dedicated parent worker isolates blocking WSI operations from child dispatch.
namespace nested;

import binary;
import os;

import .window;
import src.geom.geom;
import src.render.swapchain;
import src.scene.latch;

// Libc expects a terminating zero even for an empty value.
const WAYLAND_SOCKET = "WAYLAND_SOCKET\0";
const WAYLAND_DISPLAY = "WAYLAND_DISPLAY\0";
const EMPTY_VALUE = "\0";
const SHUTDOWN_GRACE_MS: i64 = 1000;

// Main thread's endpoint. Closing the socket wakes a sleeping worker and vice versa.
struct Output {
  name: u32 = 0,
  control: i32 = -1,
  interrupt: i32 = -1,
  worker: i64 = 0,
}

// Terminal status sent by the single parent worker.
struct WorkerResult {
  success: bool,
}

// Consumes the single signaled update after the previous submission retires.
//
// **Parameters**
//
// - `control` — Worker endpoint.
// - `device` — Present-capable device.
// - `out` — Idle presenter.
// - `wake_ns` — Monotonic worker wakeup timestamp when frame tracing is active.
//
// **Returns**
//
// `true` if the new content is staged.
// `false` on a broken channel or texture failure.
fn receive_scene(control: i32, device: const render::Device&, out: render::Presenter&, wake_ns: i64) -> bool {
  let tracing = log::frame_trace_enabled();
  let qpoll0 = if tracing { clock_ns() } else { 0 };
  var signal: u8[1] = [0];
  guard linux::socket_read(control, signal) == 1 else { return false; }

  var update, found = qpoll<scene::Update>();
  guard found else { return false; }
  defer geom::clear_region(update.damage);

  let dequeue_ns = if tracing { clock_ns() } else { 0 };
  guard render::update_scene(device, out.scene, out.targets, update) else { return false; }

  if tracing {
    out.trace.active = true;
    out.trace.handoff = update.trace;
    out.trace.wake_ns = wake_ns;
    out.trace.dequeue_ns = dequeue_ns;
    out.trace.qpoll_ns = dequeue_ns - qpoll0;
    out.trace.tex_close_ns = out.scene.last_tex_close_ns;
    out.trace.tex_alloc_ns = out.scene.last_tex_alloc_ns;
    out.trace.stage_ns = out.scene.last_stage_ns;
  }

  return true;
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
  return linux::socket_write(fd, packet);
}

// Runs parent dispatch and draws on configure, child update or deferred acquisition.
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
fn run_output(fd: i32, stop: i32, name: u32) -> bool {
  var window = Window {
    output_name: name,
    display: parent::connect_fd(fd)
  };

  guard window.display != 0 else { return false; }
  defer close_window(window);

  let epfd = linux::epoll_create();
  guard epfd >= 0 else { return false; }
  defer linux::close_fd(epfd);

  guard linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, fd, window.display_events, TAG_DISPLAY) &&
    linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, stop, linux::EPOLLIN, TAG_STOP) else { return false; }

  window.registry = parent::registry(window.display);
  window.callback = parent::sync(window.display);

  guard window.registry != 0 && window.callback != 0 else { return false; }

  // the first configure establishes the surface and its initial extent
  guard wait_for_redraw(window, epfd, fd) else { return false; }
  if window.closed { return true; }

  return draw_window(window, epfd, fd, stop);
}

// Keeps the device and presenter alive until the window closes or the parent fails.
//
// **Parameters**
//
// - `window` — Configured parent window.
// - `epfd` — Worker epoll instance.
// - `fd` — Parent display descriptor.
// - `control` — Worker endpoint for scene updates and shutdown.
//
// **Returns**
//
// `true` after a normal close.
// `false` on a connection or rendering failure.
fn draw_window(window: Window&, epfd: i32, fd: i32, control: i32) -> bool {
  var device = render::Device {};
  guard render::open_device(device, window.display, window.surface) else { return false; }
  defer {
    render::close_device(device);
    log::debug("nested", "destroyed device and surface");
  }

  var presenter = render::Presenter {};
  guard render::open_presenter(device, presenter) else { return false; }
  defer render::close_presenter(device, presenter);

  guard send_extent(control, window.output_name, window.width, window.height) else { return false; }
  defer {
    let _ = send_extent(control, window.output_name, 0, 0);
  }

  return present_window(window, epfd, fd, control, device, presenter);
}

// Processes scene and parent changes until shutdown or a failed presentation.
fn present_window(
  window: Window&, epfd: i32, fd: i32, control: i32, device: render::Device&, presenter: render::Presenter&,
) -> bool {
  var recreate = true;
  var initial = true;
  var notify = true;

  var width = window.width;
  var height = window.height;

  while !window.closed {
    if width != window.width || height != window.height {
      width = window.width;
      height = window.height;
      guard send_extent(control, window.output_name, width, height) else { return false; }
    }

    guard render::retire_frame(device, presenter) else { return false; }

    if recreate || window.width != presenter.width || window.height != presenter.height {
      guard render::replace_swapchain(device, presenter, window.width, window.height) else { return false; }
      recreate = false;
    }

    if window.update {
      let wake_ns = window.wake_ns;
      window.wake_ns = 0;
      guard receive_scene(control, device, presenter, wake_ns) else { return false; }
      window.update = false;
      notify = true;
    }

    match render::present_scene(device, presenter) {
      Queued => {
        window.redraw = false;

        if initial {
          let pipeline .= presenter.scene.pipeline;
          guard qput(scene::Limits { width: pipeline.max_width, height: pipeline.max_height }) else { return false; }
          initial = false;
        }

        // return exactly one credit, even across a resize or acquisition retry;
        // a closed control socket signals normal shutdown from the main thread
        if notify && !linux::socket_write(control, [1 as u8]) { return true; }
        notify = false;
      },
      Retry => {},
      Recreate => { recreate = true; },
      Failed => { return false; },
    }

    // park one retired transfer buffer until replacement or shutdown
    if presenter.submitted {
      guard render::retire_render(device, presenter) else { return false; }
      render::park_upload(device, presenter.scene.upload);
    }

    guard wait_for_redraw(window, epfd, fd) else { return false; }
  }

  return true;
}

// Reports the terminal status before waking the server.
//
// **Parameters**
//
// - `fd` — Parent Wayland connection.
// - `stop` — Shutdown socket owned by the worker.
// - `name` - Global name assigned by the owner.
thread_fn worker(fd: i32, stop: i32, name: u32) {
  defer linux::close_fd(stop);

  let ok = run_output(fd, stop, name);
  if !ok { log::error("nested", "parent connection or presentation failed"); }

  qput(WorkerResult {
    success: ok
  });
}

// Starts a worker with exclusive ownership of the connected parent socket.
//
// **Parameters**
//
// - `output` — Empty main thread endpoint.
// - `fd` — Connected display descriptor, consumed on success.
// - `epfd` — Child server epoll instance.
// - `tag` — Reserved tag for worker readiness and shutdown.
//
// **Returns**
//
// `true` once the worker owns the display, `false` if setup failed.
fn start(output: Output&, fd: i32, epfd: i32, tag: u64) -> bool {
  // never reuse a retired global name while clients may still hold bindings
  guard output.name < 0xFFFFFFFF else { return false; }

  // implicit Vulkan layers can open a second display and block outside our shutdown path
  // an empty display prevents libwayland from falling back to wayland-0
  guard linux::unsetenv(WAYLAND_SOCKET[0]) == 0 && linux::setenv(WAYLAND_DISPLAY[0], EMPTY_VALUE[0], 1) == 0 else {
    log::error("nested", "failed to sanitize nested display environment");
    return false;
  }

  var pair: i32[2] = [-1; 2];
  let flags = linux::SOCK_SEQPACKET | linux::SOCK_CLOEXEC;

  guard linux::socketpair(linux::AF_UNIX, flags, 0, pair[0]) == 0 else {
    log::error("nested", "failed to create nested control socketpair");
    return false;
  }

  // retain a stable descriptor to wake a driver blocked on a private Wayland queue
  let interrupt = linux::dup_fd_cloexec(fd, 0);

  guard interrupt >= 0 && linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, pair[0], linux::EPOLLIN, tag) else {
    log::error("nested", "failed to register nested worker channel with epoll");
    linux::close_fd(interrupt);
    linux::close_fd(pair[0]);
    linux::close_fd(pair[1]);
    return false;
  }

  output.interrupt = interrupt;
  output.control = pair[0];
  qlimit<scene::Update>(1);
  output.name = if output.name == 0 { core::FIRST_OUTPUT } else { output.name + 1 };
  output.worker = thread_spawn(worker, fd, pair[1], output.name);

  return true;
}

// Wakes the parent worker and collects its result.
//
// **Parameters**
//
// - `output` — Main thread endpoint, including an unused headless endpoint.
//
// **Returns**
//
// `true` for headless mode or clean shutdown, `false` after a parent failure.
fn stop(output: Output&) -> bool {
  // headless mode never starts a worker thread
  if output.control < 0 { return true; }

  linux::close_fd(output.control);
  output.control = -1;

  let result, finished = qget<WorkerResult>(SHUTDOWN_GRACE_MS);
  if !finished {
    log::warn("nested", "interrupting stalled parent during shutdown");
    linux::shutdown(output.interrupt, linux::SHUT_RDWR);
  }

  linux::close_fd(output.interrupt);
  output.interrupt = -1;
  thread_wait(output.worker);

  // shutdown can win the race with queued updates or an unread initial credit
  loop {
    var pending, found = qpoll<scene::Update>();
    if !found { break; }

    geom::clear_region(pending.damage);
  }

  loop {
    let _, found = qpoll<scene::Limits>();
    if !found { break; }
  }

  return if finished { result.success } else { qget<WorkerResult>().success };
}
