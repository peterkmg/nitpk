// Buffered Wayland wire frame draining with FD-readiness suspension.
namespace wire;

import slice_pool;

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
