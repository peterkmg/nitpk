// Unit tests for bounded SCM_RIGHTS file descriptor queues in `src/io/fd_queue.goose`.
namespace io_fd_queue_test;

import goosetest;
import native.linux;
import src.io.fd_queue;
import src.platform.os;
import tests.common.os_fd;

fn test_fifo_order_and_empty_reset(t: goosetest::Test&) {
  var q = io::FdQueue {};
  defer q.close_fd_queue();

  let _, ok_empty = q.pop_fd();
  t.assert_false(ok_empty);
  t.assert_false(q.push_fd(-1));
  t.assert_eq(0, q.fd_count());

  let r0, w0 = os_fd::make_pipe(t);
  let r1, w1 = os_fd::make_pipe(t);
  defer platform::close_fd(r0);
  defer platform::close_fd(r1);

  t.assert_true(q.push_fd(w0));
  t.assert_true(q.push_fd(w1));
  t.assert_eq(2, q.fd_count());

  let out0, ok0 = q.pop_fd();
  t.assert_true(ok0);
  t.assert_eq(w0, out0);
  platform::close_fd(out0);

  let out1, ok1 = q.pop_fd();
  t.assert_true(ok1);
  t.assert_eq(w1, out1);
  platform::close_fd(out1);

  t.assert_eq(0, q.head);
  t.assert_eq(0, q.fds.len);
}

fn test_lazy_compaction_and_overflow_closes_fd(t: goosetest::Test&) {
  var q = io::FdQueue {};
  defer q.close_fd_queue();

  // push 20 then pop 10 so q.head == 10 and q.fds.len == 20 (non-empty, non-zero head)
  for _ in 20 {
    let r, w = os_fd::make_pipe(t);
    platform::close_fd(r);
    t.assert_true(q.push_fd(w));
  }

  for _ in 10 {
    let fd, ok = q.pop_fd();
    t.assert_true(ok);
    platform::close_fd(fd);
  }
  t.assert_eq(10, q.head);

  // push 22 more: hitting len == 32 with head == 10 triggers compact_fd_queue and fills to 32
  for _ in 22 {
    let r, w = os_fd::make_pipe(t);
    platform::close_fd(r);
    t.assert_true(q.push_fd(w));
  }
  t.assert_eq(0, q.head);
  t.assert_eq(io::FD_QUEUE_CAP, q.fd_count());

  // overflowing push must return false and close the rejected write-end immediately
  let extra_r, extra_w = os_fd::make_pipe(t);
  defer platform::close_fd(extra_r);
  t.assert_false(q.push_fd(extra_w));
  t.assert_true(os_fd::is_pipe_eof(extra_r));
}

fn test_transfer_fds_atomic_and_overflow_rollback(t: goosetest::Test&) {
  var dst = io::FdQueue {};
  var src = io::FdQueue {};
  defer dst.close_fd_queue();
  defer src.close_fd_queue();

  // transferring an empty queue is a no-op success
  t.assert_true(dst.transfer_fds(src));

  // populate dst with 20 descriptors (after consuming 10 so dst.head > 0)
  for _ in 10 {
    let r, w = os_fd::make_pipe(t);
    platform::close_fd(r);
    t.assert_true(dst.push_fd(w));
  }
  for _ in 10 {
    let fd, ok = dst.pop_fd();
    t.assert_true(ok);
    platform::close_fd(fd);
  }
  for _ in 20 {
    let r, w = os_fd::make_pipe(t);
    platform::close_fd(r);
    t.assert_true(dst.push_fd(w));
  }

  // transfer 12 descriptors: fits exactly (20 + 12 == 32)
  for _ in 12 {
    let r, w = os_fd::make_pipe(t);
    platform::close_fd(r);
    t.assert_true(src.push_fd(w));
  }
  t.assert_true(dst.transfer_fds(src));
  t.assert_eq(32, dst.fd_count());
  t.assert_eq(0, src.fd_count());

  // overflowing transfer closes every fd in src and leaves dst untouched
  let overflow_r, overflow_w = os_fd::make_pipe(t);
  defer platform::close_fd(overflow_r);
  t.assert_true(src.push_fd(overflow_w));
  t.assert_false(dst.transfer_fds(src));
  t.assert_eq(32, dst.fd_count());
  t.assert_eq(0, src.fd_count());
  t.assert_true(os_fd::is_pipe_eof(overflow_r));
}
