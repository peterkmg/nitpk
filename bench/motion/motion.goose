// One callback-paced xdg toplevel on the selected Wayland display.
namespace motion;

import binary;
import os;
import std;

import .feedback;
import .fixture;

namespace client = probe_client;

const TIMEOUT_NS: i64 = 2_000_000_000;

// Routes motion events separately from the shared registry and shell handshake.
//
// **Parameters**
//
// - `c` — Client with a single toplevel.
// - `fixture` — Storage awaiting release.
// - `run` — Callback and feedback state.
// - `header` — Target object and opcode.
// - `payload` — Complete event arguments.
//
// **Returns**
//
// True on a handled event, false on malformed or unexpected input or a close.
fn event(c: client::Client&, fixture: Fixture&, run: Run&, header: wire::Header, payload: const u8[:]) -> bool {
  let id = header.object_id;
  let op = header.opcode;
  var reader = binary::reader(payload);
  guard id != 0 else { return false; }

  if id == run.callback {
    let ms, ok = binary::read_u32le(reader);
    guard ok && op == wl::CALLBACK_EVT_DONE && wire::expect_empty(reader) else { return false; }
    run.samples[run.samples.len - 1].callback_ms = ms;
    run.callback = 0;
    return true;
  }
  for &buffer in fixture.buffers {
    if id == buffer.id {
      guard buffer.busy && op == wl::BUFFER_EVT_RELEASE && wire::expect_empty(reader) else { return false; }
      buffer.busy = false;
      return true;
    }
  }
  if id == run.presentation {
    let clock, ok = binary::read_u32le(reader);
    guard ok && op == wp::PRESENTATION_EVT_CLOCK_ID && wire::expect_empty(reader) else { return false; }
    run.clock_id = clock;
    return true;
  }
  if id == run.shm {
    let _, ok = binary::read_u32le(reader);
    return ok && op == wl::SHM_EVT_FORMAT && wire::expect_empty(reader);
  }
  if position(run.outputs, id) >= 0 {
    // only the output object identity is needed for sync_output
    return op == wl::OUTPUT_EVT_GEOMETRY || op == wl::OUTPUT_EVT_MODE;
  }
  if id == c.surfaces[0].wl_id {
    let output, ok = binary::read_u32le(reader);
    guard ok && position(run.outputs, output) >= 0 else { return false; }
    return (op == wl::SURFACE_EVT_ENTER || op == wl::SURFACE_EVT_LEAVE) && wire::expect_empty(reader);
  }
  let index: i64 = {
    let found = run.pending.get(id);
    if found { found } else { -1 }
  };
  if index >= 0 { return feedback_event(run, index, op, reader); }

  guard client::dispatch_event(c, id, op, reader) && !c.surfaces[0].closed else { return false; }
  if id == c.surfaces[0].xdg_id {
    client::ack_configure(c, 0, c.surfaces[0].serial);
  }
  return true;
}

// Requests one pacing signal and, when supported, independent presentation evidence.
//
// **Parameters**
//
// - `c` — Client with staged attach and damage.
// - `run` — Evidence for the current connection.
// - `x` — Left edge in surface coordinates.
//
// **Returns**
//
// True after flushing the commit, false on a pending callback or transport failure.
fn submit(c: client::Client&, run: Run&, x: i32) -> bool {
  guard run.callback == 0 else { return false; }
  let surface = c.surfaces[0].wl_id;
  let callback = client::allocate_id(c);
  wl_req::req_surface_frame(c.tx, surface, callback);
  var sample = Sample {
    x: x,
    ..
  };
  if run.presentation != 0 {
    sample.feedback = client::allocate_id(c);
    sample.outcome = Outcome.Outstanding;
    wp_req::req_presentation_feedback(c.tx, run.presentation, surface, sample.feedback);
    if run.clock_id >= 0 && run.clock_id <= 2147483647 {
      sample.commit_ns = linux::clock_time_ns(run.clock_id as i32);
    }
  }
  client::commit(c, 0);
  guard client::flush_once(c) == client::FlushStatus.Flushed else { return false; }

  run.callback = callback;
  if sample.feedback != 0 { run.pending.insert(sample.feedback, run.samples.len); }
  run.samples.push(sample);
  return true;
}

// Waits for configure, pacing and free storage under one deadline per commit.
//
// **Parameters**
//
// - `c` — Client with the initial empty commit staged.
// - `fixture` — Initialized storage.
// - `run` — Evidence and bound objects.
// - `fd` — Writable SHM backing.
// - `count` — Number of content commits.
//
// **Returns**
//
// True at the final callback, false on timeout or a failed event or commit.
fn animate(c: client::Client&, fixture: Fixture&, run: Run&, fd: i32, count: i64) -> bool {
  let epfd = linux::epoll_create();
  guard epfd >= 0 else { return false; }
  defer linux::close_fd(epfd);
  guard linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, c.fd, linux::EPOLLIN, 0) else { return false; }

  var frame: u8[>..] = [];
  var deadline = clock_ns() + TIMEOUT_NS;
  loop {
    if run.callback == 0 && c.surfaces[0].configure_count > 0 {
      if run.samples.len == count { return true; }
      if free_slot(fixture) >= 0 {
        guard draw(c, fixture, fd) && submit(c, run, fixture.x) else { return false; }
        deadline = clock_ns() + TIMEOUT_NS;
      }
    }

    let header, ok = client::receive(c, frame, epfd, deadline);
    if clock_ns() >= deadline {
      if run.callback != 0 {
        print("timeout waiting for wl_surface.frame callback on commit ", run.samples.len);
      } else if c.surfaces[0].configure_count == 0 {
        print("timeout waiting for xdg_surface.configure");
      } else {
        print("timeout waiting for wl_buffer.release");
      }
      return false;
    }
    guard ok && io::fd_count(c.rx_fds) == 0 && event(c, fixture, run, header, frame) else {
      print("motion event failed id=", header.object_id, " op=", header.opcode, " error=", c.error_code);
      return false;
    }
  }
}

// Runs the fixed fixture and prints raw records at the last callback or early failure.
//
// **Parameters**
//
// - `count` — Number of paced content commits.
//
// **Returns**
//
// True on completion, false on missing prerequisites or a failed run.
fn run_motion(count: i64) -> bool {
  var c = client::Client {};
  guard client::connect(c) else { return false; }
  defer client::disconnect(c);
  guard c.shm_global != 0 else {
    print("motion unavailable: missing wl_shm");
    return false;
  }

  var run = Run {};
  run.shm = client::allocate_id(c);
  let version = min(c.shm_version, wl::SHM_VERSION);
  wl_req::req_registry_bind(c.tx, c.registry, c.shm_global, wl::SHM_INTERFACE, version, run.shm);
  if c.presentation_global != 0 {
    run.presentation = client::allocate_id(c);
    wl_req::req_registry_bind(c.tx, c.registry, c.presentation_global, wp::PRESENTATION_INTERFACE, 1, run.presentation);
  }
  for global in c.output_globals {
    let output = client::allocate_id(c);
    wl_req::req_registry_bind(c.tx, c.registry, global, wl::OUTPUT_INTERFACE, 1, output);
    run.outputs.push(output);
  }

  let name = "nitpk-motion\0";
  let fd = linux::memfd_create(name[0], linux::MFD_CLOEXEC);
  guard fd >= 0 else { return false; }
  defer linux::close_fd(fd);

  var fixture = Fixture {};
  guard create_buffers(c, fixture, run.shm, fd) else { return false; }
  if version >= wl::SHM_REQ_RELEASE_SINCE { wl_req::req_shm_release(c.tx, run.shm); }
  let slot = client::create_toplevel(c);
  client::commit(c, slot);
  let ok = animate(c, fixture, run, fd, count);
  report(run);
  return ok;
}
