// Compositor startup and shutdown.
namespace compositor;

import os;

import .cli.parse;
import .core.dispatch;
import .core.state;
import .log.log;
import .render.nested.output;
import .render.standalone;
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

// Runs the standalone single-thread Vulkan offscreen output directly inside the main epoll loop,
// signaling `--ready-fd` only after GPU device and output initialization succeed.
fn run_standalone(
  srv: wire::Server&,
  rx_pool: slice_pool<u8>&,
  tx_pool: slice_pool<u8>&,
  state: core::State&,
  opts: const cli::Options&,
  ready_fd: i32&,
) -> bool {
  var device = render::Device {};
  guard render::open_standalone_device(device) else { return false; }
  defer render::close_device(device);

  var out = render::StandaloneOutput {};
  guard render::open_standalone_output(device, out, state, opts.offscreen_width, opts.offscreen_height) else {
    return false;
  }
  defer render::close_standalone_output(device, out, srv.epfd, state);

  guard signal_ready(ready_fd, opts.socket_name) else { return false; }

  let served = runtime::run_with_output(srv, rx_pool, tx_pool, state, -1, true) {
    s,
    st,
    loop_rt => render::service_standalone(device, out, s, tx_pool, st, loop_rt)
  };

  log::info("compositor", "shutting down") {
    it.int("clients", srv.live_clients);
  };

  return served;
}

// Runs the headless or nested event loop until shutdown.
fn run_nested(
  srv: wire::Server&,
  rx_pool: slice_pool<u8>&,
  tx_pool: slice_pool<u8>&,
  state: core::State&,
  output: nested::Output&,
) -> bool {
  let served = runtime::run(srv, rx_pool, tx_pool, state, output.control);

  log::info("compositor", "shutting down") {
    it.int("clients", srv.live_clients);
  };

  let stopped = nested::stop(output);
  return served && stopped;
}

// Runs the full compositor lifecycle: parses CLI flags, allocates root I/O pools and state,
// starts the Wayland socket server, drives the epoll loop until shutdown, tears down all
// live clients in order, and prints object/client leak stats when --log-stats is set.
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
  if opts.display.len != 0 || standalone_mode {
    state.pixels .= pixels;
    srv.allow_client_fds = true;
  }

  let ok = {
    var output = nested::Output {};
    var ready_fd: i32 = -1;

    // startup failure exits immediately with status 1 without entering teardown
    guard start_server(srv, output, opts, ready_fd) else { return 1; }
    defer linux::close_fd(ready_fd);

    // tear down active clients before closing server so epoll and wire tables stay valid
    defer {
      for &client, i in srv.clients {
        if client.active {
          core::disconnect_client(srv, rx_pool, tx_pool, state, i as i32);
        }
      }

      wire::close_server(srv);
    }

    if standalone_mode {
      run_standalone(srv, rx_pool, tx_pool, state, opts, ready_fd)
    } else if !signal_ready(ready_fd, opts.socket_name) {
      let _ = nested::stop(output);
      false
    } else {
      run_nested(srv, rx_pool, tx_pool, state, output)
    }
  };

  if opts.log_stats {
    print_stats(srv, state);
  }

  return if ok { 0 } else { 1 };
}
