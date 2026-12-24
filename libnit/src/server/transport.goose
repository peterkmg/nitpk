// Nonblocking socket I/O, epoll interest updates, frame draining, and outbound event queuing.
namespace server;

import slice_pool;

// Outcome of one nonblocking `read_chunk` call.
enum ReadStatus {
  Read,
  WouldBlock,
  BufferFull,
  Eof,
  Err,
}

// Outcome of attempting to dispatch the head wire frame in a client receive buffer.
enum FrameDispatch {
  Consumed,
  Yield,
  NeedFds,
}

// Outcome of draining one client's buffered Wayland frames.
enum DrainResult {
  Done,
  WaitingFds,
  MoreBuffered,
}

// Queues ordinary outbound event bytes up to `SEND_LIMIT`, keeping `ERROR_RESERVE` intact for
// a fatal `wl_display.error` frame even after a maximum-size ordinary event.
//
// **Parameters**
//
// - `tx` — Shared transmit byte pool.
// - `client` — Target client; marked closing if `SEND_LIMIT` would be exceeded.
// - `bytes` — Framed Wayland event bytes to append.
//
// **Returns**
//
// `true` if queued.
// `false` if queuing failed and `client.closing` was set.
fn queue_bytes(tx: slice_pool<u8>&, client: Client&, bytes: const u8[:]) -> bool {
  const assert SEND_LIMIT >= wire::MAX_MSG_BYTES, "ordinary transmit limit must fit a max Wayland frame";
  const assert SEND_BUF_CAP >= SEND_LIMIT + ERROR_RESERVE, "send buffer must include fatal error reserve";

  // mark slow peers closing when ordinary queued replies exceed SEND_LIMIT
  guard io::append_bytes(tx, client.send, bytes, SEND_LIMIT, SEND_BUF_CAP) else {
    client.closing = true;
    return false;
  }

  return true;
}

// Moves staged outbound event bytes and FDs from `srv.out_buf`/`out_fds` into a client's transmit queue.
// Drops staged data for already-closing clients, arms close deadline on queue overflow, and always
// clears `srv.out_buf` and `srv.out_fds` before returning.
//
// **Parameters**
//
// - `srv` — Server holding the staged outbound buffers and client table.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Destination client slot index.
fn queue_events(srv: Server&, tx: slice_pool<u8>&, client_slot: i32) {
  if srv.out_buf.len == 0 && srv.out_fds.fd_count() == 0 { return; }

  if !srv.clients[client_slot].closing && !srv.clients[client_slot].peer_hup {
    // check descriptor capacity before appending bytes that depend on the descriptors
    let fits = srv.clients[client_slot].send_fds.fd_count() + srv.out_fds.fd_count() <= io::FD_QUEUE_CAP;
    if srv.out_buf.len == 0 || !fits || !queue_bytes(tx, srv.clients[client_slot], srv.out_buf) {
      log::warn("wire", "client send queue overflow; closing") {
        it.int("client", client_slot)
          .int("pending", srv.clients[client_slot].send.pending_bytes())
          .int("queued_fds", srv.clients[client_slot].send_fds.fd_count());
      };

      srv.clients[client_slot].closing = true;
      srv.track_close_deadline(client_slot);
    } else if srv.out_fds.fd_count() > 0 {
      srv.clients[client_slot].send_fds.transfer_fds(srv.out_fds);
    }

    srv.request_flush(client_slot);
  }

  srv.out_buf.clear();
  srv.out_fds.close_fd_queue();
}

// Emits a fatal `wl_display.error` event, marks the client closing, and starts a bounded flush drain.
// No-ops if the client is already closing so the first fatal protocol error is preserved.
//
// **Parameters**
//
// - `srv` — Server holding the staging buffer, epoll FD, and client table.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Offending client slot index.
// - `target_id` — Wayland object ID associated with the protocol error.
// - `code` — Interface-specific protocol error code.
// - `msg` — Human-readable UTF-8 error description.
fn post_error(srv: Server&, tx: slice_pool<u8>&, client_slot: i32, target_id: u32, code: u32, msg: const u8[:]) {
  // preserve the first fatal error once the client has started closing
  guard !srv.clients[client_slot].closing;

  log::warn("wire", "protocol error") {
    it.int("client", client_slot)
      .uint("object", target_id)
      .uint("code", code)
      .str("msg", msg);
  };

  srv.out_buf.clear();
  srv.out_fds.close_fd_queue();

  wl::send_display_error(srv.out_buf, wire::DISPLAY_ID, target_id, code, msg);

  // use ERROR_RESERVE above SEND_LIMIT so fatal errors append on a frame boundary
  let queued = io::append_bytes(tx, srv.clients[client_slot].send, srv.out_buf, SEND_BUF_CAP, SEND_BUF_CAP);
  srv.out_buf.clear();
  srv.clients[client_slot].closing = true;

  if !queued {
    log::warn("wire", "dropping client send queue after error overflow") {
      it.int("client", client_slot);
    };

    // abort the stream if the error cannot follow the last complete frame
    let client .= srv.clients[client_slot];
    client.send.head = 0;
    client.send.tail = 0;
    client.send_fds.close_fd_queue();
    client.close_deadline_ns = 1;
  }

  // the runtime owns writes, epoll interest changes and teardown after the final flush
  srv.track_close_deadline(client_slot);
  srv.request_flush(client_slot);
}

// Updates epoll `EPOLLIN`/`EPOLLOUT` interest for `client` only when its desired readiness mask changes.
//
// **Parameters**
//
// - `epfd` — Server epoll file descriptor.
// - `slot` — Client slot index used to reconstruct the epoll tag.
// - `client` — Client whose `want_in`/`want_out` flags are synchronized with epoll.
//
// **Returns**
//
// `true` if interest is up to date or unchanged.
// `false` on `epoll_ctl` failure.
fn update_epoll_interest(epfd: i32, slot: i32, client: Client&) -> bool {
  let need_in = !client.paused && !client.closing && !client.read_eof;
  let need_out = client.send.pending_bytes() > 0;

  if need_in == client.want_in && need_out == client.want_out {
    return true;
  }

  var ev: u32 = 0;
  if need_in {
    ev = ev | platform::POLL_IN;
  }

  if need_out {
    ev = ev | platform::POLL_OUT;
  }

  guard platform::poll_mod(epfd, client.fd, ev, client_tag(slot, client.gen)) else {
    log::error("wire", "epoll_ctl mod failed") {
      it.int("client", slot)
        .int("fd", client.fd);
    };

    return false;
  }

  client.want_in = need_in;
  client.want_out = need_out;

  return true;
}

// Flushes queued bytes and `SCM_RIGHTS` descriptors without blocking, then refreshes epoll flags.
//
// **Parameters**
//
// - `epfd` — Server epoll file descriptor.
// - `tx` — Shared transmit byte pool.
// - `slot` — Client slot used to build the epoll tag.
// - `client` — Client whose transmit queue is flushed.
//
// **Returns**
//
// `true` if the epoll flags are up to date after flushing or hitting `EAGAIN`.
// `false` on a fatal socket or epoll error.
fn flush_client(epfd: i32, tx: slice_pool<u8>&, slot: i32, client: Client&) -> bool {
  while client.send.pending_bytes() > 0 {
    let out_bytes = tx.items[client.send.off + client.send.head..client.send.off + client.send.tail];
    let fds = client.send_fds.fds[client.send_fds.head..client.send_fds.fds.len];
    let n = platform::send_msg(client.fd, out_bytes, fds);

    // send_msg returns -1 for EAGAIN (retry when EPOLLOUT fires) and -2 on fatal error
    if n == -1 { break; }

    // reject fatal send_msg errors (-2) or unexpected zero-byte progress
    guard n > 0 else { return false; }

    if fds.len > 0 {
      client.send_fds.close_fd_queue();
    }

    client.send.consume_span(n);
  }

  return update_epoll_interest(epfd, slot, client);
}

// Validates and queues received `SCM_RIGHTS` descriptors, closing all unconsumed descriptors on failure.
fn accept_recv_fds(client: Client&, fds: const i32[:], allow_fds: bool) -> bool {
  var next: i64 = 0;
  defer {
    if next < fds.len { io::close_fds(fds[next..]); }
  }

  // reject unexpected SCM_RIGHTS descriptors when client FD reception is disabled
  guard allow_fds else {
    log::warn("wire", "rejected unexpected client fds") {
      it.int("fds", fds.len);
    };
    return false;
  }

  // check FD queue capacity atomically before committing any received descriptors
  guard client.recv_fds.fd_count() + fds.len <= io::FD_QUEUE_CAP else {
    log::warn("wire", "client receive fd queue overflow") {
      it.int("queued", client.recv_fds.fd_count()).int("incoming", fds.len);
    };
    return false;
  }

  while next < fds.len {
    let fd = fds[next];
    next += 1;
    // push_fd already closes `fd` on failure; defer closes the remaining tail `fds[next..]`
    guard client.recv_fds.push_fd(fd) else { return false; }
  }

  return true;
}

// Reads one nonblocking chunk directly into the client's pooled receive span with zero staging copies.
// Closes any rejected or overflowing `SCM_RIGHTS` file descriptors before returning an error status.
//
// **Parameters**
//
// - `rx` — Shared receive byte pool.
// - `client` — Client socket and receive span to read into.
// - `allow_fds` — When `false`, rejects and closes any incoming `SCM_RIGHTS` descriptors.
//
// **Returns**
//
// `ReadStatus` indicating whether bytes arrived, the socket would block, the buffer is full,
// the peer reached EOF, or a fatal or policy error occurred.
fn read_chunk(rx: slice_pool<u8>&, client: Client&, allow_fds: bool = ALLOW_CLIENT_FDS) -> ReadStatus {
  const assert RECV_BUF_CAP >= wire::MAX_MSG_BYTES, "client receive buffer must fit a maximum Wayland frame";

  let recv .= client.recv;
  if recv.cap - recv.tail < READ_CHUNK_CAP {
    io::compact_span(rx, recv);
  }

  if recv.cap - recv.tail < READ_CHUNK_CAP && recv.cap < RECV_BUF_CAP {
    let target = min(recv.tail + READ_CHUNK_CAP, RECV_BUF_CAP);
    guard io::reserve_span(rx, recv, target, RECV_BUF_CAP) else { return ReadStatus.Err; }
  }

  let space = recv.cap - recv.tail;
  guard space > 0 else { return ReadStatus.BufferFull; }

  let want = min(space, READ_CHUNK_CAP);
  var fds: i32[platform::MAX_CMSG_FDS] = [-1; platform::MAX_CMSG_FDS];
  var nfds: i32 = 0;
  defer if nfds > 0 { io::close_fds(fds[..nfds]); }

  let tail = recv.off + recv.tail;
  let n = platform::recv_msg(client.fd, rx.items[tail..tail + want], fds, nfds);

  // recv_msg returns -1 on EAGAIN, 0 on EOF, and -2 on fatal error or truncated SCM_RIGHTS
  if n == -1 { return ReadStatus.WouldBlock; }
  if n == 0 { return ReadStatus.Eof; }
  guard n > 0 else { return ReadStatus.Err; }

  if nfds > 0 {
    let count = nfds;
    nfds = 0;
    guard client.accept_recv_fds(fds[..count], allow_fds) else { return ReadStatus.Err; }
  }

  recv.tail += n;

  return ReadStatus.Read;
}

// Drains up to `max_requests` complete wire frames for `client_slot` using `Dispatch`.
// Suspends at the head frame without consuming bytes or FDs when `Dispatch` reports `NeedFds`.
//
// **Parameters**
//
// - `srv` — Wire server owning client state and error delivery.
// - `rx` — Shared receive byte pool holding unread frames.
// - `tx` — Shared transmit byte pool receiving generated events.
// - `client_slot` — Client slot index to drain.
// - `max_requests` — Maximum number of frames dispatched in one turn.
// - `Dispatch` — Frame dispatcher invoked for each complete wire frame.
//
// **Returns**
//
// `DrainResult.WaitingFds` if the head frame is suspended awaiting ancillary descriptors.
// `DrainResult.MoreBuffered` if another complete or malformed frame remains after hitting `max_requests` or yielding.
// `DrainResult.Done` if no further frame can be dispatched now or the client is closing.
fn drain_frames<Dispatch>(
  srv: Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  client_slot: i32,
  max_requests: i64,
) -> DrainResult {
  var processed: i64 = 0;
  while processed < max_requests {
    if srv.clients[client_slot].closing { return DrainResult.Done; }

    let view = recv_view(rx, srv.clients[client_slot]);
    match wire::peek_msg(view) {
      Incomplete => { return DrainResult.Done; },
      Malformed => {
        srv.post_error(
          tx,
          client_slot,
          wire::DISPLAY_ID,
          wl::DISPLAY_ERROR_INVALID_METHOD,
          "invalid wire header",
        );

        return DrainResult.Done;
      },
      Complete message => {
        let msg_len = message.header.size as i64;

        // borrow payload zero-copy from rx while dispatch mutates tx and srv
        match Dispatch(srv, tx, client_slot, message.header, view[wire::HEADER_BYTES..msg_len]) {
          NeedFds => { return DrainResult.WaitingFds; },
          // the full frame stays at the head of rx until the next turn
          Yield => { return DrainResult.MoreBuffered; },
          Consumed => {
            srv.clients[client_slot].recv.consume_span(msg_len);
            processed += 1;
          },
        }
      },
    }
  }

  if srv.clients[client_slot].closing { return DrainResult.Done; }

  return match wire::peek_msg(recv_view(rx, srv.clients[client_slot])) {
    Incomplete => DrainResult.Done,
    _ => DrainResult.MoreBuffered,
  };
}
