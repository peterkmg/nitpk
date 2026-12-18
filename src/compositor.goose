// Compositor startup and shutdown.
namespace compositor;

import os;

import .cli.parse;
import .core.dispatch;
import .core.state;
import .log.log;
import .render.backends.nested.adapter;
import .render.backends.offscreen;
import .render.renderer;
import .runtime.event_loop;
import .wire.server;
import native.linux;

// Signals compositor readiness by writing "<socket_name>\n" to fd when readiness reporting is enabled.
//
// **Parameters**
//
// - `fd` — Open readiness pipe descriptor, or a negative value when --ready-fd was not passed.
// - `socket_name` — Listening Wayland socket name written to the readiness pipe.
//
// **Returns**
//
// `true` if readiness was disabled or written in full.
// `false` on write error.
fn notify_ready(fd: i32, socket_name: const u8[:]) -> bool {
  // readiness signaling is disabled when --ready-fd was not passed
  if fd < 0 { return true; }

  var line: u8[..wire::MAX_SOCKET_NAME + 1] = [];
  line.append(socket_name);
  line.push('\n');

  return linux::write_fd(fd, line);
}

// Validates startup preconditions, acquires --ready-fd, and opens the Wayland server and optional nested worker.
// Closes and unlinks the server if startup fails so the caller never leaks resources.
//
// **Parameters**
//
// - `srv` — Server state initialized with open epoll, signalfd, lock, and listening descriptors.
// - `output` — Optional parent worker endpoint.
// - `opts` — Parsed CLI options supplying socket_name and optional ready_fd.
// - `ready_fd` — Receives the acquired `--ready-fd` descriptor (or `-1`) so the caller can signal readiness
//   after any standalone GPU output initialization succeeds.
//
// **Returns**
//
// `true` if the server is listening (caller must signal and close `ready_fd`).
// `false` on any startup failure.
fn start_server(srv: wire::Server&, output: nested::Output&, opts: const cli::Options&, ready_fd: i32&) -> bool {
  ready_fd = -1;
  var fd: i32 = -1;
  if opts.ready_fd >= 0 {
    // acquire --ready-fd before opening server descriptors so fd numbers cannot collide
    fd = linux::take_ready_fd(opts.ready_fd);

    guard fd >= 0 else {
      log::error("compositor", "invalid --ready-fd descriptor");
      return false;
    }
  }

  defer linux::close_fd(fd);

  var runtime_dir: u8[>..] = [];

  guard env("XDG_RUNTIME_DIR", runtime_dir) && runtime_dir.len > 0 else {
    log::error("compositor", "XDG_RUNTIME_DIR is not set");
    return false;
  }

  // connect before binding our listener, even if the caller supplied an absolute alias
  var parent_fd: i32 = -1;
  defer linux::close_fd(parent_fd);

  if opts.display.len != 0 {
    parent_fd = nested::connect_display(runtime_dir, opts.display);

    guard parent_fd >= 0 else {
      log::error("nested", "failed to connect to parent display");
      return false;
    }
  }

  guard wire::open_server(srv, runtime_dir, opts.socket_name) else {
    return false;
  }

  if parent_fd >= 0 {
    // unwind the open Wayland server if spawning the parent worker fails
    guard nested::start(output, parent_fd, srv.epfd, wire::TAG_PARENT) else {
      log::error("nested", "failed to start parent output worker");
      wire::close_server(srv);
      return false;
    }

    parent_fd = -1;
  }

  ready_fd = fd;
  fd = -1;
  return true;
}

// Signals readiness and closes `ready_fd`, logging the listening socket on success.
fn signal_ready(ready_fd: i32&, socket_name: const u8[:]) -> bool {
  let fd = ready_fd;
  ready_fd = -1;
  defer linux::close_fd(fd);

  guard notify_ready(fd, socket_name) else {
    log::error("compositor", "failed to signal readiness");
    return false;
  }

  log::info("compositor", "listening") {
    it.str("socket", socket_name);
  };

  return true;
}

// Prints final compositor object, client, SHM, and batch counters for `--log-stats`.
//
// **Parameters**
//
// - `srv` — Wire server owning client and wire object counts.
// - `state` — Core state owning entity, SHM, and frame batch counts.
fn print_stats(srv: wire::Server&, state: core::State&) {
  print(
    "nitpk stats: live_core_objects=",
    core::object_count(state),
    " live_wire_objects=",
    wire::object_count(srv),
    " live_clients=",
    srv.live_clients,
    " copied_bytes=",
    state.shm.total_copied_bytes,
    " retained_bytes=",
    state.shm.total_copy_bytes,
    " batches=",
    state.live_frame_batches,
    " direct_copies=",
    state.direct_slots.direct_copies,
    " direct_repairs=",
    state.direct_slots.direct_repairs,
    " repair_bytes=",
    state.direct_slots.repair_bytes,
    " live_fds=",
    state.shm.live_fds,
    " backing=",
    state.shm.total_backing_bytes,
  );
}

// Child listener readiness and the optional parent endpoint have the same startup lifetime.
struct Startup {
  ready_fd: i32 = -1,
  parent: nested::Output = nested::Output {},
}

// Only startup, target acquisition and shutdown depend on the selected output.
fn serve(
  srv: wire::Server&, rx_pool: slice_pool<u8>&, tx_pool: slice_pool<u8>&,
  state: core::State&, opts: const cli::Options&, startup: Startup&,
) -> bool {
  let output .= startup.parent;
  let standalone_mode = opts.offscreen_width > 0;
  var device = render::Device {};
  var renderer = render::Renderer {};

  // nested devices are borrowed until the worker is stopped
  if standalone_mode {
    guard render::open_render_device(device) else { return false; }
    guard offscreen::open_output(device, renderer, state, opts.offscreen_width, opts.offscreen_height) else {
      render::close_device(device);
      return false;
    }
  }

  var served = false;
  if signal_ready(startup.ready_fd, opts.socket_name) {
    served = runtime::run_with_output(srv, rx_pool, tx_pool, state, standalone_mode || output.control >= 0) {
      s,
      st,
      rt => {
        if standalone_mode {
          offscreen::service(device, renderer, s, tx_pool, st, rt)
        } else if output.control >= 0 {
          nested::service(output, renderer, s, tx_pool, st, rt)
        } else { true }
      }
    };
  }

  log::info("compositor", "shutting down") {
    it.int("clients", srv.live_clients);
  };
  if renderer.active {
    if standalone_mode {
      render::close_renderer(device, renderer, srv.epfd, state);
    } else {
      render::close_renderer(output.device, renderer, srv.epfd, state);
    }
  }
  if standalone_mode { render::close_device(device); }
  let stopped = nested::stop(output);
  return served && stopped;
}

// Runs the compositor until shutdown, closing clients before their backing pools.
//
// **Returns**
//
// Process exit status (0 on clean shutdown, 1 on CLI, startup, parent or fatal epoll error).
fn run() -> i32 {
  var opts = cli::Options {};

  let argv = args();

  // if CLI arguments are invalid, print usage to stderr and exit with status 1
  guard cli::parse(argv, opts) else {
    write_stderr(cli::USAGE);
    write_stderr(cli::USAGE_OPTS);
    return 1;
  }

  log::init_from_env();
  if opts.has_log_level { log::set_level(opts.log_level); }
  if opts.trace_frames { log::set_frame_trace(true); }

  // separate rx_pool and tx_pool roots keep rx decoder slices disjoint from tx growth
  var srv = wire::Server {};
  var rx_pool = slice_pool<u8> {};
  var tx_pool = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};

  let standalone_mode = opts.offscreen_width > 0 && opts.offscreen_height > 0;
  state.seat.enabled = opts.display.len != 0;
  defer core::close_keyboard(state.seat);
  if opts.display.len != 0 || standalone_mode {
    state.pixels .= pixels;
    srv.allow_client_fds = true;
  }

  let ok = {
    var startup = Startup {};
    guard start_server(srv, startup.parent, opts, startup.ready_fd) else { return 1; }
    defer linux::close_fd(startup.ready_fd);

    // tear down active clients before closing server so epoll and wire tables stay valid
    defer {
      for &client, i in srv.clients {
        if client.active {
          core::disconnect_client(srv, rx_pool, tx_pool, state, i as i32);
        }
      }

      wire::close_server(srv);
    }

    serve(srv, rx_pool, tx_pool, state, opts, startup)
  };

  if opts.log_stats {
    print_stats(srv, state);
  }

  return if ok { 0 } else { 1 };
}
