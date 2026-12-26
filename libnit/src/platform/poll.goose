// Platform event readiness, signal handling, wakeup descriptors, clocks, and thread naming.
namespace platform;

type PollEvent = linux::PollEvent;

// Creates a close-on-exec readiness polling instance.
//
// **Returns**
//
// Owned poll descriptor on success, or `-1` on failure.
fn poll_create() -> i32 {
  return linux::epoll_create1(linux::O_CLOEXEC);
}

// Registers `fd` in the poll instance with `events` and `tag`.
inline fn poll_add(epfd: i32, fd: i32, events: u32, tag: u64) -> bool {
  return linux::set_epoll_event(epfd, linux::EPOLL_CTL_ADD, fd, events, tag) == 0;
}

// Updates interest flags and tag for a registered descriptor.
inline fn poll_mod(epfd: i32, fd: i32, events: u32, tag: u64) -> bool {
  return linux::set_epoll_event(epfd, linux::EPOLL_CTL_MOD, fd, events, tag) == 0;
}

// Removes a registered descriptor from the poll instance.
inline fn poll_del(epfd: i32, fd: i32) -> bool {
  return linux::set_epoll_event(epfd, linux::EPOLL_CTL_DEL, fd, 0, 0) == 0;
}

// Waits for ready descriptors and copies their tags and masks into `out`.
//
// **Parameters**
//
// - `epfd` — Poll descriptor.
// - `out` — Storage for ready events.
// - `timeout_ms` — Wait limit in milliseconds, or `-1` to wait indefinitely.
//
// **Returns**
//
// Number of events copied, `0` on timeout/interruption/empty storage, or `-1` on error.
fn poll_wait(epfd: i32, out: PollEvent[:], timeout_ms: i32) -> i32 {
  if out.len == 0 { return 0; }

  let n = linux::wait_epoll_events(epfd, out[0], out.len as u64, timeout_ms);
  if n < 0 {
    return if linux::errno() == linux::EINTR { 0 } else { -1 };
  }

  return n;
}

// Ignores SIGPIPE so peer disconnects surface as write errors instead of terminating the process.
inline fn ignore_sigpipe() {
  let _ = linux::ignore_signal(linux::SIGPIPE);
}

// Blocks the selected signals and routes them to a new signal descriptor.
fn signalfd_create(numbers: const i32[:], flags: i32) -> i32 {
  guard numbers.len > 0 else { return -1; }

  return linux::create_signalfd(numbers[0], numbers.len as u64, flags);
}

// Masks SIGINT/SIGTERM into a nonblocking close-on-exec signal descriptor.
inline fn open_shutdown_signal_fd() -> i32 {
  let sigs: i32[2] = [linux::SIGINT, linux::SIGTERM];
  return signalfd_create(sigs, linux::SFD_NONBLOCK | linux::SFD_CLOEXEC);
}

// Reads signal records until the descriptor stops yielding them.
//
// **Parameters**
//
// - `fd` — Nonblocking signal descriptor.
//
// **Returns**
//
// `true` if at least one record was read, `false` otherwise.
fn drain_signal(fd: i32) -> bool {
  var got = false;
  loop {
    let n = linux::read_signal_record(fd);
    if n == 1 {
      got = true;
    } else if n == 0 || linux::errno() != linux::EINTR {
      return got;
    }
  }
}

// Creates a nonblocking close-on-exec wakeup descriptor (eventfd on Linux).
inline fn wakeup_create() -> i32 {
  return linux::eventfd_create(0, linux::EFD_NONBLOCK | linux::EFD_CLOEXEC);
}

// Signals `fd` by incrementing its wakeup counter, retrying `EINTR`.
//
// **Parameters**
//
// - `fd` — Open wakeup descriptor.
//
// **Returns**
//
// `true` if incremented or already saturated (`EAGAIN`), `false` on fatal error or invalid fd.
fn wakeup_signal(fd: i32) -> bool {
  guard fd >= 0 else { return false; }

  loop {
    if linux::eventfd_write_raw(fd, 1) == 0 {
      return true;
    }

    let err = linux::errno();
    if err == linux::EINTR { continue; }

    return err == linux::EAGAIN;
  }
}

// Drains the accumulated counter from a nonblocking wakeup descriptor, retrying `EINTR`.
//
// **Parameters**
//
// - `fd` — Open nonblocking wakeup descriptor.
//
// **Returns**
//
// `true` if drained or already zero (`EAGAIN`), `false` on fatal error or invalid fd.
fn wakeup_drain(fd: i32) -> bool {
  guard fd >= 0 else { return false; }

  var value: u64 = 0;
  loop {
    if linux::eventfd_read_raw(fd, value) == 0 {
      return true;
    }

    let err = linux::errno();
    if err == linux::EINTR { continue; }

    return err == linux::EAGAIN;
  }
}

// Sets the current OS thread name (expects a NUL-terminated byte slice).
inline fn set_thread_name(name: const u8[:]) -> i32 {
  guard name.len > 0 else { return -1; }

  return linux::set_thread_name(name[0]);
}

// Routes SIGHUP to a separate nonblocking descriptor for optional configuration reloads.
//
// **Returns**
//
// Owned descriptor on success, or -1 on failure.
fn open_reload_signal_fd() -> i32 {
  let signals: i32[1] = [linux::SIGHUP];
  return signalfd_create(signals, linux::SFD_NONBLOCK | linux::SFD_CLOEXEC);
}
