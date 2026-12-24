// Zero-allocation structured stderr logger and fluent line builder for libnit.
namespace log;

import os;

import .level;

const LINE_CAP: i64 = 512;
const RECORD_CAP: i64 = 1536;
const SCALAR_HEADROOM: i64 = 20;

const ASCII_PRINT_MIN: u8 = 32;
const ASCII_DEL: u8 = 127;
const ASCII_REPLACEMENT: u8 = '?';

// Lightweight handle over a stack-allocated single-line buffer for fluent field chaining.
struct Line<Buf> {
  buf: Buf&,
}

// Appends up to the remaining text capacity (`out.cap - 1`) of `out`, clipping safely without panicking.
//
// **Parameters**
//
// - `out` — Fixed-capacity line buffer reserving its final byte for `'\n'`.
// - `text` — UTF-8 slice to append.
fn append_clipped<Buf>(out: Buf&, text: const u8[:]) {
  let avail = (out.cap - 1) - out.len;

  // clip silently once text capacity is full so the trailing newline always fits
  guard avail > 0;

  out.append(text[..min(text.len, avail)]);
}

// Clips a scalar via a small stack buffer when remaining headroom is below `SCALAR_HEADROOM`.
fn append_scalar_clipped<Buf, Value>(out: Buf&, val: Value) {
  var tmp: u8[..32] = [];
  format(tmp, val);
  out.append_clipped(tmp);
}

// Formats a scalar directly into `out` when headroom suffices, clipping safely otherwise.
//
// **Parameters**
//
// - `out` — Fixed-capacity line buffer.
// - `val` — Scalar value supported by Goose `format`.
inline fn append_scalar<Buf, Value>(out: Buf&, val: Value) {
  guard (out.cap - 1) - out.len >= SCALAR_HEADROOM else {
    out.append_scalar_clipped(val);
    return;
  }

  format(out, val);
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
fn format_header(out: u8[..LINE_CAP]&, elapsed: u64, level: Level, scope: const u8[:], msg: const u8[:]) {
  out.clear();

  let ms = elapsed % 1000;
  var frac: u8[3] = [
    '0' + (((ms / 100) % 10) as! u8),
    '0' + (((ms / 10) % 10) as! u8),
    '0' + ((ms % 10) as! u8),
  ];

  out.append_clipped("[");
  out.append_scalar(elapsed / 1000);
  out.append_clipped(".");
  out.append_clipped(frac);
  out.append_clipped("] ");
  out.append_clipped(level.level_name());
  out.append_clipped(" [");
  out.append_clipped(scope);
  out.append_clipped("] ");
  out.append_clipped(msg);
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
fn format_line<WriteFields>(out: u8[..LINE_CAP]&, elapsed: u64, level: Level, scope: const u8[:], msg: const u8[:]) {
  out.format_header(elapsed, level, scope, msg);
  WriteFields(Line<u8[..LINE_CAP]> { buf: out });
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
fn format_line(out: u8[..LINE_CAP]&, elapsed: u64, level: Level, scope: const u8[:], msg: const u8[:]) {
  out.format_line(elapsed, level, scope, msg) {
    _ => {}
  };
}

// Formats an unprefixed `tag key=value...\n` record into `out` without writing to stderr.
//
// **Parameters**
//
// - `out` — Fixed-capacity destination record buffer.
// - `tag` — Leading record kind token (e.g., `"trace_frame"`).
// - `WriteFields` — Block or function appending `key=value` fields onto the `Line`.
fn format_record<WriteFields>(out: u8[..RECORD_CAP]&, tag: const u8[:]) {
  out.clear();
  out.append_clipped(tag);
  WriteFields(Line<u8[..RECORD_CAP]> { buf: out });
  out.push('\n');
}

// Formats and writes one unprefixed `tag key=value...\n` record atomically to stderr.
//
// **Parameters**
//
// - `tag` — Leading record kind token (e.g., `"trace_frame"`).
// - `WriteFields` — Block or function appending `key=value` fields onto the `Line`.
//
// **Returns**
//
// Byte length of the formatted record written to stderr.
fn write_record<WriteFields>(tag: const u8[:]) -> u64 {
  var buf: u8[..RECORD_CAP] = [];
  buf.format_record(tag, WriteFields);
  write_stderr(buf);

  return buf.len as u64;
}

// Clips a `" key="` prefix when the buffer is nearly full.
fn append_key_clipped<Buf>(out: Buf&, key: const u8[:]) {
  out.append_clipped(" ");
  out.append_clipped(key);
  out.append_clipped("=");
}

// Starts a structured field with a leading space, key name, and equals sign.
//
// **Parameters**
//
// - `line` — Destination line handle.
// - `key` — Field name.
inline fn append_key<Buf>(line: Line<Buf>, key: const u8[:]) {
  guard (line.buf.cap - 1) - line.buf.len >= key.len + 2 else {
    line.buf.append_key_clipped(key);
    return;
  }

  line.buf.push(' ');
  line.buf.append(key);
  line.buf.push('=');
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
fn str<Buf>(line: Line<Buf>, key: const u8[:], val: const u8[:]) -> Line<Buf> {
  line.append_key(key);
  line.buf.append_clipped(val);
  return line;
}

// Appends a string field, replacing ASCII control bytes and DEL with '?'.
//
// **Parameters**
//
// - `line` - Destination line handle.
// - `key` - Field name.
// - `val` - Untrusted string value.
//
// **Returns**
//
// The same line handle for fluent chaining.
fn sanitized_str<Buf>(line: Line<Buf>, key: const u8[:], val: const u8[:]) -> Line<Buf> {
  line.append_key(key);

  let buf .= line.buf;
  let start = buf.len;
  let count = min(val.len, buf.cap - 1 - start);
  if count <= 0 { return line; }

  buf.resize(start + count, 0);

  let field = buf[start..];
  for i in count {
    let ch = val[i];
    field[i] = if ch < ASCII_PRINT_MIN || ch == ASCII_DEL { ASCII_REPLACEMENT } else { ch };
  }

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
fn int<Buf>(line: Line<Buf>, key: const u8[:], val: i64) -> Line<Buf> {
  line.append_key(key);
  line.buf.append_scalar(val);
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
fn uint<Buf>(line: Line<Buf>, key: const u8[:], val: u64) -> Line<Buf> {
  line.append_key(key);
  line.buf.append_scalar(val);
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
fn flag<Buf>(line: Line<Buf>, key: const u8[:], val: bool) -> Line<Buf> {
  line.str(key, if val { "true" } else { "false" })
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
  var buf: u8[..LINE_CAP] = [];
  buf.format_line(elapsed_ms(), level, scope, msg, WriteFields);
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
