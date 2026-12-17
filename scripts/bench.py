#!/usr/bin/env python3
"""Standardized Wayland frame-latency benchmark, A/B comparator, and SHM safety runner for nitpk."""

from __future__ import annotations

import argparse
import array
import contextlib
import datetime
import hashlib
import json
import math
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

SCHEMA_VERSION = 2
FIXTURE_VERSION = "v2"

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

SHM_FORMAT_ARGB8888 = 0
SHM_FORMAT_XRGB8888 = 1
SHM_ERROR_INVALID_FD = 2

VALID_WORKLOADS = (
    "shm-full",
    "shm-motion",
    "shm-mixed",
    "shm-mixed-pad4",
    "shm-full-pad4",
    "shm-argb-mixed",
    "shm-argb-full",
)

WORKLOAD_ALIASES = {
    "full": "shm-full",
    "motion": "shm-motion",
    "mixed": "shm-mixed",
    "mixed-pad4": "shm-mixed-pad4",
    "padded": "shm-full-pad4",
    "full-pad4": "shm-full-pad4",
    "argb-mixed": "shm-argb-mixed",
    "argb-full": "shm-argb-full",
}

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
    "quick": {
        "mode": "bench",
        "size": "1280x720",
        "workloads": ["shm-full", "shm-motion", "shm-mixed", "shm-argb-mixed"],
        "rounds": 1,
        "frames": 48,
        "warmup": 16,
        "settle_ms": 200,
    },
    "720p": {
        "mode": "bench",
        "size": "1280x720",
        "workloads": list(VALID_WORKLOADS),
        "rounds": 6,
        "frames": 96,
        "warmup": 32,
        "settle_ms": 400,
    },
    "4k": {
        "mode": "bench",
        "size": "3840x2160",
        "workloads": ["shm-full", "shm-motion", "shm-mixed", "shm-full-pad4"],
        "rounds": 4,
        "frames": 64,
        "warmup": 16,
        "settle_ms": 400,
    },
    "nested": {
        "mode": "nested",
        "size": "1280x720",
        "workloads": ["nested-labwc-motion"],
        "rounds": 4,
        "frames": 96,
        "warmup": 32,
        "settle_ms": 400,
    },
    "contend": {
        "mode": "contend",
        "size": "1280x720",
        "workloads": ["contend"],
        "rounds": 3,
        "frames": 96,
        "warmup": 32,
        "settle_ms": 400,
    },
    "safety": {
        "mode": "safety",
        "size": "1280x720",
        "workloads": [],
        "rounds": 1,
        "frames": 0,
        "warmup": 0,
        "settle_ms": 0,
    },
}


def pack_str(text: str) -> bytes:
    raw = text.encode("utf-8") + b"\x00"
    pad = (4 - (len(raw) % 4)) % 4
    return struct.pack("<I", len(raw)) + raw + (b"\x00" * pad)


def pack_msg(obj_id: int, opcode: int, payload: bytes = b"") -> bytes:
    size = 8 + len(payload)
    return struct.pack("<II", obj_id, (size << 16) | opcode) + payload


def normalize_workload(name: str) -> str:
    return WORKLOAD_ALIASES.get(name, name)


def parse_size(text: str) -> tuple[int, int]:
    parts = text.split("x")
    if len(parts) != 2 or not parts[0].isdigit() or not parts[1].isdigit():
        raise ValueError(f"invalid --size {text!r}; expected WxH")
    w, h = int(parts[0]), int(parts[1])
    if not (1 <= w <= 16384 and 1 <= h <= 16384):
        raise ValueError(f"invalid --size {text!r}; dimensions must be in 1..16384")
    return w, h


def percentile(values: list[float], p: float) -> float:
    """Linear-interpolated percentile (used for round medians and small summaries)."""
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = (len(ordered) - 1) * (p / 100.0)
    lo = int(idx)
    hi = min(lo + 1, len(ordered) - 1)
    frac = idx - lo
    return ordered[lo] + (ordered[hi] - ordered[lo]) * frac


def percentile_nearest(values: list[float], p: float) -> float:
    """Nearest-rank percentile matching NITPK-90 / NITPK-106 pooled frame distributions."""
    if not values:
        return 0.0
    ordered = sorted(values)
    rank = max(0, min(len(ordered) - 1, math.ceil(len(ordered) * (p / 100.0)) - 1))
    return ordered[rank]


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


def extract_frame_metrics(frames: list[dict[str, int | bool | str]], warmup: int) -> dict[str, list[float]]:
    commits = [f for f in frames if f.get("kind") == "commit"]
    warm = commits[warmup:]
    m: dict[str, list[float]] = {
        "cal_ms": [],
        "obs_ms": [],
        "cpu_ms": [],
        "rd_ms": [],
        "fstat_ms": [],
        "oth_ms": [],
        "rec_ms": [],
        "sc_ms": [],
        "drv_ms": [],
        "gpu_ms": [],
        "g2o_ms": [],
    }
    for f in warm:
        arr = int(f.get("arrival_ns", -1))
        sub = int(f.get("submit_ns", -1))
        gpu_start = int(f.get("gpu_start_ns", -1))
        gpu_end = int(f.get("gpu_end_ns", -1))
        gpu_tot = int(f.get("gpu_total_ns", -1))
        obs = int(f.get("observed_ns", -1))
        rd = int(f.get("pread_ns", -1))
        fst = int(f.get("fstat_ns", -1))
        rec = int(f.get("record_ns", -1))
        sc = int(f.get("submit_call_ns", -1))
        if arr >= 0 and sub >= arr:
            m["cpu_ms"].append((sub - arr) / 1e6)
            if rd >= 0 and rec >= 0 and sc >= 0:
                oth = (sub - arr) - rd - max(0, fst) - rec - sc
                m["oth_ms"].append(max(0, oth) / 1e6)
        if rd >= 0:
            m["rd_ms"].append(rd / 1e6)
        if fst >= 0:
            m["fstat_ms"].append(fst / 1e6)
        if rec >= 0:
            m["rec_ms"].append(rec / 1e6)
        if sc >= 0:
            m["sc_ms"].append(sc / 1e6)
        if sub >= 0 and sc >= 0 and gpu_start >= 0:
            sub0 = sub - sc
            if gpu_start >= sub0:
                m["drv_ms"].append((gpu_start - sub0) / 1e6)
        if gpu_tot >= 0:
            m["gpu_ms"].append(gpu_tot / 1e6)
        if arr >= 0 and obs >= arr:
            m["obs_ms"].append((obs - arr) / 1e6)
        if arr >= 0 and gpu_end >= arr and gpu_start >= 0 and gpu_end >= gpu_start:
            m["cal_ms"].append((gpu_end - arr) / 1e6)
            if obs >= gpu_end:
                m["g2o_ms"].append((obs - gpu_end) / 1e6)
    return m


def summarize_frames(frames: list[dict[str, int | bool | str]], warmup: int) -> dict[str, float | int]:
    commits = [f for f in frames if f.get("kind") == "commit"]
    warm = commits[warmup:]
    m = extract_frame_metrics(frames, warmup)
    cal = m["cal_ms"]
    obs = m["obs_ms"]
    # Keep calibrated GPU completion and host-observed fence completion strictly separate.
    primary = cal if len(cal) == len(warm) and len(warm) > 0 else obs
    return {
        "frames": len(warm),
        "calibrated": len(cal),
        "observed": len(obs),
        "valid_cpu": len(m["cpu_ms"]),
        "valid_gpu": len(m["gpu_ms"]),
        "p50_ms": round(percentile(primary, 50), 3),
        "p95_ms": round(percentile(primary, 95), 3),
        "p99_ms": round(percentile(primary, 99), 3),
        "p95_nearest_ms": round(percentile_nearest(primary, 95), 3),
        "max_ms": round(max(primary) if primary else 0.0, 3),
        "obs_p95_ms": round(percentile_nearest(obs, 95), 3),
        "cpu_p95_ms": round(percentile_nearest(m["cpu_ms"], 95), 3),
        "rd_p95_ms": round(percentile_nearest(m["rd_ms"], 95), 3),
        "fstat_p95_ms": round(percentile_nearest(m["fstat_ms"], 95), 3),
        "oth_p95_ms": round(percentile_nearest(m["oth_ms"], 95), 3),
        "rec_p95_ms": round(percentile_nearest(m["rec_ms"], 95), 3),
        "sc_p95_ms": round(percentile_nearest(m["sc_ms"], 95), 3),
        "drv_p95_ms": round(percentile_nearest(m["drv_ms"], 95), 3),
        "gpu_p95_ms": round(percentile_nearest(m["gpu_ms"], 95), 3),
        "g2o_p95_ms": round(percentile_nearest(m["g2o_ms"], 95), 3),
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
    sched_ns = 0
    try:
        for tid in os.listdir(f"/proc/{pid}/task"):
            try:
                sched_ns += int(Path(f"/proc/{pid}/task/{tid}/schedstat").read_text().split()[0])
            except OSError:
                pass
    except OSError:
        pass
    if sched_ns > 0:
        cpu_ms = sched_ns / 1e6
    else:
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


def _run_cmd_line(cmd: list[str]) -> str:
    try:
        out = subprocess.check_output(cmd, stderr=subprocess.STDOUT, timeout=3, text=True)
        return out.strip().splitlines()[0] if out.strip() else ""
    except (OSError, subprocess.SubprocessError):
        return ""


def _read_first_line(path: str) -> str:
    try:
        return Path(path).read_text().strip().splitlines()[0]
    except (OSError, IndexError):
        return ""


def collect_env_info(bin_path: str | None = None) -> dict[str, object]:
    cpu_model = ""
    try:
        for line in Path("/proc/cpuinfo").read_text().splitlines():
            if line.startswith("model name"):
                cpu_model = line.split(":", 1)[1].strip()
                break
    except OSError:
        pass

    gpu = ""
    vk_driver = ""
    try:
        vi = subprocess.check_output(["vulkaninfo", "--summary"], stderr=subprocess.DEVNULL, timeout=5, text=True)
        for line in vi.splitlines():
            s = line.strip()
            if s.startswith("deviceName") and not gpu:
                gpu = s.split("=", 1)[1].strip()
            elif s.startswith("driverInfo") and not vk_driver:
                vk_driver = s.split("=", 1)[1].strip()
    except (OSError, subprocess.SubprocessError):
        pass

    git_sha = _run_cmd_line(["git", "rev-parse", "HEAD"])
    git_dirty = bool(_run_cmd_line(["git", "status", "--porcelain"]))
    bin_sha = ""
    if bin_path and Path(bin_path).is_file():
        bin_sha = hashlib.sha256(Path(bin_path).read_bytes()).hexdigest()[:16]

    cc_name = os.environ.get("GOOSE_CC", "clang")
    return {
        "schema_version": SCHEMA_VERSION,
        "fixture_version": FIXTURE_VERSION,
        "timestamp_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "git_sha": git_sha,
        "git_dirty": git_dirty,
        "bin_sha256": bin_sha,
        "kernel": platform.release(),
        "cpu_model": cpu_model,
        "governor": _read_first_line("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"),
        "epp": _read_first_line("/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference"),
        "gpu": gpu,
        "vulkan_driver": vk_driver,
        "goose_version": _run_cmd_line(["goose", "--version"]),
        "cc": _run_cmd_line([cc_name, "--version"]),
        "labwc_version": _run_cmd_line(["labwc", "--version"]),
    }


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
            msgs += pack_msg(
                reg, WL_REGISTRY_BIND, struct.pack("<I", name) + pack_str(iface) + struct.pack("<II", min(ver, 1), target)
            )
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

    def create_shm_buffers(
        self,
        shm_id: int,
        fd: int,
        pool_bytes: int,
        w: int,
        h: int,
        stride: int,
        count: int = 1,
        fmt: int = SHM_FORMAT_XRGB8888,
    ) -> tuple[int, list[int]]:
        pool = self.alloc_id()
        self.send(pack_msg(shm_id, WL_SHM_CREATE_POOL, struct.pack("<Ii", pool, pool_bytes)), fds=[fd])
        bufs: list[int] = []
        buf_bytes = stride * h
        for i in range(count):
            buf = self.alloc_id()
            self._buffer_ids.add(buf)
            self.send(
                pack_msg(pool, WL_SHM_POOL_CREATE_BUFFER, struct.pack("<IiiiiI", buf, i * buf_bytes, w, h, stride, fmt))
            )
            bufs.append(buf)
        return pool, bufs

    def create_shm_buffer(self, shm_id: int, fd: int, pool_bytes: int, w: int, h: int, stride: int) -> tuple[int, int]:
        pool, bufs = self.create_shm_buffers(shm_id, fd, pool_bytes, w, h, stride, count=1, fmt=SHM_FORMAT_XRGB8888)
        return pool, bufs[0]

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
def open_compositor(
    bin_path: str,
    size: str,
    tmp: str,
    sock_name: str,
    validate: bool,
    nested_parent: str | None = None,
    env_override: dict[str, str] | None = None,
) -> Iterator[CompositorSession]:
    out_path = Path(tmp) / "nitpk.stdout"
    err_path = Path(tmp) / "nitpk.stderr"
    r_fd, w_fd = os.pipe()
    proc: subprocess.Popen[bytes] | None = None
    try:
        os.set_inheritable(w_fd, True)
        env = dict(env_override) if env_override is not None else os.environ.copy()
        env["XDG_RUNTIME_DIR"] = tmp
        if validate:
            env["VK_INSTANCE_LAYERS"] = "VK_LAYER_KHRONOS_validation"
            env["VK_KHRONOS_VALIDATION_VALIDATE_SYNC"] = "true"
            env["VK_KHRONOS_VALIDATION_REPORT_FLAGS"] = "error,warn"
        if nested_parent:
            cmd = [
                bin_path, "--socket", sock_name, "--nested", nested_parent,
                "--ready-fd", str(w_fd), "--trace-frames", "--log-stats",
            ]
        else:
            cmd = [
                bin_path, "--socket", sock_name, "--offscreen", size,
                "--ready-fd", str(w_fd), "--trace-frames", "--log-stats",
            ]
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


def _set_labwc_mode(sock_path: str, width: int, height: int, refresh_mhz: int = 60000) -> None:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(5.0)
    sock.connect(sock_path)
    next_id = [2]

    def alloc() -> int:
        oid = next_id[0]
        next_id[0] += 1
        return oid

    reg = alloc()
    sync_id = alloc()
    sock.sendall(pack_msg(1, 1, struct.pack("<I", reg)) + pack_msg(1, 0, struct.pack("<I", sync_id)))
    rx = bytearray()
    globals_map: dict[str, tuple[int, int]] = {}
    sync_done: set[int] = set()
    mgr_id: int | None = None
    heads: list[int] = []
    done_serial: list[int | None] = [None]
    cfg_id: int | None = None
    cfg_result: list[str | None] = [None]

    def pump() -> None:
        chunk = sock.recv(65536)
        if not chunk:
            raise EOFError("labwc closed socket during output configuration")
        rx.extend(chunk)
        while len(rx) >= 8:
            oid, hdr = struct.unpack_from("<II", rx, 0)
            size, op = hdr >> 16, hdr & 0xFFFF
            if size < 8 or len(rx) < size:
                break
            payload = bytes(rx[8:size])
            del rx[:size]
            if oid == 1 and op == 0:
                eo, ec, sl = struct.unpack_from("<III", payload, 0)
                raise RuntimeError(f"wl_display.error obj={eo} code={ec} msg={payload[12 : 12 + sl - 1]!r}")
            if oid == reg and op == 0:
                name, sl = struct.unpack_from("<II", payload, 0)
                iface = payload[8 : 8 + sl - 1].decode("utf-8", errors="replace")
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
        name, ver = globals_map["zwlr_output_manager_v1"]
        mgr_id = alloc()
        sock.sendall(
            pack_msg(
                reg, 0,
                struct.pack("<I", name) + pack_str("zwlr_output_manager_v1") + struct.pack("<II", min(ver, 4), mgr_id),
            )
        )
        while done_serial[0] is None:
            pump()
        assert heads, "labwc reported no output heads"
        cfg_id = alloc()
        cfg_head = alloc()
        sock.sendall(
            pack_msg(mgr_id, 0, struct.pack("<II", cfg_id, done_serial[0]))
            + pack_msg(cfg_id, 0, struct.pack("<II", cfg_head, heads[0]))
            + pack_msg(cfg_head, 1, struct.pack("<iii", width, height, refresh_mhz))
            + pack_msg(cfg_id, 2)
        )
        while cfg_result[0] is None:
            pump()
        if cfg_result[0] != "succeeded":
            raise RuntimeError(f"labwc mode {width}x{height}@{refresh_mhz}mHz failed: {cfg_result[0]}")
    finally:
        sock.close()


@contextlib.contextmanager
def open_headless_labwc(root: Path, width: int, height: int, hz: int = 60) -> Iterator[tuple[dict[str, str], str]]:
    work = root / "labwc"
    work.mkdir()
    cfg = work / "cfg"
    cfg.mkdir()
    (cfg / "autostart").touch()
    (cfg / "shutdown").touch()
    (cfg / "rc.xml").write_text(
        '<labwc_config><windowRules><windowRule identifier="*">'
        '<action name="ToggleFullscreen"/></windowRule></windowRules></labwc_config>\n'
    )
    env = os.environ.copy()
    for key in (
        "WAYLAND_SOCKET", "WAYLAND_DISPLAY", "DISPLAY", "DBUS_SESSION_BUS_ADDRESS",
        "HYPRLAND_INSTANCE_SIGNATURE", "NOTIFY_SOCKET", "INVOCATION_ID",
    ):
        env.pop(key, None)
    for kind in ("runtime", "config", "cache", "data", "state"):
        p = work / kind
        p.mkdir(mode=0o700)
        env["XDG_RUNTIME_DIR" if kind == "runtime" else f"XDG_{kind.upper()}_HOME"] = str(p)
    env.update(
        XDG_CURRENT_DESKTOP="labwc",
        LIBSEAT_BACKEND="seatd",
        SEATD_SOCK=str(work / "no-seat"),
        DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={work}/no-system-bus",
        WLR_BACKENDS="headless",
        WLR_HEADLESS_OUTPUTS="1",
        WLR_RENDERER="vulkan",
    )
    runtime = Path(env["XDG_RUNTIME_DIR"])
    log_path = work / "labwc.log"
    with log_path.open("w") as log_f:
        proc = subprocess.Popen(
            ["dbus-run-session", "--", "labwc", "-C", str(cfg)],
            env=env, stdout=log_f, stderr=log_f, start_new_session=True,
        )
        try:
            deadline = time.monotonic() + 15.0
            display: Path | None = None
            while proc.poll() is None and time.monotonic() < deadline:
                display = next((p for p in runtime.glob("wayland-*") if p.is_socket()), None)
                if display is not None:
                    break
                time.sleep(0.05)
            if display is None:
                raise RuntimeError(f"labwc did not create socket:\n{log_path.read_text(errors='replace')[-2000:]}")
            _set_labwc_mode(str(display), width, height, hz * 1000)
            env["WAYLAND_DISPLAY"] = display.name
            yield env, display.name
        finally:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
            except ProcessLookupError:
                proc.wait()


def _drive_shm_client(
    sock_path: str, w: int, h: int, workload: str, n_frames: int, settle_ms: int
) -> None:
    if settle_ms > 0:
        time.sleep(settle_ms / 1000.0)
    pad = 4 if workload in ("shm-mixed-pad4", "shm-full-pad4") else 0
    fmt = SHM_FORMAT_ARGB8888 if workload in ("shm-argb-mixed", "shm-argb-full") else SHM_FORMAT_XRGB8888
    stride = w * 4 + pad
    buf_bytes = stride * h
    pool_bytes = buf_bytes * 2

    with contextlib.closing(WaylandClient.connect(sock_path)) as client, open_shm_memfd("nitpk-bench", pool_bytes) as (fd, mem):
        comp, shm, wm = client.bind_core()
        surf, _ = client.create_toplevel(comp, wm)
        _, bufs = client.create_shm_buffers(shm, fd, pool_bytes, w, h, stride, count=2, fmt=fmt)

        alpha = 180 if fmt == SHM_FORMAT_ARGB8888 else 7
        row_a = bytes([20, 40, 80, alpha] * w + [0] * pad)
        row_b = bytes([90, 30, 120, alpha] * w + [0] * pad)
        pat_a = row_a * h
        pat_b = row_b * h
        sq_side = min(64, w, h)
        sq_step = 8
        patch_w = min(sq_side + sq_step, w)
        patch_h = sq_side
        patch_row = bytes([200, 180, 40, alpha] * patch_w)
        mem[0:buf_bytes] = pat_a
        mem[buf_bytes:pool_bytes] = pat_a

        for i in range(n_frames):
            slot = i & 1
            base = slot * buf_bytes
            is_full = (
                workload in ("shm-full", "shm-full-pad4", "shm-argb-full")
                or i == 0
                or (workload in ("shm-mixed", "shm-mixed-pad4", "shm-argb-mixed") and i % 8 == 0)
            )
            if is_full:
                mem[base : base + buf_bytes] = pat_a if (i % 2 == 0) else pat_b
                dmg = (0, 0, w, h)
            else:
                max_x = max(1, w - patch_w)
                px = (i * sq_step) % max_x
                py = max(0, (h - patch_h) // 2)
                for r in range(patch_h):
                    off = base + (py + r) * stride + px * 4
                    mem[off : off + patch_w * 4] = patch_row
                dmg = (px, py, patch_w, patch_h)
            client.commit_and_wait_frame(surf, bufs[slot], dmg)


def run_workload(
    bin_path: str,
    size: str,
    workload: str,
    n_frames: int,
    warmup: int,
    validate: bool,
    settle_ms: int = 400,
) -> tuple[dict[str, object], dict[str, list[float]]]:
    wl = normalize_workload(workload)
    w, h = parse_size(size)
    with tempfile.TemporaryDirectory(prefix="nitpk-bench-") as tmp:
        os.chmod(tmp, 0o700)
        sock_name = f"wayland-bench-{os.getpid()}"
        with open_compositor(bin_path, size, tmp, sock_name, validate) as sess:
            if settle_ms > 0:
                time.sleep(settle_ms / 1000.0)
            cpu0, _ = read_proc_metrics(sess.proc.pid)
            _drive_shm_client(sess.sock_path, w, h, wl, n_frames, 0)
            cpu1, pss_mb = read_proc_metrics(sess.proc.pid)
            cpu_ms = max(0.0, cpu1 - cpu0)
            frames, summary, stats, combined = sess.stop()
        commits = [f for f in frames if f.get("kind") == "commit"]
        verify_invariants(summary, stats, combined, validate, expect_frames=n_frames, parsed_commits=len(commits))
        res = summarize_frames(frames, warmup)
        if int(res["frames"]) != len(commits) - warmup or int(res["observed"]) != int(res["frames"]):
            raise RuntimeError(f"incomplete timing samples: {res}")
        res["cpu_ms"] = round(cpu_ms, 1)
        res["pss_mb"] = round(pss_mb, 1)
        res["workload"] = wl
        res["size"] = size
        return res, extract_frame_metrics(frames, warmup)


def run_nested_labwc(
    bin_path: str,
    size: str,
    n_frames: int,
    warmup: int,
    validate: bool,
    settle_ms: int = 400,
) -> tuple[dict[str, object], dict[str, list[float]]]:
    w, h = parse_size(size)
    with tempfile.TemporaryDirectory(prefix="nitpk-nested-bench-", dir="/tmp") as tmp:
        root = Path(tmp)
        with open_headless_labwc(root, w, h, hz=60) as (parent_env, parent_display):
            sock_name = "wayland-nitpk"
            with open_compositor(
                bin_path, size, parent_env["XDG_RUNTIME_DIR"], sock_name, validate,
                nested_parent=parent_display, env_override=parent_env,
            ) as sess:
                if settle_ms > 0:
                    time.sleep(settle_ms / 1000.0)
                cpu0, _ = read_proc_metrics(sess.proc.pid)
                _drive_shm_client(sess.sock_path, w, h, "shm-motion", n_frames, 0)
                cpu1, pss_mb = read_proc_metrics(sess.proc.pid)
                cpu_ms = max(0.0, cpu1 - cpu0)
                frames, summary, stats, combined = sess.stop()
        commits = [f for f in frames if f.get("kind") == "commit"]
        verify_invariants(summary, stats, combined, validate, expect_frames=n_frames, parsed_commits=len(commits))
        res = summarize_frames(frames, warmup)
        res["cpu_ms"] = round(cpu_ms, 1)
        res["pss_mb"] = round(pss_mb, 1)
        res["workload"] = "nested-labwc-motion"
        res["size"] = size
        return res, extract_frame_metrics(frames, warmup)


def run_contention(
    bin_path: str, size: str, n_frames: int, warmup: int, validate: bool, settle_ms: int = 400
) -> tuple[dict[str, object], dict[str, list[float]]]:
    w, h = parse_size(size)
    pool_bytes = w * h * 4
    with tempfile.TemporaryDirectory(prefix="nitpk-contend-") as tmp:
        os.chmod(tmp, 0o700)
        sock_name = f"wayland-contend-{os.getpid()}"
        with open_compositor(bin_path, size, tmp, sock_name, validate) as sess:
            if settle_ms > 0:
                time.sleep(settle_ms / 1000.0)
            cpu0, _ = read_proc_metrics(sess.proc.pid)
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
                cpu1, pss_mb = read_proc_metrics(sess.proc.pid)
                cpu_ms = max(0.0, cpu1 - cpu0)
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
        res["peer_sync_p95_ms"] = round(percentile_nearest(peer_sync_ms, 95), 3)
        res["workload"] = "contend"
        res["size"] = size
        return res, extract_frame_metrics(fg_frames, warmup + 2)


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


def aggregate_rounds(
    workload: str,
    size: str,
    per_round: list[dict[str, object]],
    pooled_raw: list[dict[str, list[float]]],
) -> dict[str, object]:
    merged: dict[str, list[float]] = {k: [] for k in ("cal_ms", "obs_ms", "cpu_ms", "rd_ms", "fstat_ms", "oth_ms", "rec_ms", "sc_ms", "drv_ms", "gpu_ms", "g2o_ms")}
    for r in pooled_raw:
        for k in merged:
            merged[k].extend(r.get(k, []))

    primary = merged["cal_ms"] if merged["cal_ms"] else merged["obs_ms"]
    rounds = len(per_round)
    pass_1ms = sum(1 for r in per_round if float(r.get("p95_nearest_ms", r["p95_ms"])) < 1.0)
    agg: dict[str, object] = {
        "workload": workload,
        "size": size,
        "rounds": rounds,
        "warm_frames": len(primary),
        "pass_1ms": f"{pass_1ms}/{rounds}",
        "pass_rounds": pass_1ms,
        "p50_ms": round(percentile_nearest(primary, 50), 3),
        "p95_ms": round(percentile_nearest(primary, 95), 3),
        "med_round_p95_ms": round(percentile([float(r["p95_ms"]) for r in per_round], 50), 3),
        "p99_ms": round(percentile_nearest(primary, 99), 3),
        "max_ms": round(max(primary) if primary else 0.0, 3),
        "over_1ms": sum(1 for x in primary if x > 1.0),
        "rd_p95_ms": round(percentile_nearest(merged["rd_ms"], 95), 3),
        "oth_p95_ms": round(percentile_nearest(merged["oth_ms"], 95), 3),
        "rec_p95_ms": round(percentile_nearest(merged["rec_ms"], 95), 3),
        "sc_p95_ms": round(percentile_nearest(merged["sc_ms"], 95), 3),
        "drv_p95_ms": round(percentile_nearest(merged["drv_ms"], 95), 3),
        "gpu_p95_ms": round(percentile_nearest(merged["gpu_ms"], 95), 3),
        "g2o_p95_ms": round(percentile_nearest(merged["g2o_ms"], 95), 3),
        "obs_p95_ms": round(percentile_nearest(merged["obs_ms"], 95), 3),
        "cpu_p95_ms": round(percentile_nearest(merged["cpu_ms"], 95), 3),
        "cpu_ms": round(percentile([float(r["cpu_ms"]) for r in per_round], 50), 1),
        "pss_mb": round(percentile([float(r["pss_mb"]) for r in per_round], 50), 1),
        "samples": per_round,
    }
    if all("peer_sync_p95_ms" in r for r in per_round):
        agg["peer_sync_p95_ms"] = round(percentile([float(r["peer_sync_p95_ms"]) for r in per_round], 50), 3)
    return agg


def evaluate_comparison(
    base: dict[str, object],
    cand: dict[str, object],
    rel_tol: float = 0.05,
    abs_tol_ms: float | None = None,
) -> dict[str, object]:
    b_p95 = float(base["p95_ms"])
    c_p95 = float(cand["p95_ms"])
    delta_ms = round(c_p95 - b_p95, 3)
    delta_pct = round(((c_p95 - b_p95) / b_p95 * 100.0) if b_p95 > 0 else 0.0, 1)
    size = str(cand.get("size", "1280x720"))
    tol_ms = abs_tol_ms if abs_tol_ms is not None else (0.150 if size == "3840x2160" else 0.025)

    regressed = (c_p95 - b_p95) > max(tol_ms, b_p95 * rel_tol)
    improved = (b_p95 - c_p95) > max(tol_ms, b_p95 * rel_tol)
    if size == "1280x720" and "pass_rounds" in base and "pass_rounds" in cand:
        if int(cand["pass_rounds"]) < int(base["pass_rounds"]):
            regressed = True

    status = "REGRESSED" if regressed else ("IMPROVED" if improved else "EQUIV")
    b_obs = float(base.get("obs_p95_ms", 0.0))
    c_obs = float(cand.get("obs_p95_ms", 0.0))
    b_cpu = float(base.get("cpu_ms", 0.0))
    c_cpu = float(cand.get("cpu_ms", 0.0))
    return {
        "workload": cand["workload"],
        "size": size,
        "base_p95_ms": b_p95,
        "new_p95_ms": c_p95,
        "delta_p95_ms": delta_ms,
        "delta_p95_pct": delta_pct,
        "base_pass": base.get("pass_1ms", "-"),
        "new_pass": cand.get("pass_1ms", "-"),
        "delta_obs_ms": round(c_obs - b_obs, 3),
        "delta_cpu_pct": round(((c_cpu - b_cpu) / b_cpu * 100.0) if b_cpu > 0 else 0.0, 1),
        "status": status,
        "base": base,
        "new": cand,
    }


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
        normalized = [normalize_workload(wl) for wl in workloads]
        bad = [wl for wl in normalized if wl not in VALID_WORKLOADS]
        if bad:
            raise ValueError(f"unknown workload(s): {bad}; valid: {VALID_WORKLOADS}")


def _run_mode_round(
    mode: str, bin_path: str, size: str, wl: str, n_frames: int, warmup: int, validate: bool, settle_ms: int
) -> tuple[dict[str, object], dict[str, list[float]]]:
    if mode == "nested":
        return run_nested_labwc(bin_path, size, n_frames, warmup, validate, settle_ms)
    if mode == "contend":
        return run_contention(bin_path, size, n_frames, warmup, validate, settle_ms)
    return run_workload(bin_path, size, wl, n_frames, warmup, validate, settle_ms)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="nitpk standardized Wayland benchmark, A/B comparator, and safety runner")
    parser.add_argument("--preset", choices=sorted(PRESETS.keys()), default="quick")
    parser.add_argument("--bin", default="build/nitpk")
    parser.add_argument("--compare", nargs=2, metavar=("BASE_BIN", "NEW_BIN"), default=None,
                        help="run rotated alternating A/B comparison between two nitpk binaries")
    parser.add_argument("--compare-json", dest="compare_json", default=None,
                        help="compare single-binary results against a saved v2 baseline JSON")
    parser.add_argument("--fail-on-regression", action="store_true",
                        help="exit 2 when --compare or --compare-json detects a regression")
    parser.add_argument("--size", default=None)
    parser.add_argument("--workloads", default=None, help="comma-separated workloads (canonical shm-* or short aliases)")
    parser.add_argument("--rounds", type=int, default=None)
    parser.add_argument("--frames", type=int, default=None)
    parser.add_argument("--warmup", type=int, default=None)
    parser.add_argument("--settle-ms", type=int, default=None)
    parser.add_argument("--validate", action="store_true", help="enable Vulkan + Sync Validation layers")
    parser.add_argument("--json", dest="json_path", default=None, help="write JSON results to file")
    args = parser.parse_args(argv)

    cfg = dict(PRESETS[args.preset])
    size = args.size or str(cfg["size"])
    raw_wls = [w for w in args.workloads.split(",") if w] if args.workloads is not None else list(cfg["workloads"])
    workloads = [normalize_workload(w) for w in raw_wls]
    rounds = args.rounds if args.rounds is not None else int(cfg["rounds"])
    n_frames = args.frames if args.frames is not None else int(cfg["frames"])
    warmup = args.warmup if args.warmup is not None else int(cfg["warmup"])
    settle_ms = args.settle_ms if args.settle_ms is not None else int(cfg["settle_ms"])
    mode = str(cfg["mode"])

    validate_args(size, workloads, rounds, n_frames, warmup, mode)

    if args.compare:
        if mode == "safety":
            raise ValueError("--compare cannot be used with --preset safety")
        base_bin, new_bin = args.compare
        env_info = collect_env_info(new_bin)
        env_info["base_bin"] = base_bin
        env_info["new_bin"] = new_bin
        print(
            f"nitpk bench compare ({args.preset}, fixture={FIXTURE_VERSION}, size={size}, "
            f"rounds={rounds}, kernel={env_info['kernel']})",
            flush=True,
        )
        print(
            f"{'workload':<20} {'base_p95':>8} {'new_p95':>8} {'delta':>8} {'delta%':>7} "
            f"{'pass':>9} {'d_obs':>7} {'d_cpu%':>7} {'status':<10}",
            flush=True,
        )
        comparisons: list[dict[str, object]] = []
        any_reg = False
        for wl in workloads:
            base_r, base_m = [], []
            new_r, new_m = [], []
            for r in range(rounds):
                order = [("base", base_bin), ("new", new_bin)] if (r % 2 == 0) else [("new", new_bin), ("base", base_bin)]
                for tag, bpath in order:
                    res, raw = _run_mode_round(mode, bpath, size, wl, n_frames, warmup, args.validate, settle_ms)
                    if tag == "base":
                        base_r.append(res)
                        base_m.append(raw)
                    else:
                        new_r.append(res)
                        new_m.append(raw)
            base_agg = aggregate_rounds(wl, size, base_r, base_m)
            new_agg = aggregate_rounds(wl, size, new_r, new_m)
            cmp = evaluate_comparison(base_agg, new_agg)
            comparisons.append(cmp)
            if cmp["status"] == "REGRESSED":
                any_reg = True
            pass_str = f"{cmp['base_pass']}->{cmp['new_pass']}"
            print(
                f"{wl:<20} {cmp['base_p95_ms']:8.3f} {cmp['new_p95_ms']:8.3f} {cmp['delta_p95_ms']:+8.3f} "
                f"{cmp['delta_p95_pct']:+6.1f}% {pass_str:>9} {cmp['delta_obs_ms']:+7.3f} "
                f"{cmp['delta_cpu_pct']:+6.1f}% {cmp['status']:<10}",
                flush=True,
            )
        if args.json_path:
            payload = {"env": env_info, "preset": args.preset, "comparisons": comparisons}
            Path(args.json_path).write_text(json.dumps(payload, indent=2) + "\n")
        return 2 if (args.fail_on_regression and any_reg) else 0

    env_info = collect_env_info(args.bin)
    results: list[dict[str, object]] = []
    if mode == "safety":
        res = run_safety(args.bin, size, args.validate)
        results.append(res)
        print(f"safety: {res['cases_passed']}/{res['cases_total']} mapped truncation cases passed (0 leaks)")
    else:
        print(
            f"nitpk bench ({args.preset}, fixture={FIXTURE_VERSION}, size={size}, "
            f"rounds={rounds}, kernel={env_info['kernel']})",
            flush=True,
        )
        print(
            f"{'workload':<20} {'pass':>5} {'p50':>6} {'p95':>6} {'mp95':>6} {'p99':>6} {'max':>6} "
            f"{'rd95':>6} {'oth95':>6} {'rec95':>6} {'drv95':>6} {'gpu95':>6} {'obs95':>6} {'cpu':>6} {'pss':>5}",
            flush=True,
        )
        for wl in workloads:
            per_round, raw_list = [], []
            for _ in range(rounds):
                res, raw = _run_mode_round(mode, args.bin, size, wl, n_frames, warmup, args.validate, settle_ms)
                per_round.append(res)
                raw_list.append(raw)
            agg = aggregate_rounds(wl, size, per_round, raw_list)
            results.append(agg)
            print(
                f"{wl:<20} {str(agg['pass_1ms']):>5} {float(agg['p50_ms']):6.3f} {float(agg['p95_ms']):6.3f} "
                f"{float(agg['med_round_p95_ms']):6.3f} {float(agg['p99_ms']):6.3f} {float(agg['max_ms']):6.3f} "
                f"{float(agg['rd_p95_ms']):6.3f} {float(agg['oth_p95_ms']):6.3f} {float(agg['rec_p95_ms']):6.3f} "
                f"{float(agg['drv_p95_ms']):6.3f} {float(agg['gpu_p95_ms']):6.3f} {float(agg['obs_p95_ms']):6.3f} "
                f"{float(agg['cpu_ms']):6.1f} {float(agg['pss_mb']):5.1f}",
                flush=True,
            )

    comparisons_out: list[dict[str, object]] = []
    any_reg = False
    if args.compare_json and mode != "safety":
        base_doc = json.loads(Path(args.compare_json).read_text())
        base_map = {str(r["workload"]): r for r in base_doc.get("results", [])}
        print("\nDelta vs baseline JSON:", flush=True)
        for agg in results:
            wl = str(agg["workload"])
            if wl not in base_map:
                continue
            cmp = evaluate_comparison(base_map[wl], agg)
            comparisons_out.append(cmp)
            if cmp["status"] == "REGRESSED":
                any_reg = True
            print(
                f"  {wl:<20} {cmp['base_p95_ms']:.3f} -> {cmp['new_p95_ms']:.3f} ms "
                f"({cmp['delta_p95_ms']:+.3f} ms, {cmp['delta_p95_pct']:+.1f}%) [{cmp['status']}]",
                flush=True,
            )

    if args.json_path:
        payload: dict[str, object] = {"env": env_info, "preset": args.preset, "kernel": env_info["kernel"], "results": results}
        if comparisons_out:
            payload["comparisons"] = comparisons_out
        Path(args.json_path).write_text(json.dumps(payload, indent=2) + "\n")
    return 2 if (args.fail_on_regression and any_reg) else 0


if __name__ == "__main__":
    sys.exit(main())
