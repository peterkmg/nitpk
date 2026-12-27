"""Check Linux DMA-BUF negotiation, implicit synchronization and Vulkan readback."""
from contextlib import contextmanager, closing
import os
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import threading
import time

from bench import WaylandClient, open_compositor, open_shm_memfd, pack_msg, pack_str
from check_globals import expect_error


INTERFACE = "zwp_linux_dmabuf_v1"
ARGB = 0x34325241
VALIDATION = dict(os.environ, VK_INSTANCE_LAYERS="VK_LAYER_KHRONOS_validation",
                  VK_KHRONOS_VALIDATION_VALIDATE_SYNC="true")


def words(*values):
    return struct.pack(f"<{len(values)}I", *values)


@contextmanager
def producer(binary, wait=False):
    a, b = socket.socketpair()
    with a, b, subprocess.Popen(
        [binary, str(b.fileno()), *(["hold"] if wait else [])], pass_fds=(b.fileno(),),
        env=VALIDATION, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    ) as process:
        b.close()
        a.settimeout(8)
        try:
            data, fds, *_ = socket.recv_fds(a, 1, 1)
            assert data == b"R" and len(fds) == 1
            try:
                yield fds[0], a
            finally:
                os.close(fds[0])
        finally:
            a.close()
            log = process.communicate(timeout=10)[0].decode()
            if process.returncode or "VUID-" in log or "Validation Error" in log:
                raise RuntimeError(log)


def check_pixels(binary, root):
    path = str(root / "fixture")
    with producer(binary) as (fd, _), socket.socket(socket.AF_UNIX) as listener:
        listener.bind(path)
        listener.listen()

        def supply():
            conn, _ = listener.accept()
            with conn:
                socket.send_fds(conn, [b"R"], [fd])

        sender = threading.Thread(target=supply, daemon=True)
        sender.start()
        result = subprocess.run(
            ["goosetest", "test", "--project", "libnit", "--target", "vulkan",
             "--filter", "dmabuf_pixels", "--no-coverage"],
            env=dict(VALIDATION, NITPK_TEST_DMABUF=path),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=180,
        )
        print(result.stdout, flush=True)
        result.check_returncode()
        sender.join(timeout=2)
        assert not sender.is_alive() and "VUID-" not in result.stdout and "Validation Error" not in result.stdout


def bind(client, version):
    reg = next(iter(client._registry_ids))
    name, maximum = client.globals_map[INTERFACE]
    assert maximum == 4
    manager = client.alloc_id()
    client.send(pack_msg(reg, 0, words(name) + pack_str(INTERFACE) + words(version, manager)))
    return manager


def events(client, target):
    """Collect events and SCM_RIGHTS in order up to the sync callback."""
    callback = client.alloc_id()
    client.send(pack_msg(1, 0, words(callback)))
    client.sock.settimeout(4)
    replies = []
    fds = []
    try:
        while True:
            while len(client.rx) < 8:
                data, received, *_ = socket.recv_fds(client.sock, 65536, 8)
                assert data
                client.rx.extend(data)
                fds.extend(received)
            obj, header = struct.unpack_from("<II", client.rx)
            size = header >> 16
            assert size >= 8
            while len(client.rx) < size:
                data = client.sock.recv(size - len(client.rx))
                assert data
                client.rx.extend(data)
            payload = bytes(client.rx[8:size])
            del client.rx[:size]
            opcode = header & 65535
            if obj == callback:
                return replies, fds
            assert (obj, opcode) != (1, 0), payload
            if obj == target:
                replies.append((opcode, payload))
    finally:
        client.sock.setblocking(False)


def feedback(client, manager, surface=None):
    obj = client.alloc_id()
    args = words(obj) if surface is None else words(obj, surface)
    client.send(pack_msg(manager, 2 if surface is None else 3, args))
    replies, fds = events(client, obj)
    assert [op for op, _ in replies] == [1, 2, 4, 6, 5, 3, 0]
    assert len(fds) == 1
    with os.fdopen(fds[0], "rb") as table:
        assert replies[0][1] == words(16)
        assert os.pread(table.fileno(), 16, 0) == words(ARGB, 0, 0, 0)
    assert replies[1][1] == replies[2][1]
    length, device = struct.unpack("<IQ", replies[1][1])
    assert length == 8 and Path(f"/dev/char/{os.major(device)}:{os.minor(device)}").exists()
    assert replies[3][1] == words(0) and replies[4][1] == words(2, 0)
    client.send(pack_msg(obj, 0))
    print("feedback", os.major(device), os.minor(device), "ARGB8888 linear", flush=True)


def create(client, manager, fd, immediate, modifier=0, stride=2560):
    params = client.alloc_id()
    client.send(pack_msg(manager, 1, words(params)) + pack_msg(params, 1, words(0, 0, stride, 0, modifier)), [fd])
    args = words(640, 360, ARGB, 0)
    if immediate:
        buf = client.alloc_id()
        client.send(pack_msg(params, 3, words(buf) + args))
    else:
        client.send(pack_msg(params, 2, args))
        buf = None
    return params, buf


def check_rejections(path, fd):
    for modifier, stride, error in ((1, 2560, 4), (0, 4, 6), (0, 2560, 7)):
        with closing(WaylandClient.connect(path)) as c:
            c.get_registry()
            manager = bind(c, 4)
            params, _ = create(c, manager, fd, True, modifier, stride)
            expect_error(c, params, error)
    with closing(WaylandClient.connect(path)) as c:
        c.get_registry()
        manager = bind(c, 4)
        params, _ = create(c, manager, fd, False)
        assert events(c, params) == ([(1, b"")], [])
        c.send(pack_msg(params, 2, words(640, 360, ARGB, 0)))
        expect_error(c, params, 0)
    print("invalid modifier, stride, failed and immediate creation, reused params passed", flush=True)


def check_wait(path, fd, gate, fallback):
    with closing(WaylandClient.connect(path)) as c, closing(WaylandClient.connect(path)) as peer:
        comp, shm, wm = c.bind_core()
        manager = bind(c, 4)
        surface, _ = c.create_toplevel(comp, wm)
        feedback(c, manager)
        feedback(c, manager, surface)
        params, buf = create(c, manager, fd, True)
        c._buffer_ids.add(buf)
        c.send(pack_msg(params, 0))
        c.sync()

        cb = c.alloc_id()
        c._callback_ids.add(cb)
        c.send(pack_msg(surface, 1, words(buf, 0, 0)) + pack_msg(surface, 2, words(0, 0, 640, 360))
               + pack_msg(surface, 3, words(cb)) + pack_msg(surface, 6))
        other_comp, other_shm, other_wm = peer.bind_core()
        other, _ = peer.create_toplevel(other_comp, other_wm)
        _, other_buf = peer.create_shm_buffer(other_shm, fallback, 921600, 640, 360, 2560)
        for _ in range(4):
            peer.commit_and_wait_frame(other, other_buf, (0, 0, 640, 360))
        c.pump(.01)
        assert cb not in c.callbacks_done and buf not in c.released_buffers
        # Abandon a second client on the same writer and reuse its socket slot.
        with closing(WaylandClient.connect(path)) as abandoned:
            comp2, _, wm2 = abandoned.bind_core()
            surface2, _ = abandoned.create_toplevel(comp2, wm2)
            _, buf2 = create(abandoned, bind(abandoned, 4), fd, True)
            abandoned.sync()
            abandoned.send(pack_msg(surface2, 1, words(buf2, 0, 0)) + pack_msg(surface2, 6))
            assert not abandoned.pump(.01)
        peer.commit_and_wait_frame(other, other_buf, (0, 0, 640, 360))
        with closing(WaylandClient.connect(path)) as fresh:
            fresh.sync()
            gate.sendall(b"G")
            fresh.sync()
        end = time.monotonic() + 4
        while cb not in c.callbacks_done:
            c.pump()
            assert time.monotonic() < end
        for _ in range(4):
            peer.commit_and_wait_frame(other, other_buf, (0, 0, 640, 360))
        c.sync()
        assert buf not in c.released_buffers

        _, replacement = c.create_shm_buffer(shm, fallback, 921600, 640, 360, 2560)
        c.commit_and_wait_frame(surface, replacement, (0, 0, 640, 360))
        c.sync()
        assert buf in c.released_buffers
        c.released_buffers.clear()
        c.commit_and_wait_frame(surface, buf, (0, 0, 640, 360))
        c.send(pack_msg(buf, 0))
        c.sync()
        peer.commit_and_wait_frame(other, other_buf, (0, 0, 640, 360))
        c.commit_and_wait_frame(surface, replacement, (0, 0, 640, 360))
        c.sync()
        assert buf not in c.released_buffers
        print("peer frames during unsignaled writer, release on replacement passed", flush=True)


def check_versions(path, fd):
    for version in range(1, 5):
        with closing(WaylandClient.connect(path)) as c:
            comp, _, wm = c.bind_core()
            manager = bind(c, version)
            replies, fds = events(c, manager)
            legacy = [(0, words(ARGB))]
            if version == 3:
                legacy.append((1, words(ARGB, 0, 0)))
            assert not fds and replies == (legacy if version < 4 else [])
            surface, _ = c.create_toplevel(comp, wm)
            params, _ = create(c, manager, fd, False)
            replies, fds = events(c, params)
            assert not fds and len(replies) == 1 and replies[0][0] == 0
            buf, = struct.unpack("<I", replies[0][1])
            assert buf >= 0xff000000
            c.send(pack_msg(params, 0))
            c.commit_and_wait_frame(surface, buf, (0, 0, 640, 360))
            c.send(pack_msg(buf, 0))
            c.sync()
    print("v1–4 created, attached, destroyed and disconnected", flush=True)


def main():
    with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
        root = Path(tmp)
        binary = root / "producer"
        subprocess.run(["clang", "-std=c23", "-O2", "tests/dmabuf/producer.c", "-lvulkan", "-o", binary], check=True)
        with open_compositor("build/nitpk", "1280x720", tmp, "dma", True,
                             env_override=dict(os.environ, NITPK_LOG="debug")) as session:
            try:
                path = session.sock_path
                with open_shm_memfd("fallback", 921600) as (shm, _):
                    check_rejections(path, shm)
                    with producer(binary, True) as (fd, gate):
                        check_wait(path, fd, gate, shm)
                    with producer(binary) as (fd, _):
                        check_versions(path, fd)
                time.sleep(.1)
                frames, summary, stats, log = session.stop()
                assert not summary["unresolved"] and not stats["live_fds"] and not stats["live_core_objects"]
                assert stats["dma_imports"] == 6 and stats["dma_peak"] >= 921600
                assert not stats["dma_bytes"] and not stats["dma_planes"]
                assert "could not publish implicit reader" not in log
                assert "VUID-" not in log and "Validation Error" not in log
                assert any(f["kind"] == "commit" and f["upload"] == 0 for f in frames)
                print(summary, stats)
            except BaseException:
                print(session.err_path.read_text()[-3200:], session.out_path.read_text()[-1600:])
                raise
        check_pixels(binary, root)


if __name__ == "__main__":
    main()
