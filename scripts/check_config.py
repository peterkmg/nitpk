"""Exercise the configuration CLI and reload worker on the binary built for the live tests."""
import json
import os
from pathlib import Path
import sys
import signal
import struct
import subprocess
import zlib
import time


def icon_png(side=16):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    header = struct.pack(">IIBBBBB", side, side, 8, 6, 0, 0, 0)
    rows = (b"\x00" + bytes([12, 35, 67, 128]) * side) * side
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def check_config(server, root):
    config = root / "settings.toml"
    module = root / "module.toml"

    def validate(source, valid=False):
        config.write_bytes(source)
        result = subprocess.run(
            [server, "config", "validate", "--json", config],
            capture_output=True, timeout=5,
        )
        report = json.loads(result.stdout)
        if result.returncode != int(not valid) or report["valid"] != valid:
            raise RuntimeError(f"unexpected validation result {report}")
        return report

    schema = json.loads(subprocess.check_output([server, "config", "schema"], timeout=5))
    if schema["properties"]["decoration"]["properties"]["border_width"]["default"] != 4:
        raise RuntimeError("incorrect schema default")

    module.write_text('[[binding]]\nkeys="Ctrl+Alt+F4"\naction="close"\n')
    include = b'include=["module.toml"]\n'
    valid = include + '[[window_rule]]\napp_id="🪿"\non="map"\nplacement="center"\n'.encode()
    if schema["properties"]["output"]["properties"]["scale120"]["default"] != 120:
        raise RuntimeError("incorrect scale default")
    validate(b"[output]\nscale120=150", True)
    validate(b"[output]\nscale120=119")
    validate(b"[output]\nscale120=481")
    report = validate(valid, True)
    if (report["bindings"], report["rules"]) != (1, 1):
        raise RuntimeError(report)

    conflict = validate(include + b'[[binding]]\nkeys="alt+ctrl+f4"\naction="unbind"')
    for key, file, line in (("at", config, 3), ("previous", module, 2)):
        site = conflict[key]
        if site["file"] != str(file) or site["line"] != line or site["column"] < 1:
            raise RuntimeError(conflict)

    validate(b'include=["settings.toml"]')
    validate(b'x=1\nx=2')
    validate(b'#\xff')
    validate(b'[[binding]]\nkeys="Super+Tab"\naction="unbind"', True)
    error = validate(b'[decoration]\nborder_width = [1 2]')
    if error["at"]["line"] != 2:
        raise RuntimeError(error)
    theme = root / "theme"
    theme.mkdir()
    icon = theme / "icon.png"
    (theme / "style.toml").write_text('[decoration]\nicon="icon.png"')
    themed = b'include=["theme/style.toml"]'
    for invalid in (b"not a PNG" * 10, icon_png()[:40], icon_png(17), icon_png() + bytes(65536)):
        icon.write_bytes(invalid)
        validate(themed)
    icon.write_bytes(icon_png())
    validate(themed, True)
    validate(b'[decoration]\nicon="theme/icon.png"\nborder_width=0', True)
    validate(b'[decoration]\nicon=1')
    validate(b'[decoration]\nicon="/icon.png"')
    config.write_bytes(valid)

    log = root / "config.log"
    env = {**os.environ, "XDG_RUNTIME_DIR": str(root), "NITPK_LOG": "info"}
    with log.open("w") as stream, subprocess.Popen(
        [server, "--config", config], env=env, stderr=stream,
    ) as proc:
        def wait_for(marker):
            deadline = time.monotonic() + 5
            while marker not in log.read_text():
                if proc.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError(f"missing {marker}: {log.read_text()}")
                time.sleep(0.01)

        try:
            wait_for("listening socket=")
            config.write_text("[decoration]\nborder_width=100")
            proc.send_signal(signal.SIGHUP)
            wait_for("border_width out of range")
            config.write_text('[[binding]]\nkeys="Super+Tab"\naction="unbind"')
            proc.send_signal(signal.SIGHUP)
            wait_for("applied generation=3")
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                raise
        if proc.returncode:
            raise RuntimeError(log.read_text())
    print("PASS: schema, includes, diagnostics, failed and successful reload", flush=True)


if __name__ == "__main__":
    check_config(Path(sys.argv[1]), Path(sys.argv[2]))
