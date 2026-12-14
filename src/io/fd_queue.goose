// Bounded FIFO queue of Unix file descriptors passed via SCM_RIGHTS.
namespace io;

const FD_QUEUE_CAP: i64 = 32;

// Bounded FIFO of Unix file descriptors passed via SCM_RIGHTS.
struct FdQueue {
  fds: i32[..32] = [],
  head: i64 = 0,
}

// Counts queued file descriptors that have not yet been popped.
//
// **Parameters**
//
// - `queue` — File descriptor queue to inspect.
//
// **Returns**
//
// Number of descriptors still queued in `queue`.
fn fd_count(queue: FdQueue&) -> i64 { queue.fds.len - queue.head }

// Shifts live descriptors down to index 0 when consumed front slots exist.
//
// **Parameters**
//
// - `queue` — File descriptor queue to compact in place.
checkfree fn compact_fd_queue(queue: FdQueue&) {
  let head = queue.head;
  let len = queue.fds.len;

  // if head is already at 0 or out of range, nothing to shift
  guard head > 0 && head <= len;

  let remain = len - head;
  if remain > 0 {
    queue.fds[..remain].move_from(queue.fds[head..len]);
  }

  queue.fds.resize(remain, -1);
  queue.head = 0;
}

// Appends an open file descriptor to `queue`, compacting consumed front slots lazily when full.
// Closes `fd` immediately if `queue` is already at `FD_QUEUE_CAP` to prevent descriptor leaks.
//
// **Parameters**
//
// - `queue` — Destination file descriptor queue.
// - `fd` — Open file descriptor whose ownership transfers into `queue` (or is closed on overflow).
//
// **Returns**
//
// `true` if `fd` was queued.
// `false` if the queue was full and `fd` was closed.
fn push_fd(queue: FdQueue&, fd: i32) -> bool {
  const assert FD_QUEUE_CAP <= linux::MAX_CMSG_FDS, "FdQueue capacity cannot exceed CMSG batch limit";

  // reject negative sentinel descriptors before touching the queue
  guard fd >= 0 else { return false; }

  // compact consumed front slots lazily only when the backing array hits capacity
  if queue.head > 0 && queue.fds.len == FD_QUEUE_CAP {
    compact_fd_queue(queue);
  }

  // if queue is full even after compaction, close fd and return false
  guard queue.fds.len < FD_QUEUE_CAP else {
    linux::close_fd(fd);
    return false;
  }

  queue.fds.push(fd);
  return true;
}

// Removes and returns the oldest queued file descriptor from `queue` in FIFO order.
// Resets `queue`'s backing slice and head cursor to 0 once the final descriptor is popped.
//
// **Parameters**
//
// - `queue` — File descriptor queue to pop from.
//
// **Returns**
//
// Popped descriptor and `true` on success, or `(-1, false)` when `queue` is empty.
checkfree fn pop_fd(queue: FdQueue&) -> i32, bool {
  let head = queue.head;

  // if queue is empty, return -1 and false
  guard head >= 0 && head < queue.fds.len else { return -1, false; }

  let fd = queue.fds[head];
  let next_head = head + 1;

  if next_head == queue.fds.len {
    queue.fds.clear();
    queue.head = 0;
  } else {
    queue.head = next_head;
  }

  return fd, true;
}

// Moves all pending file descriptors from `src` to `dst` atomically with respect to capacity.
// Closes every descriptor in `src` without modifying `dst` if the combined count exceeds `FD_QUEUE_CAP`.
//
// **Parameters**
//
// - `dst` — Destination file descriptor queue.
// - `src` — Source file descriptor queue drained by the transfer.
//
// **Returns**
//
// `true` if all descriptors transferred (or `src` was empty).
// `false` on capacity overflow.
fn transfer_fds(dst: FdQueue&, src: FdQueue&) -> bool {
  let needed = fd_count(src);

  // if src has no queued descriptors, nothing to transfer so return true
  guard needed > 0 else { return true; }

  // if combined fd count exceeds dst capacity, close all src fds and return false
  guard fd_count(dst) + needed <= FD_QUEUE_CAP else {
    close_fd_queue(src);
    return false;
  }

  // compact dst once up front when tail space alone cannot fit the full batch
  if dst.head > 0 && dst.fds.len + needed > FD_QUEUE_CAP {
    compact_fd_queue(dst);
  }

  var i = src.head;
  while i < src.fds.len {
    dst.fds.push(src.fds[i]);
    i += 1;
  }

  src.fds.clear();
  src.head = 0;
  return true;
}

// Closes every remaining open file descriptor in `queue` and resets the queue to empty.
//
// **Parameters**
//
// - `queue` — File descriptor queue to drain and close.
fn close_fd_queue(queue: FdQueue&) {
  close_fds(queue.fds[queue.head..]);

  queue.fds.clear();
  queue.head = 0;
}

// Closes every file descriptor in a slice.
//
// **Parameters**
//
// - `fds` — Slice of open file descriptors to close.
fn close_fds(fds: const i32[:]) {
  for fd in fds { linux::close_fd(fd); }
}
