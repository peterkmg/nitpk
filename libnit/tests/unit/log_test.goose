// Unit tests for zero-allocation structured logger in `src/log/log.goose`.
namespace log_test;

import goosetest;
import src.log.log;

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

fn test_format_line_and_fluent_fields(t: goosetest::Test&) {
  var buf: u8[..512] = [];
  log::format_line(buf, 12005, log::Level.Error, "compositor", "failed to signal readiness");
  t.assert_true(buf == "[12.005] ERROR [compositor] failed to signal readiness\n");

  log::format_line(buf, 0, log::Level.Info, "wire", "ready");
  t.assert_true(buf == "[0.000] INFO [wire] ready\n");

  var sock: u8[..32] = [];
  sock.append("wl");
  let slot: i32 = -42;
  let obj: u32 = 7;
  let op: u16 = 3;

  log::format_line(buf, 42, log::Level.Debug, "core", "commit") {
    it.str("sock", sock)
      .int("neg", slot)
      .int("min", -9223372036854775807 - 1)
      .uint("obj", obj)
      .uint("op", op)
      .uint("id", 0)
      .uint("max", 0xFFFFFFFFFFFFFFFF)
      .flag("ok", true)
      .flag("off", false);
  };
  t.assert_true(
    buf == "[0.042] DEBUG [core] commit sock=wl neg=-42 min=-9223372036854775808 obj=7 op=3 id=0 max=18446744073709551615 ok=true off=false\n",
  );
}

fn test_sanitized_string_fields(t: goosetest::Test&) {
  var buf: u8[..log::LINE_CAP] = [];
  let value: u8[10] = [0, '\t', '\n', '\r', 31, 32, 126, 127, 0xc3, 0xa9];

  log::format_line(buf, 0, log::Level.Trace, "xdg", "grab") {
    it.uint("edges", 2).sanitized_str("app_id", value).sanitized_str("title", "").str("end", "ok");
  };
  t.assert_true(buf == "[0.000] TRACE [xdg] grab edges=2 app_id=????? ~?é title= end=ok\n");

  var huge: u8[600] = ['\n'; 600];
  log::format_line(buf, 0, log::Level.Trace, "xdg", "grab") {
    it.sanitized_str("app_id", huge).sanitized_str("title", value);
  };
  t.assert_eq(log::LINE_CAP, buf.len);
  t.assert_eq('?', buf[buf.len - 2]);
  t.assert_eq('\n', buf[buf.len - 1]);
}

fn test_disabled_structured_emit_skips_fields(t: goosetest::Test&) {
  let prev = log::get_level();
  defer log::set_level(prev);

  log::set_level(log::Level.Info);

  var calls: i64 = 0;
  log::debug("test", "skipped") {
    calls += 1;
    it.int("calls", calls);
  };
  log::trace("test", "skipped") {
    calls += 1;
    it.int("calls", calls);
  };

  t.assert_eq(0, calls);
}

fn test_long_line_and_fields_clip_safely(t: goosetest::Test&) {
  var huge: u8[600] = ['a'; 600];
  var buf: u8[..512] = [];
  log::format_line(buf, 1, log::Level.Warn, "test", huge);
  t.assert_eq(log::LINE_CAP, buf.len);
  t.assert_eq('\n', buf[buf.len - 1]);

  log::format_line(buf, 2, log::Level.Warn, "test", "overflow") {
    it.str("blob", huge).int("tail", 12345);
  };
  t.assert_eq(log::LINE_CAP, buf.len);
  t.assert_eq('\n', buf[buf.len - 1]);
}

fn test_format_record_and_clipping(t: goosetest::Test&) {
  var buf: u8[..log::RECORD_CAP] = [];
  log::format_record(buf, "trace_output") {
    it.uint("out_gen", 2).int("format", -1).flag("ok", true).str("kind", "commit");
  };
  t.assert_true(buf == "trace_output out_gen=2 format=-1 ok=true kind=commit\n");

  var huge: u8[1600] = ['z'; 1600];
  log::format_record(buf, "trace_frame") {
    it.str("blob", huge).int("tail", 99);
  };
  t.assert_eq(log::RECORD_CAP, buf.len);
  t.assert_eq('\n', buf[buf.len - 1]);
}
