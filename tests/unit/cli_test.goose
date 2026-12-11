// Unit tests for CLI flag and socket-name validation helpers.
namespace cli_test;

import goosetest;
import src.cli.parse;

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

fn test_socket_name_validation(t: goosetest::Test&) {
  t.assert_true(cli::is_valid_socket_name("wayland-0"));
  t.assert_true(cli::is_valid_socket_name("wayland-nitpk"));

  var max_name: u8[128] = ['a'; 128];
  t.assert_true(cli::is_valid_socket_name(max_name));

  var too_long: u8[129] = ['a'; 129];
  t.assert_false(cli::is_valid_socket_name(too_long));
  t.assert_false(cli::is_valid_socket_name(""));
  t.assert_false(cli::is_valid_socket_name("dir/wayland-0"));

  var with_nul: u8[4] = ['w', 'l', 0, '0'];
  t.assert_false(cli::is_valid_socket_name(with_nul));
}
