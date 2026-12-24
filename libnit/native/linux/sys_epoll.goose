// Raw epoll constants, packed event layout, and C ABI bindings.
namespace linux;

const EPOLL_CTL_ADD: i32 = 1;
const EPOLL_CTL_DEL: i32 = 2;
const EPOLL_CTL_MOD: i32 = 3;

const EPOLLIN: u32 = 1;
const EPOLLOUT: u32 = 4;
const EPOLLERR: u32 = 8;
const EPOLLHUP: u32 = 16;

struct PollEvent {
  tag: u64 = 0,
  events: u32 = 0,
}

extern fn epoll_create1(flags: i32) -> i32;

extern fn set_epoll_event(epfd: i32, op: i32, fd: i32, events: u32, tag: u64) -> i32 = "shim_epoll_ctl";

extern fn wait_epoll_events(epfd: i32, out: PollEvent&, cap: u64, timeout_ms: i32) -> i32 = "shim_epoll_wait";
