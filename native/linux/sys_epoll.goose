namespace linux;

const EPOLL_CTL_ADD: i32 = 1;
const EPOLL_CTL_DEL: i32 = 2;
const EPOLL_CTL_MOD: i32 = 3;

const EPOLLIN: u32 = 1;
const EPOLLOUT: u32 = 4;
const EPOLLERR: u32 = 8;
const EPOLLHUP: u32 = 16;

struct PollEvent {
  tag: u64,
  events: u32,
}

extern fn epoll_create1(flags: i32) -> i32;

extern fn set_epoll_event(epfd: i32, op: i32, fd: i32, events: u32, tag: u64) -> i32 = "shim_epoll_ctl";

extern fn wait_epoll_events(epfd: i32, out: PollEvent&, cap: u64, timeout_ms: i32) -> i32 = "shim_epoll_wait";

// Creates a close-on-exec epoll instance.
//
// **Returns**
//
// Owned epoll descriptor on success.
// `-1` on failure.
fn epoll_create() -> i32 { epoll_create1(O_CLOEXEC) }

// Updates a descriptor registration in the epoll instance.
//
// **Parameters**
//
// - `epfd` — Epoll descriptor.
// - `op` — Registration operation.
// - `fd` — Descriptor to watch.
// - `events` — Requested event mask.
// - `tag` — Value returned with matching events.
//
// **Returns**
//
// `true` if the kernel accepted the operation, `false` otherwise.
fn epoll_ctl(epfd: i32, op: i32, fd: i32, events: u32, tag: u64) -> bool {
  set_epoll_event(epfd, op, fd, events, tag) == 0
}

// Waits for ready descriptors and copies their tags and masks into the output slice.
//
// **Parameters**
//
// - `epfd` — Epoll descriptor.
// - `out` — Storage for ready events.
// - `timeout_ms` — Wait limit in milliseconds, or `-1` to wait indefinitely.
//
// **Returns**
//
// Number of events copied.
// `0` on timeout, interruption or empty storage.
// `-1` on other errors.
fn epoll_wait(epfd: i32, out: PollEvent[:], timeout_ms: i32) -> i32 {
  if out.len == 0 {
    return 0;
  }

  let n = wait_epoll_events(epfd, out[0], out.len as u64, timeout_ms);
  if n < 0 {
    return if errno() == EINTR {
      0
    } else {
      -1
    };
  }

  return n;
}
