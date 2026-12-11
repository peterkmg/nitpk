// Command-line argument parsing for nitpk.
namespace cli;

import os;

import src.log.log;

const USAGE = "usage: nitpk [--socket NAME] [--ready-fd FD] [--log-level LEVEL] [--log-stats]\n";
const MAX_FD_VALUE: u64 = 0x7FFFFFFF;

// Parsed command-line configuration for compositor startup.
struct Options {
  socket_name: u8[..128] = [],
  ready_fd: i32 = -1,
  log_level: log::Level = log::Level.Info,
  has_log_level: bool = false,
  log_stats: bool = false,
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
  // if empty or starts with a non-digit (like '+' or '-'), reject as invalid fd
  guard text.len > 0 && text[0] >= '0' && text[0] <= '9' else { return -1, false; }

  let val, ok = parse_uint(text);

  // if not a valid unsigned integer or exceeds i32 max, reject with -1
  guard ok && val <= MAX_FD_VALUE else { return -1, false; }

  return val as i32, true;
}

// Validates that a relative Wayland socket name is non-empty, bounded, and path-safe.
//
// **Parameters**
//
// - `name` — Candidate Wayland socket filename to place inside XDG_RUNTIME_DIR.
//
// **Returns**
//
// `true` if length is 1..=128 and contains no '/' or NUL bytes.
// `false` otherwise.
fn is_valid_socket_name(name: const u8[:]) -> bool {
  // if empty or exceeds 128-byte buffer limit, reject socket name
  guard name.len > 0 && name.len <= 128 else { return false; }

  for ch in name {
    if ch == '/' || ch == 0 {
      return false;
    }
  }

  return true;
}

// Parses process command-line flags into out, defaulting socket_name to "wayland-nitpk".
// Recognizes --socket NAME, --ready-fd FD, and --log-stats; rejects unknown flags.
//
// **Parameters**
//
// - `out` — Options struct reset and populated with parsed CLI flags and defaults.
//
// **Returns**
//
// `true` if all arguments parsed cleanly.
// `false` if usage should be printed.
fn parse(out: Options&) -> bool {
  let argv = args();

  out.socket_name.clear();
  out.socket_name.append("wayland-nitpk");

  var i: i64 = 1;
  while i < argv.len {
    let arg = argv[i];
    if arg == "--socket" {
      // if --socket has no following value, fail parsing
      guard i + 1 < argv.len else { return false; }

      i += 1;

      // if socket name is empty, too long, or contains '/' or NUL, fail parsing
      guard is_valid_socket_name(argv[i]) else { return false; }

      out.socket_name.clear();
      out.socket_name.append(argv[i]);
    } else if arg == "--ready-fd" {
      // if --ready-fd has no following value, fail parsing
      guard i + 1 < argv.len else { return false; }

      i += 1;

      let fd, ok = parse_fd(argv[i]);

      // if --ready-fd is not a valid non-negative i32, fail parsing
      guard ok else { return false; }

      out.ready_fd = fd;
    } else if arg == "--log-level" {
      // if --log-level has no following value, fail parsing
      guard i + 1 < argv.len else { return false; }

      i += 1;

      let lvl, ok = log::parse_level(argv[i]);

      // if --log-level is not a recognized severity name, fail parsing
      guard ok else { return false; }

      out.log_level = lvl;
      out.has_log_level = true;
    } else if arg == "--log-stats" {
      out.log_stats = true;
    } else {
      return false;
    }

    i += 1;
  }

  return true;
}
