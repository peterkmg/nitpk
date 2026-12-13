// Unit tests for zero-allocation structured logger in `src/log/log.goose`.
namespace log_test;

import goosetest;
import src.log.log;

fn test_parse_level_valid_and_invalid(t: goosetest::Test&) {
  let l0, ok0 = log::parse_level("off");
  t.assert_true(ok0);
  t.assert_true(l0 == log::Level.Off);

  let l1, ok1 = log::parse_level("ERROR");
  t.assert_true(ok1);
  t.assert_true(l1 == log::Level.Error);

  let l2, ok2 = log::parse_level("Warn");
  t.assert_true(ok2);
  t.assert_true(l2 == log::Level.Warn);

  let l3, ok3 = log::parse_level("info");
  t.assert_true(ok3);
  t.assert_true(l3 == log::Level.Info);

  let l4, ok4 = log::parse_level("DeBuG");
  t.assert_true(ok4);
  t.assert_true(l4 == log::Level.Debug);

  let l5, ok5 = log::parse_level("trace");
  t.assert_true(ok5);
  t.assert_true(l5 == log::Level.Trace);

  let _, bad_empty = log::parse_level("");
  t.assert_false(bad_empty);

  let _, bad_long = log::parse_level("verbose");
  t.assert_false(bad_long);

  let _, bad_word = log::parse_level("fatal");
  t.assert_false(bad_word);
}

fn test_level_filtering(t: goosetest::Test&) {
  let prev = log::get_level();
  defer log::set_level(prev);

  log::set_level(log::Level.Off);
  t.assert_true(log::get_level() == log::Level.Off);
  t.assert_false(log::enabled(log::Level.Off));
  t.assert_false(log::enabled(log::Level.Error));

  log::set_level(log::Level.Warn);
  t.assert_true(log::get_level() == log::Level.Warn);
  t.assert_true(log::enabled(log::Level.Error));
  t.assert_true(log::enabled(log::Level.Warn));
  t.assert_false(log::enabled(log::Level.Info));
  t.assert_false(log::enabled(log::Level.Debug));

  log::set_level(log::Level.Trace);
  t.assert_true(log::get_level() == log::Level.Trace);
  t.assert_true(log::enabled(log::Level.Trace));
}

fn test_format_line_and_kv_fields(t: goosetest::Test&) {
  var buf: u8[..512] = [];
  log::format_line(buf, 12005, log::Level.Error, "compositor", "failed to signal readiness");
  t.assert_true(buf == "[12.005] ERROR [compositor] failed to signal readiness\n");

  log::format_line(buf, 0, log::Level.Info, "wire", "ready");
  t.assert_true(buf == "[0.000] INFO [wire] ready\n");

  var line = log::Line {};
  log::format_prefix(line.buf, 42, log::Level.Debug, "core");
  log::text(line, "commit");
  log::kv_str(line, "sock", "wl");
  log::kv_i64(line, "neg", -42);
  log::kv_i64(line, "min", -9223372036854775807 - 1);
  log::kv_u64(line, "id", 0);
  log::kv_u64(line, "max", 0xFFFFFFFFFFFFFFFF);
  line.buf.push('\n');
  t.assert_true(
    line.buf == "[0.042] DEBUG [core] commit sock=wl neg=-42 min=-9223372036854775808 id=0 max=18446744073709551615\n",
  );
}

fn test_long_line_clips_safely(t: goosetest::Test&) {
  var huge: u8[600] = ['a'; 600];
  var buf: u8[..512] = [];
  log::format_line(buf, 1, log::Level.Warn, "test", huge);
  t.assert_eq(log::LINE_CAP, buf.len);
  t.assert_eq('\n', buf[buf.len - 1]);
}
