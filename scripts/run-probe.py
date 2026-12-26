"""Run the xdg and SHM probes on a selected display, nitpk, or isolated reference sessions."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager


def proc_fd_count(pid):
    return len(os.listdir(f"/proc/{pid}/fd"))


def wait_fd_count(pid, expected, timeout=2.0):
    deadline = time.monotonic() + timeout
    count = proc_fd_count(pid)
    while count != expected and time.monotonic() < deadline:
        time.sleep(0.02)
        count = proc_fd_count(pid)
    return count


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
    with subprocess.Popen([client, "motion", "8"], env=session) as motion:
        try:
            if session["XDG_CURRENT_DESKTOP"] == "jay":
                # Jay 1.15.1 stops pacing a stationary headless output after mapping.
                # Exercise real callbacks during resize, never use this for timing.
                print("Jay virtual output resize smoke (timing unavailable)", flush=True)
                for step in range(24):
                    if motion.poll() is not None:
                        break
                    width = str(1600 + step % 2)
                    subprocess.run(["jay", "randr", "output", "VO-motion", "mode", width, "960", "60"],
                                   env=session, timeout=5, check=True)
                    time.sleep(0.05)
            if motion.wait(timeout=10) != 0:
                raise RuntimeError("paced SHM client failed")
        finally:
            if motion.poll() is None:
                motion.kill()


def run_references(client, root):
    print(f"probe sha256={hashlib.sha256(client.read_bytes()).hexdigest()}", flush=True)
    with compositor(root, "jay", ["jay", "run", "--backends", "headless"]) as session:
        # A headless Jay socket alone has no output to pace a mapped client.
        session["WAYLAND_DISPLAY"] = Path(session["WAYLAND_DISPLAY"]).name
        for command in (["virtual-output", "create", "motion"], ["output", "VO-motion", "enable"]):
            subprocess.run(["jay", "randr", *command], env=session, timeout=5, check=True)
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


def _pack_wl_str(text):
    raw = text.encode("utf-8") + b"\x00"
    pad = (4 - (len(raw) % 4)) % 4
    return struct.pack("<I", len(raw)) + raw + (b"\x00" * pad)


def _pack_wl_msg(obj_id, opcode, payload=b""):
    size = 8 + len(payload)
    return struct.pack("<II", obj_id, (size << 16) | opcode) + payload


def set_labwc_mode(sock_path, width, height, refresh_mhz=60000):
    """Apply an exact custom mode on headless labwc via zwlr_output_manager_v1."""
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(5.0)
    sock.connect(str(sock_path))
    next_id = [2]

    def alloc():
        oid = next_id[0]
        next_id[0] += 1
        return oid

    reg = alloc()
    sync_id = alloc()
    sock.sendall(_pack_wl_msg(1, 1, struct.pack("<I", reg)) + _pack_wl_msg(1, 0, struct.pack("<I", sync_id)))

    rx = bytearray()
    globals_map = {}
    sync_done = set()
    mgr_id = None
    heads = []
    done_serial = [None]
    cfg_id = None
    cfg_result = [None]

    def pump():
        data = sock.recv(65536)
        if not data:
            raise EOFError("parent compositor closed socket while configuring mode")
        rx.extend(data)
        while len(rx) >= 8:
            oid, hdr = struct.unpack_from("<II", rx, 0)
            size, op = hdr >> 16, hdr & 0xFFFF
            if size < 8 or len(rx) < size:
                break
            payload = bytes(rx[8:size])
            del rx[:size]
            if oid == 1 and op == 0:
                eo, ec, sl = struct.unpack_from("<III", payload, 0)
                raise RuntimeError(f"wl_display.error obj={eo} code={ec} msg={payload[12:12 + sl - 1]!r}")
            if oid == reg and op == 0:
                name, sl = struct.unpack_from("<II", payload, 0)
                iface = payload[8:8 + sl - 1].decode("utf-8", errors="replace")
                ver = struct.unpack_from("<I", payload, 8 + ((sl + 3) & ~3))[0]
                globals_map[iface] = (name, ver)
            elif oid == sync_id and op == 0:
                sync_done.add(oid)
            elif oid == mgr_id and op == 0:
                heads.append(struct.unpack_from("<I", payload, 0)[0])
            elif oid == mgr_id and op == 1:
                done_serial[0] = struct.unpack_from("<I", payload, 0)[0]
            elif oid == cfg_id and op in (0, 1, 2):
                cfg_result[0] = ("succeeded", "failed", "cancelled")[op]

    try:
        while sync_id not in sync_done:
            pump()
        if "zwlr_output_manager_v1" not in globals_map:
            raise RuntimeError("labwc did not advertise zwlr_output_manager_v1")
        name, ver = globals_map["zwlr_output_manager_v1"]
        mgr_id = alloc()
        sock.sendall(
            _pack_wl_msg(
                reg, 0,
                struct.pack("<I", name) + _pack_wl_str("zwlr_output_manager_v1")
                + struct.pack("<II", min(ver, 4), mgr_id),
            )
        )
        while done_serial[0] is None:
            pump()
        if not heads:
            raise RuntimeError("no output heads reported by labwc")
        cfg_id = alloc()
        cfg_head = alloc()
        sock.sendall(
            _pack_wl_msg(mgr_id, 0, struct.pack("<II", cfg_id, done_serial[0]))
            + _pack_wl_msg(cfg_id, 0, struct.pack("<II", cfg_head, heads[0]))
            + _pack_wl_msg(cfg_head, 1, struct.pack("<iii", width, height, refresh_mhz))
            + _pack_wl_msg(cfg_id, 2)
        )
        while cfg_result[0] is None:
            pump()
        if cfg_result[0] != "succeeded":
            raise RuntimeError(f"labwc custom mode {width}x{height}@{refresh_mhz}mHz failed: {cfg_result[0]}")
    finally:
        sock.close()


def find_process_pid(comm_name, runtime_dir):
    needle = f"XDG_RUNTIME_DIR={runtime_dir}".encode()
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            if Path(f"/proc/{entry}/comm").read_text().strip() != comm_name:
                continue
            if needle in Path(f"/proc/{entry}/environ").read_bytes():
                return int(entry)
        except OSError:
            continue
    raise RuntimeError(f"could not locate {comm_name} process for {runtime_dir}")


@contextmanager
def nested_parent(root, parent_name):
    """Launch an isolated headless labwc (default) or Jay parent with a resize callback."""
    if parent_name == "labwc":
        cfg = root / "labwc-nested-config"
        cfg.mkdir()
        (cfg / "autostart").touch()
        (cfg / "shutdown").touch()
        (cfg / "rc.xml").write_text(
            '<labwc_config><windowRules><windowRule identifier="*">'
            '<action name="ToggleFullscreen"/></windowRule></windowRules></labwc_config>\n'
        )
        with compositor(
            root, "labwc", ["labwc", "-C", str(cfg)],
            WLR_BACKENDS="headless", WLR_HEADLESS_OUTPUTS="1", WLR_RENDERER="vulkan",
        ) as env:
            sock_full = env["WAYLAND_DISPLAY"]
            set_labwc_mode(sock_full, 800, 600, 60000)
            env["WAYLAND_DISPLAY"] = Path(sock_full).name
            parent_pid = find_process_pid("labwc", env["XDG_RUNTIME_DIR"])
            yield env, parent_pid, lambda w, h: set_labwc_mode(sock_full, w, h, 60000)
    elif parent_name == "jay":
        with compositor(root, "jay", ["jay", "run", "--backends", "headless"]) as env:
            # Jay's control tools resolve a name inside the private runtime directory.
            env["WAYLAND_DISPLAY"] = Path(env["WAYLAND_DISPLAY"]).name

            def jay(*args):
                return subprocess.check_output(["jay", *args], env=env, timeout=5)

            jay("randr", "virtual-output", "create", "nitpk")
            jay("randr", "output", "VO-nitpk", "enable")
            parent_pid = int(jay("pid"))
            # Jay places a 36 px titlebar above the tiled child window.
            yield env, parent_pid, lambda w, h: jay("randr", "output", "VO-nitpk", "mode", str(w), str(h + 36), "60")
    else:
        raise ValueError(f"unsupported nested parent: {parent_name}")


def probe_stopped_parent(client, child, parent_pid, parent_name):
    """Check that the child wire loop needs no parent round trip."""
    os.kill(parent_pid, signal.SIGSTOP)
    try:
        deadline = time.monotonic() + 2
        while "State:\tT" not in Path(f"/proc/{parent_pid}/status").read_text():
            if time.monotonic() > deadline:
                raise RuntimeError(f"{parent_name} did not stop")
            time.sleep(0.005)
        start = time.monotonic()
        subprocess.run([client], env=child, timeout=3, check=True)
        print(f"Child probe with {parent_name} stopped took {time.monotonic() - start:.3f}s", flush=True)
    finally:
        os.kill(parent_pid, signal.SIGCONT)


def check_nested_frames(trace):
    """Require one upload per paced commit and both retirements per submission."""
    frame_bytes = 1280 * 720 * 4
    draws = [dict(field.split("=", 1) for field in line.split("submit ", 1)[1].split())
             for line in trace.splitlines() if "[render] submit frame=" in line]
    uploads = [int(draw["commit"]) for draw in draws if 0 < int(draw["upload"]) <= frame_bytes]
    # The initial empty xdg commit is outside the 24 samples.
    if uploads != list(range(2, 26)):
        raise RuntimeError(f"unexpected SHM upload sequence: {uploads}")
    if not any(0 < int(draw["upload"]) < frame_bytes for draw in draws):
        raise RuntimeError("no partial texture repair")
    if not any(int(draw["prev"]) and 0 < int(draw["drawn"]) < 840 * 600 for draw in draws):
        raise RuntimeError("no partial redraw on a reused image")
    if any(int(draws[-1][field]) for field in ("commit", "drawn", "upload")):
        raise RuntimeError("final submission still references client content")
    if "retained_bytes=0 batches=0" not in trace:
        raise RuntimeError("child content or callbacks survived shutdown")

    for event in ("present ns=", "render complete", "present resources retired"):
        if trace.count(event) != len(draws):
            raise RuntimeError(f"incomplete frame retirement: {event}")


def check_nested_output(child, width):
    """Check the child output through libwayland at bind and after a parent resize."""
    info = subprocess.check_output(["wayland-info", "-i", "wl_output"], env=child, timeout=5, text=True)
    expected = [r"interface: 'wl_output',\s+version:\s*4,", r"\bname: '?WL-1'?\s*$",
                r"description: '?Wayland Nested'?\s*$",
                rf"width: {width} px", r"scale: 1"]
    for pattern in expected:
        if not re.search(pattern, info, re.MULTILINE):
            raise RuntimeError(f"missing {pattern!r} in nested output: {info}")
    print(f"PASS: wayland-info wl_output v4 WL-1 Wayland Nested at {width} px", flush=True)


def run_nested(server, client, root, parent_name="labwc"):
    """Resize a real parent, suspend its dispatch, then lose it with a queued frame."""
    log = root / "nested.log"
    proc = None
    try:
        with nested_parent(root, parent_name) as (env, parent_pid, resize_parent):
            validated = {**env, "VK_LOADER_LAYERS_ENABLE": "VK_LAYER_KHRONOS_validation",
                         "VK_LAYER_VALIDATE_SYNC": "1", "VK_LOADER_DEBUG": "layer"}
            with log.open("w") as output:
                proc = subprocess.Popen(
                    [server, "--nested", env["WAYLAND_DISPLAY"], "--log-level", "debug", "--log-stats"],
                    env=validated, stdout=output, stderr=output,
                )

            def wait_present(width):
                deadline = time.monotonic() + 10
                while proc.poll() is None and time.monotonic() < deadline:
                    _, _, frame = log.read_text(errors="replace").partition(f"width={width} ")
                    if any("present ns=" in line and "result=0 " in line for line in frame.splitlines()):
                        return
                    time.sleep(0.02)
                raise RuntimeError(f"no successful present at width {width}")

            child = {**env, "WAYLAND_DISPLAY": "wayland-nitpk"}
            wait_present(800)
            check_nested_output(child, 800)
            resize_parent(980, 700)
            wait_present(980)
            check_nested_output(child, 980)
            with subprocess.Popen([client, "motion", "24"], env=child) as motion:
                try:
                    deadline = time.monotonic() + 5
                    while "commit=7 image=" not in log.read_text(errors="replace"):
                        if motion.poll() is not None or time.monotonic() > deadline:
                            raise RuntimeError("no paced child submissions")
                        time.sleep(0.005)

                    probe_stopped_parent(client, child, parent_pid, parent_name)
                    resize_parent(840, 600)
                    wait_present(840)
                    if motion.wait(timeout=8) != 0:
                        raise RuntimeError("nested SHM motion failed")
                finally:
                    if motion.poll() is None:
                        motion.kill()

            # Wait for the post-disconnect empty clear after the last motion commit.
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                _, _, after_motion = log.read_text(errors="replace").partition("commit=25 ")
                _, clear_submit, cleared = after_motion.rpartition("slot=-1")
                if clear_submit and "present ns=" in cleared:
                    break
                time.sleep(0.01)
            else:
                raise RuntimeError("disconnect did not clear the output")
            os.kill(parent_pid, signal.SIGTERM)
            if proc.wait(timeout=5) != 1:
                raise RuntimeError("parent loss should terminate nested mode with an error")
            if (Path(env["XDG_RUNTIME_DIR"]) / "wayland-nitpk").exists():
                raise RuntimeError("child socket survived parent loss")
        trace = log.read_text(errors="replace")
        print(trace, flush=True)
        if 'Inserted device layer "VK_LAYER_KHRONOS_validation"' not in trace:
            raise RuntimeError("validation layer did not load")
        for token in ("Validation Error", "Validation Warning", "VUID-", "SYNC-HAZARD"):
            if token in trace:
                raise RuntimeError(f"Vulkan diagnostic found: {token}")

        check_nested_frames(trace)
        for token in ("destroyed swapchain", "destroyed device and surface", "disconnected parent",
                      "live_core_objects=0 live_wire_objects=0 live_clients=0"):
            if token not in trace:
                raise RuntimeError(f"missing cleanup: {token}")
    except Exception:
        if log.exists():
            print(log.read_text(errors="replace")[-4000:], file=sys.stderr)
        raise
    finally:
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.wait()


def run_nitpk(server, probe_client, root):
    work = root / "nitpk"
    runtime = work / "runtime"
    runtime.mkdir(parents=True, mode=0o700)
    env = os.environ.copy()
    for key in ("WAYLAND_SOCKET", "WAYLAND_DISPLAY", "DISPLAY"):
        env.pop(key, None)
    env["XDG_RUNTIME_DIR"] = str(runtime)
    env["XDG_CURRENT_DESKTOP"] = "nitpk"

    r_fd, w_fd = os.pipe()
    os.set_inheritable(w_fd, True)
    log = work / "nitpk.log"
    proc = None
    try:
        with log.open("w") as output:
            proc = subprocess.Popen(
                [server, "--socket", "wayland-nitpk", "--ready-fd", str(w_fd), "--log-stats"],
                env=env,
                stdout=output,
                stderr=output,
                pass_fds=(w_fd,),
            )
            os.close(w_fd)
            w_fd = -1
            ready, _, _ = select.select([r_fd], [], [], 5.0)
            if not ready:
                raise RuntimeError("timed out waiting for nitpk readiness notification")
            with os.fdopen(r_fd, "r") as reader:
                r_fd = -1
                socket_name = reader.readline().strip()
            if socket_name != "wayland-nitpk":
                raise RuntimeError(f"nitpk reported unexpected socket: {socket_name!r}")
            socket_path = runtime / socket_name
            lock_path = Path(f"{socket_path}.lock")
            if not socket_path.is_socket():
                raise RuntimeError(f"nitpk socket missing at {socket_path}")

            # Opening the parent first prevents a loop through our own listener.
            own = runtime / "wayland-self"
            nested = subprocess.run(
                [server, "--socket", own.name, "--nested", own],
                env={**env, "WAYLAND_DISPLAY": str(socket_path), "WAYLAND_SOCKET": "999"},
                capture_output=True, timeout=5,
            )
            if nested.returncode != 1 or own.exists() or b"failed to connect to parent" not in nested.stderr:
                raise RuntimeError("nested startup accepted its own socket")

            # Verify a second instance on the same socket fails without unlinking the live socket.
            print("nitpk (socket collision)", flush=True)
            dup = subprocess.run(
                [server, "--socket", "wayland-nitpk"],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=5,
            )
            if dup.returncode == 0:
                raise RuntimeError("second nitpk instance unexpectedly succeeded on locked socket")
            if not socket_path.is_socket() or not lock_path.exists():
                raise RuntimeError("failed second nitpk instance removed the running socket or lockfile")

            # Verify an invalid --ready-fd fails cleanly without creating a socket.
            print("nitpk (invalid ready-fd)", flush=True)
            bad_fd = subprocess.run(
                [server, "--socket", "wayland-badfd", "--ready-fd", "999"],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=5,
            )
            if bad_fd.returncode == 0 or (runtime / "wayland-badfd").exists():
                raise RuntimeError("nitpk accepted invalid --ready-fd or left stray socket behind")

            print("nitpk (broken readiness pipe)", flush=True)
            broken_read, broken_write = os.pipe()
            os.close(broken_read)
            try:
                failed_ready = subprocess.run(
                    [server, "--socket", "wayland-badready", "--ready-fd", str(broken_write)],
                    env=env,
                    pass_fds=(broken_write,),
                    capture_output=True,
                    text=True,
                    timeout=5,
                )
            finally:
                os.close(broken_write)
            if failed_ready.returncode != 1 or "failed to signal readiness" not in failed_ready.stderr:
                raise RuntimeError(f"unexpected readiness failure: {failed_ready.stderr!r}")
            if (runtime / "wayland-badready").exists() or (runtime / "wayland-badready.lock").exists():
                raise RuntimeError("nitpk left its socket or lock behind after readiness failed")

            # Verify a group/world-accessible XDG_RUNTIME_DIR is rejected per XDG spec.
            print("nitpk (bad runtime-dir perms)", flush=True)
            bad_dir = work / "runtime-0755"
            bad_dir.mkdir(mode=0o755)
            os.chmod(bad_dir, 0o755)
            bad_perms = subprocess.run(
                [server, "--socket", "wayland-badperms"],
                env={**env, "XDG_RUNTIME_DIR": str(bad_dir)},
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=5,
            )
            if bad_perms.returncode == 0 or (bad_dir / "wayland-badperms").exists():
                raise RuntimeError("nitpk accepted group/world-accessible XDG_RUNTIME_DIR")

            session = {**env, "WAYLAND_DISPLAY": str(socket_path)}
            fd_base = proc_fd_count(proc.pid)

            print("nitpk (run 1)", flush=True)
            subprocess.run([probe_client], env=session, timeout=10, check=True)
            fd_after_1 = wait_fd_count(proc.pid, fd_base)

            print("nitpk (run 2)", flush=True)
            subprocess.run([probe_client], env=session, timeout=10, check=True)
            fd_after_2 = wait_fd_count(proc.pid, fd_base)

            print("nitpk (transport)", flush=True)
            subprocess.run([probe_client, "transport"], env=session, timeout=15, check=True)
            fd_after_life = wait_fd_count(proc.pid, fd_base)

            print("nitpk (post-error recovery)", flush=True)
            subprocess.run([probe_client], env=session, timeout=10, check=True)
            fd_after_3 = wait_fd_count(proc.pid, fd_base)

            if not (fd_base == fd_after_1 == fd_after_2 == fd_after_life == fd_after_3):
                raise RuntimeError(
                    f"nitpk FD count drifted: base={fd_base} run1={fd_after_1} "
                    f"run2={fd_after_2} lifecycle={fd_after_life} recovery={fd_after_3}"
                )
            print(f"PASS: nitpk FD count stable at {fd_base} across all runs", flush=True)

            proc.send_signal(signal.SIGTERM)
            rc = proc.wait(timeout=5)
            proc = None
            if rc != 0:
                raise RuntimeError(f"nitpk exited with status {rc} on SIGTERM")

        stats = log.read_text(errors="replace").strip()
        print(stats, flush=True)
        for token in ("live_core_objects=0", "live_wire_objects=0", "live_clients=0"):
            if token not in stats:
                raise RuntimeError(f"nitpk did not report {token} on exit: {stats!r}")
    except Exception:
        if log.exists():
            print(log.read_text(errors="replace")[-4000:], file=sys.stderr)
        raise
    finally:
        if w_fd >= 0:
            os.close(w_fd)
        if r_fd >= 0:
            os.close(r_fd)
        if proc is not None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", choices=("display", "references", "nitpk", "nested", "nested-jay"))
    args = parser.parse_args()
    repo = Path(__file__).resolve().parents[1]
    # Hyprland also places Unix sockets below this path. Keep it short.
    with tempfile.TemporaryDirectory(prefix="pw", dir="/tmp") as tmp:
        root = Path(tmp)
        env = {**os.environ, "GOOSE_HOME": str(root / "goose-cache")}
        probe_build = root / "probe-build"
        subprocess.run(["just", "_build-probe", probe_build], check=True, cwd=repo, env=env)
        client = probe_build / "probe"
        if args.target == "display":
            subprocess.run([client], check=True, timeout=10)
        elif args.target == "references":
            run_references(client, root)
        else:
            nitpk_build = root / "nitpk-build"
            subprocess.run(["just", "_build-nitpk", nitpk_build], check=True, cwd=repo, env=env)
            if args.target == "nested":
                run_nested(nitpk_build / "nitpk", client, root, parent_name="labwc")
            elif args.target == "nested-jay":
                run_nested(nitpk_build / "nitpk", client, root, parent_name="jay")
            else:
                subprocess.run(
                    [sys.executable, repo / "scripts/check_config.py", nitpk_build / "nitpk", root],
                    check=True, timeout=30,
                )
                run_nitpk(nitpk_build / "nitpk", client, root)
