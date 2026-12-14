// Nonblocking socket I/O, epoll interest updates, frame draining, and outbound event queuing.
namespace wire;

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
  const assert SEND_LIMIT >= MAX_MSG_BYTES, "ordinary transmit limit must fit a max Wayland frame";
  const assert SEND_BUF_CAP >= SEND_LIMIT + ERROR_RESERVE, "send buffer must include fatal error reserve";

  // if slow client overflows SEND_LIMIT, mark closing and fail
  guard io::append_bytes(tx, client.send, bytes, SEND_LIMIT, SEND_BUF_CAP) else {
    client.closing = true;
    return false;
  }

  return true;
}

// Appends a fatal `wl_display.error` frame using `ERROR_RESERVE` without truncating in-flight frames.
//
// **Parameters**
//
// - `tx` — Shared transmit byte pool.
// - `client` — Target client receiving the fatal error frame.
// - `bytes` — Framed `wl_display.error` bytes to append.
//
// **Returns**
//
// `true` if appended cleanly on a frame boundary.
// `false` if `SEND_BUF_CAP` was exceeded.
fn queue_error_bytes(tx: slice_pool<u8>&, client: Client&, bytes: const u8[:]) -> bool {
  io::append_bytes(tx, client.send, bytes, SEND_BUF_CAP, SEND_BUF_CAP)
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
  // if nothing is staged to send, return without touching client queues
  guard srv.out_buf.len > 0 || io::fd_count(srv.out_fds) > 0;

  if !srv.clients[client_slot].closing && !srv.clients[client_slot].peer_hup {
    // check descriptor capacity before appending bytes that depend on the descriptors
    let fits = io::fd_count(srv.clients[client_slot].send_fds) + io::fd_count(srv.out_fds) <= io::FD_QUEUE_CAP;
    if srv.out_buf.len == 0 || !fits || !queue_bytes(tx, srv.clients[client_slot], srv.out_buf) {
      log::warn("wire", "client send queue overflow; closing") {
        it.int("client", client_slot)
        .int("pending", send_pending(srv.clients[client_slot]))
        .int("queued_fds", io::fd_count(srv.clients[client_slot].send_fds));
      };
      srv.clients[client_slot].closing = true;
      track_close_deadline(srv, client_slot);
    } else if io::fd_count(srv.out_fds) > 0 {
      io::transfer_fds(srv.clients[client_slot].send_fds, srv.out_fds);
    }

    request_flush(srv, client_slot);
  }

  srv.out_buf.clear();
  io::close_fd_queue(srv.out_fds);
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
  // if client is already closing, preserve the first fatal error and return
  guard !srv.clients[client_slot].closing;

  log::warn("wire", "protocol error") {
    it.int("client", client_slot).uint("object", target_id).uint("code", code).str("msg", msg);
  };

  srv.out_buf.clear();
  io::close_fd_queue(srv.out_fds);
  wl::send_display_error(srv.out_buf, DISPLAY_ID, target_id, code, msg);

  let queued = queue_error_bytes(tx, srv.clients[client_slot], srv.out_buf);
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
    io::close_fd_queue(client.send_fds);
    client.close_deadline_ns = 1;
  }

  // the runtime owns writes, epoll interest changes and teardown after the final flush
  track_close_deadline(srv, client_slot);
  request_flush(srv, client_slot);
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
  let need_in = !client.closing && !client.read_eof;
  let need_out = send_pending(client) > 0;

  if need_in == client.want_in && need_out == client.want_out {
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
  guard linux::epoll_ctl(epfd, linux::EPOLL_CTL_MOD, client.fd, ev, client_tag(slot, client.gen)) else {
    log::error("wire", "epoll_ctl mod failed") {
      it.int("client", slot).int("fd", client.fd);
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
  while send_pending(client) > 0 {
    let out_bytes = tx.items[client.send.off + client.send.head..client.send.off + client.send.tail];
    let fds = client.send_fds.fds[client.send_fds.head..client.send_fds.fds.len];
    let n = linux::send_msg(client.fd, out_bytes, fds);

    // send_msg returns -1 for EAGAIN (retry when EPOLLOUT fires) and -2 on fatal error
    if n == -1 {
      break;
    }

    // if send_msg returned fatal error (-2) or unexpected 0 bytes, fail flush
    guard n > 0 else { return false; }

    if fds.len > 0 {
      io::close_fd_queue(client.send_fds);
    }

    io::consume_span(client.send, n);
  }

  return update_epoll_interest(epfd, slot, client);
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
  const assert RECV_BUF_CAP >= MAX_MSG_BYTES, "client receive buffer must fit a maximum Wayland frame";

  if client.recv.cap - client.recv.tail < READ_CHUNK_CAP {
    io::compact_span(rx, client.recv);
  }

  if client.recv.cap - client.recv.tail < READ_CHUNK_CAP && client.recv.cap < RECV_BUF_CAP {
    let target = min(client.recv.tail + READ_CHUNK_CAP, RECV_BUF_CAP);

    // if receive span cannot grow to target capacity, return Err
    guard io::reserve_span(rx, client.recv, target, RECV_BUF_CAP) else { return ReadStatus.Err; }
  }

  let space = client.recv.cap - client.recv.tail;

  // if receive span has no remaining room, return BufferFull
  guard space > 0 else { return ReadStatus.BufferFull; }

  let want = min(space, READ_CHUNK_CAP);
  var fds: i32[32] = [-1; 32];
  var nfds: i32 = 0;
  let dst = rx.items[client.recv.off + client.recv.tail..client.recv.off + client.recv.tail + want];
  let n = linux::recv_msg(client.fd, dst, fds, nfds);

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
    log::warn("wire", "rejected unexpected client fds") {
      it.int("fds", nfds);
    };
    io::close_fds(fds[..nfds]);
    return ReadStatus.Err;
  }

  // check FD queue capacity atomically before committing received bytes or descriptors
  guard nfds <= 0 || io::fd_count(client.recv_fds) + nfds <= io::FD_QUEUE_CAP else {
    log::warn("wire", "client receive fd queue overflow") {
      it.int("queued", io::fd_count(client.recv_fds)).int("incoming", nfds);
    };
    io::close_fds(fds[..nfds]);
    return ReadStatus.Err;
  }

  client.recv.tail += n;
  for i in nfds as i64 {
    // if pushing an individual fd unexpectedly fails, close remaining fds and return Err
    guard io::push_fd(client.recv_fds, fds[i]) else {
      io::close_fds(fds[i + 1..nfds]);
      return ReadStatus.Err;
    }
  }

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
// `DrainResult.MoreBuffered` if another complete or malformed frame remains after hitting `max_requests`.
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
    if srv.clients[client_slot].closing {
      return DrainResult.Done;
    }

    let view = recv_view(rx, srv.clients[client_slot]);
    match peek_msg(view) {
      Incomplete => {
        return DrainResult.Done;
      },
      Malformed => {
        post_error(
          srv,
          tx,
          client_slot,
          DISPLAY_ID,
          wl::DISPLAY_ERROR_INVALID_METHOD,
          "invalid wire header",
        );

        return DrainResult.Done;
      },
      Complete message => {
        let msg_len = message.header.size as i64;

        // borrow payload zero-copy from rx while dispatch mutates tx and srv
        match Dispatch(srv, tx, client_slot, message.header, view[HEADER_BYTES..msg_len]) {
          NeedFds => {
            return DrainResult.WaitingFds;
          },
          Consumed => {
            consume_recv(srv.clients[client_slot], msg_len);
            processed += 1;
          },
        }
      },
    }
  }

  if srv.clients[client_slot].closing { return DrainResult.Done; }

  return match peek_msg(recv_view(rx, srv.clients[client_slot])) {
    Incomplete => DrainResult.Done,
    _ => DrainResult.MoreBuffered,
  };
}
