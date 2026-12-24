// Xdg parent window, configured independently of the compositor's child protocol.
namespace nested;

import os;

import .input;
import native.wayland.wayland_client;
import src.log.log;
import src.platform.os;

const TAG_DISPLAY: u64 = 1;
const TAG_STOP: u64 = 2;
const RETRY_MS: i32 = 8;

// Reason the parent worker woke after preparing a display read.
enum Wake {
  Readable,
  Retry,
  Stop,
  Failed,
}

// Parent proxies and size negotiated by the last configure.
struct Window {
  control: i32 = -1,
  output_name: u32 = 0,
  display: u64 = 0,
  display_events: u32 = platform::POLL_IN,
  registry: u64 = 0,
  callback: u64 = 0,
  compositor: u64 = 0,
  wm: u64 = 0,
  surface: u64 = 0,
  role: u64 = 0,
  top: u64 = 0,
  pending_width: i32 = 0,
  pending_height: i32 = 0,
  width: u32 = DEFAULT_WIDTH,
  height: u32 = DEFAULT_HEIGHT,
  calibrate: bool = true,
  title: u8[TITLE_CAP] = default<u8[TITLE_CAP]>(),
  configured: bool = false,
  redraw: bool = false,
  closed: bool = false,
  devices: Devices = Devices {},
}

// Drops local proxies immediately before disconnect, after destroying the Vulkan surface.
//
// **Parameters**
//
// - `window` — Complete or partially constructed parent connection.
fn close_window(window: Window&) {
  let proxies = [
    window.devices.pointer, window.devices.keyboard, window.devices.seat,
    window.top, window.role, window.surface, window.wm, window.compositor, window.callback, window.registry,
  ];

  for proxy in proxies {
    if proxy != 0 {
      parent::destroy(proxy);
    }
  }

  parent::disconnect(window.display);
  log::debug("nested", "disconnected parent");
}

// Creates the role and requests the first configure without attaching a buffer.
//
// **Parameters**
//
// - `window` — Parent after receiving the initial registry globals.
//
// **Returns**
//
// `true` after the initial commit, `false` on missing globals or proxy allocation failure.
fn create_window(window: Window&) -> bool {
  guard window.compositor != 0 && window.wm != 0 else {
    log::error("nested", "parent requires wl_compositor and xdg_wm_base");
    return false;
  }

  window.surface = parent::surface(window.compositor);
  guard window.surface != 0 else { return false; }

  window.role = parent::xdg_surface(window.wm, window.surface);
  guard window.role != 0 else { return false; }

  window.top = parent::toplevel(window.role);
  guard window.top != 0 else { return false; }

  parent::title(window.top, window.title[0]);
  parent::commit(window.surface);

  return true;
}

// Flushes any coalesced pointer motion before a non-motion event, releasing a carried keymap FD
// if forwarding fails.
fn flush_motion_before(window: Window&, event: const parent::Event&) -> bool {
  let needs_flush = event.kind != parent::MOTION && (event.kind != parent::FRAME || window.devices.scroll.len > 0);
  if !needs_flush { return true; }
  if window.flush_motion() { return true; }

  if event.kind == parent::KEYMAP {
    platform::close_fd(event.width);
  }

  return false;
}

// Applies one parent window or registry event, returning `false` on fatal setup or input failure.
fn apply_parent_event(window: Window&, event: const parent::Event&) -> bool {
  match event.kind {
    parent::COMPOSITOR => {
      if window.compositor == 0 {
        window.compositor = parent::compositor(window.registry, event.serial, 1);
      }
    },
    parent::WM_BASE => {
      if window.wm == 0 {
        window.wm = parent::wm_base(window.registry, event.serial, 1);
      }
    },
    parent::DONE => {
      parent::destroy(window.callback);
      window.callback = 0;
      return window.create_window();
    },
    parent::PING => {
      parent::pong(window.wm, event.serial);
    },
    parent::SIZE => {
      window.pending_width = event.width;
      window.pending_height = event.height;
    },
    parent::CONFIGURE => {
      if window.pending_width > 0 { window.width = window.pending_width as u32; }
      if window.pending_height > 0 { window.height = window.pending_height as u32; }

      parent::ack(window.role, event.serial);
      window.configured = true;
      window.redraw = true;

      log::debug("nested", "parent configure") {
        it.uint("width", window.width).uint("height", window.height).uint("serial", event.serial);
      };
    },
    parent::CLOSE => {
      log::info("nested", "parent requested window close");
      window.closed = true;
    },
    _ => { return window.parent_input(event); },
  }

  return true;
}

// Drains copied listener data, applying toplevel sizes only at xdg_surface.configure.
//
// **Parameters**
//
// - `window` — Parent connection and staged geometry.
//
// **Returns**
//
// `true` when the queue is empty or close was requested.
// `false` on protocol, connection or window setup failure.
fn dispatch_pending(window: Window&) -> bool {
  loop {
    var event = parent::Event {};

    let count = parent::dispatch(window.display, event);
    if count <= 0 {
      return count == 0 && window.flush_motion();
    }

    if event.kind == 0 { continue; }

    guard window.flush_motion_before(event) else { return false; }
    guard window.apply_parent_event(event) else { return false; }

    if window.closed { return true; }
  }
}

// Flushes pending requests and waits for the display or the stop socket.
//
// **Parameters**
//
// - `window` — Parent connection, registered display events and redraw state.
// - `epfd` — Worker epoll instance.
// - `fd` — Display file descriptor.
//
// **Returns**
//
// `Readable` for incoming events.
// `Retry` for a writable socket, timeout or interrupted wait.
// `Stop` when the compositor requests shutdown.
// `Failed` on a lost connection or system error.
fn poll_parent(window: Window&, epfd: i32, fd: i32) -> Wake {
  var mask = platform::POLL_IN;

  if parent::flush(window.display) < 0 {
    guard platform::is_would_block() else { return Wake.Failed; }
    mask = mask | platform::POLL_OUT;
  }

  if mask != window.display_events {
    guard platform::poll_mod(epfd, fd, mask, TAG_DISPLAY) else { return Wake.Failed; }
    window.display_events = mask;
  }

  var events = default<platform::PollEvent[2]>();

  let timeout = if window.redraw { RETRY_MS } else { -1 };
  let count = platform::poll_wait(epfd, events, timeout);
  guard count >= 0 else { return Wake.Failed; }

  var wake = Wake.Retry;
  for event in events[..count as i64] {
    if event.tag == TAG_STOP { return Wake.Stop; }

    if (event.events & (platform::POLL_HUP | platform::POLL_ERR)) != 0 {
      wake = Wake.Failed;
    } else if (event.events & platform::POLL_IN) != 0 {
      wake = Wake.Readable;
    }
  }

  return wake;
}

// Pairs each prepared display read with exactly one read or cancellation.
//
// **Parameters**
//
// - `window` — Parent connection, marked closed on a stop request.
// - `epfd` — Worker epoll instance.
// - `fd` — Display file descriptor.
//
// **Returns**
//
// `true` for pending events, a retry or shutdown.
// `false` on a failed flush, poll or read.
fn wait_events(window: Window&, epfd: i32, fd: i32) -> bool {
  let display = window.display;

  // the driver may have queued events during presentation
  if parent::prepare_read(display) != 0 { return platform::is_would_block(); }

  let wake = window.poll_parent(epfd, fd);
  if wake == Wake.Readable {
    return parent::read_events(display) == 0;
  }

  parent::cancel_read(display);

  if wake == Wake.Stop {
    window.closed = true;
  }

  return wake != Wake.Failed;
}

// Services the queue until a configure or shutdown.
//
// **Parameters**
//
// - `window` — Parent window and pending redraw state.
// - `epfd` — Worker epoll instance.
// - `fd` — Display file descriptor.
//
// **Returns**
//
// `true` when the caller can draw or the window has closed.
// `false` on connection, protocol or setup failure.
fn wait_for_redraw(window: Window&, epfd: i32, fd: i32) -> bool {
  loop {
    guard window.wait_events(epfd, fd) else { return false; }
    if window.closed { return true; }

    guard window.dispatch_pending() else { return false; }
    if window.closed || window.redraw { return true; }
  }
}

// Resolves an explicit parent independently of WAYLAND_SOCKET and WAYLAND_DISPLAY.
//
// **Parameters**
//
// - `runtime_dir` — Directory for relative display names.
// - `display` — Nonempty display name or absolute path.
//
// **Returns**
//
// Connected socket descriptor or -1 on failure.
fn connect_display(runtime_dir: const u8[:], display: const u8[:]) -> i32 {
  if display[0] == '/' {
    return platform::unix_connect(display);
  }

  var path: u8[>..] = [];
  path.append(runtime_dir);
  path.push('/');
  path.append(display);

  return platform::unix_connect(path);
}
