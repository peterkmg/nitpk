// Platform OS boundary binding Linux C ABI shims and constants to portable `platform::*` operations.
// Swapping to BSD (kqueue/shm_open) or io_uring stays behind `src/platform/` without touching upper domains.
namespace platform;

import .platform;
import native.linux;

const POLL_IN: u32 = linux::EPOLLIN;
const POLL_OUT: u32 = linux::EPOLLOUT;
const POLL_ERR: u32 = linux::EPOLLERR;
const POLL_HUP: u32 = linux::EPOLLHUP;

const SEAL_SHRINK: i32 = linux::F_SEAL_SHRINK;
const SEAL_GROW: i32 = linux::F_SEAL_GROW;
const SEAL_WRITE: i32 = linux::F_SEAL_WRITE;

const MAX_UNIX_PATH: i64 = linux::MAX_UNIX_PATH;
const MAX_LOCK_PATH: i64 = linux::MAX_LOCK_PATH;
