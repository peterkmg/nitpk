// Raw Unix domain socket address layout and path limits.
namespace linux;

const MAX_UNIX_PATH: i64 = 107;
const MAX_LOCK_PATH: i64 = 255;

struct UnixAddress {
  family: u16 = AF_UNIX as u16,
  path: u8[108] = [0; 108],
}
