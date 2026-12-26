"""Exercise the control protocol from independent Unix and Wayland clients."""

import contextlib
import json
import math
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import bench


def connect(stack, path):
    peer = stack.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET))
    peer.settimeout(4)
    peer.connect(path)
    return peer


def send(peer, command, number=1, **fields):
    packet = json.dumps(dict(command=command, request_id=number, **fields)).encode()
    assert peer.send(packet) == len(packet)


def receive(peer):
    packet = peer.recv(65537)
    assert 0 < len(packet) <= 65536, len(packet)
    return json.loads(packet)


def request(peer, command, number=1, **fields):
    send(peer, command, number, **fields)
    reply = receive(peer)
    assert reply["request_id"] == number, reply
    return reply


def window(stack, path):
    client = stack.enter_context(contextlib.closing(bench.WaylandClient.connect(path)))
    comp, shm, wm = client.bind_core()
    surface, _ = client.create_toplevel(comp, wm)
    fd, _ = stack.enter_context(bench.open_shm_memfd("control", 64 * 64 * 4))
    _, buf = client.create_shm_buffer(shm, fd, 64 * 64 * 4, 64, 64, 256)

    def commit():
        client.commit_and_wait_frame(surface, buf, (0, 0, 64, 64))

    commit()
    return client, commit


def target(snapshot, index):
    win = snapshot["windows"][index]
    return {
        "instance_id": snapshot["instance_id"],
        "slot": win["slot"],
        "gen": win["gen"],
    }


def check_cli(binary, path, peer):
    env = dict(os.environ, NITPK_SOCKET=path)
    schema = subprocess.check_output([binary, "msg", "schema"], env=env, timeout=3)
    assert "focus" in json.loads(schema)["properties"]["command"]["enum"]
    result = subprocess.check_output(
        [binary, "msg", "--json", "list"], env=env, timeout=3
    )
    assert json.loads(result) == request(peer, "list")
    for body, expected in [(b"{", "bad_request"), (b"x" * 4097, "request_too_large")]:
        peer.send(body)
        assert receive(peer)["error"] == expected


def check_stream(stack, path, peer, snapshot):
    stream = connect(stack, path)
    # Both orders are valid. An earlier snapshot must be followed by the racing change.
    send(stream, "subscribe")
    reply = request(peer, "focus", **target(snapshot, 1))
    first = receive(stream)
    assert first["ok"] and reply["ok"]
    if first["event_seq"] < reply["event_seq"]:
        updated = receive(stream)
        assert updated["event_seq"] == first["event_seq"] + 1 == reply["event_seq"]
        assert updated["focus"] == reply["focus"]
    else:
        assert (
            first["event_seq"] == reply["event_seq"]
            and first["focus"] == reply["focus"]
        )

    for field, value, error in [
        ("gen", 4294967295, "stale_window"),
        ("instance_id", snapshot["instance_id"] + 1, "wrong_instance"),
    ]:
        invalid = target(snapshot, 1)
        invalid[field] = value
        rejected = request(peer, "focus", 2, **invalid)
        event = receive(stream)
        assert rejected["error"] == event["error"] == error
        assert rejected["desktop_revision"] == reply["desktop_revision"]
        assert event["event_seq"] == rejected["event_seq"] == reply["event_seq"] + 1
        reply = rejected
    return stream, reply["event_seq"]


def stress(binary, stack, path, session, mode, count):
    peer = connect(stack, path)
    healthy = connect(stack, path)
    _, commit = window(stack, session.sock_path)
    other, _ = window(stack, session.sock_path)
    snapshot = request(peer, "list")
    assert len(snapshot["windows"]) == 2, snapshot
    check_cli(binary, path, peer)
    stream = None
    if mode != "zero":
        stream, seq = check_stream(stack, path, peer, snapshot)
    if mode == "stalled":
        stalled = connect(stack, path)
        assert request(stalled, "subscribe")["event_seq"] == seq

    if mode == "stalled":
        # A separate live endpoint must reject even a valid handle from this session.
        with (
            tempfile.TemporaryDirectory() as runtime,
            bench.open_compositor(binary, None, runtime, "second", False) as second,
        ):
            remote = connect(stack, runtime + "/nitpk.second")
            assert (
                request(remote, "focus", **target(snapshot, 0))["error"]
                == "wrong_instance"
            )
            second.stop()
            remote.close()

    durations = []
    observed = 0
    peak_fds = 0
    for i in range(count):
        if i % 100 == 0:
            commit()
            peak_fds = max(peak_fds, len(os.listdir(f"/proc/{session.proc.pid}/fd")))
        reply = request(peer, "focus", i + 10, **target(snapshot, (i // 100) % 2))
        assert reply["ok"]
        if stream:
            while seq < reply["event_seq"]:
                event = receive(stream)
                assert event["event_seq"] == seq + 1
                seq += 1
            assert event["event"] == "focus" and event["request_id"] == i + 10
            observed += 1

        if i % 10 == 0:
            start = time.monotonic_ns()
            response = request(healthy, "capabilities")
            durations.append(time.monotonic_ns() - start)
            assert response["ok"] and response["event_seq"] == reply["event_seq"]

    if mode == "stalled":
        buffered = 0
        while stalled.recv(65537):
            buffered += 1
        assert 0 < buffered < count
        fresh = connect(stack, path)
        assert request(fresh, "subscribe") == request(healthy, "list")
        print(
            f"stalled reader dropped after {buffered} queued packets, reconnect matched list"
        )

    old = target(snapshot, 0)
    other.close()
    for _ in range(100):
        if len(request(peer, "list")["windows"]) == 1:
            break
    window(stack, session.sock_path)
    replacement = target(request(peer, "list"), 0)
    assert replacement["slot"] == old["slot"] and replacement["gen"] != old["gen"]
    assert request(peer, "focus", **old)["error"] == "stale_window"
    latency = [
        round(sorted(durations)[math.ceil(len(durations) * q) - 1] / 1000, 2)
        for q in (0.50, 0.95, 0.99)
    ]
    print(
        f"{mode} requests={count} observed={observed} peak_fds={peak_fds} peer_us={latency}"
    )
    return old


def run(binary, count):
    with tempfile.TemporaryDirectory() as runtime:
        path = runtime + "/nitpk.control"
        previous = None
        for mode in ("zero", "healthy", "stalled"):
            with bench.open_compositor(
                binary, "1280x720", runtime, "control", False
            ) as session:
                with contextlib.ExitStack() as stack:
                    if previous:
                        peer = connect(stack, path)
                        assert (
                            request(peer, "focus", **previous)["error"]
                            == "wrong_instance"
                        )
                    previous = stress(binary, stack, path, session, mode, count)
                frames, summary, stats, log = session.stop()
                commits = [f for f in frames if f["kind"] == "commit"]
                assert len(commits) >= count // 100 and summary["unresolved"] == 0
                assert all(stats[k] == 0 for k in bench.REQUIRED_LEAK_KEYS)
                line = next(
                    s for s in log.splitlines() if s.startswith("control_stats ")
                )
                counters = dict(re.findall(r"(\w+)=(\d+)", line))
                assert int(counters["dropped"]) == (mode == "stalled"), line
                if mode == "zero":
                    assert int(counters["events"]) == 0
                print(
                    line, "rendered", len(commits), "unresolved", summary["unresolved"]
                )
            assert not Path(path).exists() and not Path(path + ".lock").exists()


if __name__ == "__main__":
    run(sys.argv[1], 10000)
