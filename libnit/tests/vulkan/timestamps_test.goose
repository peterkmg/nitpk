// Vulkan integration tests for asynchronous GPU timestamps and calibrated/uncalibrated fallback paths.
namespace timestamps_test;

import goosetest;
import native.vulkan;
import src.render.device;
import src.render.frame_trace;

namespace vk = vulkan;

// Records and submits one empty timestamped command buffer and resolves its GPU timestamps.
fn run_timestamp_query(
  t: goosetest::Test&,
  device: const render::Device&,
  trace: render::FrameTrace&,
  summary: render::TraceSummary&,
) {
  var cmd_pool: vk::CommandPool = 0;
  var cmd: vk::CommandBuffer = 0;
  var fence: vk::Fence = 0;
  var qpool: vk::QueryPool = 0;

  t.assert_eq(vk::SUCCESS, vk::create_command_pool(device.handle, device.family, cmd_pool));
  defer vk::destroy_command_pool(device.handle, cmd_pool);
  t.assert_eq(vk::SUCCESS, vk::allocate_command_buffer(device.handle, cmd_pool, cmd));
  t.assert_eq(vk::SUCCESS, vk::create_fence(device.handle, fence));
  defer vk::destroy_fence(device.handle, fence);
  t.assert_eq(vk::SUCCESS, vk::create_timestamp_pool(device.handle, render::TIMESTAMP_QUERIES, qpool));
  defer vk::destroy_query_pool(device.handle, qpool);

  t.assert_eq(vk::SUCCESS, vk::begin_commands(cmd));
  vk::reset_query_pool(cmd, qpool, 0, render::TIMESTAMP_QUERIES);
  vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, qpool, 0);
  vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, qpool, 1);
  vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, qpool, 2);
  t.assert_eq(vk::SUCCESS, vk::end_commands(cmd));

  t.assert_eq(vk::SUCCESS, vk::submit(device.queue, cmd, fence, 0));
  t.assert_eq(vk::SUCCESS, vk::wait_fence(device.handle, fence, vk::WAIT_FOREVER));

  device.resolve_gpu_timestamps(qpool, trace, summary);
}

fn test_gpu_timestamps_and_fallback(t: goosetest::Test&) {
  // 1) Default device open (uses calibration if hardware supports it)
  var cal_dev = render::Device {};
  t.assert_true(cal_dev.open_device_with(0, 0, render::DeviceRequests { calibrate: true, .. }));
  defer cal_dev.close_device();

  if cal_dev.timestamps.valid_bits > 0 && cal_dev.timestamps.period_ns > 0.0 {
    var trace = render::FrameTrace {};
    var summary = render::TraceSummary {};
    run_timestamp_query(t, cal_dev, trace, summary);

    t.assert_true(trace.gpu_avail);
    t.assert_true(trace.gpu_total_ns >= 0);
    t.assert_eq(1, summary.gpu_ts_ok);

    if cal_dev.timestamps.calibrated {
      t.assert_true(trace.cal_ok);
      t.assert_true(trace.gpu_start_ns > 0);
      t.assert_true(trace.gpu_end_ns >= trace.gpu_start_ns);
      t.assert_true(trace.cal_dev_ns >= 0);
      t.assert_eq(1, summary.cal_ok);
    }
  }

  // 2) Forced uncalibrated fallback path: separate GPU durations still publish cleanly
  var uncal_dev = render::Device {};
  t.assert_true(uncal_dev.open_device_with(0, 0, render::DeviceRequests { calibrate: false, .. }));
  defer uncal_dev.close_device();

  t.assert_false(uncal_dev.timestamps.calibrated);
  t.assert_eq(0, uncal_dev.timestamps.cal_fn);

  if uncal_dev.timestamps.valid_bits > 0 && uncal_dev.timestamps.period_ns > 0.0 {
    var trace = render::FrameTrace {};
    var summary = render::TraceSummary {};
    run_timestamp_query(t, uncal_dev, trace, summary);

    t.assert_true(trace.gpu_avail);
    t.assert_true(trace.gpu_total_ns >= 0);
    t.assert_false(trace.cal_ok);
    t.assert_eq(-1, trace.gpu_start_ns);
    t.assert_eq(-1, trace.gpu_end_ns);
    t.assert_eq(-1, trace.cal_dev_ns);
    t.assert_eq(0, summary.cal_ok);
    t.assert_eq(0, summary.cal_failed);
  }
}
