"""Run the xdg probe on a selected display or in isolated reference sessions."""
import argparse
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager


@contextmanager
def compositor(root, name, command, **settings):
    work = root / name
    work.mkdir()
    env = os.environ.copy()
    for key in ("WAYLAND_SOCKET", "WAYLAND_DISPLAY", "DISPLAY", "DBUS_SESSION_BUS_ADDRESS",
                "HYPRLAND_INSTANCE_SIGNATURE", "NOTIFY_SOCKET", "INVOCATION_ID"):
        env.pop(key, None)
    for kind in ("runtime", "config", "cache", "data", "state"):
        path = work / kind
        path.mkdir(mode=0o700)
        key = "XDG_RUNTIME_DIR" if kind == "runtime" else f"XDG_{kind.upper()}_HOME"
        env[key] = str(path)
    # Nested compositors may also probe for a seat. Keep the physical seat private.
    env.update(XDG_CURRENT_DESKTOP=name, LIBSEAT_BACKEND="seatd",
               SEATD_SOCK=str(work / "no-seat"),
               DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={work}/no-system-bus",
               HYPRLAND_NO_SD_NOTIFY="1", HYPRLAND_NO_SD_VARS="1", HYPRLAND_NO_SD_TARGET="1")
    env.update(settings)
    runtime = Path(env["XDG_RUNTIME_DIR"])
    log = work / "session.log"
    with log.open("w") as output:
        proc = subprocess.Popen(["dbus-run-session", "--", *command], env=env,
                                stdout=output, stderr=output, start_new_session=True)
        try:
            deadline = time.monotonic() + 15
            while proc.poll() is None and time.monotonic() < deadline:
                display = next((p for p in runtime.glob("wayland-*") if p.is_socket()), None)
                if display:
                    yield {**env, "WAYLAND_DISPLAY": str(display)}
                    return
                time.sleep(0.05)
            raise RuntimeError(f"{name} did not create its Wayland socket")
        except Exception:
            print(log.read_text(errors="replace")[-4000:], file=sys.stderr)
            raise
        finally:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
            except ProcessLookupError:
                proc.wait()


def probe(client, session):
    print(session["XDG_CURRENT_DESKTOP"], flush=True)
    subprocess.run([client], env=session, timeout=10, check=True)


def run(client, root):
    with compositor(root, "jay", ["jay", "run", "--backends", "headless"]) as session:
        probe(client, session)

    config = root / "lab-config"
    config.mkdir()
    (config / "autostart").touch()
    (config / "shutdown").touch()
    (config / "rc.xml").write_text("<labwc_config/>")
    with compositor(root, "labwc", ["labwc", "-C", config], WLR_BACKENDS="headless",
                    WLR_HEADLESS_OUTPUTS="1") as parent:
        probe(client, parent)
        lua = root / "hyprland.lua"
        lua.write_text('hl.monitor({output = "", mode = "preferred", position = "auto", scale = 1})\n')
        with compositor(root, "Hyprland", ["Hyprland", "-c", lua],
                        WAYLAND_DISPLAY=parent["WAYLAND_DISPLAY"]) as session:
            probe(client, session)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", choices=("display", "references"))
    args = parser.parse_args()
    # Hyprland also places Unix sockets below this path. Keep it short.
    with tempfile.TemporaryDirectory(prefix="pw", dir="/tmp") as tmp:
        root = Path(tmp)
        build = root / "build"
        subprocess.run(["just", "_build-probe", build], check=True,
                       cwd=Path(__file__).resolve().parents[1],
                       env={**os.environ, "GOOSE_HOME": str(root / "goose-cache")})
        client = build / "probe"
        if args.target == "display":
            subprocess.run([client], check=True, timeout=10)
        else:
            run(client, root)
