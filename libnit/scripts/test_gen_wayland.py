#!/usr/bin/env python3
"""Unit tests for scripts/gen_wayland.py XML validation and Goose codegen."""
from pathlib import Path
import tempfile
import unittest

import gen_wayland


SAMPLE_XML = """\
<?xml version="1.0" encoding="UTF-8"?>
<protocol name="sample">
  <interface name="wl_demo" version="2">
    <enum name="error">
      <entry name="bad" value="0"/>
      <entry name="later" value="1" since="2"/>
    </enum>
    <request name="create_pool">
      <arg name="id" type="new_id" interface="wl_demo_pool"/>
      <arg name="fd" type="fd"/>
      <arg name="size" type="int"/>
      <arg name="type" type="string" allow-null="true"/>
    </request>
    <request name="bind">
      <arg name="name" type="uint"/>
      <arg name="id" type="new_id"/>
    </request>
    <request name="v2_only" since="2"/>
    <request name="v2_pair" since="2">
      <arg name="first" type="fd"/>
      <arg name="second" type="fd"/>
      <arg name="tag" type="uint"/>
    </request>
    <event name="offer">
      <arg name="fd" type="fd"/>
      <arg name="mime" type="string"/>
    </event>
    <event name="offer_pair" since="2">
      <arg name="first" type="fd"/>
      <arg name="second" type="fd"/>
    </event>
  </interface>
</protocol>
"""


class GenWaylandTests(unittest.TestCase):
    def _write_xml(self, tmpdir: str, content: str) -> Path:
        path = Path(tmpdir) / "sample.xml"
        path.write_text(content)
        return path

    def test_fd_nullable_untyped_new_id_and_keyword_escape(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            xml = self._write_xml(tmp, SAMPLE_XML)
            server = gen_wayland.render_protocol(xml, "wl", "wl_", {"wl_demo": 1})
            client = gen_wayland.render_client_requests(
                xml, "wl_req", "wl", "wl_", {"wl_demo": 1}
            )

            # Decode and enqueue descriptors through io::FdQueue.
            self.assertIn("fds: io::FdQueue&", server)
            self.assertIn("-> DemoCreatePool, wire::DecodeStatus", server)
            self.assertIn("r.read_u32le()", server)
            self.assertIn("r.read_i32le()", server)
            self.assertIn("return empty, wire::DecodeStatus.BadPayload;", server)
            self.assertIn(
                "guard fds.fd_count() >= 1 else { return empty, wire::DecodeStatus.NeedFds; }",
                server,
            )
            self.assertIn("fds.pop_fd()", server)
            self.assertIn("wire::DecodeStatus.Ok", server)
            self.assertIn("out_fds: io::FdQueue&", server)
            self.assertIn("out_fds.fd_count() + 1 <= io::FD_QUEUE_CAP", server)
            self.assertIn("io::close_fds([fd]);", server)
            self.assertIn("out_fds.push_fd(fd)", server)
            self.assertNotIn("wire::FdQueue", server)
            self.assertNotIn("wire::pop_fd", server)
            self.assertNotIn("wire::push_fd", server)

            # Byte validation precedes FD count checks and popping.
            self.assertLess(
                server.index("guard r.pos == r.data.len else { return empty, wire::DecodeStatus.BadPayload; }"),
                server.index("guard fds.fd_count() >= 1"),
            )
            self.assertLess(
                server.index("guard fds.fd_count() >= 1"),
                server.index("fds.pop_fd()"),
            )

            self.assertIn("const DEMO_EVT_OFFER_SINCE: u32 = 1;", server)
            self.assertNotIn("DEMO_EVT_OFFER_PAIR", server)
            newer = gen_wayland.render_protocol(xml, "wl", "wl_", {"wl_demo": 2})
            self.assertIn("const DEMO_EVT_OFFER_PAIR_SINCE: u32 = 2;", newer)

            # Emits version-aware request signature metadata.
            self.assertIn("fn demo_request_spec(opcode: u16, version: u32) -> wire::RequestSpec", server)
            self.assertIn("wire::RequestSpec { valid: true, since: 1, fds: 1 }", server)
            self.assertIn("wire::RequestSpec { valid: true, since: 1, fds: 0 }", server)

            # Escapes Goose keyword 'type' -> 'type_val' and uses OptStr for allow-null string.
            self.assertIn("type_val: wire::OptStr", server)
            self.assertIn("wire::read_opt_string(r)", server)
            self.assertIn("wire::write_opt_string(out, type_val)", client)

            # Untyped new_id expands to interface_name, version, id.
            self.assertIn("interface_name: const u8[:]", server)
            self.assertIn("wire::write_string(out, interface_name);", client)

            # Respects max_ver=1 (omits v2 requests, v2 events and since="2" enum entry).
            self.assertNotIn("DEMO_REQ_V2_ONLY", server)
            self.assertNotIn("DEMO_REQ_V2_PAIR", server)
            self.assertNotIn("DEMO_EVT_OFFER_PAIR", server)
            self.assertNotIn("DEMO_ERROR_LATER", server)
            self.assertNotIn("req_demo_v2_only", client)
            self.assertNotIn("req_demo_v2_pair", client)

            # Client request encoder checks framing and capacity atomically before pushing FDs.
            self.assertIn("fn req_demo_create_pool(out: u8[>..]&, out_fds: io::FdQueue&", client)
            self.assertIn("wire::finish_msg(out, start) && fd >= 0 && out_fds.fd_count() + 1 <= io::FD_QUEUE_CAP", client)
            self.assertIn("io::close_fds([fd]);", client)
            self.assertIn("out_fds.push_fd(fd)", client)

    def test_multiversion_and_multi_fd_codegen(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            xml = self._write_xml(tmp, SAMPLE_XML)
            server = gen_wayland.render_protocol(xml, "wl", "wl_", {"wl_demo": 2})
            client = gen_wayland.render_client_requests(
                xml, "wl_req", "wl", "wl_", {"wl_demo": 2}
            )

            self.assertIn("DEMO_REQ_V2_PAIR_SINCE: u32 = 2;", server)
            self.assertIn("DEMO_REQ_V2_PAIR => if version >= 2 {", server)
            self.assertIn("wire::RequestSpec { valid: true, since: 2, fds: 2 }", server)
            self.assertIn(
                "guard fds.fd_count() >= 2 else { return empty, wire::DecodeStatus.NeedFds; }",
                server,
            )
            self.assertLess(
                server.index("let first, ok_1 = fds.pop_fd();"),
                server.index("let second, ok_2 = fds.pop_fd();"),
            )
            self.assertIn(
                "wire::finish_msg(out, start) && first >= 0 && second >= 0 && out_fds.fd_count() + 2 <= io::FD_QUEUE_CAP",
                server,
            )
            self.assertIn("io::close_fds([first, second]);", server)
            self.assertIn(
                "wire::finish_msg(out, start) && first >= 0 && second >= 0 && out_fds.fd_count() + 2 <= io::FD_QUEUE_CAP",
                client,
            )
            self.assertIn("io::close_fds([first, second]);", client)

    def test_wl_shm_v3_generation_and_deterministic_check(self) -> None:
        wl_xml = Path("/usr/share/wayland/wayland.xml")
        shm_ifaces = {"wl_shm": 3, "wl_shm_pool": 3, "wl_buffer": 1}
        srv_a = gen_wayland.render_protocol(wl_xml, "wl", "wl_", shm_ifaces)
        srv_b = gen_wayland.render_protocol(wl_xml, "wl", "wl_", shm_ifaces)
        cli_a = gen_wayland.render_client_requests(wl_xml, "wl_req", "wl", "wl_", shm_ifaces)
        cli_b = gen_wayland.render_client_requests(wl_xml, "wl_req", "wl", "wl_", shm_ifaces)
        self.assertEqual(srv_a, srv_b)
        self.assertEqual(cli_a, cli_b)
        self.assertIn("const SHM_REQ_CREATE_POOL: u16 = 0;", srv_a)
        self.assertIn("const SHM_REQ_RELEASE: u16 = 1;", srv_a)
        self.assertIn("fn req_shm_release(", cli_a)
        self.assertIn("fn shm_request_spec(opcode: u16, version: u32) -> wire::RequestSpec", srv_a)
        self.assertIn("fn decode_shm_create_pool(r: binary::Reader&, fds: io::FdQueue&) -> ShmCreatePool, wire::DecodeStatus", srv_a)
        self.assertIn("fn req_shm_create_pool(out: u8[>..]&, out_fds: io::FdQueue&, obj_id: u32, id: u32, fd: i32, size: i32) -> bool", cli_a)
        self.assertIn("const SHM_POOL_REQ_CREATE_BUFFER: u16 = 0;", srv_a)
        self.assertIn("const SHM_POOL_REQ_DESTROY: u16 = 1;", srv_a)
        self.assertIn("const SHM_POOL_REQ_RESIZE: u16 = 2;", srv_a)
        self.assertIn("fn shm_pool_request_spec(opcode: u16, version: u32) -> wire::RequestSpec", srv_a)
        self.assertIn("const BUFFER_REQ_DESTROY: u16 = 0;", srv_a)
        self.assertIn("const BUFFER_EVT_RELEASE: u16 = 0;", srv_a)
        self.assertIn("fn send_buffer_release(out: u8[>..]&, obj_id: u32) -> bool", srv_a)
        self.assertIn("fn req_shm_pool_create_buffer(", cli_a)
        self.assertIn("fn req_shm_pool_resize(", cli_a)
        self.assertIn("fn req_buffer_destroy(", cli_a)
        self.assertEqual([], gen_wayland.generate_all(check=True))

    def test_wl_fixes_v2_generation(self) -> None:
        wl_xml = Path("/usr/share/wayland/wayland.xml")
        fixes_ifaces = {"wl_fixes": 2}
        srv = gen_wayland.render_protocol(wl_xml, "wl", "wl_", fixes_ifaces)
        cli = gen_wayland.render_client_requests(wl_xml, "wl_req", "wl", "wl_", fixes_ifaces)
        self.assertIn('const FIXES_INTERFACE = "wl_fixes";', srv)
        self.assertIn("const FIXES_VERSION: u32 = 2;", srv)
        self.assertIn("const FIXES_ERROR_INVALID_ACK_REMOVE: u32 = 0;", srv)
        self.assertIn("const FIXES_REQ_DESTROY: u16 = 0;", srv)
        self.assertIn("const FIXES_REQ_DESTROY_REGISTRY: u16 = 1;", srv)
        self.assertIn("const FIXES_REQ_ACK_GLOBAL_REMOVE: u16 = 2;", srv)
        self.assertIn("const FIXES_REQ_ACK_GLOBAL_REMOVE_SINCE: u32 = 2;", srv)
        self.assertIn("fn fixes_request_spec(opcode: u16, version: u32) -> wire::RequestSpec", srv)
        self.assertIn("fn decode_fixes_destroy(", srv)
        self.assertIn("fn decode_fixes_destroy_registry(", srv)
        self.assertIn("fn decode_fixes_ack_global_remove(", srv)
        self.assertIn("fn req_fixes_destroy(", cli)
        self.assertIn("fn req_fixes_destroy_registry(", cli)
        self.assertIn("fn req_fixes_ack_global_remove(", cli)

    def test_wl_data_device_manager_v2_generation(self) -> None:
        wl_xml = Path("/usr/share/wayland/wayland.xml")
        data_ifaces = {
            "wl_data_offer": 2,
            "wl_data_source": 2,
            "wl_data_device": 2,
            "wl_data_device_manager": 2,
        }
        srv = gen_wayland.render_protocol(wl_xml, "wl", "wl_", data_ifaces)
        cli = gen_wayland.render_client_requests(wl_xml, "wl_req", "wl", "wl_", data_ifaces)
        self.assertIn('const DATA_DEVICE_MANAGER_INTERFACE = "wl_data_device_manager";', srv)
        self.assertIn("const DATA_DEVICE_MANAGER_VERSION: u32 = 2;", srv)
        self.assertIn("const DATA_DEVICE_MANAGER_REQ_CREATE_DATA_SOURCE: u16 = 0;", srv)
        self.assertIn("const DATA_DEVICE_MANAGER_REQ_GET_DATA_DEVICE: u16 = 1;", srv)
        self.assertNotIn("DATA_DEVICE_MANAGER_REQ_RELEASE", srv)
        self.assertIn("const DATA_DEVICE_REQ_START_DRAG: u16 = 0;", srv)
        self.assertIn("const DATA_DEVICE_REQ_SET_SELECTION: u16 = 1;", srv)
        self.assertIn("const DATA_DEVICE_REQ_RELEASE: u16 = 2;", srv)
        self.assertIn("const DATA_DEVICE_REQ_RELEASE_SINCE: u32 = 2;", srv)
        self.assertIn("const DATA_DEVICE_ERROR_ROLE: u32 = 0;", srv)
        self.assertIn("const DATA_DEVICE_ERROR_USED_SOURCE: u32 = 1;", srv)
        self.assertIn("const DATA_SOURCE_REQ_OFFER: u16 = 0;", srv)
        self.assertIn("const DATA_SOURCE_REQ_DESTROY: u16 = 1;", srv)
        self.assertNotIn("DATA_SOURCE_REQ_SET_ACTIONS", srv)
        self.assertIn("fn send_data_source_cancelled(", srv)
        self.assertIn("const DATA_OFFER_REQ_ACCEPT: u16 = 0;", srv)
        self.assertIn("const DATA_OFFER_REQ_RECEIVE: u16 = 1;", srv)
        self.assertIn("const DATA_OFFER_REQ_DESTROY: u16 = 2;", srv)
        self.assertNotIn("DATA_OFFER_REQ_FINISH", srv)
        self.assertIn("fn req_data_device_manager_create_data_source(", cli)
        self.assertIn("fn req_data_device_manager_get_data_device(", cli)
        self.assertIn("fn req_data_device_release(", cli)
        self.assertIn("fn req_data_source_offer(", cli)
        self.assertIn("fn req_data_source_destroy(", cli)

    def test_rejects_missing_interface(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            xml = self._write_xml(tmp, SAMPLE_XML)
            with self.assertRaisesRegex(ValueError, "missing requested interfaces"):
                gen_wayland.render_protocol(xml, "wl", "wl_", {"wl_nonexistent": 1})

    def test_rejects_version_exceeding_xml(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            xml = self._write_xml(tmp, SAMPLE_XML)
            with self.assertRaisesRegex(ValueError, "XML defines v1..v2"):
                gen_wayland.render_protocol(xml, "wl", "wl_", {"wl_demo": 3})

    def test_rejects_unknown_arg_type(self) -> None:
        bad_xml = """\
<protocol name="bad">
  <interface name="wl_bad" version="1">
    <request name="oops"><arg name="x" type="float"/></request>
  </interface>
</protocol>
"""
        with tempfile.TemporaryDirectory() as tmp:
            xml = self._write_xml(tmp, bad_xml)
            with self.assertRaisesRegex(ValueError, "unsupported Wayland arg type"):
                gen_wayland.render_protocol(xml, "wl", "wl_", {"wl_bad": 1})

    def test_rejects_duplicate_symbol(self) -> None:
        dup_xml = """\
<protocol name="dup">
  <interface name="wl_dup" version="1">
    <request name="ping"/>
    <request name="ping"/>
  </interface>
</protocol>
"""
        with tempfile.TemporaryDirectory() as tmp:
            xml = self._write_xml(tmp, dup_xml)
            with self.assertRaisesRegex(ValueError, "duplicate generated symbol"):
                gen_wayland.render_protocol(xml, "wl", "wl_", {"wl_dup": 1})

    def test_emit_or_check_detects_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out.goose"
            src = "namespace demo;\nconst X: u32 = 1;\n"
            self.assertFalse(gen_wayland.emit_or_check(out, src, check=True))
            self.assertTrue(gen_wayland.emit_or_check(out, src, check=False))
            self.assertTrue(gen_wayland.emit_or_check(out, src, check=True))
            out.write_text("// tampered\n")
            self.assertFalse(gen_wayland.emit_or_check(out, src, check=True))


if __name__ == "__main__":
    unittest.main()
