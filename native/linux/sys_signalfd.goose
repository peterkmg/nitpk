namespace linux;

const SFD_NONBLOCK: i32 = 0x800;
const SFD_CLOEXEC: i32 = O_CLOEXEC;

extern fn create_signalfd(numbers: const i32&, count: u64, flags: i32) -> i32 = "shim_signalfd_create";

extern fn read_signal_record(fd: i32) -> i32 = "shim_read_signal_record";

fn signalfd_create(numbers: const i32[:], flags: i32) -> i32 {
  guard numbers.len > 0 else { return -1; }
  return create_signalfd(numbers[0], numbers.len as u64, flags);
}

fn signalfd_drain(fd: i32) -> bool {
  var got = false;
  loop {
    let n = read_signal_record(fd);
    if n == 1 {
      got = true;
    } else if n == 0 || errno() != EINTR {
      return got;
    }
  }
}
