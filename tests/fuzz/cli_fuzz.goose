// Fuzz targets for CLI flag parsing, fd parsing, and log-level parsing.
namespace cli_fuzz;

import goosetest;
import native.linux;
import src.cli.parse;
import src.log.level;
import src.wire.socket_name;

const MAX_ARGV_LEN: i64 = 24;

// Verifies that `text` consists strictly of ASCII decimal digits representing `expected`.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `text` — Accepted `--ready-fd` text.
// - `expected` — Parsed non-negative integer value.
fn assert_decimal_fd<C>(t: C&, text: const u8[:], expected: i32) {
  t.assert_true(text.len > 0);
  t.assert_true(expected >= 0);

  var acc: u64 = 0;
  for ch in text {
    t.assert_true(ch >= '0' && ch <= '9');
    acc = acc * 10 + (ch - '0');
    t.assert_true(acc <= cli::MAX_FD_VALUE);
  }

  t.assert_eq(expected as u64, acc);
}

// Verifies postconditions on `opts` whenever `cli::parse` succeeds.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `opts` — Parsed compositor options.
fn assert_valid_options<C>(t: C&, opts: const cli::Options&) {
  t.assert_true(opts.socket_name.len > 0);
  t.assert_true(opts.socket_name.len <= wire::MAX_SOCKET_NAME);
  t.assert_true(wire::is_valid_socket_name(opts.socket_name));

  t.assert_true(opts.display.len <= linux::MAX_UNIX_PATH);
  if opts.display.len > 0 {
    t.assert_true(position(opts.display, 0) < 0);
    t.assert_true(opts.display[0] == '/' || wire::is_valid_socket_name(opts.display));
  }

  t.assert_true(opts.ready_fd >= - 1);
}

// Populates `argv` with known nitpk flag names paired with length-delimited slices from `data`.
//
// **Parameters**
//
// - `data` — Fuzzed payload starting after the mode byte.
// - `argv` — Destination argument vector already containing argv[0].
fn build_structured_argv(data: const u8[:], argv: const u8[:][..24]&) {
  var pos: i64 = 0;
  while pos < data.len && argv.len + 2 <= MAX_ARGV_LEN {
    let tag = data[pos];
    pos += 1;

    if (tag & 7) == 4 {
      argv.push("--log-stats");
      continue;
    }

    guard pos < data.len else {
      // exercise missing-value rejection at the end of argv
      match tag & 7 {
        0 => argv.push("--socket"),
        1 => argv.push("--nested"),
        2 => argv.push("--ready-fd"),
        3 => argv.push("--log-level"),
        _ => argv.push("--unknown"),
      }
      break;
    }

    let raw_len = data[pos] as i64;
    pos += 1;
    let val_len = if pos + raw_len <= data.len { raw_len } else { data.len - pos };
    let val = data[pos..pos + val_len];
    pos += val_len;

    match tag & 7 {
      0 => {
        argv.push("--socket");
        argv.push(val);
      },
      1,
      5 => {
        argv.push("--nested");
        argv.push(val);
      },
      2 => {
        argv.push("--ready-fd");
        argv.push(val);
      },
      3 => {
        argv.push("--log-level");
        argv.push(val);
      },
      _ => { argv.push(val); },
    }
  }
}

// Splits `data` on NUL bytes into arbitrary raw `argv` slices.
//
// **Parameters**
//
// - `data` — Fuzzed payload starting after the mode byte.
// - `argv` — Destination argument vector already containing argv[0].
fn build_raw_argv(data: const u8[:], argv: const u8[:][..24]&) {
  var start: i64 = 0;
  var i: i64 = 0;
  while i <= data.len && argv.len < MAX_ARGV_LEN {
    if i == data.len || data[i] == 0 {
      argv.push(data[start..i]);
      start = i + 1;
    }
    i += 1;
  }
}

// Exercises `cli::parse_fd`, `log::parse_level`, and `cli::parse` across both structured flag
// combinations and arbitrary NUL-delimited argument vectors.
//
// **Parameters**
//
// - `t` — Test context for parser invariant assertions.
// - `data` — Raw fuzzed byte buffer.
fn fuzz_cli_parse(t: goosetest::Test&, data: const u8[:]) {
  let fd, fd_ok = cli::parse_fd(data);
  if fd_ok {
    assert_decimal_fd(t, data, fd);
  } else {
    t.assert_eq(-1, fd);
  }

  let _, _ = log::parse_level(data);

  guard data.len > 0 else { return; }

  var argv: const u8[:][..24] = [];
  argv.push("nitpk");

  if (data[0] & 1) == 0 {
    build_structured_argv(data[1..], argv);
  } else {
    build_raw_argv(data[1..], argv);
  }

  var opts = cli::Options {};
  if cli::parse(argv, opts) {
    assert_valid_options(t, opts);
  }
}
