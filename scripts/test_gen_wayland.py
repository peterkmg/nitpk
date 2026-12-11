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
    <event name="offer">
      <arg name="fd" type="fd"/>
      <arg name="mime" type="string"/>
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

            # Uses io::FdQueue / io::fd_count / io::pop_fd / io::push_fd (never wire::FdQueue).
            self.assertIn("fds: io::FdQueue&", server)
            self.assertIn("guard io::fd_count(fds) >= 1", server)
            self.assertIn("io::pop_fd(fds)", server)
            self.assertIn("out_fds: io::FdQueue&", server)
            self.assertIn("guard io::push_fd(out_fds, fd)", server)
            self.assertNotIn("wire::FdQueue", server)
            self.assertNotIn("wire::pop_fd", server)
            self.assertNotIn("wire::push_fd", server)

            # Escapes Goose keyword 'type' -> 'type_val' and uses OptStr for allow-null string.
            self.assertIn("type_val: wire::OptStr", server)
            self.assertIn("wire::read_opt_string(r)", server)
            self.assertIn("wire::write_opt_string(out, type_val)", client)

            # Untyped new_id expands to interface_name, version, id.
            self.assertIn("interface_name: const u8[:]", server)
            self.assertIn("wire::write_string(out, interface_name);", client)

            # Respects max_ver=1 (omits v2_only request and since="2" enum entry).
            self.assertNotIn("DEMO_REQ_V2_ONLY", server)
            self.assertNotIn("DEMO_ERROR_LATER", server)
            self.assertNotIn("req_demo_v2_only", client)

            # Client request encoder uses io::push_fd for FD arguments.
            self.assertIn("fn req_demo_create_pool(out: u8[>..]&, out_fds: io::FdQueue&", client)
            self.assertIn("guard io::push_fd(out_fds, fd)", client)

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
