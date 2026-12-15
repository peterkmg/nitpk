// Command-line argument parsing for nitpk.
namespace cli;

import native.linux;
import src.log.log;
import src.wire.socket_name;

const USAGE = "usage: nitpk [--socket NAME] [--nested DISPLAY] [--ready-fd FD]\n";
const USAGE_OPTS = "             [--log-level LEVEL] [--log-stats] [--trace-frames]\n";
const MAX_FD_VALUE: u64 = 0x7FFFFFFF;

// Parsed command-line configuration for compositor startup.
struct Options {
  socket_name: u8[..wire::MAX_SOCKET_NAME] = [],
  display: u8[..linux::MAX_UNIX_PATH] = [],
  ready_fd: i32 = -1,
  log_level: log::Level = log::Level.Info,
  has_log_level: bool = false,
  log_stats: bool = false,
  trace_frames: bool = false,
}

// Parses a non-negative base-10 file descriptor string that fits in a signed 32-bit fd.
//
// **Parameters**
//
// - `text` — Raw CLI argument slice following --ready-fd.
//
// **Returns**
//
// Parsed fd and `true` on success, or `(-1, false)` if malformed or out of range.
fn parse_fd(text: const u8[:]) -> i32, bool {
  // reject empty strings or leading signs ('+'/'-') before parsing base-10 digits
  guard text.len > 0 && text[0] >= '0' && text[0] <= '9' else { return -1, false; }

  let val, ok = parse_uint(text);
  guard ok && val <= MAX_FD_VALUE else { return -1, false; }

  return val as i32, true;
}

// Parses compositor command-line flags, defaulting the socket name to "wayland-nitpk".
//
// **Parameters**
//
// - `argv` — Byte strings including the program name. Accepts both process arguments and string literals.
// - `out` — Options reset to defaults before parsing.
//
// **Returns**
//
// `true` if all arguments parsed cleanly.
// `false` if usage should be printed.
fn parse<Arg>(argv: const Arg[:], out: Options&) -> bool {
  out = Options {};
  out.socket_name.append("wayland-nitpk");

  var i: i64 = 1;
  while i < argv.len {
    let arg = argv[i];
    if arg == "--socket" {
      guard i + 1 < argv.len else { return false; }
      i += 1;

      guard wire::is_valid_socket_name(argv[i]) else { return false; }

      out.socket_name.clear();
      out.socket_name.append(argv[i]);
    } else if arg == "--nested" {
      guard i + 1 < argv.len else { return false; }
      i += 1;

      let name = argv[i];
      guard name.len > 0 && name.len <= linux::MAX_UNIX_PATH && position(name, 0) < 0 else { return false; }
      guard name[0] == '/' || wire::is_valid_socket_name(name) else { return false; }

      out.display.clear();
      out.display.append(name);
    } else if arg == "--ready-fd" {
      guard i + 1 < argv.len else { return false; }
      i += 1;

      let fd, ok = parse_fd(argv[i]);
      guard ok else { return false; }

      out.ready_fd = fd;
    } else if arg == "--log-level" {
      guard i + 1 < argv.len else { return false; }
      i += 1;

      let lvl, ok = log::parse_level(argv[i]);
      guard ok else { return false; }

      out.log_level = lvl;
      out.has_log_level = true;
    } else if arg == "--log-stats" {
      out.log_stats = true;
    } else if arg == "--trace-frames" {
      out.trace_frames = true;
    } else {
      return false;
    }

    i += 1;
  }

  return true;
}
