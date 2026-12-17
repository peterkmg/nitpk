#!/usr/bin/env python3
"""Self-contained Wayland frame-latency benchmark and SHM safety runner for nitpk."""

from __future__ import annotations

import argparse
import array
import contextlib
import json
import mmap
import os
import platform
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterator

WL_DISPLAY_ID = 1
WL_DISPLAY_SYNC = 0
WL_DISPLAY_GET_REGISTRY = 1
WL_REGISTRY_BIND = 0
WL_COMPOSITOR_CREATE_SURFACE = 0
WL_SHM_CREATE_POOL = 0
WL_SHM_POOL_CREATE_BUFFER = 0
WL_SURFACE_ATTACH = 1
WL_SURFACE_DAMAGE = 2
WL_SURFACE_FRAME = 3
WL_SURFACE_COMMIT = 6
XDG_WM_BASE_GET_XDG_SURFACE = 2
XDG_WM_BASE_PONG = 3
XDG_SURFACE_GET_TOPLEVEL = 1
XDG_SURFACE_ACK_CONFIGURE = 4
SHM_FORMAT_XRGB8888 = 1
SHM_ERROR_INVALID_FD = 2

VALID_WORKLOADS = ("full", "motion", "mixed", "padded")
REQUIRED_LEAK_KEYS = (
    "live_core_objects",
    "live_wire_objects",
    "live_clients",
    "live_fds",
    "retained_bytes",
    "backing",
    "batches",
)

PRESETS = {
    "quick": {"mode": "bench", "size": "1280x720", "workloads": list(VALID_WORKLOADS), "rounds": 1, "frames": 40, "warmup": 8},
    "720p": {"mode": "bench", "size": "1280x720", "workloads": list(VALID_WORKLOADS), "rounds": 3, "frames": 72, "warmup": 8},
    "4k": {"mode": "bench", "size": "3840x2160", "workloads": list(VALID_WORKLOADS), "rounds": 2, "frames": 40, "warmup": 8},
    "contend": {"mode": "contend", "size": "1280x720", "workloads": ["full"], "rounds": 1, "frames": 64, "warmup": 8},
    "safety": {"mode": "safety", "size": "1280x720", "workloads": [], "rounds": 1, "frames": 0, "warmup": 0},
}


def pack_str(text: str) -> bytes:
    raw = text.encode("utf-8") + b"\x00"
    pad = (4 - (len(raw) % 4)) % 4
    return struct.pack("<I", len(raw)) + raw + (b"\x00" * pad)


def pack_msg(obj_id: int, opcode: int, payload: bytes = b"") -> bytes:
    size = 8 + len(payload)
    return struct.pack("<II", obj_id, (size << 16) | opcode) + payload


def parse_size(text: str) -> tuple[int, int]:
    parts = text.split("x")
    if len(parts) != 2 or not parts[0].isdigit() or not parts[1].isdigit():
        raise ValueError(f"invalid --size {text!r}; expected WxH")
    w, h = int(parts[0]), int(parts[1])
    if not (1 <= w <= 16384 and 1 <= h <= 16384):
        raise ValueError(f"invalid --size {text!r}; dimensions must be in 1..16384")
    return w, h


def percentile(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = (len(ordered) - 1) * (p / 100.0)
    lo = int(idx)
    hi = min(lo + 1, len(ordered) - 1)
    frac = idx - lo
    return ordered[lo] + (ordered[hi] - ordered[lo]) * frac


def parse_trace_line(line: str) -> dict[str, int | bool | str] | None:
    if "trace_frame " not in line:
        return None
    tail = line.split("trace_frame ", 1)[1].strip()
    out: dict[str, int | bool | str] = {}
    for token in tail.split():
        if "=" not in token:
            continue
        k, v = token.split("=", 1)
        if v == "true":
            out[k] = True
        elif v == "false":
            out[k] = False
        else:
            try:
                out[k] = int(v)
            except ValueError:
                out[k] = v
    return out if "frame" in out else None


def parse_summary_line(line: str) -> dict[str, int] | None:
    if "trace_summary " not in line:
        return None
    tail = line.split("trace_summary ", 1)[1].strip()
    out: dict[str, int] = {}
    for token in tail.split():
        if "=" in token:
            k, v = token.split("=", 1)
            try:
                out[k] = int(v)
            except ValueError:
                pass
    return out


def parse_stats_line(line: str) -> dict[str, int] | None:
    if "nitpk stats:" not in line:
        return None
    tail = line.split("nitpk stats:", 1)[1].strip()
    out: dict[str, int] = {}
    for token in tail.split():
        if "=" in token:
            k, v = token.split("=", 1)
            try:
                out[k] = int(v)
            except ValueError:
                pass
    return out


def summarize_frames(frames: list[dict[str, int | bool | str]], warmup: int) -> dict[str, float | int]:
    commits = [f for f in frames if f.get("kind") == "commit"]
    warm = commits[warmup:]
    cal_ms: list[float] = []
    obs_ms: list[float] = []
    cpu_ms: list[float] = []
    gpu_ms: list[float] = []
    for f in warm:
        arr = int(f.get("arrival_ns", -1))
        sub = int(f.get("submit_ns", -1))
        gpu_end = int(f.get("gpu_end_ns", -1))
        gpu_start = int(f.get("gpu_start_ns", -1))
        gpu_tot = int(f.get("gpu_total_ns", -1))
        obs = int(f.get("observed_ns", -1))
        if arr >= 0 and sub >= arr:
            cpu_ms.append((sub - arr) / 1e6)
        if gpu_tot >= 0:
            gpu_ms.append(gpu_tot / 1e6)
        if arr >= 0 and obs >= arr:
            obs_ms.append((obs - arr) / 1e6)
        if arr >= 0 and gpu_end >= arr and gpu_start >= 0 and gpu_end >= gpu_start:
            cal_ms.append((gpu_end - arr) / 1e6)

    # Keep calibrated GPU completion and host-observed fence completion strictly separate.
    primary = cal_ms if len(cal_ms) == len(warm) and len(warm) > 0 else obs_ms
    return {
        "frames": len(warm),
        "calibrated": len(cal_ms),
        "observed": len(obs_ms),
        "valid_cpu": len(cpu_ms),
        "valid_gpu": len(gpu_ms),
        "p50_ms": round(percentile(primary, 50), 3),
        "p95_ms": round(percentile(primary, 95), 3),
        "p99_ms": round(percentile(primary, 99), 3),
        "max_ms": round(max(primary) if primary else 0.0, 3),
        "obs_p95_ms": round(percentile(obs_ms, 95), 3),
        "cpu_p95_ms": round(percentile(cpu_ms, 95), 3),
        "gpu_p95_ms": round(percentile(gpu_ms, 95), 3),
        "over_1ms": sum(1 for x in primary if x > 1.0),
    }


def verify_invariants(
    summary: dict[str, int],
    stats: dict[str, int],
    combined_log: str,
    validate: bool,
    expect_frames: int = 0,
    parsed_commits: int = 0,
) -> None:
    if validate and ("VUID-" in combined_log or "SYNC-" in combined_log or "Validation Error" in combined_log):
        raise RuntimeError(f"Vulkan validation error:\n{combined_log}")
    if not summary:
        raise RuntimeError("missing trace_summary line")
    if not stats:
        raise RuntimeError("missing nitpk stats line")
    if "submitted" not in summary or "completed" not in summary or "unresolved" not in summary:
        raise RuntimeError(f"incomplete trace_summary: {summary}")
    if summary["submitted"] != summary["completed"]:
        raise RuntimeError(f"frame mismatch: {summary}")
    if summary["unresolved"] != 0:
        raise RuntimeError(f"unresolved frames: {summary}")
    if expect_frames > 0 and (summary["completed"] < expect_frames or parsed_commits < expect_frames):
        raise RuntimeError(f"insufficient frames: expected>={expect_frames}, summary={summary}, parsed={parsed_commits}")
    for key in REQUIRED_LEAK_KEYS:
        if key not in stats:
            raise RuntimeError(f"missing required leak counter {key!r} in {stats}")
        if stats[key] != 0:
            raise RuntimeError(f"resource leak {key}={stats[key]} in {stats}")


def read_proc_metrics(pid: int) -> tuple[float, float]:
    cpu_ms = 0.0
    pss_mb = 0.0
    try:
        stat = Path(f"/proc/{pid}/stat").read_text()
        parts = stat.rsplit(")", 1)[1].split()
        ticks = int(parts[11]) + int(parts[12])
        cpu_ms = ticks * 1000.0 / os.sysconf(os.sysconf_names["SC_CLK_TCK"])
    except OSError:
        pass
    try:
        for line in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines():
            if line.startswith("Pss:"):
                pss_mb = int(line.split()[1]) / 1024.0
                break
    except OSError:
        pass
    return cpu_ms, pss_mb


@dataclass
class WaylandClient:
    sock: socket.socket
    next_id: int = 2
    rx: bytearray = field(default_factory=bytearray)
    globals_map: dict[str, tuple[int, int]] = field(default_factory=dict)
    callbacks_done: set[int] = field(default_factory=set)
    configure_serial: int = 0
    released_buffers: set[int] = field(default_factory=set)
    errors: list[tuple[int, int, str]] = field(default_factory=list)
    wm_base_id: int = 0

    def __post_init__(self) -> None:
        self._registry_ids: set[int] = set()
        self._callback_ids: set[int] = set()
        self._buffer_ids: set[int] = set()
        self._xdg_surface_ids: set[int] = set()

    @classmethod
    def connect(cls, sock_path: str) -> WaylandClient:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            s.connect(sock_path)
            s.setblocking(False)
        except Exception:
            s.close()
            raise
        return cls(s)

    def close(self) -> None:
        self.sock.close()

    def alloc_id(self) -> int:
        oid = self.next_id
        self.next_id += 1
        return oid

    def send(self, data: bytes, fds: list[int] | None = None, timeout: float = 5.0) -> None:
        deadline = time.monotonic() + timeout
        view = memoryview(data)
        pending_fds = fds
        while view:
            try:
                if pending_fds:
                    anc = [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", pending_fds).tobytes())]
                    sent = self.sock.sendmsg([view], anc)
                else:
                    sent = self.sock.send(view)
                if sent <= 0:
                    raise OSError("socket write returned 0")
                pending_fds = None
                view = view[sent:]
            except BlockingIOError:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raise TimeoutError("socket write timed out") from None
                select.select([], [self.sock], [], min(0.05, rem))

    def _parse_events(self) -> None:
        while len(self.rx) >= 8:
            obj_id, hdr = struct.unpack_from("<II", self.rx, 0)
            size = hdr >> 16
            opcode = hdr & 0xFFFF
            if size < 8 or len(self.rx) < size:
                return
            payload = bytes(self.rx[8:size])
            del self.rx[:size]
            if obj_id == WL_DISPLAY_ID and opcode == 0:
                err_obj, code, slen = struct.unpack_from("<III", payload, 0)
                msg = payload[12 : 12 + max(0, slen - 1)].decode("utf-8", errors="replace")
                self.errors.append((err_obj, code, msg))
            elif opcode == 0 and obj_id in self._registry_ids:
                name, slen = struct.unpack_from("<II", payload, 0)
                iface = payload[8 : 8 + max(0, slen - 1)].decode("utf-8", errors="replace")
                off = 8 + ((slen + 3) & ~3)
                version = struct.unpack_from("<I", payload, off)[0]
                self.globals_map[iface] = (name, version)
            elif opcode == 0 and obj_id in self._callback_ids:
                self.callbacks_done.add(obj_id)
            elif opcode == 0 and obj_id in self._buffer_ids:
                self.released_buffers.add(obj_id)
            elif opcode == 0 and obj_id in self._xdg_surface_ids:
                self.configure_serial = struct.unpack_from("<I", payload, 0)[0]
            elif opcode == 0 and obj_id == self.wm_base_id:
                serial = struct.unpack_from("<I", payload, 0)[0]
                self.send(pack_msg(self.wm_base_id, XDG_WM_BASE_PONG, struct.pack("<I", serial)))

    def pump(self, timeout: float = 0.05) -> bool:
        r, _, _ = select.select([self.sock], [], [], timeout)
        if not r:
            return False
        chunk = self.sock.recv(65536)
        if not chunk:
            raise EOFError("compositor closed connection")
        self.rx.extend(chunk)
        self._parse_events()
        return True

    def sync(self, timeout: float = 5.0) -> float:
        t0 = time.monotonic()
        cb = self.alloc_id()
        self._callback_ids.add(cb)
        self.send(pack_msg(WL_DISPLAY_ID, WL_DISPLAY_SYNC, struct.pack("<I", cb)))
        deadline = t0 + timeout
        while cb not in self.callbacks_done:
            if self.errors:
                raise RuntimeError(f"protocol error: {self.errors[0]}")
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("wl_display.sync timed out")
            self.pump(min(0.05, rem))
        return (time.monotonic() - t0) * 1000.0

    def bind_core(self) -> tuple[int, int, int]:
        reg = self.alloc_id()
        self._registry_ids.add(reg)
        self.send(pack_msg(WL_DISPLAY_ID, WL_DISPLAY_GET_REGISTRY, struct.pack("<I", reg)))
        self.sync()
        comp_id = self.alloc_id()
        shm_id = self.alloc_id()
        wm_id = self.alloc_id()
        self.wm_base_id = wm_id
        msgs = bytearray()
        for iface, target in (("wl_compositor", comp_id), ("wl_shm", shm_id), ("xdg_wm_base", wm_id)):
            name, ver = self.globals_map[iface]
            msgs += pack_msg(reg, WL_REGISTRY_BIND, struct.pack("<I", name) + pack_str(iface) + struct.pack("<II", min(ver, 1), target))
        self.send(bytes(msgs))
        self.sync()
        return comp_id, shm_id, wm_id

    def create_toplevel(self, comp_id: int, wm_id: int) -> tuple[int, int]:
        surf = self.alloc_id()
        xdg_surf = self.alloc_id()
        top = self.alloc_id()
        self._xdg_surface_ids.add(xdg_surf)
        self.send(
            pack_msg(comp_id, WL_COMPOSITOR_CREATE_SURFACE, struct.pack("<I", surf))
            + pack_msg(wm_id, XDG_WM_BASE_GET_XDG_SURFACE, struct.pack("<II", xdg_surf, surf))
            + pack_msg(xdg_surf, XDG_SURFACE_GET_TOPLEVEL, struct.pack("<I", top))
            + pack_msg(surf, WL_SURFACE_COMMIT)
        )
        deadline = time.monotonic() + 5.0
        while self.configure_serial == 0:
            self.pump(0.05)
            if time.monotonic() > deadline:
                raise TimeoutError("xdg_surface.configure timed out")
        self.send(pack_msg(xdg_surf, XDG_SURFACE_ACK_CONFIGURE, struct.pack("<I", self.configure_serial)))
        return surf, xdg_surf

    def create_shm_buffer(self, shm_id: int, fd: int, pool_bytes: int, w: int, h: int, stride: int) -> tuple[int, int]:
        pool = self.alloc_id()
        buf = self.alloc_id()
        self._buffer_ids.add(buf)
        self.send(pack_msg(shm_id, WL_SHM_CREATE_POOL, struct.pack("<Ii", pool, pool_bytes)), fds=[fd])
        self.send(pack_msg(pool, WL_SHM_POOL_CREATE_BUFFER, struct.pack("<IiiiiI", buf, 0, w, h, stride, SHM_FORMAT_XRGB8888)))
        return pool, buf

    def commit_and_wait_frame(self, surf: int, buf: int, damage: tuple[int, int, int, int]) -> None:
        cb = self.alloc_id()
        self._callback_ids.add(cb)
        dx, dy, dw, dh = damage
        self.send(
            pack_msg(surf, WL_SURFACE_ATTACH, struct.pack("<Iii", buf, 0, 0))
            + pack_msg(surf, WL_SURFACE_DAMAGE, struct.pack("<iiii", dx, dy, dw, dh))
            + pack_msg(surf, WL_SURFACE_FRAME, struct.pack("<I", cb))
            + pack_msg(surf, WL_SURFACE_COMMIT)
        )
        deadline = time.monotonic() + 5.0
        while cb not in self.callbacks_done:
            if self.errors:
                raise RuntimeError(f"protocol error: {self.errors[0]}")
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("wl_surface.frame callback timed out")
            self.pump(min(0.05, rem))


@dataclass
class CompositorSession:
    proc: subprocess.Popen[bytes]
    sock_path: str
    out_path: Path
    err_path: Path
    stopped: bool = False

    def stop(self) -> tuple[list[dict[str, int | bool | str]], dict[str, int], dict[str, int], str]:
        if not self.stopped:
            self.stopped = True
            if self.proc.poll() is None:
                self.proc.send_signal(signal.SIGTERM)
                try:
                    self.proc.wait(timeout=10.0)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait(timeout=5.0)
        combined = self.out_path.read_text(errors="replace") + "\n" + self.err_path.read_text(errors="replace")
        if self.proc.returncode != 0:
            raise RuntimeError(f"nitpk exited with status {self.proc.returncode}:\n{combined}")
        frames: list[dict[str, int | bool | str]] = []
        summary: dict[str, int] = {}
        stats: dict[str, int] = {}
        for line in combined.splitlines():
            if (tr := parse_trace_line(line)) is not None:
                frames.append(tr)
            elif (sm := parse_summary_line(line)) is not None:
                summary = sm
            elif (st := parse_stats_line(line)) is not None:
                stats = st
        return frames, summary, stats, combined


@contextlib.contextmanager
def open_compositor(bin_path: str, size: str, tmp: str, sock_name: str, validate: bool) -> Iterator[CompositorSession]:
    out_path = Path(tmp) / "nitpk.stdout"
    err_path = Path(tmp) / "nitpk.stderr"
    r_fd, w_fd = os.pipe()
    proc: subprocess.Popen[bytes] | None = None
    try:
        os.set_inheritable(w_fd, True)
        env = os.environ.copy()
        env["XDG_RUNTIME_DIR"] = tmp
        if validate:
            env["VK_INSTANCE_LAYERS"] = "VK_LAYER_KHRONOS_validation"
            env["VK_KHRONOS_VALIDATION_VALIDATE_SYNC"] = "true"
            env["VK_KHRONOS_VALIDATION_REPORT_FLAGS"] = "error,warn"
        cmd = [bin_path, "--socket", sock_name, "--offscreen", size, "--ready-fd", str(w_fd), "--trace-frames", "--log-stats"]
        # Redirect stdout/stderr to files so long trace runs never deadlock on a 64 KiB pipe buffer.
        with open(out_path, "wb") as out_f, open(err_path, "wb") as err_f:
            proc = subprocess.Popen(cmd, pass_fds=(w_fd,), env=env, stdout=out_f, stderr=err_f)
        os.close(w_fd)
        w_fd = -1

        ready = select.select([r_fd], [], [], 10.0)[0]
        if not ready:
            raise TimeoutError("nitpk startup timed out")
        line = os.read(r_fd, 256).decode("utf-8", errors="replace").strip()
        if line != sock_name:
            err_text = err_path.read_text(errors="replace") if err_path.exists() else ""
            raise RuntimeError(f"unexpected ready-fd output: {line!r}\n{err_text}")
        os.close(r_fd)
        r_fd = -1

        session = CompositorSession(proc=proc, sock_path=os.path.join(tmp, sock_name), out_path=out_path, err_path=err_path)
        yield session
    finally:
        if r_fd >= 0:
            os.close(r_fd)
        if w_fd >= 0:
            os.close(w_fd)
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5.0)


@contextlib.contextmanager
def open_shm_memfd(name: str, size: int) -> Iterator[tuple[int, mmap.mmap]]:
    fd = os.memfd_create(name, os.MFD_CLOEXEC)
    mem: mmap.mmap | None = None
    try:
        os.ftruncate(fd, size)
        mem = mmap.mmap(fd, size, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)
        yield fd, mem
    finally:
        if mem is not None:
            mem.close()
        os.close(fd)


def run_workload(bin_path: str, size: str, workload: str, n_frames: int, warmup: int, validate: bool) -> dict[str, object]:
    w, h = parse_size(size)
    stride = w * 4 + (4 if workload == "padded" else 0)
    pool_bytes = stride * h
    with tempfile.TemporaryDirectory(prefix="nitpk-bench-") as tmp:
        os.chmod(tmp, 0o700)
        sock_name = f"wayland-bench-{os.getpid()}"
        with open_compositor(bin_path, size, tmp, sock_name, validate) as sess:
            with contextlib.closing(WaylandClient.connect(sess.sock_path)) as client, open_shm_memfd("nitpk-bench", pool_bytes) as (fd, mem):
                comp, shm, wm = client.bind_core()
                surf, _ = client.create_toplevel(comp, wm)
                _, buf = client.create_shm_buffer(shm, fd, pool_bytes, w, h, stride)
                row_a = bytes([20, 40, 80, 7] * w + [0] * (stride - w * 4))
                row_b = bytes([90, 30, 120, 3] * w + [0] * (stride - w * 4))
                pat_a = row_a * h
                pat_b = row_b * h
                patch_w, patch_h = min(96, w), min(48, h)
                patch_row = bytes([200, 180, 40, 9] * patch_w)
                mem[0:pool_bytes] = pat_a
                for i in range(n_frames):
                    is_full = workload in ("full", "padded") or i == 0 or (workload == "mixed" and i % 4 == 0)
                    if is_full:
                        mem[0:pool_bytes] = pat_a if (i % 2 == 0) else pat_b
                        dmg = (0, 0, w, h)
                    else:
                        px = (i * 13) % max(1, w - patch_w)
                        py = (i * 7) % max(1, h - patch_h)
                        for r in range(patch_h):
                            off = (py + r) * stride + px * 4
                            mem[off : off + patch_w * 4] = patch_row
                        dmg = (px, py, patch_w, patch_h)
                    client.commit_and_wait_frame(surf, buf, dmg)
                cpu_ms, pss_mb = read_proc_metrics(sess.proc.pid)
            frames, summary, stats, combined = sess.stop()
        commits = [f for f in frames if f.get("kind") == "commit"]
        verify_invariants(summary, stats, combined, validate, expect_frames=n_frames, parsed_commits=len(commits))
        res = summarize_frames(frames, warmup)
        if int(res["frames"]) != len(commits) - warmup or int(res["observed"]) != int(res["frames"]):
            raise RuntimeError(f"incomplete timing samples: {res}")
        res["cpu_ms"] = round(cpu_ms, 1)
        res["pss_mb"] = round(pss_mb, 1)
        res["workload"] = workload
        res["size"] = size
        return res


def run_contention(bin_path: str, size: str, n_frames: int, warmup: int, validate: bool) -> dict[str, object]:
    w, h = parse_size(size)
    pool_bytes = w * h * 4
    with tempfile.TemporaryDirectory(prefix="nitpk-contend-") as tmp:
        os.chmod(tmp, 0o700)
        sock_name = f"wayland-contend-{os.getpid()}"
        with open_compositor(bin_path, size, tmp, sock_name, validate) as sess:
            peer_sync_ms: list[float] = []
            with (
                contextlib.closing(WaylandClient.connect(sess.sock_path)) as fg,
                contextlib.closing(WaylandClient.connect(sess.sock_path)) as bg,
                contextlib.closing(WaylandClient.connect(sess.sock_path)) as peer,
                open_shm_memfd("nitpk-fg", pool_bytes) as (fg_fd, fg_mem),
                open_shm_memfd("nitpk-bg", pool_bytes) as (bg_fd, bg_mem),
            ):
                fc, fs, fw = fg.bind_core()
                fg_surf, _ = fg.create_toplevel(fc, fw)
                _, fg_buf = fg.create_shm_buffer(fs, fg_fd, pool_bytes, w, h, w * 4)
                fg_mem[0:pool_bytes] = bytes([30, 60, 90, 255] * (w * h))
                # Establish foreground surface selection deterministically before introducing contention.
                fg.commit_and_wait_frame(fg_surf, fg_buf, (0, 0, w, h))
                fg.commit_and_wait_frame(fg_surf, fg_buf, (0, 0, w, h))

                bc, bs, bw = bg.bind_core()
                bg_surf, _ = bg.create_toplevel(bc, bw)
                _, bg_buf = bg.create_shm_buffer(bs, bg_fd, pool_bytes, w, h, w * 4)
                bg_mem[0:pool_bytes] = bytes([10, 20, 30, 255] * (w * h))
                for i in range(n_frames):
                    bg.send(
                        pack_msg(bg_surf, WL_SURFACE_ATTACH, struct.pack("<Iii", bg_buf, 0, 0))
                        + pack_msg(bg_surf, WL_SURFACE_DAMAGE, struct.pack("<iiii", 0, 0, w, h))
                        + pack_msg(bg_surf, WL_SURFACE_COMMIT)
                    )
                    fg.commit_and_wait_frame(fg_surf, fg_buf, (0, 0, w, h))
                    if i >= warmup and i % 4 == 0:
                        peer_sync_ms.append(peer.sync())
                    while bg.pump(0.0):
                        pass
                cpu_ms, pss_mb = read_proc_metrics(sess.proc.pid)
            frames, summary, stats, combined = sess.stop()
        commits = [f for f in frames if f.get("kind") == "commit"]
        if not commits:
            raise RuntimeError("missing foreground commit traces")
        fg_slot, fg_gen = commits[0].get("slot"), commits[0].get("gen")
        fg_frames = [f for f in commits if f.get("slot") == fg_slot and f.get("gen") == fg_gen]
        verify_invariants(summary, stats, combined, validate, expect_frames=n_frames + 2, parsed_commits=len(fg_frames))
        res = summarize_frames(fg_frames, warmup + 2)
        res["cpu_ms"] = round(cpu_ms, 1)
        res["pss_mb"] = round(pss_mb, 1)
        res["peer_sync_p95_ms"] = round(percentile(peer_sync_ms, 95), 3)
        res["workload"] = "contend"
        res["size"] = size
        return res


def run_safety(bin_path: str, size: str, validate: bool) -> dict[str, object]:
    w, h = parse_size(size)
    full_bytes = w * h * 4
    cases = [("subpage_trunc", full_bytes - 1), ("page_sigbus_trunc", full_bytes - 4096), ("zero_trunc", 0)]
    with tempfile.TemporaryDirectory(prefix="nitpk-safety-") as tmp:
        os.chmod(tmp, 0o700)
        sock_name = f"wayland-safety-{os.getpid()}"
        with open_compositor(bin_path, size, tmp, sock_name, validate) as sess:
            passed = 0
            with contextlib.closing(WaylandClient.connect(sess.sock_path)) as healthy:
                healthy.sync()
                for label, trunc_size in cases:
                    with (
                        contextlib.closing(WaylandClient.connect(sess.sock_path)) as bad,
                        open_shm_memfd(f"nitpk-bad-{label}", full_bytes) as (fd, _),
                    ):
                        c, s, wm = bad.bind_core()
                        surf, _ = bad.create_toplevel(c, wm)
                        _, buf = bad.create_shm_buffer(s, fd, full_bytes, w, h, w * 4)
                        bad.sync()
                        # Complete 2 valid commits first so lazy mmap is established before truncation.
                        bad.commit_and_wait_frame(surf, buf, (0, 0, w, h))
                        bad.commit_and_wait_frame(surf, buf, (0, 0, w, h))
                        bad.released_buffers.clear()

                        os.ftruncate(fd, trunc_size)
                        bad.send(
                            pack_msg(surf, WL_SURFACE_ATTACH, struct.pack("<Iii", buf, 0, 0))
                            + pack_msg(surf, WL_SURFACE_DAMAGE, struct.pack("<iiii", 0, 0, w, h))
                            + pack_msg(surf, WL_SURFACE_COMMIT)
                        )
                        deadline = time.monotonic() + 2.0
                        while not bad.errors and time.monotonic() < deadline:
                            try:
                                bad.pump(0.05)
                            except EOFError:
                                break
                        if not bad.errors:
                            raise RuntimeError(f"expected protocol error for {label} (trunc_size={trunc_size})")
                        if bad.errors[0][1] != SHM_ERROR_INVALID_FD:
                            raise RuntimeError(f"expected SHM_ERROR_INVALID_FD for {label}, got {bad.errors[0]}")
                        if buf in bad.released_buffers:
                            raise RuntimeError(f"truncated buffer must not be released for {label}")
                        passed += 1
                    healthy.sync()
            _, summary, stats, combined = sess.stop()
        verify_invariants(summary, stats, combined, validate, expect_frames=len(cases) * 2, parsed_commits=len(cases) * 2)
        return {"workload": "safety", "cases_passed": passed, "cases_total": len(cases)}


def validate_args(size: str, workloads: list[str], rounds: int, n_frames: int, warmup: int, mode: str) -> None:
    parse_size(size)
    if rounds < 1:
        raise ValueError(f"--rounds must be >= 1, got {rounds}")
    if warmup < 0:
        raise ValueError(f"--warmup must be >= 0, got {warmup}")
    if mode != "safety" and n_frames <= warmup:
        raise ValueError(f"--frames ({n_frames}) must be > --warmup ({warmup})")
    if mode == "bench":
        if not workloads:
            raise ValueError("at least one workload is required")
        bad = [wl for wl in workloads if wl not in VALID_WORKLOADS]
        if bad:
            raise ValueError(f"unknown workload(s): {bad}; valid: {VALID_WORKLOADS}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="nitpk Wayland frame-latency benchmark and safety runner")
    parser.add_argument("--preset", choices=sorted(PRESETS.keys()), default="quick")
    parser.add_argument("--bin", default="build/nitpk")
    parser.add_argument("--size", default=None)
    parser.add_argument("--workloads", default=None, help="comma-separated workloads: full,motion,mixed,padded")
    parser.add_argument("--rounds", type=int, default=None)
    parser.add_argument("--frames", type=int, default=None)
    parser.add_argument("--warmup", type=int, default=None)
    parser.add_argument("--validate", action="store_true", help="enable Vulkan + Sync Validation layers")
    parser.add_argument("--json", dest="json_path", default=None, help="write JSON results to file")
    args = parser.parse_args(argv)

    cfg = dict(PRESETS[args.preset])
    size = args.size or str(cfg["size"])
    workloads = [w for w in args.workloads.split(",") if w] if args.workloads is not None else list(cfg["workloads"])
    rounds = args.rounds if args.rounds is not None else int(cfg["rounds"])
    n_frames = args.frames if args.frames is not None else int(cfg["frames"])
    warmup = args.warmup if args.warmup is not None else int(cfg["warmup"])
    mode = str(cfg["mode"])

    validate_args(size, workloads, rounds, n_frames, warmup, mode)

    results: list[dict[str, object]] = []
    if mode == "safety":
        res = run_safety(args.bin, size, args.validate)
        results.append(res)
        print(f"safety: {res['cases_passed']}/{res['cases_total']} mapped truncation cases passed (0 leaks)")
    elif mode == "contend":
        res = run_contention(args.bin, size, n_frames, warmup, args.validate)
        results.append(res)
        print(
            f"contend ({size}): p50={res['p50_ms']:.3f}ms p95={res['p95_ms']:.3f}ms "
            f"max={res['max_ms']:.3f}ms peer_sync_p95={res['peer_sync_p95_ms']:.3f}ms "
            f"cpu={res['cpu_ms']:.1f}ms pss={res['pss_mb']:.1f}MB"
        )
    else:
        print(f"nitpk bench ({args.preset}, size={size}, rounds={rounds}, kernel={platform.release()})")
        print(f"{'workload':<10} {'p50':>7} {'p95':>7} {'p99':>7} {'max':>7} {'cpu95':>7} {'gpu95':>7} {'proc_ms':>8} {'pss_mb':>7}")
        for wl in workloads:
            per_round = [run_workload(args.bin, size, wl, n_frames, warmup, args.validate) for _ in range(rounds)]
            med_p50 = percentile([float(r["p50_ms"]) for r in per_round], 50)
            med_p95 = percentile([float(r["p95_ms"]) for r in per_round], 50)
            med_p99 = percentile([float(r["p99_ms"]) for r in per_round], 50)
            max_v = max(float(r["max_ms"]) for r in per_round)
            med_cpu95 = percentile([float(r["cpu_p95_ms"]) for r in per_round], 50)
            med_gpu95 = percentile([float(r["gpu_p95_ms"]) for r in per_round], 50)
            med_proc = percentile([float(r["cpu_ms"]) for r in per_round], 50)
            med_pss = percentile([float(r["pss_mb"]) for r in per_round], 50)
            agg = {
                "workload": wl,
                "size": size,
                "rounds": rounds,
                "p50_ms": round(med_p50, 3),
                "p95_ms": round(med_p95, 3),
                "p99_ms": round(med_p99, 3),
                "max_ms": round(max_v, 3),
                "cpu_p95_ms": round(med_cpu95, 3),
                "gpu_p95_ms": round(med_gpu95, 3),
                "cpu_ms": round(med_proc, 1),
                "pss_mb": round(med_pss, 1),
                "samples": per_round,
            }
            results.append(agg)
            print(
                f"{wl:<10} {med_p50:7.3f} {med_p95:7.3f} {med_p99:7.3f} {max_v:7.3f} "
                f"{med_cpu95:7.3f} {med_gpu95:7.3f} {med_proc:8.1f} {med_pss:7.1f}"
            )

    if args.json_path:
        Path(args.json_path).write_text(json.dumps({"kernel": platform.release(), "results": results}, indent=2) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
