// Fuzz targets for Wayland wire framing, string/array codecs, generated request decoders and socket names.
namespace wire_codec_fuzz;

import binary;

import goosetest;
import native.linux;
import src.io.fd_queue;
import src.platform.os;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.server.socket_name;
import src.wire.codec;

// Exercises `wire::peek_msg` across prefixes of `data` and checks message frame invariants.
//
// **Parameters**
//
// - `t` — Test context for invariant assertions.
// - `data` — Raw fuzzed byte buffer.
fn fuzz_wire_framing(t: goosetest::Test&, data: const u8[:]) {
  let limit = if data.len < 64 { data.len } else { 64 };
  for prefix_len in limit + 1 {
    let slice = data[..prefix_len];
    match wire::peek_msg(slice) {
      Incomplete,
      Malformed => {},
      Complete msg => {
        let size = msg.header.size as i64;
        t.assert_true(size >= wire::HEADER_BYTES);
        t.assert_eq(0, size & 3);
        t.assert_true(size <= slice.len);
      },
    }
  }
}

// Exercises UTF-8 validation plus string and byte-array encode/decode round-trip invariants.
//
// **Parameters**
//
// - `t` — Test context for invariant assertions.
// - `data` — Raw fuzzed payload bytes.
fn fuzz_wire_strings_and_arrays(t: goosetest::Test&, data: const u8[:]) {
  let _ = wire::is_valid_utf8_no_nul(data);

  var opt_reader = binary::reader(data);
  let opt_str, opt_ok = wire::read_opt_string(opt_reader);
  if opt_ok {
    var encoded: u8[>..] = [];
    wire::write_opt_string(encoded, opt_str);
    var roundtrip = binary::reader(encoded);
    let decoded, ok = wire::read_opt_string(roundtrip);
    t.assert_true(ok);
    t.assert_true(wire::expect_empty(roundtrip));
    t.assert_eq(opt_str.present, decoded.present);
    t.assert_eq(opt_str.data, decoded.data);
  }

  var req_reader = binary::reader(data);
  let text, req_ok = wire::read_string(req_reader);
  if req_ok {
    t.assert_true(wire::is_valid_utf8_no_nul(text));
  }

  var arr_reader = binary::reader(data);
  let arr, arr_ok = wire::read_array(arr_reader);
  if arr_ok {
    var encoded: u8[>..] = [];
    wire::write_array(encoded, arr);
    var roundtrip = binary::reader(encoded);
    let decoded, ok = wire::read_array(roundtrip);
    t.assert_true(ok);
    t.assert_true(wire::expect_empty(roundtrip));
    t.assert_eq(arr, decoded);
  }
}

// Exercises generated Wayland/xdg-shell request decoders and socket-name validation.
//
// **Parameters**
//
// - `data` — Raw fuzzed byte buffer; byte 0 selects the request decoder when non-empty.
fn fuzz_wire_decoders(data: const u8[:]) {
  let _ = server::is_valid_socket_name(data);

  // need at least one selector byte before slicing the payload
  guard data.len > 0 else { return; }

  var r = binary::reader(data[1..]);
  match data[0] & 15 {
    0 => { let _, _ = wl::decode_display_sync(r); },
    1 => { let _, _ = wl::decode_display_get_registry(r); },
    2 => { let _, _ = wl::decode_registry_bind(r); },
    3 => { let _, _ = wl::decode_compositor_create_surface(r); },
    4 => { let _, _ = wl::decode_compositor_create_region(r); },
    5 => { let _, _ = wl::decode_shm_pool_create_buffer(r); },
    6 => { let _, _ = wl::decode_surface_attach(r); },
    7 => { let _, _ = wl::decode_surface_damage(r); },
    8 => { let _, _ = wl::decode_region_add(r); },
    9 => { let _, _ = xdg::decode_wm_base_get_xdg_surface(r); },
    10 => { let _, _ = xdg::decode_positioner_set_anchor_rect(r); },
    11 => { let _, _ = xdg::decode_surface_get_popup(r); },
    12 => { let _, _ = xdg::decode_surface_set_window_geometry(r); },
    13 => { let _, _ = xdg::decode_toplevel_set_title(r); },
    14 => { let _, _ = xdg::decode_toplevel_set_app_id(r); },
    _ => { let _, _ = xdg::decode_toplevel_show_window_menu(r); },
  }
}
