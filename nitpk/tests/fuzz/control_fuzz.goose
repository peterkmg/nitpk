// Exercise the same bounded packet decoder used in the control socket.
namespace control_fuzz;

import goosetest;
import libnit;
import src.control.protocol;

fn fuzz_control_request(t: goosetest::Test&, data: const u8[:]) {
  if data.len > control::REQUEST_BYTES + 1 { return; }
  var bytes: u8[>..] = [];
  bytes.append(data);

  let req = control::parse_request(bytes);
  if req.command != control::Command.Invalid {
    t.assert_true(req.id > 0 && req.id <= control::MAX_ID);
    t.assert_true(data.len <= control::REQUEST_BYTES);
  }
  if req.command == control::Command.Focus {
    t.assert_true(req.target.is_set());
    t.assert_true(req.instance > 0);
  }
}
