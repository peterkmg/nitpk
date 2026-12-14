// Per-client Wayland wire connection state, epoll tags, deadlines, and pooled span views.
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
// - `client` — Recycled client slot to reinitialize.
// - `gen` — Non-zero generation counter assigned to this new connection lifecycle.
// - `fd` — Accepted nonblocking client socket descriptor.
fn activate_client(client: Client&, gen: u32, fd: i32) {
  // mutating fields in place avoids compiling a full-struct zero-init and memcpy of owned_ids
  client.active = true;
  client.closing = false;
  client.read_eof = false;
  client.peer_hup = false;
  client.want_in = true;
  client.want_out = false;
  client.gen = gen;
  client.fd = fd;
  client.close_deadline_ns = 0;
  client.next_client_id = 2;
  client.live_objects = 0;
  client.recv = io::Span {};
  client.send = io::Span {};
  client.recv_fds.fds.clear();
  client.recv_fds.head = 0;
  client.send_fds.fds.clear();
  client.send_fds.head = 0;
  client.owned_ids.clear();
}

// Marks a client slot inactive and resets its connection metadata while preserving `client.gen`
// so subsequent reuses advance the generation counter cleanly.
//
// **Parameters**
//
// - `client` — Client slot being retired back to the server free-list.
fn deactivate_client(client: Client&) {
  client.owned_ids.clear();
  client.active = false;
  client.closing = false;
  client.read_eof = false;
  client.peer_hup = false;
  client.want_in = true;
  client.want_out = false;
  client.close_deadline_ns = 0;
  client.live_objects = 0;
  client.fd = -1;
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

// Arms the bounded shutdown drain deadline on `client` if not already armed so stalled peers cannot leak slots.
//
// **Parameters**
//
// - `client` — Client entering EOF or fatal-error close drain.
// - `now` — Current monotonic timestamp in nanoseconds.
fn arm_close_deadline(client: Client&, now: i64) {
  if client.close_deadline_ns == 0 {
    client.close_deadline_ns = deadline_after(now, CLOSE_TIMEOUT_NS);
  }
}

// Releases a client's receive and transmit spans back to their respective slice pools.
//
// **Parameters**
//
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `client` — Client whose pooled I/O spans are freed.
fn free_client_buffers(rx: slice_pool<u8>&, tx: slice_pool<u8>&, client: Client&) {
  io::free_span(rx, client.recv);
  io::free_span(tx, client.send);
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
fn client_tag(slot: i32, gen: u32) -> u64 {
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
// - `client` — Client whose receive span is viewed.
//
// **Returns**
//
// Borrowed slice of unread bytes (empty slice when no bytes are buffered).
fn recv_view(rx: slice_pool<u8>&, client: Client&) -> const u8[:] {
  if client.recv.cap == 0 || client.recv.head >= client.recv.tail {
    return ""[..0];
  }

  return rx.items[client.recv.off + client.recv.head..client.recv.off + client.recv.tail];
}

// Returns the number of unread bytes currently buffered in a client's receive span.
//
// **Parameters**
//
// - `client` — Client whose receive span is inspected.
//
// **Returns**
//
// Buffered unread byte count.
fn recv_pending(client: Client&) -> i64 { io::pending_bytes(client.recv) }

// Returns the number of unsent bytes currently queued in a client's transmit span.
//
// **Parameters**
//
// - `client` — Client whose transmit span is inspected.
//
// **Returns**
//
// Queued unsent byte count.
fn send_pending(client: Client&) -> i64 { io::pending_bytes(client.send) }

// Advances a client's receive cursor past `count` consumed bytes after dispatching a frame.
//
// **Parameters**
//
// - `client` — Client whose receive cursor is advanced.
// - `count` — Number of decoded frame bytes to consume.
fn consume_recv(client: Client&, count: i64) { io::consume_span(client.recv, count); }
