// Raw socket burst helper for testing multi-batch drains, half-close EOF, and EPOLLHUP.
namespace probe_client;

import linux;

// How `burst_sync` terminates the client socket after writing the sync burst.
enum BurstEnd {
  Close,
  ShutdownWrite,
}

// Writes `count` back-to-back `wl_display.sync` frames and either closes immediately or verifies EOF drain.
//
// **Parameters**
//
// - `count` — Number of sync requests.
// - `ending` — Whether to close immediately or half-close and drain replies.
//
// **Returns**
//
// `true` if the burst and requested shutdown checks succeed, `false` otherwise.
fn burst_sync(count: i64, ending: BurstEnd) -> bool {
  let fd = display_socket();

  // if socket connection failed, abort burst
  guard fd >= 0 else { return false; }

  defer platform::close_fd(fd);

  var bytes: u8[>..] = [];
  for i in count {
    wl_req::req_display_sync(bytes, wire::DISPLAY_ID, (i + 2) as u32);
  }

  // if writing burst bytes failed, abort burst
  guard platform::socket_write(fd, bytes) else { return false; }

  if ending == BurstEnd.Close {
    return true;
  }

  // if half-closing write end failed, abort burst
  guard platform::shutdown_write(fd) else { return false; }

  var buffer = default<u8[512]>();
  var received: i64 = 0;
  loop {
    let n = platform::socket_read(fd, buffer);

    // if socket read failed before clean EOF, fail burst check
    guard n >= 0 else { return false; }

    if n == 0 {
      // each sync emits wl_callback.done (12 B) + wl_display.delete_id (12 B) = 24 bytes
      return received == count * 24;
    }

    received += n;
  }
}
