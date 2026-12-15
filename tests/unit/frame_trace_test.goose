// Unit tests for GPU timestamp masking, wrap-around deltas, and calibrated clock mapping.
namespace frame_trace_test;

import goosetest;
import src.render.frame_trace;

fn test_timestamp_mask_and_unsupported(t: goosetest::Test&) {
  t.assert_eq(0, render::timestamp_mask(0));
  t.assert_eq(0xFFFFFFFF, render::timestamp_mask(32));
  t.assert_eq(0xFFFFFFFFF, render::timestamp_mask(36));
  t.assert_eq(0xFFFFFFFFFFFFFFFF, render::timestamp_mask(64));

  t.assert_eq(-1, render::timestamp_delta_ns(10, 20, 0, 1.0));
  t.assert_eq(-1, render::timestamp_delta_ns(10, 20, 64, 0.0));
  t.assert_eq(-1, render::timestamp_delta_ns(10, 20, 64, -1.0));
}

fn test_timestamp_delta_wrap_and_period(t: goosetest::Test&) {
  // 64-bit 1 ns/tick
  t.assert_eq(250, render::timestamp_delta_ns(1000, 1250, 64, 1.0));

  // 32-bit counter wrap across 2^32 boundary with fractional period (12.5 ns/tick)
  let wrapped = render::timestamp_delta_ns(0xFFFFFFF0, 0x10, 32, 12.5);
  t.assert_eq(400, wrapped);

  // 36-bit counter wrap with non-integer period (83.333 ns/tick, 12 ticks -> 1000 ns)
  let wrap36 = render::timestamp_delta_ns(0xFFFFFFFFA, 0x6, 36, 83.333336);
  t.assert_eq(1000, wrap36);
}

fn test_calibrated_gpu_clock_mapping(t: goosetest::Test&) {
  let host_ns: i64 = 1_000_000_000;

  // 64-bit tick earlier and later than calibration sample
  let earlier = render::map_calibrated_gpu_ns(5000, 5250, host_ns, 64, 2.0);
  t.assert_eq(host_ns - 500, earlier);

  let later = render::map_calibrated_gpu_ns(5500, 5250, host_ns, 64, 2.0);
  t.assert_eq(host_ns + 500, later);

  // 32-bit wrap where GPU tick is slightly before calibration sample across 0
  let pre_wrap = render::map_calibrated_gpu_ns(0xFFFFFFF6, 0xA, host_ns, 32, 10.0);
  t.assert_eq(host_ns - 200, pre_wrap);

  // invalid calibration inputs return -1
  t.assert_eq(-1, render::map_calibrated_gpu_ns(10, 10, -1, 64, 1.0));
  t.assert_eq(-1, render::map_calibrated_gpu_ns(10, 10, host_ns, 0, 1.0));
  t.assert_eq(-1, render::map_calibrated_gpu_ns(10, 10, host_ns, 64, 0.0));
}
