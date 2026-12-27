"""Cross-check the public protocol matrix against isolated nitpk instances."""
import argparse
from contextlib import closing
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET

from bench import WaylandClient, open_compositor, open_headless_labwc, pack_msg, pack_str


ALIASES = {
    "linux-dmabuf-v1": "zwp_linux_dmabuf_v1",
    "xdg-shell": "xdg_wm_base",
    "xdg-decoration-unstable-v1": "zxdg_decoration_manager_v1",
    "viewporter": "wp_viewporter",
    "fractional-scale-v1": "wp_fractional_scale_manager_v1",
}
NESTED_ONLY = {"wl_output", "wl_seat"}
RENDER_ONLY = {"wl_shm"}


def interfaces():
    protocols = Path(subprocess.check_output(
        ["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True
    ).strip())
    paths = [
        Path("/usr/share/wayland/wayland.xml"),
        protocols / "stable/linux-dmabuf/linux-dmabuf-v1.xml",
        protocols / "stable/xdg-shell/xdg-shell.xml",
        protocols / "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml",
        protocols / "stable/viewporter/viewporter.xml",
        protocols / "staging/fractional-scale/fractional-scale-v1.xml",
    ]
    return {i.attrib["name"]: i for path in paths for i in ET.parse(path).findall("interface")}


def documented(xml):
    matrix = Path(__file__).resolve().parents[1] / "docs/protocols.md"
    result = {}
    for line in matrix.read_text().splitlines():
        if not line.startswith("| `"):
            continue
        name, _, versions, status = (v.strip() for v in line.split("|")[1:5])
        version, upstream = (v.strip() for v in versions.split("/"))
        if version == "-":
            if status in ("implemented", "partially implemented"):
                raise ValueError(f"{name} has no advertised version")
            continue

        name = name.strip("`")
        iface = ALIASES.get(name, name)
        if iface in result or xml[iface].attrib["version"] != upstream:
            raise ValueError(f"duplicate or stale upstream version for {name}")
        if status not in ("implemented", "partially implemented") or (
            status == "implemented" and version != upstream
        ):
            raise ValueError(f"inconsistent status for {name}")
        result[iface] = int(version)
    return result


def expect_error(client, target, code):
    try:
        client.sync()
    except (RuntimeError, EOFError, BrokenPipeError):
        if client.errors and client.errors[0][:2] == (target, code):
            return
        raise
    raise RuntimeError(f"expected wl_display.error({target}, {code}), got {client.errors}")


def check_bind_events(client, obj, version, spec):
    """Check initial events up to the sync barrier against the negotiated version."""
    name = spec.attrib["name"]
    events = spec.findall("event")
    expected = {
        "wl_output": {"geometry", "mode", "done", "scale", "name", "description"},
        "wl_shm": {"format"},
        "zwp_linux_dmabuf_v1": {"format", "modifier"} if version < 4 else set(),
        "wl_seat": {"capabilities", "name"},
    }.get(name, set())
    required = {e.attrib["name"] for e in events
                if e.attrib["name"] in expected and int(e.get("since", "1")) <= version}
    seen = set()
    callback = client.alloc_id()
    client.send(pack_msg(1, 0, struct.pack("<I", callback)))
    client.sock.settimeout(5)
    try:
        while True:
            while len(client.rx) < 8:
                receive(client)
            target, header = struct.unpack_from("<II", client.rx)
            size, opcode = header >> 16, header & 0xFFFF
            if size < 8:
                raise RuntimeError(f"invalid event size {size}")
            while len(client.rx) < size:
                receive(client)
            del client.rx[:size]
            if target == callback and opcode == 0:
                break
            if target == 1 and opcode == 1:
                continue
            if target != obj or opcode >= len(events) or int(events[opcode].get("since", "1")) > version:
                raise RuntimeError(f"{name} v{version} unexpected event {target}.{opcode}")
            if name == "zwp_linux_dmabuf_v1" and version >= 4:
                raise RuntimeError("legacy DMA-BUF event on a feedback binding")
            seen.add(events[opcode].attrib["name"])
    finally:
        client.sock.setblocking(False)
    if required - seen:
        raise RuntimeError(f"{name} v{version} missing events {required - seen}")


def receive(client):
    data = client.sock.recv(65536)
    if not data:
        raise EOFError("disconnected before bind completed")
    client.rx.extend(data)


def check_interface(path, name, maximum, spec):
    requests = spec.findall("request")
    for version in range(maximum + 2):
        with closing(WaylandClient.connect(path)) as client:
            reg = client.get_registry()
            number, advertised = client.globals_map[name]
            if advertised != maximum:
                raise RuntimeError(f"{name} changed version during the test")

            obj = client.alloc_id()
            payload = struct.pack("<I", number) + pack_str(name) + struct.pack("<II", version, obj)
            client.send(pack_msg(reg, 0, payload))
            if version == 0 or version > maximum:
                expect_error(client, reg, 0)
                continue

            check_bind_events(client, obj, version, spec)
            # Send the first request introduced after this version, or the first unknown opcode.
            opcode = next((i for i, req in enumerate(requests)
                           if int(req.get("since", "1")) > version), len(requests))
            client.send(pack_msg(obj, opcode))
            expect_error(client, obj, 1)
    print(f"  {name} v1..{maximum} bound, events checked, invalid versions and requests rejected")


def audit(mode, session, env, xml, versions):
    absent = set() if mode == "nested" else NESTED_ONLY
    if mode == "headless":
        absent = absent | RENDER_ONLY
    expected = {key: value for key, value in versions.items() if key not in absent}
    child = dict(env, WAYLAND_DISPLAY=Path(session.sock_path).name)
    deadline = time.monotonic() + 5
    while True:
        listing = subprocess.check_output(["wayland-info"], text=True, env=child, timeout=5)
        pairs = re.findall(r"^interface: '([^']+)',\s+version:\s*(\d+),", listing, re.MULTILINE)
        found = {name: int(version) for name, version in pairs}
        if mode != "nested" or "width: 800 px" in listing or time.monotonic() >= deadline:
            break
        time.sleep(.05)

    print(f"\n{mode}\n{listing}", flush=True)
    # The offscreen backend advertises imports only on a capable device.
    if mode != "offscreen" or "zwp_linux_dmabuf_v1" not in found:
        expected.pop("zwp_linux_dmabuf_v1", None)
    if len(found) != len(pairs) or found != expected:
        raise RuntimeError(f"{mode} expected {expected}, received {pairs}")

    for name, maximum in expected.items():
        check_interface(session.sock_path, name, maximum, xml[name])

    # Require another peer to make progress after the failed connections.
    with closing(WaylandClient.connect(session.sock_path)) as client:
        client.get_registry()
        if {key: v for key, (_, v) in client.globals_map.items()} != expected:
            raise RuntimeError("wire registry disagrees with wayland-info")

    _, _, stats, _ = session.stop()
    for field in ("live_core_objects", "live_wire_objects", "live_clients", "live_fds", "backing", "retained_bytes"):
        if stats.get(field) != 0:
            raise RuntimeError(f"{mode} incomplete teardown: {stats}")
    print(f"PASS: {mode}, {len(found)} globals and clean teardown")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary")
    args = parser.parse_args()
    xml = interfaces()
    versions = documented(xml)
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ, XDG_RUNTIME_DIR=tmp)
        for key in ("WAYLAND_SOCKET", "WAYLAND_DISPLAY", "NITPK_CONFIG"):
            env.pop(key, None)
        for mode, size in (("headless", None), ("offscreen", "800x600")):
            with open_compositor(args.binary, size, tmp, "wayland-audit", False, env_override=env) as session:
                audit(mode, session, env, xml, versions)

        with open_headless_labwc(Path(tmp), 800, 600) as (parent, display):
            parent.pop("NITPK_CONFIG", None)
            with open_compositor(args.binary, None, parent["XDG_RUNTIME_DIR"], "wayland-audit",
                                 False, display, parent) as session:
                audit("nested", session, parent, xml, versions)


if __name__ == "__main__":
    main()
