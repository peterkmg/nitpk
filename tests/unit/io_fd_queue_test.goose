// Unit tests for bounded SCM_RIGHTS file descriptor queues in `src/io/fd_queue.goose`.
namespace io_fd_queue_test;

import goosetest;
import native.linux;
import src.io.fd_queue;
import tests.common.os_fd;

fn test_fifo_order_and_empty_reset(t: goosetest::Test&) {
  var q = io::FdQueue {};
  defer io::close_fd_queue(q);

  let _, ok_empty = io::pop_fd(q);
  t.assert_false(ok_empty);
  t.assert_false(io::push_fd(q, -1));
  t.assert_eq(0, io::fd_count(q));

  let r0, w0 = os_fd::make_pipe(t);
  let r1, w1 = os_fd::make_pipe(t);
  defer linux::close_fd(r0);
  defer linux::close_fd(r1);

  t.assert_true(io::push_fd(q, w0));
  t.assert_true(io::push_fd(q, w1));
  t.assert_eq(2, io::fd_count(q));

  let out0, ok0 = io::pop_fd(q);
  t.assert_true(ok0);
  t.assert_eq(w0, out0);
  linux::close_fd(out0);

  let out1, ok1 = io::pop_fd(q);
  t.assert_true(ok1);
  t.assert_eq(w1, out1);
  linux::close_fd(out1);

  t.assert_eq(0, q.head);
  t.assert_eq(0, q.fds.len);
}

fn test_lazy_compaction_and_overflow_closes_fd(t: goosetest::Test&) {
  var q = io::FdQueue {};
  defer io::close_fd_queue(q);

  // push 20 then pop 10 so q.head == 10 and q.fds.len == 20 (non-empty, non-zero head)
  for _ in 20 {
    let r, w = os_fd::make_pipe(t);
    linux::close_fd(r);
    t.assert_true(io::push_fd(q, w));
  }

  for _ in 10 {
    let fd, ok = io::pop_fd(q);
    t.assert_true(ok);
    linux::close_fd(fd);
  }
  t.assert_eq(10, q.head);

  // push 22 more: hitting len == 32 with head == 10 triggers compact_fd_queue and fills to 32
  for _ in 22 {
    let r, w = os_fd::make_pipe(t);
    linux::close_fd(r);
    t.assert_true(io::push_fd(q, w));
  }
  t.assert_eq(0, q.head);
  t.assert_eq(io::FD_QUEUE_CAP, io::fd_count(q));

  // overflowing push must return false and close the rejected write-end immediately
  let extra_r, extra_w = os_fd::make_pipe(t);
  defer linux::close_fd(extra_r);
  t.assert_false(io::push_fd(q, extra_w));
  t.assert_true(os_fd::is_pipe_eof(extra_r));
}

fn test_transfer_fds_atomic_and_overflow_rollback(t: goosetest::Test&) {
  var dst = io::FdQueue {};
  var src = io::FdQueue {};
  defer io::close_fd_queue(dst);
  defer io::close_fd_queue(src);

  // transferring an empty queue is a no-op success
  t.assert_true(io::transfer_fds(dst, src));

  // populate dst with 20 descriptors (after consuming 10 so dst.head > 0)
  for _ in 10 {
    let r, w = os_fd::make_pipe(t);
    linux::close_fd(r);
    t.assert_true(io::push_fd(dst, w));
  }
  for _ in 10 {
    let fd, ok = io::pop_fd(dst);
    t.assert_true(ok);
    linux::close_fd(fd);
  }
  for _ in 20 {
    let r, w = os_fd::make_pipe(t);
    linux::close_fd(r);
    t.assert_true(io::push_fd(dst, w));
  }

  // transfer 12 descriptors: fits exactly (20 + 12 == 32)
  for _ in 12 {
    let r, w = os_fd::make_pipe(t);
    linux::close_fd(r);
    t.assert_true(io::push_fd(src, w));
  }
  t.assert_true(io::transfer_fds(dst, src));
  t.assert_eq(32, io::fd_count(dst));
  t.assert_eq(0, io::fd_count(src));

  // overflowing transfer closes every fd in src and leaves dst untouched
  let overflow_r, overflow_w = os_fd::make_pipe(t);
  defer linux::close_fd(overflow_r);
  t.assert_true(io::push_fd(src, overflow_w));
  t.assert_false(io::transfer_fds(dst, src));
  t.assert_eq(32, io::fd_count(dst));
  t.assert_eq(0, io::fd_count(src));
  t.assert_true(os_fd::is_pipe_eof(overflow_r));
}
