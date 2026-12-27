// Behavioral tests for bounded SHM copy workers: selection, mapped reader faults, fallback, and live copies.
namespace shm_worker_test;

import slice_pool;

import goosetest;
import native.linux;
import src.platform.os;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.reactor.event_loop;
import src.reactor.scheduler;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.shm.worker;
import src.wayland.shm.worker_io;
import src.wayland.shm.worker_queue;
import src.wayland.state;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Pumps the server loop until `peer` finishes an offloaded commit or hits an error.
fn pump_until_released(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  peer: live::Peer&,
) {
  var rt = reactor::Loop {};
  for _ in 64 {
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let _ = peer.drain();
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
  let comp = peer.alloc_id();
  let wm = peer.alloc_id();
  let surf = peer.alloc_id();
  peer.xdg_id = peer.alloc_id();
  let top = peer.alloc_id();

  var req: u8[>..] = [];
  wl_req::req_registry_bind(req, peer.registry_id, wayland::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 1, comp);
  wl_req::req_registry_bind(req, peer.registry_id, wayland::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 1, wm);
  wl_req::req_compositor_create_surface(req, comp, surf);
  xdg_req::req_wm_base_get_xdg_surface(req, wm, peer.xdg_id, surf);
  xdg_req::req_surface_get_toplevel(req, peer.xdg_id, top);
  wl_req::req_surface_commit(req, surf);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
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
  let sync_id = peer.alloc_id();
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_id);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
  return sync_id;
}

fn test_shm_worker_selection(t: goosetest::Test&) {
  var state = wayland::State {};
  let shmem = wayland::ShmBacking { is_shmem: true, .. };
  let external = wayland::ShmBacking { is_shmem: false, .. };

  let small_packed = wayland::ClientBuffer { width: 64, height: 64, stride: 256, .. };
  let strip_buf = wayland::ClientBuffer { width: 1, height: 65536, stride: 8, .. };
  let wide_720 = wayland::ClientBuffer { width: 1280, height: 720, stride: 5124, .. };
  let sparse_tall = wayland::ClientBuffer { width: 1, height: 4096, stride: 4096, .. };

  t.assert_eq(1, small_packed.estimate_shm_reads(256));
  t.assert_eq(64, strip_buf.estimate_shm_reads(4));
  t.assert_eq(720, wide_720.estimate_shm_reads(5120));
  t.assert_eq(4096, sparse_tall.estimate_shm_reads(4));

  t.assert_false(state.should_offload_shm_copy(external, wide_720, 5120, 1280 * 720 * 4));

  state.shm_workers.started = true;
  t.assert_false(state.should_offload_shm_copy(shmem, small_packed, 256, 64 * 64 * 4));
  t.assert_false(state.should_offload_shm_copy(shmem, strip_buf, 4, 65536 * 4));

  t.assert_true(state.should_offload_shm_copy(shmem, wide_720, 5120, 1280 * 720 * 4));
  t.assert_true(state.should_offload_shm_copy(shmem, sparse_tall, 4, 4096 * 4));
  t.assert_true(state.should_offload_shm_copy(external, small_packed, 256, 64 * 64 * 4));
}

// Writes 65 padded 1px rows with poisoned stride gaps into `fd`.
fn write_strip_oracle_pattern(t: goosetest::Test&, fd: i32, rows: i64) {
  var row = default<u8[8]>();
  for y in rows {
    row[0] = (y & 0xFF) as! u8;
    row[1] = ((y * 5 + 11) & 0xFF) as! u8;
    row[2] = ((y * 9 + 3) & 0xFF) as! u8;
    row[3] = 0x7A;
    row[4] = 0xEE;
    row[5] = 0xEE;
    row[6] = 0xEE;
    row[7] = 0xEE;
    t.assert_true(platform::pwrite_all(fd, row, y * 8));
  }
}

// Verifies mapped reader rejects premature EOF, read errors, and oversized return lengths.
fn assert_mapped_reader_errors(t: goosetest::Test&, fd: i32, addr: u64) {
  t.assert_eq(
    wayland::ShmCopyStatus.BackingTruncated,
    wayland::read_exact_mapped_with(fd, addr, 0, 256, 0) {
      src_fd,
      base,
      dst_off,
      len,
      file_off => 0 as i64
    },
  );
  t.assert_eq(
    wayland::ShmCopyStatus.ReadError,
    wayland::read_exact_mapped_with(fd, addr, 0, 256, 0) {
      src_fd,
      base,
      dst_off,
      len,
      file_off => -1 as i64
    },
  );
  t.assert_eq(
    wayland::ShmCopyStatus.ReadError,
    wayland::read_exact_mapped_with(fd, addr, 0, 256, 0) {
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
    defer platform::close_fd(fd);
    write_strip_oracle_pattern(t, fd, rows);

    let copy_bytes = rows * 4;
    let addr = linux::mmap_anon(copy_bytes as u64);
    t.assert_ne(0, addr);
    defer {
      let _ = linux::munmap_anon(addr, copy_bytes as u64);
    }

    let job = wayland::ShmCopyJob {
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
    let st_ok = wayland::copy_shm_pixels_mapped_with(fd, addr, job, platform::pread_mapped_once) {
      src_fd,
      dst,
      file_off =>
        strip_calls += 1;
      let cap = if dst.len > 3 { 3 } else { dst.len };
      platform::pread_once(src_fd, dst[..cap], file_off)
    };
    t.assert_eq(wayland::ShmCopyStatus.Ok, st_ok);
    t.assert_true(strip_calls > 1);

    var out = default<u8[260]>();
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
    var srv = server::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = wayland::State {};
    state.pixels .= pixels;
    live::init_server(t, srv, true);
    defer live::teardown_server(srv, rx, tx, state);

    t.assert_false(state.start_shm_workers(-1));
    t.assert_false(state.shm_workers.started);
    t.assert_eq(-1, state.shm_workers.wake_fd);

    var peer = live::Peer {};
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
    defer peer.close_fd();

    let size: i64 = 4 * 1024 * 1024;
    let fd = os_fd::make_memfd(t, size);
    defer platform::close_fd(fd);
    let surf,
    buf = send_toplevel_setup(t, peer, fd, size as i32, live::ShmBufferSpec {
      width: 1024,
      height: 1024,
      stride: 4096,
      ..
    });
    live::pump(t, srv, rx, tx, state);
    let _ = peer.drain();

    let sync_id = send_attach_commit_sync(t, peer, surf, buf, peer.configure_serial);
    live::pump(t, srv, rx, tx, state);
    let _ = peer.drain();
    t.assert_false(peer.has_error);
    t.assert_eq(1, peer.released_buffers.len);
    live::assert_sync_done(t, peer, sync_id);
  }

  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

// Verifies direct append_shm_image_bytes from mmap and view_shm_image materialization on `surf`.
fn assert_large_worker_image(
  t: goosetest::Test&,
  srv: server::Server&,
  state: wayland::State&,
  slot: i32,
  surf: u32,
  big_size: i64,
) {
  let surf_h, ok = wayland::resolve_object(srv, state, slot, surf, wayland::ObjectKind.Surface);
  t.assert_true(ok);
  let img_h = state.surfaces.items[surf_h.slot].image;
  var copied: u8[>..] = [];
  t.assert_true(state.append_shm_image_bytes(img_h, copied));
  t.assert_eq(big_size, copied.len);
  t.assert_eq(0x12, copied[0]);
  t.assert_eq(0xF0, copied[big_size - 1]);

  let view = state.view_shm_image(img_h);
  t.assert_true(view.valid);
  t.assert_eq(0x12, view.bytes[0]);
  t.assert_eq(0xF0, view.bytes[big_size - 1]);
}

// Commits a 1x2048 stride-4096 sparse buffer that triggers worker offload by read count.
fn assert_sparse_tall_offload(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  producer: live::Peer&,
) {
  let sparse_rows: i64 = 2048;
  let sparse_size: i64 = sparse_rows * 4096;
  let sparse_fd = os_fd::make_memfd(t, sparse_size);
  defer platform::close_fd(sparse_fd);
  t.assert_true(platform::pwrite_all(sparse_fd, [0x5A as u8, 0x6B, 0x7C, 0x8D], 0));
  t.assert_true(platform::pwrite_all(sparse_fd, [0x11 as u8, 0x22, 0x33, 0x44], (sparse_rows - 1) * 4096));

  let surf, sparse_buf = send_toplevel_setup(t, producer, sparse_fd, sparse_size as i32, live::ShmBufferSpec {
    width: 1,
    height: sparse_rows as i32,
    stride: 4096,
    ..
  });
  live::pump(t, srv, rx, tx, state);
  let _ = producer.drain();

  let sync2 = send_attach_commit_sync(t, producer, surf, sparse_buf, producer.configure_serial);
  pump_until_released(t, srv, rx, tx, state, producer);
  t.assert_false(producer.has_error);
  t.assert_eq(sparse_buf, producer.released_buffers[0]);
  live::assert_sync_done(t, producer, sync2);
  t.assert_eq(2, state.shm_workers.completed);
}

// Exercises a live 4 MiB memfd worker commit and a high-read-count sparse commit alongside a healthy peer.
fn run_live_worker_scenario(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  t.assert_true(state.start_shm_workers(srv.epfd));
  defer {
    let _ = wayland::stop_shm_workers(srv, state);
    live::teardown_server(srv, rx, tx, state);
  }

  var producer = live::Peer {};
  var healthy = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, producer);
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, healthy);
  defer producer.close_fd();
  defer healthy.close_fd();

  let big_size: i64 = 1024 * 1024 * 4;
  let big_fd = os_fd::make_memfd(t, big_size);
  defer platform::close_fd(big_fd);
  t.assert_true(platform::pwrite_all(big_fd, [0x12 as u8, 0x34, 0x56, 0x78], 0));
  t.assert_true(platform::pwrite_all(big_fd, [0x9A as u8, 0xBC, 0xDE, 0xF0], big_size - 4));

  let surf, big_buf = send_toplevel_setup(t, producer, big_fd, big_size as i32, live::ShmBufferSpec {
    width: 1024,
    height: 1024,
    stride: 4096,
    ..
  });
  live::pump(t, srv, rx, tx, state);
  let _ = producer.drain();

  let sync_id = send_attach_commit_sync(t, producer, surf, big_buf, producer.configure_serial);
  let h_sync, h_sent = healthy.send_sync();
  t.assert_true(h_sent);

  pump_until_released(t, srv, rx, tx, state, producer);
  let _ = healthy.drain();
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

fn test_poisoned_shm_worker_refuses_restart(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  live::init_server(t, srv, true);
  defer srv.close_server();

  t.assert_true(wayland::stop_shm_workers(srv, state));
  state.shm_workers.poisoned = true;
  t.assert_false(state.start_shm_workers(srv.epfd));
  t.assert_false(state.shm_workers.started);
  t.assert_false(wayland::stop_shm_workers(srv, state));
}

// Verifies process-wide SHM queue exclusivity and session-ID filtering on completions.
fn test_shm_worker_exclusivity_and_session_id(t: goosetest::Test&) {
  var srv1 = server::Server {};
  var srv2 = server::Server {};
  var state1 = wayland::State {};
  var state2 = wayland::State {};
  live::init_server(t, srv1, true);
  live::init_server(t, srv2, true);
  defer srv1.close_server();
  defer srv2.close_server();

  t.assert_true(state1.start_shm_workers(srv1.epfd));
  // a second independent State must be rejected while state1 owns the process-global queues
  t.assert_false(state2.start_shm_workers(srv2.epfd));

  // mismatched session_id completion is rejected even if job_id collides
  state1.shm_workers.jobs[0] = wayland::ShmInflightJob { active: true, job_id: 1, byte_len: 16, .. };
  state1.shm_workers.inflight = 1;
  let stale = wayland::ShmCopyResult {
    session_id: state1.shm_workers.session_id + 1,
    job_id: 1,
    byte_len: 16,
    status: wayland::ShmCopyStatus.Ok,
    ..
  };
  t.assert_false(wayland::apply_shm_copy_result(srv1, state1, stale));
  t.assert_eq(1, state1.shm_workers.inflight);
  state1.shm_workers.jobs[0] = wayland::ShmInflightJob {};
  state1.shm_workers.inflight = 0;

  t.assert_true(wayland::stop_shm_workers(srv1, state1));
  // after clean shutdown, a fresh State can acquire ownership
  t.assert_true(state2.start_shm_workers(srv2.epfd));
  t.assert_true(wayland::stop_shm_workers(srv2, state2));
}

// Verifies shim_copy_shm_rect rejects a short final row (size - src_off < row_bytes).
fn test_shim_copy_shm_rect_short_final_row(t: goosetest::Test&) {
  let fd = os_fd::make_memfd(t, 16);
  defer platform::close_fd(fd);
  let src = platform::map_shm_source(fd, 16);
  t.assert_true(src != 0);
  defer {
    let _ = platform::munmap_anon(src, 16);
  }

  let dst = platform::mmap_anon(16);
  t.assert_true(dst != 0);
  defer {
    let _ = platform::munmap_anon(dst, 16);
  }

  // size=10, src_off=9, row_bytes=4, src_stride=4, rows=1: only 1 byte remains for a 4-byte row
  let layout = platform::ShmRectLayout {
    row_bytes: 4,
    src_stride: 4,
    rows: 1,
    dst_stride: 4,
    opaque: 0,
    strip_rows: 0,
  };
  t.assert_eq(-1, platform::copy_shm_rect(src, 10, 9, dst, layout));
}
