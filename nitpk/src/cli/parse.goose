// Command-line and environment configuration parsing for nitpk.
namespace cli;

import os;

import libnit;
import src.config.model;
import src.utils.ascii;

const USAGE = "usage: nitpk [--config FILE] [--socket NAME] [--nested DISPLAY | --offscreen WxH] [--ready-fd FD]\n";
const USAGE_OPTS = "             [--log-level LEVEL] [--log-stats] [--trace-frames]\n";
const MAX_FD_VALUE: u64 = 0x7FFFFFFF;
const MAX_OFFSCREEN_DIM: u64 = 16384;

// Parsed startup configuration for nitpk (combining defaults, environment, and CLI flags).
struct Options {
  config_path: u8[..config::MAX_PATH] = [],
  socket_name: u8[..server::MAX_SOCKET_NAME] = [],
  backend_type: backend::BackendType = backend::BackendType.Headless,
  display: u8[..platform::MAX_UNIX_PATH] = [],
  offscreen_width: u32 = 0,
  offscreen_height: u32 = 0,
  ready_fd: i32 = -1,
  log_level: log::Level = log::Level.Info,
  has_log_level: bool = false,
  log_stats: bool = false,
  trace_frames: bool = false,
  has_trace_frames: bool = false,
  gpu_calibration: bool = true,
}

// Parses a log level name (`off`, `error`, `warn`, `info`, `debug`, `trace`), ASCII case-insensitively.
//
// **Parameters**
//
// - `raw` — Candidate level name from CLI flags or `NITPK_LOG`.
//
// **Returns**
//
// Parsed `log::Level` and `true` on match, or `(log::Level.Info, false)` if unrecognized.
fn parse_log_level(raw: const u8[:]) -> log::Level, bool {
  guard raw.len > 0 && raw.len <= 5 else { return log::Level.Info, false; }

  if utils::eq_ignore_ascii_case(raw, "off") { return log::Level.Off, true; }
  if utils::eq_ignore_ascii_case(raw, "error") { return log::Level.Error, true; }
  if utils::eq_ignore_ascii_case(raw, "warn") { return log::Level.Warn, true; }
  if utils::eq_ignore_ascii_case(raw, "info") { return log::Level.Info, true; }
  if utils::eq_ignore_ascii_case(raw, "debug") { return log::Level.Debug, true; }
  if utils::eq_ignore_ascii_case(raw, "trace") { return log::Level.Trace, true; }

  return log::Level.Info, false;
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

// Parses a single positive offscreen dimension within `1..=MAX_OFFSCREEN_DIM`.
fn parse_dim(text: const u8[:]) -> u32, bool {
  guard text.len > 0 && text[0] >= '0' && text[0] <= '9' else { return 0, false; }

  let val, ok = parse_uint(text);
  guard ok && val > 0 && val <= MAX_OFFSCREEN_DIM else { return 0, false; }

  return val as u32, true;
}

// Parses an offscreen output geometry string of the form `<width>x<height>`.
//
// **Parameters**
//
// - `text` — Raw CLI argument slice following `--offscreen`.
// - `width` — Populated with parsed positive width on success.
// - `height` — Populated with parsed positive height on success.
//
// **Returns**
//
// `true` on success, or `false` if malformed or out of range.
fn parse_offscreen_size(text: const u8[:], width: u32&, height: u32&) -> bool {
  let sep = position(text, 'x');
  guard sep > 0 && sep + 1 < text.len else { return false; }

  let w, ok_w = parse_dim(text[..sep]);
  let h, ok_h = parse_dim(text[sep + 1..]);
  guard ok_w && ok_h else { return false; }

  width = w;
  height = h;

  return true;
}

// Validates mutually exclusive output flags and records the selected `BackendType`.
fn select_backend_type(out: Options&) -> bool {
  guard out.display.len == 0 || out.offscreen_width == 0 else { return false; }

  if out.display.len > 0 {
    out.backend_type = backend::BackendType.Nested;
  } else if out.offscreen_width > 0 {
    out.backend_type = backend::BackendType.Offscreen;
  } else {
    out.backend_type = backend::BackendType.Headless;
  }

  return true;
}

// Applies `NITPK_LOG`, `NITPK_TRACE_FRAMES`, and `NITPK_GPU_CALIBRATION` from the process
// environment without overriding flags already supplied on the command line.
//
// **Parameters**
//
// - `out` — Parsed CLI options to fill with environment defaults.
fn apply_env(out: Options&) {
  var raw: u8[>..] = [];
  if !out.has_log_level && env("NITPK_LOG", raw) {
    let parsed, ok = parse_log_level(raw);
    if ok {
      out.log_level = parsed;
    }
  }

  raw.clear();
  if !out.has_trace_frames && env("NITPK_TRACE_FRAMES", raw) {
    let parsed, ok = utils::parse_bool(raw);
    if ok {
      out.trace_frames = parsed;
    }
  }

  raw.clear();
  if env("NITPK_GPU_CALIBRATION", raw) {
    let parsed, ok = utils::parse_bool(raw);
    if ok {
      out.gpu_calibration = parsed;
    }
  }
}

// Parses a `--nested` display argument (either an absolute socket path or a Wayland socket name).
fn parse_nested_display(name: const u8[:], out: Options&) -> bool {
  guard name.len > 0 && name.len <= platform::MAX_UNIX_PATH && position(name, 0) < 0 else { return false; }
  guard name[0] == '/' || server::is_valid_socket_name(name) else { return false; }

  out.display.clear();
  out.display.append(name);

  return true;
}

// Applies one option that consumes a following value argument.
fn parse_value_flag(flag: const u8[:], val: const u8[:], out: Options&) -> bool {
  if flag == "--config" {
    guard val.len > 0 && val.len < config::MAX_PATH && out.config_path.len == 0 else { return false; }
    out.config_path.append(val);
    return true;
  }

  if flag == "--socket" {
    guard server::is_valid_socket_name(val) else { return false; }
    out.socket_name.clear();
    out.socket_name.append(val);
    return true;
  }

  if flag == "--nested" {
    return parse_nested_display(val, out);
  }

  if flag == "--offscreen" {
    return parse_offscreen_size(val, out.offscreen_width, out.offscreen_height);
  }

  if flag == "--ready-fd" {
    let fd, ok = parse_fd(val);
    guard ok else { return false; }

    out.ready_fd = fd;

    return true;
  }

  if flag == "--log-level" {
    let lvl, ok = parse_log_level(val);
    guard ok else { return false; }

    out.log_level = lvl;
    out.has_log_level = true;

    return true;
  }

  return false;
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
// `true` if all arguments parsed cleanly, or `false` if usage should be printed.
fn parse<Arg>(argv: const Arg[:], out: Options&) -> bool {
  out = Options {};
  out.socket_name.append("wayland-nitpk");

  var i: i64 = 1;
  while i < argv.len {
    let arg = argv[i];
    if arg == "--log-stats" {
      out.log_stats = true;
    } else if arg == "--trace-frames" {
      out.trace_frames = true;
      out.has_trace_frames = true;
    } else {
      guard i + 1 < argv.len else { return false; }
      i += 1;
      guard parse_value_flag(arg, argv[i], out) else { return false; }
    }
    i += 1;
  }

  return out.select_backend_type();
}
