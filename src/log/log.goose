// Zero-allocation structured stderr logger and fluent line builder for nitpk.
namespace log;

import os;

import .level;

const LINE_CAP: i64 = 512;
const LINE_TEXT_CAP: i64 = 511; // reserve final byte for trailing '\n'

// Lightweight handle over a stack-allocated single-line log buffer for fluent field chaining.
struct Line {
  buf: u8[..512]&,
}

// Appends up to the remaining text capacity (`LINE_TEXT_CAP`) of `out`, clipping safely without panicking.
//
// **Parameters**
//
// - `out` — Fixed-capacity line buffer.
// - `text` — UTF-8 slice to append.
fn append_clipped(out: u8[..512]&, text: const u8[:]) {
  let avail = LINE_TEXT_CAP - out.len;

  // clip silently once text capacity is full so the trailing newline always fits
  guard avail > 0;

  out.append(text[..min(text.len, avail)]);
}

// Formats a scalar into a small stack buffer and appends it safely to `out`.
//
// **Parameters**
//
// - `out` — Fixed-capacity line buffer.
// - `val` — Scalar value supported by Goose `format`.
fn append_scalar<Value>(out: u8[..512]&, val: Value) {
  var tmp: u8[..32] = [];
  format(tmp, val);
  append_clipped(out, tmp);
}

// Formats the prefix `[secs.mmm] LEVEL [scope] msg` into `out` without a trailing newline.
// Kept non-generic so every structured call site shares one prefix implementation.
//
// **Parameters**
//
// - `out` — Fixed-capacity destination buffer.
// - `elapsed` — Monotonic milliseconds since logger startup.
// - `level` — Severity level tag.
// - `scope` — Subsystem label (e.g., `"compositor"`, `"wire"`, `"core"`).
// - `msg` — Message text.
fn format_header(out: u8[..512]&, elapsed: u64, level: Level, scope: const u8[:], msg: const u8[:]) {
  out.clear();

  let ms = elapsed % 1000;
  var frac: u8[3] = [
    '0' + (((ms / 100) % 10) as! u8),
    '0' + (((ms / 10) % 10) as! u8),
    '0' + ((ms % 10) as! u8),
  ];

  append_clipped(out, "[");
  append_scalar(out, elapsed / 1000);
  append_clipped(out, ".");
  append_clipped(out, frac);
  append_clipped(out, "] ");
  append_clipped(out, level_name(level));
  append_clipped(out, " [");
  append_clipped(out, scope);
  append_clipped(out, "] ");
  append_clipped(out, msg);
}

// Formats a complete newline-terminated structured log line into `out` without writing to stderr.
//
// **Parameters**
//
// - `out` — Fixed-capacity destination buffer.
// - `elapsed` — Monotonic milliseconds since logger startup.
// - `level` — Severity level tag.
// - `scope` — Subsystem label (e.g., `"compositor"`, `"wire"`, `"core"`).
// - `msg` — Message text.
// - `WriteFields` — Block or function appending `key=value` fields onto the `Line`.
fn format_line<WriteFields>(out: u8[..512]&, elapsed: u64, level: Level, scope: const u8[:], msg: const u8[:]) {
  format_header(out, elapsed, level, scope, msg);
  WriteFields(Line {
    buf: out
  });
  out.push('\n');
}

// Formats a complete newline-terminated log line into `out` without writing to stderr.
//
// **Parameters**
//
// - `out` — Fixed-capacity destination buffer.
// - `elapsed` — Monotonic milliseconds since logger startup.
// - `level` — Severity level tag.
// - `scope` — Subsystem label.
// - `msg` — Message text.
fn format_line(out: u8[..512]&, elapsed: u64, level: Level, scope: const u8[:], msg: const u8[:]) {
  format_line(out, elapsed, level, scope, msg) {
    _ => {}
  };
}

// Starts a structured field with a leading space, key name, and equals sign.
//
// **Parameters**
//
// - `line` — Destination line handle.
// - `key` — Field name.
fn append_key(line: Line, key: const u8[:]) {
  append_clipped(line.buf, " ");
  append_clipped(line.buf, key);
  append_clipped(line.buf, "=");
}

// Appends a `key=value` string field onto `line`.
//
// **Parameters**
//
// - `line` — Destination line handle.
// - `key` — Field name.
// - `val` — UTF-8 string value.
//
// **Returns**
//
// The same `Line` handle for fluent chaining.
fn str(line: Line, key: const u8[:], val: const u8[:]) -> Line {
  append_key(line, key);
  append_clipped(line.buf, val);
  return line;
}

// Appends a `key=value` signed integer field onto `line`.
//
// **Parameters**
//
// - `line` — Destination line handle.
// - `key` — Field name.
// - `val` — Signed integer value.
//
// **Returns**
//
// The same `Line` handle for fluent chaining.
fn int(line: Line, key: const u8[:], val: i64) -> Line {
  append_key(line, key);
  append_scalar(line.buf, val);
  return line;
}

// Appends a `key=value` unsigned integer field onto `line`.
//
// **Parameters**
//
// - `line` — Destination line handle.
// - `key` — Field name.
// - `val` — Unsigned integer value.
//
// **Returns**
//
// The same `Line` handle for fluent chaining.
fn uint(line: Line, key: const u8[:], val: u64) -> Line {
  append_key(line, key);
  append_scalar(line.buf, val);
  return line;
}

// Appends a `key=value` boolean field onto `line`.
//
// **Parameters**
//
// - `line` — Destination line handle.
// - `key` — Field name.
// - `val` — Boolean value formatted as `true` or `false`.
//
// **Returns**
//
// The same `Line` handle for fluent chaining.
fn flag(line: Line, key: const u8[:], val: bool) -> Line {
  str(line, key, if val { "true" } else { "false" })
}

// Formats and writes one structured log line to stderr on the cold emission path.
//
// **Parameters**
//
// - `level` — Severity level.
// - `scope` — Subsystem label.
// - `msg` — Message text.
// - `WriteFields` — Block or function appending `key=value` fields onto the `Line`.
fn write_line<WriteFields>(level: Level, scope: const u8[:], msg: const u8[:]) {
  var buf: u8[..512] = [];
  format_line(buf, elapsed_ms(), level, scope, msg, WriteFields);
  write_stderr(buf);
}

// Emits a structured log line to stderr if `level` is enabled, skipping `WriteFields` when disabled.
//
// **Parameters**
//
// - `level` — Severity level.
// - `scope` — Subsystem label.
// - `msg` — Message text.
// - `WriteFields` — Block or function appending `key=value` fields onto the `Line`.
fn emit<WriteFields>(level: Level, scope: const u8[:], msg: const u8[:]) {
  // guard keeps the enabled formatting path cold so disabled call sites stay a single branch
  guard !enabled(level) else {
    write_line(level, scope, msg, WriteFields);
    return;
  }
}

// Emits a single-message log line to stderr if `level` is enabled.
//
// **Parameters**
//
// - `level` — Severity level.
// - `scope` — Subsystem label.
// - `msg` — Message text.
fn emit(level: Level, scope: const u8[:], msg: const u8[:]) {
  emit(level, scope, msg) {
    _ => {}
  };
}

// Emits an `Error`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Error message text.
fn error(scope: const u8[:], msg: const u8[:]) { emit(Level.Error, scope, msg); }

// Emits a structured `Error`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Error message text.
// - `WriteFields` — Block or function appending `key=value` fields onto the `Line`.
fn error<WriteFields>(scope: const u8[:], msg: const u8[:]) { emit(Level.Error, scope, msg, WriteFields); }

// Emits a `Warn`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Warning message text.
fn warn(scope: const u8[:], msg: const u8[:]) { emit(Level.Warn, scope, msg); }

// Emits a structured `Warn`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Warning message text.
// - `WriteFields` — Block or function appending `key=value` fields onto the `Line`.
fn warn<WriteFields>(scope: const u8[:], msg: const u8[:]) { emit(Level.Warn, scope, msg, WriteFields); }

// Emits an `Info`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Informational message text.
fn info(scope: const u8[:], msg: const u8[:]) { emit(Level.Info, scope, msg); }

// Emits a structured `Info`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Informational message text.
// - `WriteFields` — Block or function appending `key=value` fields onto the `Line`.
fn info<WriteFields>(scope: const u8[:], msg: const u8[:]) { emit(Level.Info, scope, msg, WriteFields); }

// Emits a `Debug`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Debug message text.
fn debug(scope: const u8[:], msg: const u8[:]) { emit(Level.Debug, scope, msg); }

// Emits a structured `Debug`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Debug message text.
// - `WriteFields` — Block or function appending `key=value` fields onto the `Line`.
fn debug<WriteFields>(scope: const u8[:], msg: const u8[:]) { emit(Level.Debug, scope, msg, WriteFields); }

// Emits a `Trace`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Trace message text.
fn trace(scope: const u8[:], msg: const u8[:]) { emit(Level.Trace, scope, msg); }

// Emits a structured `Trace`-level log line when enabled.
//
// **Parameters**
//
// - `scope` — Subsystem label.
// - `msg` — Trace message text.
// - `WriteFields` — Block or function appending `key=value` fields onto the `Line`.
fn trace<WriteFields>(scope: const u8[:], msg: const u8[:]) { emit(Level.Trace, scope, msg, WriteFields); }
