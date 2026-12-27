// Exercise output generation reuse without a display or DRM dependencies.
namespace kms_flip_test;

import goosetest;
import src.backend.kms.flip;

fn accept(token: u64) -> bool { return token != 0; }

fn reject(token: u64) -> bool { return false; }

fn test_late_flip_on_reused_output(t: goosetest::Test&) {
  var slot = kms::Scanout { generation: 1, current: 51, .. };
  var old = kms::Flip {};
  var next = kms::Flip {};

  t.assert_false(slot.begin_flip(old, 1, 52, reject));
  t.assert_eq(51, slot.current);
  t.assert_eq(0, slot.pending);
  t.assert_eq(0, old.token);

  t.assert_true(slot.begin_flip(old, 2, 52, accept));
  let stale = old.token;
  t.assert_false(slot.begin_flip(next, 3, 53, accept));
  t.assert_eq(0, slot.complete(old, stale + 1));
  t.assert_eq(0, slot.disabled(next));
  t.assert_eq(51, slot.current);
  t.assert_eq(52, slot.disabled(old));

  slot = kms::Scanout { generation: 2, current: 61, .. };
  t.assert_true(slot.begin_flip(next, 2, 62, accept));
  let live = next.token;
  t.assert_ne(stale, live);
  t.assert_eq(51, slot.complete(old, stale));
  t.assert_eq(0, slot.complete(old, stale));
  t.assert_eq(61, slot.current);
  t.assert_eq(live, slot.pending);

  t.assert_eq(61, slot.complete(next, live));
  t.assert_eq(62, slot.current);
  t.assert_eq(62, slot.disabled(next));
  t.assert_eq(0, slot.disabled(next));
}
