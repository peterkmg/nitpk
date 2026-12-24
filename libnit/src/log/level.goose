// Log severity levels, runtime/compile-time filtering, and clock origin.
namespace log;

import os;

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

var min_level: i32 = 3; // Level.Info
var start_ns: i64 = 0;
var frame_trace: bool = false;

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

// Sets the active runtime minimum log level.
//
// **Parameters**
//
// - `level` — Highest-verbosity level allowed to emit.
fn set_level(level: Level) { min_level = level.level_rank(); }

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
//
// **Parameters**
//
// - `level` — Candidate log severity to test.
//
// **Returns**
//
// `true` if `level` is non-Off and within both compile-time and runtime limits.
fn enabled(level: Level) -> bool {
  let rank = level.level_rank();
  rank > 0 && rank <= MAX_COMPILE_LEVEL && rank <= min_level
}

// Enables or disables structured per-frame latency attribution tracing.
//
// **Parameters**
//
// - `active` — `true` to capture stage timestamps and GPU queries, `false` to skip them.
fn set_frame_trace(active: bool) { frame_trace = active; }

// Reports whether per-frame latency tracing is active.
//
// **Returns**
//
// `true` if stage tracing is enabled.
fn frame_trace_enabled() -> bool { frame_trace }

// Captures the monotonic startup clock origin for elapsed log timestamps.
fn start_clock() {
  start_ns = clock_ns();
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
