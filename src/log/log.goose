// Zero-allocation structured stderr logger for nitpk.
namespace log;

import os;

const LINE_CAP: i64 = 512;
const LINE_TEXT_CAP: i64 = 511; // reserve final byte for trailing '\n'
const MAX_COMPILE_LEVEL: i32 = 5;

// Log severity levels ordered from silent (`Off`) to most verbose (`Trace`).
enum Level {
  Off,
  Error,
  Warn,
  Info,
  Debug,
  Trace,
}

// Stack-allocated single-line log builder emitted atomically in one `write_stderr` call.
struct Line {
  buf: u8[..512] = [],
}

var min_level: i32 = 3; // Level.Info
var start_ns: i64 = 0;

// Maps a `Level` variant to its numeric severity rank (`0` = Off .. `5` = Trace).
//
// **Parameters**
//
// - `level` — Severity level to convert.
//
// **Returns**
//
// Integer rank in `0..=5`.
fn level_rank(level: Level) -> i32 {
  match level {
    Off => 0,
    Error => 1,
    Warn => 2,
    Info => 3,
    Debug => 4,
    Trace => 5,
  }
}

// Maps a `Level` variant to its fixed uppercase tag printed in log lines.
//
// **Parameters**
//
// - `level` — Severity level to format.
//
// **Returns**
//
// Short uppercase label slice.
fn level_name(level: Level) -> const u8[:] {
  match level {
    Off => "OFF",
    Error => "ERROR",
    Warn => "WARN",
    Info => "INFO",
    Debug => "DEBUG",
    Trace => "TRACE",
  }
}

// Parses a log level name (`off`, `error`, `warn`, `info`, `debug`, `trace`), ASCII case-insensitively.
//
// **Parameters**
//
// - `raw` — Candidate level name from CLI flags or `NITPK_LOG`.
//
// **Returns**
//
// Parsed `Level` and `true` on match, or `(Level.Info, false)` if unrecognized.
fn parse_level(raw: const u8[:]) -> Level, bool {
  // if input is empty or longer than the longest valid level name ("error"/"debug"/"trace"), reject
  guard raw.len > 0 && raw.len <= 5 else { return Level.Info, false; }

  var lower: u8[..5] = [];
  for ch in raw {
    if ch >= 'A' && ch <= 'Z' {
      lower.push(ch + 32);
    } else {
      lower.push(ch);
    }
  }

  if lower == "off" { return Level.Off, true; }
  if lower == "error" { return Level.Error, true; }
  if lower == "warn" { return Level.Warn, true; }
  if lower == "info" { return Level.Info, true; }
  if lower == "debug" { return Level.Debug, true; }
  if lower == "trace" { return Level.Trace, true; }

  return Level.Info, false;
}

// Sets the active runtime minimum log level.
//
// **Parameters**
//
// - `level` — Highest-verbosity level allowed to emit.
fn set_level(level: Level) { min_level = level_rank(level); }

// Returns the active runtime minimum log level.
//
// **Returns**
//
// Current `Level` threshold.
fn get_level() -> Level {
  match min_level {
    0 => Level.Off,
    1 => Level.Error,
    2 => Level.Warn,
    3 => Level.Info,
    4 => Level.Debug,
    _ => Level.Trace,
  }
}

// Reports whether `level` will be emitted under both compile-time and runtime thresholds.
// Guard hot-path structured logging behind `if log::enabled(...)` to skip all formatting work.
//
// **Parameters**
//
// - `level` — Candidate log severity to test.
//
// **Returns**
//
// `true` if `level` is non-Off and within both compile-time and runtime limits.
fn enabled(level: Level) -> bool {
  let rank = level_rank(level);
  rank > 0 && rank <= MAX_COMPILE_LEVEL && rank <= min_level
}

// Captures the monotonic startup clock origin and applies `NITPK_LOG` when set to a valid level.
fn init_from_env() {
  start_ns = clock_ns();

  var raw: u8[>..] = [];
  if env("NITPK_LOG", raw) {
    let parsed, ok = parse_level(raw);
    if ok {
      set_level(parsed);
    }
  }
}

// Appends up to the remaining text capacity (`LINE_TEXT_CAP`) of `out`, clipping safely without panicking.
//
// **Parameters**
//
// - `out` — Fixed-capacity line buffer.
// - `s` — UTF-8 slice to append.
fn append_clipped(out: u8[..512]&, s: const u8[:]) {
  let avail = LINE_TEXT_CAP - out.len;

  // if buffer has no remaining text capacity, clip silently
  guard avail > 0;

  let n = min(s.len, avail);
  out.append(s[..n]);
}

// Appends a base-10 unsigned 64-bit integer into `out` without heap allocation.
//
// **Parameters**
//
// - `out` — Fixed-capacity line buffer.
// - `val` — Unsigned integer value to format.
fn append_u64(out: u8[..512]&, val: u64) {
  // fill from the end so zero and the full u64 range need only one buffer
  var digits: u8[20] = [0; 20];
  var start = digits.len;
  var n = val;
  loop {
    start -= 1;
    digits[start] = '0' + ((n % 10) as! u8);
    n /= 10;
    if n == 0 { break; }
  }

  append_clipped(out, digits[start..]);
}

// Appends a base-10 signed 64-bit integer into `out` without heap allocation.
//
// **Parameters**
//
// - `out` — Fixed-capacity line buffer.
// - `val` — Signed integer value to format.
fn append_i64(out: u8[..512]&, val: i64) {
  if val < 0 {
    append_clipped(out, "-");

    // cast via u64 negation to handle i64 minimum (-2^63) without signed overflow
    let mag = 0 - (val as! u64);
    append_u64(out, mag);

    return;
  }

  append_u64(out, val as u64);
}

// Appends a zero-padded 3-digit millisecond fraction (`000`..`999`) into `out`.
//
// **Parameters**
//
// - `out` — Fixed-capacity line buffer.
// - `ms` — Millisecond remainder in `0..1000`.
fn append_ms_fraction(out: u8[..512]&, ms: u64) {
  var frac: u8[3] = [
    '0' + (((ms / 100) % 10) as! u8),
    '0' + (((ms / 10) % 10) as! u8),
    '0' + ((ms % 10) as! u8),
  ];

  append_clipped(out, frac);
}

// Formats a log line prefix `[secs.mmm] LEVEL [scope] ` into `out`.
//
// **Parameters**
//
// - `out` — Fixed-capacity destination buffer.
// - `elapsed_ms` — Monotonic milliseconds since logger startup.
// - `level` — Severity level tag.
// - `scope` — Subsystem label (e.g., `"compositor"`, `"wire"`, `"core"`).
fn format_prefix(out: u8[..512]&, elapsed_ms: u64, level: Level, scope: const u8[:]) {
  out.clear();
  append_clipped(out, "[");
  append_u64(out, elapsed_ms / 1000);
  append_clipped(out, ".");
  append_ms_fraction(out, elapsed_ms % 1000);
  append_clipped(out, "] ");
  append_clipped(out, level_name(level));
  append_clipped(out, " [");
  append_clipped(out, scope);
  append_clipped(out, "] ");
}

// Formats a complete newline-terminated log line into `out` without writing to stderr.
//
// **Parameters**
//
// - `out` — Fixed-capacity destination buffer.
// - `elapsed_ms` — Monotonic milliseconds since logger startup.
// - `level` — Severity level tag.
// - `scope` — Subsystem label.
// - `msg` — Message text.
fn format_line(out: u8[..512]&, elapsed_ms: u64, level: Level, scope: const u8[:], msg: const u8[:]) {
  format_prefix(out, elapsed_ms, level, scope);
  append_clipped(out, msg);
  out.push('\n');
}

// Returns monotonic milliseconds elapsed since logger initialization (initializing on first call if needed).
//
// **Returns**
//
// Non-negative elapsed milliseconds.
fn elapsed_ms() -> u64 {
  let now = clock_ns();

  if start_ns == 0 {
    start_ns = now;
    return 0;
  }

  let delta = now - start_ns;

  return if delta > 0 { (delta / 1_000_000) as u64 } else { 0 };
}

// Begins a stack-allocated structured log line with timestamp, level, and subsystem prefix.
// Callers on hot paths should guard with `if log::enabled(level)` before calling `begin`.
//
// **Parameters**
//
// - `level` — Severity level tag.
// - `scope` — Subsystem label.
//
// **Returns**
//
// Initialized `Line` builder ready for `text` and `kv_*` appends.
fn begin(level: Level, scope: const u8[:]) -> Line {
  var line = Line {};
  format_prefix(line.buf, elapsed_ms(), level, scope);

  return line;
}

// Appends raw text onto a `Line` builder.
//
// **Parameters**
//
// - `line` — Destination line builder.
// - `s` — UTF-8 text to append.
fn text(line: Line&, s: const u8[:]) {
  append_clipped(line.buf, s);
}

// Starts a structured field with a space, its key and the equals sign.
//
// **Parameters**
//
// - `line` — Destination line builder.
// - `key` — Field name.
fn append_key(line: Line&, key: const u8[:]) {
  append_clipped(line.buf, " ");
  append_clipped(line.buf, key);
  append_clipped(line.buf, "=");
}

// Appends a space-prefixed `key=value` string field onto a `Line` builder.
//
// **Parameters**
//
// - `line` — Destination line builder.
// - `key` — Field name.
// - `val` — Field string value.
fn kv_str(line: Line&, key: const u8[:], val: const u8[:]) {
  append_key(line, key);
  append_clipped(line.buf, val);
}

// Appends a space-prefixed `key=value` signed integer field onto a `Line` builder.
//
// **Parameters**
//
// - `line` — Destination line builder.
// - `key` — Field name.
// - `val` — Signed 64-bit integer value.
fn kv_i64(line: Line&, key: const u8[:], val: i64) {
  append_key(line, key);
  append_i64(line.buf, val);
}

// Appends a space-prefixed `key=value` unsigned integer field onto a `Line` builder.
//
// **Parameters**
//
// - `line` — Destination line builder.
// - `key` — Field name.
// - `val` — Unsigned 64-bit integer value.
fn kv_u64(line: Line&, key: const u8[:], val: u64) {
  append_key(line, key);
  append_u64(line.buf, val);
}

// Appends the trailing newline and flushes `line` to stderr in a single write.
//
// **Parameters**
//
// - `line` — Completed line builder to emit.
fn finish(line: Line&) {
  line.buf.push('\n');
  write_stderr(line.buf);
}

// Emits a single-message log line to stderr if `level` is enabled.
//
// **Parameters**
//
// - `level` — Severity level.
// - `scope` — Subsystem label.
// - `msg` — Message text.
fn emit(level: Level, scope: const u8[:], msg: const u8[:]) {
  // if level is filtered out, return before reading the clock or formatting
  guard enabled(level);

  var buf: u8[..512] = [];
  format_line(buf, elapsed_ms(), level, scope, msg);
  write_stderr(buf);
}

// Emits an `Error`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Error message text.
fn error(scope: const u8[:], msg: const u8[:]) { emit(Level.Error, scope, msg); }

// Emits a `Warn`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Warning message text.
fn warn(scope: const u8[:], msg: const u8[:]) { emit(Level.Warn, scope, msg); }

// Emits an `Info`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Informational message text.
fn info(scope: const u8[:], msg: const u8[:]) { emit(Level.Info, scope, msg); }

// Emits a `Debug`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Debug message text.
fn debug(scope: const u8[:], msg: const u8[:]) { emit(Level.Debug, scope, msg); }

// Emits a `Trace`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Trace message text.
fn trace(scope: const u8[:], msg: const u8[:]) { emit(Level.Trace, scope, msg); }
