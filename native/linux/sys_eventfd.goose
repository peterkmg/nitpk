// Eventfd creation and nonblocking signaling wrappers.
namespace linux;

const EFD_CLOEXEC: i32 = 0x80000;
const EFD_NONBLOCK: i32 = 0x800;

extern fn eventfd_create(initval: u32, flags: i32) -> i32 = "shim_eventfd_create";

extern fn eventfd_read_raw(fd: i32, out: u64&) -> i32 = "shim_eventfd_read";

extern fn eventfd_write_raw(fd: i32, val: u64) -> i32 = "shim_eventfd_write";

// Signals `fd` by adding `1` to its counter, retrying `EINTR`.
//
// **Parameters**
//
// - `fd` — Open eventfd descriptor.
//
// **Returns**
//
// `true` if the counter was incremented or already saturated (`EAGAIN`).
// `false` on a fatal write error or invalid descriptor.
fn eventfd_signal(fd: i32) -> bool {
  guard fd >= 0 else { return false; }

  loop {
    if eventfd_write_raw(fd, 1) == 0 {
      return true;
    }

    let err = errno();
    if err == EINTR {
      continue;
    }

    return err == EAGAIN;
  }
}

// Drains the accumulated counter from a nonblocking eventfd, retrying `EINTR`.
//
// **Parameters**
//
// - `fd` — Open nonblocking eventfd descriptor.
//
// **Returns**
//
// `true` if the counter was read or was already zero (`EAGAIN`).
// `false` on a fatal read error or invalid descriptor.
fn eventfd_drain(fd: i32) -> bool {
  guard fd >= 0 else { return false; }

  var value: u64 = 0;
  loop {
    if eventfd_read_raw(fd, value) == 0 {
      return true;
    }

    let err = errno();
    if err == EINTR {
      continue;
    }

    return err == EAGAIN;
  }
}
