// Per-client Wayland wire connection state, epoll tags, and nonblocking socket I/O.
namespace wire;

const RECV_BUF_CAP: i64 = 65536;
const SEND_LIMIT: i64 = 65536;
const ERROR_RESERVE: i64 = 512;
const SEND_BUF_CAP: i64 = 66048; // SEND_LIMIT + ERROR_RESERVE
const MAX_TIME_NS: i64 = 9_223_372_036_854_775_807;
const CLOSE_TIMEOUT_NS: i64 = 2_000_000_000;
const MAX_CLIENTS: i64 = 64;
const MAX_CLIENT_OBJS: i32 = 1024;
const ALLOW_CLIENT_FDS: bool = false;
const CLIENT_TAG_OFFSET: u64 = 1024;
const READ_CHUNK_CAP: i64 = 4096;

// Outcome of one nonblocking `read_chunk` call.
enum ReadStatus {
  Read,
  WouldBlock,
  BufferFull,
  Eof,
  Err,
}

// Per-client metadata and pooled byte-span descriptors. Receive and transmit byte
// storage live in separate shared `slice_pool<u8>` owners so idle clients hold zero
// I/O pages and decoder borrows from `rx` never alias `tx` growth.
struct Client {
  active: bool = false,
  closing: bool = false,
  read_eof: bool = false,
  peer_hup: bool = false,
  want_in: bool = true,
  want_out: bool = false,
  gen: u32 = 0,
  fd: i32 = -1,
  close_deadline_ns: i64 = 0,
  next_client_id: u32 = 2,
  live_objects: i32 = 0,
  recv: io::Span = io::Span {},
  send: io::Span = io::Span {},
  recv_fds: io::FdQueue = io::FdQueue {},
  send_fds: io::FdQueue = io::FdQueue {},
  owned_ids: u32[..1024] = [],
}

// Reactivates a recycled client slot in place without zeroing its inline `owned_ids` storage.
//
// **Parameters**
//
// - `c` — Recycled client slot to reinitialize.
// - `gen` — Non-zero generation counter assigned to this new connection lifecycle.
// - `fd` — Accepted nonblocking client socket descriptor.
fn activate_client(c: Client&, gen: u32, fd: i32) {
  // mutating fields in place avoids compiling a full-struct zero-init and memcpy of owned_ids
  c.active = true;
  c.closing = false;
  c.read_eof = false;
  c.peer_hup = false;
  c.want_in = true;
  c.want_out = false;
  c.gen = gen;
  c.fd = fd;
  c.close_deadline_ns = 0;
  c.next_client_id = 2;
  c.live_objects = 0;
  c.recv = io::Span {};
  c.send = io::Span {};
  c.recv_fds.fds.clear();
  c.recv_fds.head = 0;
  c.send_fds.fds.clear();
  c.send_fds.head = 0;
  c.owned_ids.clear();
}

// Marks a client slot inactive and resets its connection metadata while preserving `c.gen`
// so subsequent reuses advance the generation counter cleanly.
//
// **Parameters**
//
// - `c` — Client slot being retired back to the server free-list.
fn deactivate_client(c: Client&) {
  c.owned_ids.clear();
  c.active = false;
  c.closing = false;
  c.read_eof = false;
  c.peer_hup = false;
  c.want_in = true;
  c.want_out = false;
  c.close_deadline_ns = 0;
  c.live_objects = 0;
  c.fd = -1;
}

// Adds a non-negative duration to a monotonic timestamp without overflowing the clock.
//
// **Parameters**
//
// - `now` — Non-negative timestamp in nanoseconds.
// - `duration` — Non-negative offset in nanoseconds.
//
// **Returns**
//
// The resulting timestamp, saturated at the largest representable nanosecond.
fn deadline_after(now: i64, duration: i64) -> i64 {
  if now > MAX_TIME_NS - duration { MAX_TIME_NS } else { now + duration }
}

// Arms the bounded shutdown drain deadline on `c` if not already armed so stalled peers cannot leak slots.
//
// **Parameters**
//
// - `c` — Client entering EOF or fatal-error close drain.
// - `now` — Current monotonic timestamp in nanoseconds.
fn arm_close_deadline(c: Client&, now: i64) {
  if c.close_deadline_ns == 0 {
    c.close_deadline_ns = deadline_after(now, CLOSE_TIMEOUT_NS);
  }
}

// Releases a client's receive and transmit spans back to their respective slice pools.
//
// **Parameters**
//
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `c` — Client whose pooled I/O spans are freed.
fn free_client_buffers(rx: slice_pool<u8>&, tx: slice_pool<u8>&, c: Client&) {
  io::free_span(rx, c.recv);
  io::free_span(tx, c.send);
}

// Encodes client slot and generation into an epoll user-data tag for ABA-safe event dispatch.
//
// **Parameters**
//
// - `slot` — Client slot index.
// - `gen` — Non-zero client generation counter.
//
// **Returns**
//
// 64-bit epoll tag disjoint from reserved server tags (`TAG_SIGNAL`, `TAG_LISTEN`).
fn make_client_tag(slot: i32, gen: u32) -> u64 {
  // upper 32 bits hold generation (!= 0); lower 32 bits offset slot past reserved server tags
  ((gen as u64) << 32) | ((slot as u64) + CLIENT_TAG_OFFSET)
}

// Reports whether an epoll user-data tag identifies a client connection rather than a server FD.
//
// **Parameters**
//
// - `tag` — Raw 64-bit tag returned by `epoll_wait`.
//
// **Returns**
//
// `true` if `tag` has a non-zero generation and an in-range client slot.
fn is_client_tag(tag: u64) -> bool {
  let low = tag & 0xFFFFFFFF;
  (tag >> 32) != 0 && low >= CLIENT_TAG_OFFSET && low < CLIENT_TAG_OFFSET + (MAX_CLIENTS as u64)
}

// Extracts the client slot index from a validated client epoll tag.
//
// **Parameters**
//
// - `tag` — Client epoll tag previously verified with `is_client_tag`.
//
// **Returns**
//
// Zero-based client slot index.
fn tag_slot(tag: u64) -> i32 {
  ((tag & 0xFFFFFFFF) - CLIENT_TAG_OFFSET) as i32
}

// Extracts the client generation counter from a client epoll tag.
//
// **Parameters**
//
// - `tag` — Client epoll tag previously verified with `is_client_tag`.
//
// **Returns**
//
// Non-zero generation counter from the upper 32 bits of `tag`.
fn tag_gen(tag: u64) -> u32 {
  (tag >> 32) as u32
}

// Returns a zero-copy read-only slice covering all buffered unread bytes for a client.
//
// **Parameters**
//
// - `rx` — Shared receive byte pool.
// - `c` — Client whose receive span is viewed.
//
// **Returns**
//
// Borrowed slice of unread bytes (empty slice when no bytes are buffered).
fn recv_view(rx: slice_pool<u8>&, c: Client&) -> const u8[:] {
  if c.recv.cap == 0 || c.recv.head >= c.recv.tail {
    return ""[..0];
  }

  return rx.items[c.recv.off + c.recv.head..c.recv.off + c.recv.tail];
}

// Returns the number of unread bytes currently buffered in a client's receive span.
//
// **Parameters**
//
// - `c` — Client whose receive span is inspected.
//
// **Returns**
//
// Buffered unread byte count.
fn recv_pending(c: Client&) -> i64 { io::pending_bytes(c.recv) }

// Returns the number of unsent bytes currently queued in a client's transmit span.
//
// **Parameters**
//
// - `c` — Client whose transmit span is inspected.
//
// **Returns**
//
// Queued unsent byte count.
fn send_pending(c: Client&) -> i64 { io::pending_bytes(c.send) }

// Advances a client's receive cursor past `n` consumed bytes after dispatching a frame.
//
// **Parameters**
//
// - `c` — Client whose receive cursor is advanced.
// - `n` — Number of decoded frame bytes to consume.
fn consume_recv(c: Client&, n: i64) { io::consume_span(c.recv, n); }

// Queues ordinary outbound event bytes up to `SEND_LIMIT`, keeping `ERROR_RESERVE` intact for
// a fatal `wl_display.error` frame even after a maximum-size ordinary event.
//
// **Parameters**
//
// - `tx` — Shared transmit byte pool.
// - `c` — Target client; marked closing if `SEND_LIMIT` would be exceeded.
// - `bytes` — Framed Wayland event bytes to append.
//
// **Returns**
//
// `true` if queued.
// `false` if queuing failed and `c.closing` was set.
fn queue_bytes(tx: slice_pool<u8>&, c: Client&, bytes: const u8[:]) -> bool {
  const assert SEND_LIMIT >= MAX_MSG_BYTES, "ordinary transmit limit must fit a max Wayland frame";
  const assert SEND_BUF_CAP >= SEND_LIMIT + ERROR_RESERVE, "send buffer must include fatal error reserve";

  // if slow client overflows SEND_LIMIT, mark closing and fail
  guard io::append_bytes(tx, c.send, bytes, SEND_LIMIT, SEND_BUF_CAP) else {
    c.closing = true;
    return false;
  }

  return true;
}

// Appends a fatal `wl_display.error` frame using `ERROR_RESERVE` without truncating in-flight frames.
//
// **Parameters**
//
// - `tx` — Shared transmit byte pool.
// - `c` — Target client receiving the fatal error frame.
// - `bytes` — Framed `wl_display.error` bytes to append.
//
// **Returns**
//
// `true` if appended cleanly on a frame boundary.
// `false` if `SEND_BUF_CAP` was exceeded.
fn queue_error_bytes(tx: slice_pool<u8>&, c: Client&, bytes: const u8[:]) -> bool {
  io::append_bytes(tx, c.send, bytes, SEND_BUF_CAP, SEND_BUF_CAP)
}

// Updates epoll `EPOLLIN`/`EPOLLOUT` interest for `c` only when its desired readiness mask changes.
//
// **Parameters**
//
// - `epfd` — Server epoll file descriptor.
// - `slot` — Client slot index used to reconstruct the epoll tag.
// - `c` — Client whose `want_in`/`want_out` flags are synchronized with epoll.
//
// **Returns**
//
// `true` if interest is up to date or unchanged.
// `false` on `epoll_ctl` failure.
fn update_epoll_interest(epfd: i32, slot: i32, c: Client&) -> bool {
  let need_in = !c.closing && !c.read_eof;
  let need_out = send_pending(c) > 0;

  if need_in == c.want_in && need_out == c.want_out {
    return true;
  }

  var ev: u32 = 0;
  if need_in {
    ev = ev | linux::EPOLLIN;
  }
  if need_out {
    ev = ev | linux::EPOLLOUT;
  }

  // if epoll_ctl fails to update client interest mask, report fatal error
  guard linux::epoll_ctl(epfd, linux::EPOLL_CTL_MOD, c.fd, ev, make_client_tag(slot, c.gen)) else {
    return false;
  }

  c.want_in = need_in;
  c.want_out = need_out;
  return true;
}

// Flushes queued bytes and `SCM_RIGHTS` descriptors without blocking, then refreshes epoll flags.
//
// **Parameters**
//
// - `epfd` — Server epoll file descriptor.
// - `tx` — Shared transmit byte pool.
// - `slot` — Client slot used to build the epoll tag.
// - `c` — Client whose transmit queue is flushed.
//
// **Returns**
//
// `true` if the epoll flags are up to date after flushing or hitting `EAGAIN`.
// `false` on a fatal socket or epoll error.
fn flush_client(epfd: i32, tx: slice_pool<u8>&, slot: i32, c: Client&) -> bool {
  while send_pending(c) > 0 {
    let out_bytes = tx.items[c.send.off + c.send.head..c.send.off + c.send.tail];
    let fds = c.send_fds.fds[c.send_fds.head..c.send_fds.fds.len];
    let n = linux::send_msg(c.fd, out_bytes, fds);

    // send_msg returns -1 for EAGAIN (retry when EPOLLOUT fires) and -2 on fatal error
    if n == -1 {
      break;
    }

    // if send_msg returned fatal error (-2) or unexpected 0 bytes, fail flush
    guard n > 0 else { return false; }

    if fds.len > 0 {
      io::close_fd_queue(c.send_fds);
    }

    io::consume_span(c.send, n);
  }

  return update_epoll_interest(epfd, slot, c);
}

// Reads one nonblocking chunk directly into the client's pooled receive span with zero staging copies.
// Closes any rejected or overflowing `SCM_RIGHTS` file descriptors before returning an error status.
//
// **Parameters**
//
// - `rx` — Shared receive byte pool.
// - `c` — Client socket and receive span to read into.
// - `allow_fds` — When `false`, rejects and closes any incoming `SCM_RIGHTS` descriptors.
//
// **Returns**
//
// `ReadStatus` indicating whether bytes arrived, the socket would block, the buffer is full,
// the peer reached EOF, or a fatal or policy error occurred.
fn read_chunk(rx: slice_pool<u8>&, c: Client&, allow_fds: bool = ALLOW_CLIENT_FDS) -> ReadStatus {
  const assert RECV_BUF_CAP >= MAX_MSG_BYTES, "client receive buffer must fit a maximum Wayland frame";

  if c.recv.cap - c.recv.tail < READ_CHUNK_CAP {
    io::compact_span(rx, c.recv);
  }

  if c.recv.cap - c.recv.tail < READ_CHUNK_CAP && c.recv.cap < RECV_BUF_CAP {
    let target = min(c.recv.tail + READ_CHUNK_CAP, RECV_BUF_CAP);

    // if receive span cannot grow to target capacity, return Err
    guard io::reserve_span(rx, c.recv, target, RECV_BUF_CAP) else { return ReadStatus.Err; }
  }

  let space = c.recv.cap - c.recv.tail;

  // if receive span has no remaining room, return BufferFull
  guard space > 0 else { return ReadStatus.BufferFull; }

  let want = min(space, READ_CHUNK_CAP);
  var fds: i32[32] = [-1; 32];
  var nfds: i32 = 0;
  let dst = rx.items[c.recv.off + c.recv.tail..c.recv.off + c.recv.tail + want];
  let n = linux::recv_msg(c.fd, dst, fds, nfds);

  // recv_msg returns -1 on EAGAIN, 0 on EOF, and -2 on fatal error or truncated SCM_RIGHTS
  if n == -1 {
    return ReadStatus.WouldBlock;
  }

  if n == 0 {
    io::close_fds(fds[..nfds]);
    return ReadStatus.Eof;
  }

  // if recv_msg failed fatally or truncated SCM_RIGHTS, close received fds and return Err
  guard n > 0 else {
    io::close_fds(fds[..nfds]);
    return ReadStatus.Err;
  }

  // if unexpected SCM_RIGHTS fds arrive while disabled, close them and return Err
  guard allow_fds || nfds <= 0 else {
    io::close_fds(fds[..nfds]);
    return ReadStatus.Err;
  }

  // check FD queue capacity atomically before committing received bytes or descriptors
  guard nfds <= 0 || io::fd_count(c.recv_fds) + nfds <= io::FD_QUEUE_CAP else {
    io::close_fds(fds[..nfds]);
    return ReadStatus.Err;
  }

  c.recv.tail += n;
  for i in nfds as i64 {
    // if pushing an individual fd unexpectedly fails, close remaining fds and return Err
    guard io::push_fd(c.recv_fds, fds[i]) else {
      io::close_fds(fds[i + 1..nfds]);
      return ReadStatus.Err;
    }
  }

  return ReadStatus.Read;
}
