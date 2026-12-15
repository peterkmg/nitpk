// Behavioral tests for bounded SHM copy workers: selection, mapped reader faults, fallback, and live copies.
namespace shm_worker_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.core.wl.shm_worker;
import src.core.wl.shm_worker_io;
import src.core.wl.shm_worker_queue;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.runtime.event_loop;
import src.runtime.scheduler;
import src.wire.server;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Pumps the server loop until `peer` finishes an offloaded commit or hits an error.
fn pump_until_released(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  peer: live::Peer&,
) {
  var rt = runtime::Loop {};
  for _ in 64 {
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let _ = live::drain(peer);
    if peer.released_buffers.len > 0 || peer.has_error {
      return;
    }
  }

  t.assert_true(false);
}

// Sends pool, buffer, and toplevel initial configure requests on `peer`.
fn send_toplevel_setup(
  t: goosetest::Test&,
  peer: live::Peer&,
  fd: i32,
  pool_size: i32,
  spec: live::ShmBufferSpec,
) -> u32, u32 {
  let pool_id = live::send_create_pool(t, peer, fd, pool_size);
  let buf_id = live::send_create_buffer(t, peer, pool_id, spec);
  let comp = live::alloc_id(peer);
  let wm = live::alloc_id(peer);
  let surf = live::alloc_id(peer);
  peer.xdg_id = live::alloc_id(peer);
  let top = live::alloc_id(peer);

  var req: u8[>..] = [];
  wl_req::req_registry_bind(req, peer.registry_id, core::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 1, comp);
  wl_req::req_registry_bind(req, peer.registry_id, core::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 1, wm);
  wl_req::req_compositor_create_surface(req, comp, surf);
  xdg_req::req_wm_base_get_xdg_surface(req, wm, peer.xdg_id, surf);
  xdg_req::req_surface_get_toplevel(req, peer.xdg_id, top);
  wl_req::req_surface_commit(req, surf);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  return surf, buf_id;
}

// Sends `ack_configure` (when nonzero), `attach`, `commit`, and trailing `wl_display.sync`.
fn send_attach_commit_sync(
  t: goosetest::Test&,
  peer: live::Peer&,
  surf: u32,
  buf_id: u32,
  ack: u32,
) -> u32 {
  var req: u8[>..] = [];
  if ack != 0 {
    xdg_req::req_surface_ack_configure(req, peer.xdg_id, ack);
  }
  wl_req::req_surface_attach(req, surf, buf_id, 0, 0);
  wl_req::req_surface_commit(req, surf);
  let sync_id = live::alloc_id(peer);
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_id);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  return sync_id;
}

fn test_shm_worker_selection(t: goosetest::Test&) {
  var state = core::State {};
  let shmem = core::ShmBacking {
    is_shmem: true,
    ..
  };
  let external = core::ShmBacking {
    is_shmem: false,
    ..
  };

  let small_packed = core::ShmBuffer {
    width: 64,
    height: 64,
    stride: 256,
    ..
  };
  let strip_buf = core::ShmBuffer {
    width: 1,
    height: 65536,
    stride: 8,
    ..
  };
  let wide_720 = core::ShmBuffer {
    width: 1280,
    height: 720,
    stride: 5124,
    ..
  };
  let sparse_tall = core::ShmBuffer {
    width: 1,
    height: 4096,
    stride: 4096,
    ..
  };

  t.assert_eq(1, core::estimate_shm_reads(small_packed, 256));
  t.assert_eq(64, core::estimate_shm_reads(strip_buf, 4));
  t.assert_eq(720, core::estimate_shm_reads(wide_720, 5120));
  t.assert_eq(4096, core::estimate_shm_reads(sparse_tall, 4));

  t.assert_false(core::should_offload_shm_copy(state, external, wide_720, 5120, 1280 * 720 * 4));

  state.shm_workers.started = true;
  t.assert_false(core::should_offload_shm_copy(state, shmem, small_packed, 256, 64 * 64 * 4));
  t.assert_false(core::should_offload_shm_copy(state, shmem, strip_buf, 4, 65536 * 4));

  t.assert_true(core::should_offload_shm_copy(state, shmem, wide_720, 5120, 1280 * 720 * 4));
  t.assert_true(core::should_offload_shm_copy(state, shmem, sparse_tall, 4, 4096 * 4));
  t.assert_true(core::should_offload_shm_copy(state, external, small_packed, 256, 64 * 64 * 4));
}

// Writes 65 padded 1px rows with poisoned stride gaps into `fd`.
fn write_strip_oracle_pattern(t: goosetest::Test&, fd: i32, rows: i64) {
  var row: u8[8] = [0; 8];
  for y in rows {
    row[0] = (y & 0xFF) as! u8;
    row[1] = ((y * 5 + 11) & 0xFF) as! u8;
    row[2] = ((y * 9 + 3) & 0xFF) as! u8;
    row[3] = 0x7A;
    row[4] = 0xEE;
    row[5] = 0xEE;
    row[6] = 0xEE;
    row[7] = 0xEE;
    t.assert_true(linux::pwrite_all(fd, row, y * 8));
  }
}

// Verifies mapped reader rejects premature EOF, read errors, and oversized return lengths.
fn assert_mapped_reader_errors(t: goosetest::Test&, fd: i32, addr: u64) {
  t.assert_eq(
    core::ShmCopyStatus.BackingTruncated,
    core::read_exact_mapped_with(fd, addr, 0, 256, 0) {
      src_fd,
      base,
      dst_off,
      len,
      file_off => 0 as i64
    },
  );
  t.assert_eq(
    core::ShmCopyStatus.ReadError,
    core::read_exact_mapped_with(fd, addr, 0, 256, 0) {
      src_fd,
      base,
      dst_off,
      len,
      file_off => -1 as i64
    },
  );
  t.assert_eq(
    core::ShmCopyStatus.ReadError,
    core::read_exact_mapped_with(fd, addr, 0, 256, 0) {
      src_fd,
      base,
      dst_off,
      len,
      file_off => len + 1
    },
  );
}

fn test_shm_worker_mapped_reader_oracle(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  {
    let rows: i64 = 65;
    let pool_bytes = rows * 8;
    let fd = os_fd::make_memfd(t, pool_bytes);
    defer linux::close_fd(fd);
    write_strip_oracle_pattern(t, fd, rows);

    let copy_bytes = rows * 4;
    let addr = linux::mmap_anon(copy_bytes as u64);
    t.assert_ne(0, addr);
    defer {
      let _ = linux::munmap_anon(addr, copy_bytes as u64);
    }

    let job = core::ShmCopyJob {
      fd: fd,
      width: 1,
      height: rows as i32,
      stride: 8,
      row_bytes: 4,
      copy_bytes: copy_bytes,
      end_offset: pool_bytes,
      ..
    };

    var strip_calls: i64 = 0;
    let st_ok = core::copy_shm_pixels_mapped_with(fd, addr, job, linux::pread_mapped_once) {
      src_fd,
      dst,
      file_off =>
        strip_calls += 1;
      let cap = if dst.len > 3 { 3 } else { dst.len };
      linux::pread_once(src_fd, dst[..cap], file_off)
    };
    t.assert_eq(core::ShmCopyStatus.Ok, st_ok);
    t.assert_true(strip_calls > 1);

    var out: u8[260] = [0; 260];
    linux::read_mapped(addr, 0, out[0], copy_bytes as u64);
    for y in rows {
      t.assert_eq((y & 0xFF) as! u8, out[y * 4]);
      t.assert_eq(((y * 5 + 11) & 0xFF) as! u8, out[y * 4 + 1]);
      t.assert_eq(((y * 9 + 3) & 0xFF) as! u8, out[y * 4 + 2]);
      t.assert_eq(0x7A, out[y * 4 + 3]);
    }

    assert_mapped_reader_errors(t, fd, addr);
  }

  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

fn test_shm_worker_setup_fallback(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = core::State {};
    state.pixels .= pixels;
    live::init_server(t, srv, true);
    defer live::teardown_server(srv, rx, tx, state);

    t.assert_false(core::start_shm_workers(state, -1));
    t.assert_false(state.shm_workers.started);
    t.assert_eq(-1, state.shm_workers.wake_fd);

    var peer = live::Peer {};
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
    defer live::close_fd(peer);

    let size: i64 = 4 * 1024 * 1024;
    let fd = os_fd::make_memfd(t, size);
    defer linux::close_fd(fd);
    let surf,
    buf = send_toplevel_setup(t, peer, fd, size as i32, live::ShmBufferSpec {
      width: 1024,
      height: 1024,
      stride: 4096,
      ..
    });
    live::pump(t, srv, rx, tx, state);
    let _ = live::drain(peer);

    let sync_id = send_attach_commit_sync(t, peer, surf, buf, peer.configure_serial);
    live::pump(t, srv, rx, tx, state);
    let _ = live::drain(peer);
    t.assert_false(peer.has_error);
    t.assert_eq(1, peer.released_buffers.len);
    live::assert_sync_done(t, peer, sync_id);
  }

  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

// Verifies direct append_shm_image_bytes from mmap and view_shm_image materialization on `surf`.
fn assert_large_worker_image(
  t: goosetest::Test&,
  srv: wire::Server&,
  state: core::State&,
  slot: i32,
  surf: u32,
  big_size: i64,
) {
  let surf_h, ok = core::resolve_object(srv, state, slot, surf, core::ObjectKind.Surface);
  t.assert_true(ok);
  let img_h = state.surfaces[surf_h.slot].image;
  var copied: u8[>..] = [];
  t.assert_true(core::append_shm_image_bytes(state, img_h, copied));
  t.assert_eq(big_size, copied.len);
  t.assert_eq(0x12, copied[0]);
  t.assert_eq(0xF0, copied[big_size - 1]);

  let view = core::view_shm_image(state, img_h);
  t.assert_true(view.valid);
  t.assert_eq(0x12, view.bytes[0]);
  t.assert_eq(0xF0, view.bytes[big_size - 1]);
}

// Commits a 1x2048 stride-4096 sparse buffer that triggers worker offload by read count.
fn assert_sparse_tall_offload(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  producer: live::Peer&,
) {
  let sparse_rows: i64 = 2048;
  let sparse_size: i64 = sparse_rows * 4096;
  let sparse_fd = os_fd::make_memfd(t, sparse_size);
  defer linux::close_fd(sparse_fd);
  t.assert_true(linux::pwrite_all(sparse_fd, [0x5A as u8, 0x6B, 0x7C, 0x8D], 0));
  t.assert_true(linux::pwrite_all(sparse_fd, [0x11 as u8, 0x22, 0x33, 0x44], (sparse_rows - 1) * 4096));

  let surf, sparse_buf = send_toplevel_setup(t, producer, sparse_fd, sparse_size as i32, live::ShmBufferSpec {
    width: 1,
    height: sparse_rows as i32,
    stride: 4096,
    ..
  });
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(producer);

  let sync2 = send_attach_commit_sync(t, producer, surf, sparse_buf, producer.configure_serial);
  pump_until_released(t, srv, rx, tx, state, producer);
  t.assert_false(producer.has_error);
  t.assert_eq(sparse_buf, producer.released_buffers[0]);
  live::assert_sync_done(t, producer, sync2);
  t.assert_eq(2, state.shm_workers.completed);
}

// Exercises a live 4 MiB memfd worker commit and a high-read-count sparse commit alongside a healthy peer.
fn run_live_worker_scenario(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  t.assert_true(core::start_shm_workers(state, srv.epfd));
  defer {
    core::stop_shm_workers(srv, state);
    live::teardown_server(srv, rx, tx, state);
  }

  var producer = live::Peer {};
  var healthy = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, producer);
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, healthy);
  defer live::close_fd(producer);
  defer live::close_fd(healthy);

  let big_size: i64 = 1024 * 1024 * 4;
  let big_fd = os_fd::make_memfd(t, big_size);
  defer linux::close_fd(big_fd);
  t.assert_true(linux::pwrite_all(big_fd, [0x12 as u8, 0x34, 0x56, 0x78], 0));
  t.assert_true(linux::pwrite_all(big_fd, [0x9A as u8, 0xBC, 0xDE, 0xF0], big_size - 4));

  let surf, big_buf = send_toplevel_setup(t, producer, big_fd, big_size as i32, live::ShmBufferSpec {
    width: 1024,
    height: 1024,
    stride: 4096,
    ..
  });
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(producer);

  let sync_id = send_attach_commit_sync(t, producer, surf, big_buf, producer.configure_serial);
  let h_sync, h_sent = live::send_sync(healthy);
  t.assert_true(h_sent);

  pump_until_released(t, srv, rx, tx, state, producer);
  let _ = live::drain(healthy);
  t.assert_false(producer.has_error);
  t.assert_eq(big_buf, producer.released_buffers[0]);
  live::assert_sync_done(t, producer, sync_id);
  live::assert_sync_done(t, healthy, h_sync);
  t.assert_eq(1, state.shm_workers.completed);
  assert_large_worker_image(t, srv, state, producer.slot, surf, big_size);

  assert_sparse_tall_offload(t, srv, rx, tx, state, producer);
}

fn test_shm_worker_live_commits(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  run_live_worker_scenario(t);
  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}
