// Dedicated parent worker isolates blocking WSI operations from child dispatch.
namespace nested;

import binary;
import os;

import .swapchain;
import .window;
import src.render.renderer;

// Libc expects a terminating zero even for an empty value.
const WAYLAND_SOCKET = "WAYLAND_SOCKET\0";
const WAYLAND_DISPLAY = "WAYLAND_DISPLAY\0";
const EMPTY_VALUE = "\0";
const SHUTDOWN_GRACE_MS: i64 = 1000;

// Main thread's endpoint. Closing the socket wakes a sleeping worker and vice versa.
struct Output {
  name: u32 = 0,
  device: render::Device = render::Device {},
  control: i32 = -1,
  interrupt: i32 = -1,
  worker: i64 = 0,
  index: i64 = -1,
  pending: bool = false,
  ready: bool = false,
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
  return linux::socket_write(fd, packet);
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
// - `control` — Worker endpoint for image requests and shutdown.
//
// **Returns**
//
// `true` after a normal close.
// `false` on a connection or rendering failure.
fn draw_window(window: Window&, epfd: i32, fd: i32, control: i32) -> bool {
  var device = render::Device {};
  guard render::open_render_device(device, true, window.display, window.surface) else { return false; }
  defer {
    render::close_device(device);
    log::debug("nested", "destroyed device and surface");
  }

  var presenter = Presenter {};
  guard open_presenter(device, presenter) else { return false; }
  defer close_presenter(device, presenter);

  // the main loop borrows the device until it closes the endpoint. on parent loss
  // signal EOF first and drain any racing request before reclaiming GPU objects.
  guard qput(device) else { return false; }
  defer {
    let _ = send_extent(control, window.output_name, 0, 0);
    let _ = linux::shut_write(control);
    var drain: u8[1] = [0];
    while linux::socket_read(control, drain) > 0 {}
  }

  return present_window(window, epfd, fd, control, device, presenter);
}

// Waits for demand, lends one acquired image and presents it after submission.
// The worker and renderer alternate ownership of the queue, including on resize.
fn present_window(
  window: Window&, epfd: i32, fd: i32, control: i32, device: const render::Device&, out: Presenter&,
) -> bool {
  var recreate = true;
  var requested = false;
  var packet: u8[1] = [0];

  while !window.closed {
    if window.update {
      window.update = false;
      guard linux::socket_read(control, packet) == 1 else { return true; }
      guard !requested && packet[0] == 1 else { return false; }
      requested = true;
    }

    if window.configured {
      window.configured = false;
      guard send_extent(control, window.output_name, window.width, window.height) else { return true; }
    }

    window.redraw = requested;
    if requested {
      guard retire_presentation(device, out) else { return false; }
      if recreate || window.width != out.width || window.height != out.height {
        guard replace_swapchain(device, out, window.width, window.height) else { return false; }
        recreate = false;
      }

      var index: u32 = 0;
      var suboptimal = false;
      match acquire_swapchain_image(device.handle, out, log::frame_trace_enabled(), index, suboptimal) {
        Failed => { return false; },
        Retry => {},
        Recreate => { recreate = true; },
        Queued => {
          guard index < out.targets.len else { return false; }
          guard qput(Lease {
            target: out.targets[index as i64], generation: out.out_gen, format: out.format,
            index: index, count: out.targets.len, signal: out.ready, trace: out.trace,
          }) else { return false; }
          out.trace = render::AcquisitionTrace {};
          guard linux::socket_write(control, [1 as u8]) && linux::socket_read(control, packet) == 1 else {
            return true;
          }
          guard packet[0] == 2 else { return false; }
          match present(device, out, index, suboptimal) {
            Queued => {},
            Recreate => {
              recreate = true;
              guard send_extent(control, window.output_name, window.width, window.height) else { return true; }
            },
            _ => { return false; },
          }
          requested = false;
          window.redraw = false;
        },
      }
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

  output.index = -1;
  output.pending = false;
  output.ready = false;
  output.interrupt = interrupt;
  output.control = pair[0];
  qlimit<Lease>(1);
  qlimit<render::Device>(1);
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
  output.device = render::Device {};

  // shutdown may precede delivery of the device or the last target
  let _, _ = qpoll<Lease>();
  let _, _ = qpoll<render::Device>();

  return if finished { result.success } else { qget<WorkerResult>().success };
}
