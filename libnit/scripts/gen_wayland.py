#!/usr/bin/env python3
"""Generate typed Goose Wayland protocol bindings from upstream XML specs."""
import argparse
from pathlib import Path
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET


REPO = Path(__file__).resolve().parents[1]
FMT_ROOT = REPO if (REPO / ".goosefmt.toml").exists() else REPO.parent

VALID_ARG_TYPES = {
    "int",
    "uint",
    "fixed",
    "string",
    "object",
    "new_id",
    "array",
    "fd",
}

GOOSE_KEYWORDS = {
    "import", "namespace", "struct", "enum", "type", "fn", "thread_fn", "export",
    "simd", "recursive", "let", "var", "extern", "const", "pad", "reusable",
    "if", "else", "while", "for", "in", "loop", "block", "guard", "defer",
    "match", "return", "break", "continue", "as", "true", "false", "null", "self",
    "bool", "varint", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f32", "f64",
}


def pkg_var(pkg: str, var: str) -> Path:
    out = subprocess.check_output(
        ["pkg-config", f"--variable={var}", pkg], text=True
    ).strip()
    return Path(out)


def pascal(name: str) -> str:
    return "".join(part.capitalize() for part in name.split("_") if part)


def upper(name: str) -> str:
    return name.upper()


def strip_prefix(iface_name: str, prefix: str) -> str:
    if iface_name.startswith(prefix):
        return iface_name[len(prefix) :]
    return iface_name


def parse_int(val: str) -> int:
    return int(val, 0)


def parse_since(elem: ET.Element, context: str) -> int:
    since = int(elem.attrib.get("since", "1"))
    if since < 1:
        raise ValueError(f"{context}: invalid since version {since}")
    return since


def safe_ident(name: str) -> str:
    return f"{name}_val" if name in GOOSE_KEYWORDS else name


def register_symbol(seen: set[str], name: str, context: str) -> None:
    if name in seen:
        raise ValueError(f"{context}: duplicate generated symbol {name!r}")
    seen.add(name)


def select_interfaces(
    root: ET.Element, interfaces: dict[str, int], source: str
) -> list[tuple[ET.Element, int]]:
    selected: list[tuple[ET.Element, int]] = []
    found: set[str] = set()
    for iface in root.findall("interface"):
        raw_name = iface.attrib.get("name", "")
        if not raw_name:
            raise ValueError(f"{source}: <interface> missing name attribute")
        if raw_name not in interfaces:
            continue
        if raw_name in found:
            raise ValueError(f"{source}: duplicate <interface name={raw_name!r}>")
        xml_ver = int(iface.attrib["version"])
        max_ver = interfaces[raw_name]
        if max_ver < 1 or max_ver > xml_ver:
            raise ValueError(
                f"{source}: requested {raw_name} v{max_ver}, but XML defines v1..v{xml_ver}"
            )
        found.add(raw_name)
        selected.append((iface, max_ver))

    missing = sorted(set(interfaces) - found)
    if missing:
        raise ValueError(f"{source}: missing requested interfaces: {', '.join(missing)}")
    return selected


def goose_field_type(arg: ET.Element, context: str) -> list[tuple[str, str]]:
    kind = arg.attrib.get("type", "")
    if kind not in VALID_ARG_TYPES:
        raise ValueError(f"{context}: unsupported Wayland arg type {kind!r}")
    raw_name = arg.attrib.get("name", "")
    if not raw_name:
        raise ValueError(f"{context}: <arg> missing name attribute")
    name = safe_ident(raw_name)
    allow_null = arg.attrib.get("allow-null") == "true"
    if kind == "new_id" and "interface" not in arg.attrib:
        return [
            ("interface_name", "const u8[:]"),
            ("version", "u32"),
            (name, "u32"),
        ]
    if kind == "string" and allow_null:
        return [(name, "wire::OptStr")]
    mapping = {
        "int": "i32",
        "uint": "u32",
        "fixed": "i32",
        "object": "u32",
        "new_id": "u32",
        "string": "const u8[:]",
        "array": "const u8[:]",
        "fd": "i32",
    }
    return [(name, mapping[kind])]


def format_goose(text: str, scratch_dir: Path) -> str:
    scratch_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        mode="w", suffix=".goose", dir=scratch_dir, delete=False
    ) as tmp:
        tmp_path = Path(tmp.name)
        tmp.write(text)
    try:
        subprocess.run(["goosefmt", "format", str(tmp_path)], check=True, cwd=FMT_ROOT)
        return tmp_path.read_text()
    finally:
        tmp_path.unlink(missing_ok=True)


def emit_or_check(out_path: Path, text: str, check: bool = False) -> bool:
    formatted = format_goose(text, out_path.parent if out_path.parent.exists() else REPO)
    if check:
        return out_path.exists() and out_path.read_text() == formatted
    out_path.parent.mkdir(parents=True, exist_ok=True)
    if not out_path.exists() or out_path.read_text() != formatted:
        out_path.write_text(formatted)
    return True


def append_message_arg_writes(
    lines: list[str], args: list[ET.Element], context: str
) -> None:
    fd_names: list[str] = []
    for arg in args:
        kind = arg.attrib["type"]
        if kind not in VALID_ARG_TYPES:
            raise ValueError(f"{context}: unsupported Wayland arg type {kind!r}")
        name = safe_ident(arg.attrib["name"])
        allow_null = arg.attrib.get("allow-null") == "true"
        if kind == "new_id" and "interface" not in arg.attrib:
            lines.append("    wire::write_string(out, interface_name);")
            lines.append("    binary::write_u32le(out, version);")
            lines.append(f"    binary::write_u32le(out, {name});")
        elif kind in ("uint", "object", "new_id"):
            lines.append(f"    binary::write_u32le(out, {name});")
        elif kind in ("int", "fixed"):
            lines.append(f"    binary::write_i32le(out, {name});")
        elif kind == "string":
            if allow_null:
                lines.append(f"    wire::write_opt_string(out, {name});")
            else:
                lines.append(f"    wire::write_string(out, {name});")
        elif kind == "array":
            lines.append(f"    wire::write_array(out, {name});")
        elif kind == "fd":
            fd_names.append(name)

    if not fd_names:
        lines.append("    wire::finish_msg(out, start)")
        return

    fd_checks = " && ".join(f"{name} >= 0" for name in fd_names)
    fd_slice = ", ".join(fd_names)
    lines.append(
        f"    guard wire::finish_msg(out, start) && {fd_checks} && out_fds.fd_count() + {len(fd_names)} <= io::FD_QUEUE_CAP else {{"
    )
    lines.append("        out.resize(start, 0);")
    lines.append(f"        io::close_fds([{fd_slice}]);")
    lines.append("        return false;")
    lines.append("    }")
    for name in fd_names:
        lines.append(f"    let _ = out_fds.push_fd({name});")
    lines.append("    return true;")


def render_protocol(
    xml_path: Path,
    namespace: str,
    prefix: str,
    interfaces: dict[str, int],
) -> str:
    tree = ET.parse(xml_path)
    root = tree.getroot()
    selected = select_interfaces(root, interfaces, xml_path.name)
    seen: set[str] = set()
    lines: list[str] = [
        f"// Generated by scripts/gen_wayland.py from {xml_path.name}; do not edit.",
        f"namespace {namespace};",
        "",
    ]

    for iface, max_ver in selected:
        raw_name = iface.attrib["name"]
        short = strip_prefix(raw_name, prefix)
        short_u = upper(short)
        short_p = pascal(short)

        lines.append(f"// {raw_name} (implemented up to v{max_ver})")
        for sym, decl in (
            (f"{short_u}_INTERFACE", f'const {short_u}_INTERFACE = "{raw_name}";'),
            (f"{short_u}_VERSION", f"const {short_u}_VERSION: u32 = {max_ver};"),
        ):
            register_symbol(seen, sym, raw_name)
            lines.append(decl)

        # Enums
        for enum in iface.findall("enum"):
            enum_u = upper(enum.attrib["name"])
            for entry in enum.findall("entry"):
                since = parse_since(entry, f"{raw_name}.{enum.attrib['name']}")
                if since > max_ver:
                    continue
                val = parse_int(entry.attrib["value"])
                entry_u = upper(entry.attrib["name"])
                sym = f"{short_u}_{enum_u}_{entry_u}"
                register_symbol(seen, sym, raw_name)
                lines.append(f"const {sym}: u32 = {val};")

        # Requests: opcodes & since versions
        requests = iface.findall("request")
        for opcode, req in enumerate(requests):
            req_name = req.attrib["name"]
            since = parse_since(req, f"{raw_name}.{req_name}")
            if since > max_ver:
                continue
            req_u = upper(req_name)
            sym = f"{short_u}_REQ_{req_u}"
            register_symbol(seen, sym, raw_name)
            lines.append(f"const {sym}: u16 = {opcode};")
            if since > 1:
                since_sym = f"{sym}_SINCE"
                register_symbol(seen, since_sym, raw_name)
                lines.append(f"const {since_sym}: u32 = {since};")

        # Events: opcodes & minimum bound versions
        events = iface.findall("event")
        for opcode, evt in enumerate(events):
            evt_name = evt.attrib["name"]
            since = parse_since(evt, f"{raw_name}.{evt_name}")
            if since > max_ver:
                continue
            evt_u = upper(evt_name)
            sym = f"{short_u}_EVT_{evt_u}"
            register_symbol(seen, sym, raw_name)
            lines.append(f"const {sym}: u16 = {opcode};")
            register_symbol(seen, f"{sym}_SINCE", raw_name)
            lines.append(f"const {sym}_SINCE: u32 = {since};")

        lines.append("")

        active_requests = [
            (opcode, req, parse_since(req, f"{raw_name}.{req.attrib['name']}"))
            for opcode, req in enumerate(requests)
            if parse_since(req, f"{raw_name}.{req.attrib['name']}") <= max_ver
        ]
        if active_requests:
            spec_name = f"{short}_request_spec"
            register_symbol(seen, spec_name, raw_name)
            lines.append(
                f"fn {spec_name}(opcode: u16, version: u32) -> wire::RequestSpec {{"
            )
            lines.append("    match opcode {")
            for _, req, since in active_requests:
                req_u = upper(req.attrib["name"])
                n_fds = sum(
                    1 for a in req.findall("arg") if a.attrib.get("type") == "fd"
                )
                lines.append(f"        {short_u}_REQ_{req_u} => if version >= {since} {{")
                lines.append(
                    f"            wire::RequestSpec {{ valid: true, since: {since}, fds: {n_fds} }}"
                )
                lines.append("        } else {")
                lines.append("            wire::RequestSpec {}")
                lines.append("        },")
            lines.append("        _ => wire::RequestSpec {},")
            lines.append("    }")
            lines.append("}")
            lines.append("")

        # Request structs & decoders
        for req in requests:
            req_name = req.attrib["name"]
            ctx = f"{raw_name}.{req_name}"
            if parse_since(req, ctx) > max_ver:
                continue
            dec_name = f"decode_{short}_{req_name}"
            register_symbol(seen, dec_name, ctx)
            args = req.findall("arg")
            if not args:
                lines.append(f"fn {dec_name}(r: binary::Reader&) -> bool {{")
                lines.append("    wire::expect_empty(r)")
                lines.append("}")
                lines.append("")
                continue

            fd_args = [a for a in args if a.attrib.get("type") == "fd"]
            non_fd_args = [a for a in args if a.attrib.get("type") != "fd"]
            n_fds = len(fd_args)
            status_type = "wire::DecodeStatus" if n_fds > 0 else "bool"
            bad_status = "wire::DecodeStatus.BadPayload" if n_fds > 0 else "false"
            ok_status = "wire::DecodeStatus.Ok" if n_fds > 0 else "true"

            struct_name = f"{short_p}{pascal(req_name)}"
            register_symbol(seen, struct_name, ctx)
            fields: list[tuple[str, str]] = []
            field_seen: set[str] = set()
            for arg in args:
                for fn_name, fn_type in goose_field_type(arg, ctx):
                    register_symbol(field_seen, fn_name, ctx)
                    fields.append((fn_name, fn_type))
            field_list = ", ".join(f"{n}: {t}" for n, t in fields)
            lines.append(f"struct {struct_name} {{ {field_list} }}")

            dec_params = ["r: binary::Reader&"]
            if n_fds > 0:
                dec_params.append("fds: io::FdQueue&")
            lines.append(
                f"fn {dec_name}({', '.join(dec_params)}) -> {struct_name}, {status_type} {{"
            )
            fd_names = {safe_ident(a.attrib["name"]) for a in fd_args}
            zero_inits = []
            for n, t in fields:
                if t == "const u8[:]":
                    zero_inits.append(f'{n}: ""[..0]')
                elif t == "wire::OptStr":
                    zero_inits.append(f"{n}: wire::OptStr {{}}")
                elif t == "i32" and n in fd_names:
                    zero_inits.append(f"{n}: -1")
                else:
                    zero_inits.append(f"{n}: 0")
            lines.append(f"    let empty = {struct_name} {{ {', '.join(zero_inits)} }};")

            # Decode and validate all byte fields first so we never pop FDs on malformed payloads.
            ok_idx = 0
            for arg in non_fd_args:
                kind = arg.attrib["type"]
                name = safe_ident(arg.attrib["name"])
                allow_null = arg.attrib.get("allow-null") == "true"
                if kind == "new_id" and "interface" not in arg.attrib:
                    lines.append(f"    let interface_name, ok_{ok_idx} = wire::read_string(r);")
                    lines.append(f"    guard ok_{ok_idx} else {{ return empty, {bad_status}; }}")
                    ok_idx += 1
                    lines.append(f"    let version, ok_{ok_idx} = r.read_u32le();")
                    lines.append(f"    guard ok_{ok_idx} else {{ return empty, {bad_status}; }}")
                    ok_idx += 1
                    lines.append(f"    let {name}, ok_{ok_idx} = r.read_u32le();")
                    lines.append(f"    guard ok_{ok_idx} else {{ return empty, {bad_status}; }}")
                    ok_idx += 1
                elif kind in ("uint", "object", "new_id"):
                    lines.append(f"    let {name}, ok_{ok_idx} = r.read_u32le();")
                    lines.append(f"    guard ok_{ok_idx} else {{ return empty, {bad_status}; }}")
                    ok_idx += 1
                elif kind in ("int", "fixed"):
                    lines.append(f"    let {name}, ok_{ok_idx} = r.read_i32le();")
                    lines.append(f"    guard ok_{ok_idx} else {{ return empty, {bad_status}; }}")
                    ok_idx += 1
                elif kind == "string":
                    if allow_null:
                        lines.append(f"    let {name}, ok_{ok_idx} = wire::read_opt_string(r);")
                    else:
                        lines.append(f"    let {name}, ok_{ok_idx} = wire::read_string(r);")
                    lines.append(f"    guard ok_{ok_idx} else {{ return empty, {bad_status}; }}")
                    ok_idx += 1
                elif kind == "array":
                    lines.append(f"    let {name}, ok_{ok_idx} = wire::read_array(r);")
                    lines.append(f"    guard ok_{ok_idx} else {{ return empty, {bad_status}; }}")
                    ok_idx += 1

            lines.append(f"    guard r.pos == r.data.len else {{ return empty, {bad_status}; }}")

            if n_fds > 0:
                lines.append(
                    f"    guard fds.fd_count() >= {n_fds} else {{ return empty, wire::DecodeStatus.NeedFds; }}"
                )
                for arg in fd_args:
                    name = safe_ident(arg.attrib["name"])
                    lines.append(f"    let {name}, ok_{ok_idx} = fds.pop_fd();")
                    lines.append(
                        f"    guard ok_{ok_idx} else {{ return empty, wire::DecodeStatus.NeedFds; }}"
                    )
                    ok_idx += 1

            field_names = ", ".join(n for n, _ in fields)
            lines.append(f"    return {struct_name} {{ {field_names} }}, {ok_status};")
            lines.append("}")
            lines.append("")

        # Event encoders
        for evt in events:
            evt_name = evt.attrib["name"]
            ctx = f"{raw_name}.{evt_name}"
            if parse_since(evt, ctx) > max_ver:
                continue
            send_name = f"send_{short}_{evt_name}"
            register_symbol(seen, send_name, ctx)
            args = evt.findall("arg")
            has_fd = any(a.attrib.get("type") == "fd" for a in args)

            params = ["out: u8[>..]&"]
            if has_fd:
                params.append("out_fds: io::FdQueue&")
            params.append("obj_id: u32")
            for arg in args:
                for n, t in goose_field_type(arg, ctx):
                    params.append(f"{n}: {t}")

            lines.append(f"fn {send_name}({', '.join(params)}) -> bool {{")
            lines.append(f"    let start = wire::begin_msg(out, obj_id, {short_u}_EVT_{upper(evt_name)});")
            append_message_arg_writes(lines, args, ctx)
            lines.append("}")
            lines.append("")

    return "\n".join(lines).rstrip() + "\n"


def render_client_requests(
    xml_path: Path,
    client_namespace: str,
    proto_namespace: str,
    prefix: str,
    interfaces: dict[str, int],
) -> str:
    tree = ET.parse(xml_path)
    root = tree.getroot()
    selected = select_interfaces(root, interfaces, xml_path.name)
    seen: set[str] = set()
    lines: list[str] = [
        f"// Generated by scripts/gen_wayland.py from {xml_path.name}; do not edit.",
        f"namespace {client_namespace};",
        "",
    ]

    for iface, max_ver in selected:
        raw_name = iface.attrib["name"]
        short = strip_prefix(raw_name, prefix)
        short_u = upper(short)

        lines.append(f"// {raw_name} client requests (up to v{max_ver})")
        for req in iface.findall("request"):
            req_name = req.attrib["name"]
            ctx = f"{raw_name}.{req_name}"
            if parse_since(req, ctx) > max_ver:
                continue
            fn_name = f"req_{short}_{req_name}"
            register_symbol(seen, fn_name, ctx)
            args = req.findall("arg")
            has_fd = any(a.attrib.get("type") == "fd" for a in args)

            params = ["out: u8[>..]&"]
            if has_fd:
                params.append("out_fds: io::FdQueue&")
            params.append("obj_id: u32")
            for arg in args:
                for n, t in goose_field_type(arg, ctx):
                    params.append(f"{n}: {t}")

            lines.append(f"fn {fn_name}({', '.join(params)}) -> bool {{")
            lines.append(
                f"    let start = wire::begin_msg(out, obj_id, {proto_namespace}::{short_u}_REQ_{upper(req_name)});"
            )
            append_message_arg_writes(lines, args, ctx)
            lines.append("}")
            lines.append("")

    return "\n".join(lines).rstrip() + "\n"


def generate_all(check: bool = False) -> list[Path]:
    wl_xml = Path("/usr/share/wayland/wayland.xml")
    wp_dir = pkg_var("wayland-protocols", "pkgdatadir")
    xdg_xml = wp_dir / "stable/xdg-shell/xdg-shell.xml"

    viewport_xml = wp_dir / "stable/viewporter/viewporter.xml"
    viewport_interfaces = {"wp_viewporter": 1, "wp_viewport": 1}
    fractional_xml = wp_dir / "staging/fractional-scale/fractional-scale-v1.xml"
    fractional_interfaces = {"wp_fractional_scale_manager_v1": 1, "wp_fractional_scale_v1": 1}

    dmabuf_xml = wp_dir / "stable/linux-dmabuf/linux-dmabuf-v1.xml"
    dmabuf_interfaces = {
        "zwp_linux_dmabuf_v1": 4,
        "zwp_linux_buffer_params_v1": 4,
        "zwp_linux_dmabuf_feedback_v1": 4,
    }
    decor_xml = wp_dir / "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml"
    decor_interfaces = {"zxdg_decoration_manager_v1": 2, "zxdg_toplevel_decoration_v1": 2}

    presentation_xml = wp_dir / "stable/presentation-time/presentation-time.xml"
    presentation_interfaces = {"wp_presentation": 1, "wp_presentation_feedback": 1}

    wl_interfaces = {
        "wl_display": 1,
        "wl_registry": 1,
        "wl_callback": 1,
        "wl_compositor": 6,
        "wl_shm": 3,
        "wl_shm_pool": 3,
        "wl_output": 4,
        "wl_seat": 5,
        "wl_pointer": 5,
        "wl_keyboard": 5,
        "wl_buffer": 1,
        "wl_surface": 6,
        "wl_region": 6,
        "wl_subcompositor": 1,
        "wl_subsurface": 1,
        "wl_data_offer": 2,
        "wl_data_source": 2,
        "wl_data_device": 2,
        "wl_data_device_manager": 2,
        "wl_fixes": 2,
    }
    xdg_interfaces = {
        "xdg_wm_base": 1,
        "xdg_positioner": 1,
        "xdg_surface": 1,
        "xdg_toplevel": 1,
        "xdg_popup": 1,
    }

    outputs = [
        (
            REPO / "src/proto/viewport.goose",
            render_protocol(viewport_xml, "view", "wp_", viewport_interfaces),
        ),
        (
            REPO / "tests/common/proto/viewport_client.goose",
            render_client_requests(viewport_xml, "view_req", "view", "wp_", viewport_interfaces),
        ),
        (
            REPO / "src/proto/fractional.goose",
            render_protocol(fractional_xml, "frac", "wp_", fractional_interfaces),
        ),
        (
            REPO / "tests/common/proto/fractional_client.goose",
            render_client_requests(fractional_xml, "frac_req", "frac", "wp_", fractional_interfaces),
        ),
        (
            REPO / "src/proto/dmabuf.goose",
            render_protocol(dmabuf_xml, "dma", "zwp_linux_", dmabuf_interfaces),
        ),
        (
            REPO / "tests/common/proto/dmabuf_client.goose",
            render_client_requests(dmabuf_xml, "dma_req", "dma", "zwp_linux_", dmabuf_interfaces),
        ),
        (
            REPO / "src/proto/decoration.goose",
            render_protocol(decor_xml, "decor", "zxdg_", decor_interfaces),
        ),
        (
            REPO / "tests/common/proto/decoration_client.goose",
            render_client_requests(decor_xml, "decor_req", "decor", "zxdg_", decor_interfaces),
        ),
        (
            REPO / "src/proto/wayland.goose",
            render_protocol(wl_xml, "wl", "wl_", wl_interfaces),
        ),
        (
            REPO / "src/proto/xdg_shell.goose",
            render_protocol(xdg_xml, "xdg", "xdg_", xdg_interfaces),
        ),
        (
            REPO / "tests/common/proto/presentation.goose",
            render_protocol(presentation_xml, "wp", "wp_", presentation_interfaces),
        ),
        (
            REPO / "tests/common/proto/presentation_client.goose",
            render_client_requests(presentation_xml, "wp_req", "wp", "wp_", presentation_interfaces),
        ),
        (
            REPO / "tests/common/proto/wayland_client.goose",
            render_client_requests(wl_xml, "wl_req", "wl", "wl_", wl_interfaces),
        ),
        (
            REPO / "tests/common/proto/xdg_shell_client.goose",
            render_client_requests(xdg_xml, "xdg_req", "xdg", "xdg_", xdg_interfaces),
        ),
        (
            REPO / "src/proto/proto.goose",
            "\n".join([
                "// Generated by scripts/gen_wayland.py; do not edit.",
                "import .decoration;",
                "import .dmabuf;",
                "import .fractional;",
                "import .viewport;",
                "import .wayland;",
                "import .xdg_shell;",
                "",
            ]),
        ),
        (
            REPO / "tests/common/proto/test_proto.goose",
            "\n".join([
                "// Generated by scripts/gen_wayland.py; do not edit.",
                "import .decoration_client;",
                "import .dmabuf_client;",
                "import .fractional_client;",
                "import .viewport_client;",
                "import .presentation;",
                "import .presentation_client;",
                "import .wayland_client;",
                "import .xdg_shell_client;",
                "",
            ]),
        ),
    ]

    stale: list[Path] = []
    for out_path, content in outputs:
        if not emit_or_check(out_path, content, check=check):
            stale.append(out_path)
    return stale


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check",
        action="store_true",
        help="verify generated files are up to date without modifying them",
    )
    args = parser.parse_args()
    stale = generate_all(check=args.check)
    if args.check and stale:
        for path in stale:
            print(f"stale generated file: {path.relative_to(REPO)}", file=sys.stderr)
        print("run `just gen-proto` to regenerate protocol bindings", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
