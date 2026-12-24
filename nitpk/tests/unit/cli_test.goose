// Unit tests for CLI flag, socket-name, log-level, and ASCII utility helpers.
namespace cli_test;

import goosetest;
import libnit;
import src.cli.parse;
import src.utils.ascii;

fn test_parse_fd_valid(t: goosetest::Test&) {
  let fd0, ok0 = cli::parse_fd("0");
  t.assert_true(ok0);
  t.assert_eq(0, fd0);

  let fd1, ok1 = cli::parse_fd("42");
  t.assert_true(ok1);
  t.assert_eq(42, fd1);

  let fd_max, ok_max = cli::parse_fd("2147483647");
  t.assert_true(ok_max);
  t.assert_eq(2147483647, fd_max);
}

fn test_parse_fd_rejects_invalid(t: goosetest::Test&) {
  let _, ok_empty = cli::parse_fd("");
  t.assert_false(ok_empty);

  let _, ok_neg = cli::parse_fd("-1");
  t.assert_false(ok_neg);

  let _, ok_plus = cli::parse_fd("+3");
  t.assert_false(ok_plus);

  let _, ok_overflow = cli::parse_fd("2147483648");
  t.assert_false(ok_overflow);

  let _, ok_alpha = cli::parse_fd("12abc");
  t.assert_false(ok_alpha);
}

fn test_parse_socket_and_defaults(t: goosetest::Test&) {
  var opts = cli::Options {};
  t.assert_true(
    cli::parse(["nitpk", "--socket", "wayland-7", "--ready-fd", "3", "--log-stats", "--trace-frames"], opts),
  );
  t.assert_true(opts.socket_name == "wayland-7");
  t.assert_eq(3, opts.ready_fd);
  t.assert_true(opts.backend_type == backend::BackendType.Headless);
  t.assert_true(opts.log_stats);
  t.assert_true(opts.trace_frames);

  t.assert_true(cli::parse(["nitpk"], opts));
  t.assert_true(opts.socket_name == "wayland-nitpk");
  t.assert_eq(-1, opts.ready_fd);
  t.assert_true(opts.backend_type == backend::BackendType.Headless);
  t.assert_false(opts.log_stats);
  t.assert_false(opts.trace_frames);

  t.assert_false(cli::parse(["nitpk", "--socket", "dir/wayland-0"], opts));
  t.assert_false(cli::parse(["nitpk", "--socket"], opts));
}

fn test_socket_name_validation(t: goosetest::Test&) {
  t.assert_true(server::is_valid_socket_name("wayland-0"));
  t.assert_true(server::is_valid_socket_name("wayland-nitpk"));

  var max_name: u8[128] = ['a'; 128];
  t.assert_true(server::is_valid_socket_name(max_name));

  var too_long: u8[129] = ['a'; 129];
  t.assert_false(server::is_valid_socket_name(too_long));
  t.assert_false(server::is_valid_socket_name(""));
  t.assert_false(server::is_valid_socket_name("dir/wayland-0"));

  var with_nul: u8[4] = ['w', 'l', 0, '0'];
  t.assert_false(server::is_valid_socket_name(with_nul));
}

fn test_explicit_parent_display(t: goosetest::Test&) {
  var opts = cli::Options {};
  t.assert_true(cli::parse(["nitpk", "--nested", "wayland-7"], opts));
  t.assert_true(opts.backend_type == backend::BackendType.Nested);
  t.assert_true(opts.display == "wayland-7");
  t.assert_true(opts.socket_name == "wayland-nitpk");
  t.assert_true(cli::parse(["nitpk", "--nested", "/private/wayland-1"], opts));
  t.assert_true(opts.display == "/private/wayland-1");
  t.assert_true(cli::parse(["nitpk"], opts));
  t.assert_eq(0, opts.display.len);
  t.assert_false(cli::parse(["nitpk", "--nested"], opts));
  t.assert_false(cli::parse(["nitpk", "--nested", ""], opts));
  t.assert_false(cli::parse(["nitpk", "--nested", "../other"], opts));
  t.assert_false(cli::parse(["nitpk", "--nested", "/path\0suffix"], opts));

  // leave space for the terminating NUL in sockaddr_un.sun_path
  var path: u8[108] = ['a'; 108];
  path[0] = '/';
  t.assert_true(cli::parse(["nitpk", "--nested", path[..107]], opts));
  t.assert_false(cli::parse(["nitpk", "--nested", path[..]], opts));
}

fn test_parse_offscreen_size(t: goosetest::Test&) {
  var opts = cli::Options {};
  t.assert_true(cli::parse(["nitpk", "--offscreen", "1280x720"], opts));
  t.assert_true(opts.backend_type == backend::BackendType.Offscreen);
  t.assert_eq(1280, opts.offscreen_width);
  t.assert_eq(720, opts.offscreen_height);

  t.assert_true(cli::parse(["nitpk", "--offscreen", "3840x2160"], opts));
  t.assert_eq(3840, opts.offscreen_width);
  t.assert_eq(2160, opts.offscreen_height);

  t.assert_false(cli::parse(["nitpk", "--offscreen"], opts));
  t.assert_false(cli::parse(["nitpk", "--offscreen", "0x720"], opts));
  t.assert_false(cli::parse(["nitpk", "--offscreen", "1280x0"], opts));
  t.assert_false(cli::parse(["nitpk", "--offscreen", "16385x720"], opts));
  t.assert_false(cli::parse(["nitpk", "--offscreen", "1280"], opts));
  t.assert_false(cli::parse(["nitpk", "--offscreen", "1280X720"], opts));
  t.assert_false(cli::parse(["nitpk", "--offscreen", "-1x720"], opts));
  t.assert_false(cli::parse(["nitpk", "--offscreen", "1280x720", "--nested", "wayland-0"], opts));
}

fn test_parse_log_level_valid_and_invalid(t: goosetest::Test&) {
  let l0, ok0 = cli::parse_log_level("off");
  t.assert_true(ok0);
  t.assert_true(l0 == log::Level.Off);

  let l1, ok1 = cli::parse_log_level("ERROR");
  t.assert_true(ok1);
  t.assert_true(l1 == log::Level.Error);

  let l2, ok2 = cli::parse_log_level("Warn");
  t.assert_true(ok2);
  t.assert_true(l2 == log::Level.Warn);

  let l3, ok3 = cli::parse_log_level("info");
  t.assert_true(ok3);
  t.assert_true(l3 == log::Level.Info);

  let l4, ok4 = cli::parse_log_level("DeBuG");
  t.assert_true(ok4);
  t.assert_true(l4 == log::Level.Debug);

  let l5, ok5 = cli::parse_log_level("trace");
  t.assert_true(ok5);
  t.assert_true(l5 == log::Level.Trace);

  let _, bad_empty = cli::parse_log_level("");
  t.assert_false(bad_empty);

  let _, bad_long = cli::parse_log_level("verbose");
  t.assert_false(bad_long);

  let _, bad_word = cli::parse_log_level("fatal");
  t.assert_false(bad_word);
}

fn test_ascii_utils_and_parse_bool(t: goosetest::Test&) {
  t.assert_true(utils::eq_ignore_ascii_case("True", "true"));
  t.assert_true(utils::eq_ignore_ascii_case("DeBuG", "debug"));
  t.assert_false(utils::eq_ignore_ascii_case("true", "true!"));
  t.assert_false(utils::eq_ignore_ascii_case("abc", "abd"));

  let b0, ok0 = utils::parse_bool("1");
  t.assert_true(ok0 && b0);

  let b1, ok1 = utils::parse_bool("TRUE");
  t.assert_true(ok1 && b1);

  let b2, ok2 = utils::parse_bool("0");
  t.assert_true(ok2 && !b2);

  let b3, ok3 = utils::parse_bool("False");
  t.assert_true(ok3 && !b3);

  let _, bad0 = utils::parse_bool("");
  t.assert_false(bad0);

  let _, bad1 = utils::parse_bool("yes");
  t.assert_false(bad1);
}
