// One parser worker and one pending generation. Reload bursts coalesce without losing the latest request.
namespace config;

import os;

import .command;
import libnit;

const TAG_RELOAD: u64 = server::TAG_USER_BASE + 2;
const TAG_RESULT: u64 = server::TAG_USER_BASE + 3;

struct Reload {
  path: u8[..MAX_PATH] = [],
  signal_fd: i32 = -1,
  ready_fd: i32 = -1,
  worker: i64 = -1,
  busy: bool = false,
}

struct Request {
  sequence: u64 = 0,
  path: u8[..MAX_PATH] = [],
}

thread_fn parse_worker(ready_fd: i32) {
  loop {
    let request = qget<Request>();
    if request.sequence == 0 { break; }

    var loader = Loader {};
    var result = Candidate { sequence: request.sequence, .. };
    let _ = loader.load(result, request.path, 0);
    let _ = qput(result);
    let _ = platform::wakeup_signal(ready_fd);
  }
}

// Loads the initial snapshot before readiness and before any backend threads inherit signal masks.
fn prepare(reload: Reload&, active: Active&, path: const u8[:]) -> bool {
  if path.len == 0 { return true; }
  guard path.len < MAX_PATH else { return false; }

  var loader = Loader {};
  var result = Candidate { sequence: 1, .. };
  guard loader.load(result, path, 0) else {
    write_stderr(result.diagnostic());
    return false;
  }

  active.latest = 1;
  guard active.publish(result) else { return false; }
  reload.path.append(path);
  reload.signal_fd = platform::open_reload_signal_fd();
  return reload.signal_fd >= 0;
}

fn start(reload: Reload&, srv: server::Server&) -> bool {
  if reload.path.len == 0 { return true; }

  reload.ready_fd = platform::wakeup_create();
  guard reactor::add_user_fd(srv, reload.signal_fd, platform::POLL_IN, TAG_RELOAD)
    && reactor::add_user_fd(srv, reload.ready_fd, platform::POLL_IN, TAG_RESULT) else { return false; }

  qlimit<Request>(2);
  qlimit<Candidate>(1);
  reload.worker = thread_spawn(parse_worker, reload.ready_fd);
  return true;
}

fn stop(reload: Reload&) {
  if reload.worker >= 0 {
    let _ = qput(Request {});
    let _ = thread_wait(reload.worker);
    let _, _ = qpoll<Candidate>();
  }
  platform::close_fd(reload.signal_fd);
  platform::close_fd(reload.ready_fd);
}

// Only the owner thread installs settings. No scene revision is published for a binding change.
fn handle(reload: Reload&, active: Active&, tag: u64) {
  if tag == TAG_RELOAD {
    guard platform::drain_signal(reload.signal_fd);
    active.latest += 1;
  } else if tag == TAG_RESULT {
    guard platform::wakeup_drain(reload.ready_fd);
    var result, ok = qpoll<Candidate>();
    guard ok;
    reload.busy = false;

    if result.sequence == active.latest {
      if active.publish(result) {
        log::info("config", "applied") {
          it.uint("generation", active.generation);
        };
      } else {
        write_stderr(result.diagnostic());
      }
      return;
    }
  } else {
    return;
  }

  if !reload.busy {
    reload.busy = qput(Request { sequence: active.latest, path: reload.path });
  }
}
