// Compositor startup, compile-time-specialized backend sessions, event loop, and stats reporting for nitpk.
namespace nitpk;

import os;
import slice_pool;

import .cli.parse;
import .config.command;
import .config.reload;
import .control.command;
import .titles.cache;
import .wm;
import libnit;

const TAG_SHUTDOWN: u64 = server::TAG_USER_BASE + 1;
const WAYLAND_SOCKET_ENV = "WAYLAND_SOCKET\0";
const WAYLAND_DISPLAY_ENV = "WAYLAND_DISPLAY\0";
const EMPTY_ENV = "\0";

// Groups specialized backend, renderer, WM, and signal handles passed into `serve_loop`.
struct LoopTargets<B, R> {
  b: B&,
  renderer: R&,
  compositor: wm::Nitpk&,
  sig_fd: i32,
  reload: config::Reload&,
  hub: control::Hub&,
}

// Duplicates the launcher-supplied readiness descriptor with close-on-exec and closes the original.
fn take_ready_fd(fd: i32) -> i32 {
  guard fd >= 0 else { return -1; }

  let copy = platform::dup_fd_cloexec(fd, 0);
  if copy >= 0 {
    platform::close_fd(fd);
  }

  return copy;
}

// Acquires optional `--ready-fd` and validates `XDG_RUNTIME_DIR` before opening sockets.
fn acquire_startup(opts: const cli::Options&, ready_fd: i32&, runtime_dir: u8[>..]&) -> bool {
  ready_fd = -1;
  if opts.ready_fd >= 0 {
    // acquire --ready-fd before opening server descriptors so fd numbers cannot collide
    let fd = take_ready_fd(opts.ready_fd);
    guard fd >= 0 else {
      log::error("nitpk", "invalid --ready-fd descriptor");
      return false;
    }

    ready_fd = fd;
  }

  guard env("XDG_RUNTIME_DIR", runtime_dir) && runtime_dir.len > 0 else {
    log::error("nitpk", "XDG_RUNTIME_DIR is not set");
    return false;
  }

  return true;
}

// Signals compositor readiness by writing "<socket_name>\n" to `fd` and closing it.
fn signal_ready(ready_fd: i32&, socket_name: const u8[:]) -> bool {
  let fd = ready_fd;
  ready_fd = -1;
  defer platform::close_fd(fd);

  if fd >= 0 {
    var line: u8[..server::MAX_SOCKET_NAME + 1] = [];
    line.append(socket_name);
    line.push('\n');

    guard platform::write_fd(fd, line) else {
      log::error("nitpk", "failed to signal readiness");
      return false;
    }
  }

  log::info("nitpk", "listening") {
    it.str("socket", socket_name);
  };

  return true;
}

// Logs final compositor object, client, SHM, and batch counters for `--log-stats`.
fn log_stats(srv: server::Server&, state: wayland::State&) {
  let _ = log::write_record("nitpk stats:") {
    it.int("live_core_objects", state.object_count())
      .int("live_wire_objects", srv.object_count())
      .int("live_clients", srv.live_clients)
      .uint("copied_bytes", state.shm.total_copied_bytes)
      .int("retained_bytes", state.shm.total_copy_bytes)
      .int("batches", state.frame_batches.live)
      .uint("direct_copies", state.direct_slots.direct_copies)
      .uint("direct_repairs", state.direct_slots.direct_repairs)
      .uint("repair_bytes", state.direct_slots.repair_bytes)
      .int("live_fds", state.shm.live_fds)
      .int("backing", state.shm.total_backing_bytes)
      .uint("dma_imports", state.dma_imports)
      .uint("dma_failures", state.dma_failures)
      .int("dma_peak", state.dma_peak)
      .int("dma_bytes", state.dma_bytes)
      .int("dma_planes", state.dma_pending_fds);
  };
}

// Builds a backend configuration record from parsed CLI options.
fn backend_config(opts: const cli::Options&) -> backend::BackendConfig {
  return backend::BackendConfig {
    display: opts.display[..],
    offscreen_width: opts.offscreen_width,
    offscreen_height: opts.offscreen_height,
    title: "nitpk",
    gpu_calibration: opts.gpu_calibration,
    ..
  };
}

// Logs active client count and closes the specialized backend and renderer cleanly.
fn shutdown_backend<B, R>(
  b: B&,
  renderer: R&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) -> bool {
  log::info("nitpk", "shutting down") {
    it.int("clients", srv.live_clients);
  };

  return b.close(renderer, srv, tx, state);
}

// Dispatches the shell's descriptors before servicing the backend.
fn handle_user_fd<B, R>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  targets: LoopTargets<B, R> & ,
  tag: u64
) {
  if tag == TAG_SHUTDOWN {
    if platform::drain_signal(targets.sig_fd) {
      log::info("nitpk", "received shutdown signal");
      srv.running = false;
    }
  } else if tag == titles::TAG_TITLE {
    targets.compositor.titles.receive(state, targets.compositor.active);
  } else if tag >= control::LISTENER {
    targets.hub.handle(srv, tx, state, tag, targets.compositor.metadata);
  } else {
    targets.reload.handle(targets.compositor.active, tag);
    targets.compositor.apply_style(srv, tx, state);
  }
}

// Polls the reactor and services the backend until shutdown or failure.
fn dispatch_events<B, R, OnWindow, Drain>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
  targets: LoopTargets<B, R> & ,
) -> bool {
  let compositor .= targets.compositor;
  var after_tick = false;

  while srv.running {
    let polled = reactor::poll_and_dispatch(srv, rx, tx, state, rt, after_tick, Drain, OnWindow) {
      tag,
      _ => srv.handle_user_fd(tx, state, targets, tag)
    };

    guard polled else { return false; }
    if !srv.running { break; }

    const if !same<B, backend::Headless> {
      compositor.titles.schedule(srv, state, compositor.active, compositor.metadata);
    }

    let serviced = targets.b.service(targets.renderer, srv, tx, state, rt) {
      s,
      out_tx,
      st,
      ev: backend::InputEvent => wm::on_input(compositor, s, out_tx, st, ev)
    };

    guard serviced else { return false; }

    reactor::flush_and_tick(srv, rx, tx, state, rt, OnWindow);
    if targets.hub.readers > 0 { targets.hub.observe(state, compositor.metadata); }

    // no window or client changes between this tick and the next poll
    after_tick = true;
  }

  return true;
}

// Runs the session and tears down clients, completions, and workers even if dispatch fails.
fn serve_loop<B, R, OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
  targets: LoopTargets<B, R> & ,
) -> bool {
  const if !same<B, backend::Headless> {
    if state.pixels {
      let _ = state.start_shm_workers(srv.epfd);
    }
  }

  let ok = srv.dispatch_events(rx, tx, state, rt, targets, OnWindow) {
    s,
    in_rx,
    out_tx,
    st,
    slot,
    prior_bytes =>
      wayland::drain_requests(s, in_rx, out_tx, st, slot, prior_bytes, OnWindow)
  };

  srv.running = false;
  for &client, i in srv.clients {
    if client.active {
      wayland::disconnect_client(srv, rx, tx, state, i as i32, OnWindow);
    }
  }

  reactor::retire_all_completions(state, rt);

  var workers_ok = true;
  const if !same<B, backend::Headless> {
    workers_ok = wayland::stop_shm_workers(srv, state);
    if !workers_ok { log::warn("nitpk", "SHM worker shutdown timed out"); }
  }

  return ok && workers_ok;
}

// Sanitizes parent Wayland env vars for nested mode so implicit Vulkan layers cannot deadlock.
fn sanitize_nested_env() -> bool {
  guard platform::unset_env(WAYLAND_SOCKET_ENV) && platform::set_env(WAYLAND_DISPLAY_ENV, EMPTY_ENV) else {
    log::error("nitpk", "failed to sanitize nested display environment");
    return false;
  }

  return true;
}

// Runs the opened server loop and closes the backend, reporting whether both succeeded.
fn serve_opened_session<B, R>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  targets: LoopTargets<B, R> & ,
  ready_ok: bool,
) -> bool {
  var rt = reactor::Loop {};
  var served = false;

  if ready_ok {
    const if !same<B, backend::Headless> { rt.repaint.restricted = true; }

    // capturing this reference avoids extra loads in surface dispatch
    let wm_state .= targets.compositor;
    served = srv.serve_loop(rx, tx, state, rt, targets) {
      s,
      out_tx,
      st,
      ev: wayland::WindowEvent => wm::on_window(wm_state, s, out_tx, st, ev)
    };
  }

  let stopped = targets.b.shutdown_backend(targets.renderer, srv, tx, state);
  return served && stopped;
}

// Register the shell endpoints after opening the private Wayland runtime directory.
fn start_controls(
  hub: control::Hub&,
  srv: server::Server&,
  sig_fd: i32,
  runtime_dir: const u8[:],
  name: const u8[:],
) -> bool {
  guard reactor::add_user_fd(srv, sig_fd, platform::POLL_IN, TAG_SHUTDOWN) else {
    log::error("nitpk", "failed to register shutdown signalfd");
    return false;
  }

  guard hub.start(srv, runtime_dir, name) else {
    log::error("control", "failed to open control socket");
    return false;
  }

  return true;
}

// Lays out compositor protocol/loop state and runs nitpk's specialized session for `(b, renderer)`
// with zero runtime backend branching.
fn run_session<B, R>(
  opts: const cli::Options&,
  ready_fd: i32&,
  runtime_dir: const u8[:],
  b: B&,
  renderer: R&,
) -> bool {
  var compositor = wm::Nitpk {};
  defer compositor.titles.stop();
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};

  var reload = config::Reload {};
  defer reload.stop();
  guard reload.prepare(compositor.active, opts.config_path) else { return false; }

  compositor.apply_style(srv, tx, state);

  let bcfg = opts.backend_config();
  const if same<B, backend::Nested> {
    state.enable_seat("nested");
    state.seat.clipboard.enabled = true;
  }

  const if !same<B, backend::Headless> {
    guard wayland::enable_shm(srv, state, pixels) else { return false; }
  }

  defer state.seat.close_keyboard();

  let ok = {
    // connect to any parent display before masking SIGINT/SIGTERM so a stalled parent stays interruptible
    guard b.prepare(bcfg, runtime_dir) else { return false; }
    defer b.cleanup_prepared();

    let sig_fd = platform::open_shutdown_signal_fd();
    guard sig_fd >= 0 else {
      log::error("nitpk", "failed to create shutdown signalfd");
      return false;
    }
    defer platform::close_fd(sig_fd);

    const if same<B, backend::Nested> {
      guard sanitize_nested_env() else { return false; }
    }

    guard srv.open_server(runtime_dir, opts.socket_name) else { return false; }
    defer srv.close_server();

    var hub = control::Hub { stats: opts.log_stats, .. };
    defer hub.stop();
    guard hub.start_controls(srv, sig_fd, runtime_dir, opts.socket_name) else { return false; }
    guard reload.start(srv) else { return false; }
    guard backend::open(b, renderer, srv, state, bcfg) else { return false; }

    var targets = LoopTargets<B, R> {
      b: b,
      renderer: renderer,
      compositor: compositor,
      sig_fd: sig_fd,
      reload: reload,
      hub: hub,
    };

    srv.serve_opened_session(rx, tx, state, targets, signal_ready(ready_fd, opts.socket_name))
  };

  if opts.log_stats {
    srv.log_stats(state);
  }

  return ok;
}

// Acquires startup descriptors and dispatches once into a compile-time-specialized backend session.
fn run_compositor(opts: const cli::Options&) -> bool {
  platform::ignore_sigpipe();

  var ready_fd: i32 = -1;
  var runtime_dir: u8[>..] = [];
  defer platform::close_fd(ready_fd);
  guard opts.acquire_startup(ready_fd, runtime_dir) else { return false; }

  return match opts.backend_type {
    Headless => {
      var b = backend::Headless {};
      var renderer = backend::NoRenderer {};
      opts.run_session(ready_fd, runtime_dir, b, renderer)
    },
    Offscreen => {
      var b = backend::Offscreen {};
      var renderer = render::Renderer {};
      opts.run_session(ready_fd, runtime_dir, b, renderer)
    },
    Nested => {
      var b = backend::Nested {};
      var renderer = render::Renderer {};
      opts.run_session(ready_fd, runtime_dir, b, renderer)
    },
  };
}

// Parses CLI options, applies environment defaults, configures typed logging, and runs the compositor.
fn run() {
  var opts = cli::Options {};
  let argv = args();
  if argv.len >= 2 && argv[1] == "msg" {
    exit(if control::command(argv) { 0 } else { 1 });
    return;
  }
  if argv.len >= 2 && argv[1] == "config" {
    exit(if config::command(argv) { 0 } else { 1 });
    return;
  }

  // if CLI arguments are invalid, print usage to stderr and exit with status 1
  guard cli::parse(argv, opts) else {
    write_stderr(cli::USAGE);
    write_stderr(cli::USAGE_OPTS);
    exit(1);
    return;
  }

  opts.apply_env();
  if opts.config_path.len == 0 {
    var path: u8[>..] = [];
    if env("NITPK_CONFIG", path) {
      guard path.len < config::MAX_PATH else {
        write_stderr("NITPK_CONFIG path too long\n");
        exit(1);
        return;
      }
      opts.config_path.append(path);
    }
  }

  log::start_clock();
  log::set_level(opts.log_level);
  log::set_frame_trace(opts.trace_frames);

  exit(if opts.run_compositor() { 0 } else { 1 });
}
