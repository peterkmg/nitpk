// Per-frame latency attribution, asynchronous GPU timestamps, and trace output.
namespace render;

import native.vulkan;
import src.log.log;
import src.wayland.state;

namespace vk = vulkan;

const TIMESTAMP_QUERIES: u32 = 3;
const TIMESTAMP_MAX_BITS: u32 = 64;
const TIMESTAMP_FULL_MASK: u64 = 0xFFFFFFFFFFFFFFFF;
const MAX_SIGNED_NS: u64 = 0x7FFFFFFFFFFFFFFF;
// largest IEEE 754 f64 strictly below 2^63 so `(scaled + 0.5) as! i64` cannot overflow
const MAX_SCALED_NS_F64: f64 = 9223372036854774784.0;

// Device-level Vulkan timestamp and host-clock calibration capabilities.
struct TimestampCaps {
  valid_bits: u32 = 0,
  period_ns: f32 = 0.0,
  calibrated: bool = false,
  cal_is_khr: bool = false,
  cal_fn: u64 = 0,
}

// Aggregate counters emitted at shutdown when frame tracing is active.
struct TraceSummary {
  frames_submitted: u64 = 0,
  frames_completed: u64 = 0,
  frames_unresolved: u64 = 0,
  acquire_retries: u64 = 0,
  replaced_total: u64 = 0,
  gpu_ts_ok: u64 = 0,
  gpu_ts_missed: u64 = 0,
  cal_ok: u64 = 0,
  cal_failed: u64 = 0,
  trace_bytes: u64 = 0,
}

// Metadata emitted once per swapchain creation when frame tracing is active.
struct OutputTrace {
  out_gen: u64 = 0,
  width: u32 = 0,
  height: u32 = 0,
  images: u32 = 0,
  format: i32 = 0,
  recreate_ns: i64 = 0,
}

// Target readiness timings travel with the acquired image.
struct AcquisitionTrace {
  retire_prev_ns: i64 = 0,
  recreate_ns: i64 = 0,
  acq_retries: u64 = 0,
  acq_retry_start_ns: i64 = 0,
  acq_retry_wait_ns: i64 = 0,
  acq_call_ns: i64 = 0,
  acq_fence_ns: i64 = 0,
}

// Commit and latch timing for the current frame. Queue copy time is zero for direct latching.
struct HandoffTrace {
  active: bool = false,
  is_clear: bool = false,
  commit: wayland::CommitTrace = wayland::CommitTrace {},
  replaced: u64 = 0,
  latch_ns: i64 = 0,
  qcopy_ns: i64 = 0,
  enqueue_ns: i64 = 0,
}

// Complete joined host and GPU stage measurements for one submission.
struct FrameTrace {
  acquisition: AcquisitionTrace = AcquisitionTrace {},
  direct: bool = false,
  active: bool = false,
  out_gen: u64 = 0,
  frame: u64 = 0,
  commit: u64 = 0,
  image: u32 = 0,
  prev: u64 = 0,
  slot: i32 = -1,
  gen: u32 = 0,
  cleared: i64 = 0,
  drawn: i64 = 0,
  upload_bytes: i64 = 0,
  handoff: HandoffTrace = HandoffTrace {},
  wake_ns: i64 = 0,
  dequeue_ns: i64 = 0,
  tex_close_ns: i64 = 0,
  tex_alloc_ns: i64 = 0,
  stage_ns: i64 = 0,
  record_ns: i64 = 0,
  submit_call_ns: i64 = 0,
  submit_ns: i64 = 0,
  render_fence_ns: i64 = 0,
  observed_ns: i64 = 0,
  gpu_avail: bool = false,
  gpu_upload_ns: i64 = -1,
  gpu_draw_ns: i64 = -1,
  gpu_total_ns: i64 = -1,
  cal_ok: bool = false,
  cal_dev_ns: i64 = -1,
  gpu_start_ns: i64 = -1,
  gpu_end_ns: i64 = -1,
}

// Returns the bitmask of valid counter bits for a queue's `timestampValidBits`.
//
// **Parameters**
//
// - `valid_bits` — Queue family `timestampValidBits` (`0..=64`).
//
// **Returns**
//
// Bitmask covering the valid low bits, or `0` when timestamps are unsupported.
fn timestamp_mask(valid_bits: u32) -> u64 {
  if valid_bits == 0 { return 0; }
  if valid_bits >= TIMESTAMP_MAX_BITS { return TIMESTAMP_FULL_MASK; }

  return ((1 as u64) << valid_bits) - 1;
}

// Computes an unsigned wrap-safe nanosecond interval between two GPU ticks.
//
// **Parameters**
//
// - `start_tick` — Earlier raw GPU timestamp tick.
// - `end_tick` — Later raw GPU timestamp tick.
// - `valid_bits` — Queue family `timestampValidBits`.
// - `period_ns` — Physical device `timestampPeriod` in nanoseconds per tick.
//
// **Returns**
//
// Non-negative elapsed nanoseconds, or `-1` when timestamp metadata is unsupported.
fn timestamp_delta_ns(start_tick: u64, end_tick: u64, valid_bits: u32, period_ns: f32) -> i64 {
  let mask = timestamp_mask(valid_bits);
  guard mask != 0 && period_ns > 0.0 else { return -1; }

  let delta_ticks = (end_tick - start_tick) & mask;
  let scaled = (delta_ticks as f64) * period_ns;
  guard scaled >= 0.0 && scaled < MAX_SCALED_NS_F64 else { return -1; }

  return (scaled + 0.5) as! i64;
}

// Maps a raw GPU timestamp onto the calibrated host `CLOCK_MONOTONIC` timeline.
//
// **Parameters**
//
// - `tick` — Raw GPU timestamp query result.
// - `cal_dev` — Calibrated GPU timestamp sampled alongside `cal_host_ns`.
// - `cal_host_ns` — Calibrated host `CLOCK_MONOTONIC` timestamp in nanoseconds.
// - `valid_bits` — Queue family `timestampValidBits`.
// - `period_ns` — Physical device `timestampPeriod` in nanoseconds per tick.
//
// **Returns**
//
// Mapped monotonic host timestamp in nanoseconds, or `-1` when calibration metadata is invalid.
fn map_calibrated_gpu_ns(
  tick: u64,
  cal_dev: u64,
  cal_host_ns: i64,
  valid_bits: u32,
  period_ns: f32,
) -> i64 {
  let mask = timestamp_mask(valid_bits);
  guard mask != 0 && period_ns > 0.0 && cal_host_ns >= 0 else { return -1; }

  let raw_diff = (tick - cal_dev) & mask;
  let signed_ticks: i64 = if valid_bits >= TIMESTAMP_MAX_BITS {
    raw_diff as! i64
  } else {
    let sign_bit = (1 as u64) << (valid_bits - 1);
    if (raw_diff & sign_bit) != 0 {
      (raw_diff | ~mask) as! i64
    } else {
      raw_diff as! i64
    }
  };

  let offset_f = (signed_ticks as f64) * period_ns;
  let offset_ns: i64 = if offset_f >= 0.0 {
    (offset_f + 0.5) as! i64
  } else {
    (offset_f - 0.5) as! i64
  };

  let mapped = cal_host_ns + offset_ns;
  return if mapped >= 0 { mapped } else { -1 };
}

// Reads asynchronous GPU timestamps and optional calibrated clock correlation into `trace`.
//
// **Parameters**
//
// - `device` — Logical device and timestamp capabilities.
// - `pool` — Timestamp query pool written by the retired command buffer.
// - `trace` — Frame trace populated with GPU durations and calibrated host timestamps.
// - `summary` — Aggregate counters updated with timestamp and calibration outcomes.
fn resolve_gpu_timestamps(
  device: const Device&,
  pool: vk::QueryPool,
  trace: FrameTrace&,
  summary: TraceSummary&,
) {
  let caps = device.timestamps;
  guard pool != 0 && caps.valid_bits > 0 && caps.period_ns > 0.0 else { return; }

  var values = default<u64[3]>();
  var avail = default<u64[3]>();
  let status = vk::read_timestamps(device.handle, pool, 0, values, avail);

  let ok_status = status == vk::SUCCESS || status == vk::NOT_READY;
  let all_avail = avail[0] != 0 && avail[1] != 0 && avail[2] != 0;
  guard ok_status && all_avail else {
    summary.gpu_ts_missed += 1;
    return;
  }

  trace.gpu_avail = true;
  trace.gpu_upload_ns = timestamp_delta_ns(values[0], values[1], caps.valid_bits, caps.period_ns);
  trace.gpu_draw_ns = timestamp_delta_ns(values[1], values[2], caps.valid_bits, caps.period_ns);
  trace.gpu_total_ns = timestamp_delta_ns(values[0], values[2], caps.valid_bits, caps.period_ns);
  summary.gpu_ts_ok += 1;

  if !caps.calibrated || caps.cal_fn == 0 { return; }

  var cal_dev: u64 = 0;
  var cal_host: u64 = 0;
  var cal_max_dev: u64 = 0;
  let cal_status = vk::get_calibrated_timestamps(device.handle, caps.cal_fn, cal_dev, cal_host, cal_max_dev);

  guard cal_status == vk::SUCCESS && cal_host <= MAX_SIGNED_NS else {
    summary.cal_failed += 1;
    return;
  }

  let host_ns = cal_host as i64;
  trace.gpu_start_ns = map_calibrated_gpu_ns(values[0], cal_dev, host_ns, caps.valid_bits, caps.period_ns);
  trace.gpu_end_ns = map_calibrated_gpu_ns(values[2], cal_dev, host_ns, caps.valid_bits, caps.period_ns);
  trace.cal_dev_ns = if cal_max_dev <= MAX_SIGNED_NS { cal_max_dev as i64 } else { -1 };
  trace.cal_ok = trace.gpu_start_ns >= 0 && trace.gpu_end_ns >= 0;

  if trace.cal_ok {
    summary.cal_ok += 1;
  } else {
    summary.cal_failed += 1;
  }
}

// Emits GPU timestamp and calibration capabilities once when tracing starts.
//
// **Parameters**
//
// - `caps` — Detected device timestamp capabilities.
// - `trace_bytes` — Running observer output byte counter.
fn emit_trace_caps(caps: const TimestampCaps&, trace_bytes: u64&) {
  let period_ps: u64 = if caps.period_ns > 0.0 {
    (caps.period_ns * 1000.0 + 0.5) as! u64
  } else {
    0
  };

  let cal_ext = if !caps.calibrated {
    "none"
  } else if caps.cal_is_khr {
    "khr"
  } else {
    "ext"
  };

  trace_bytes += log::write_record("trace_caps") {
    it.flag("gpu_ts", caps.valid_bits > 0 && caps.period_ns > 0.0)
      .uint("valid_bits", caps.valid_bits)
      .uint("period_ps", period_ps)
      .flag("calibrated", caps.calibrated)
      .str("cal_ext", cal_ext)
      .str("cal_domain", if caps.calibrated { "monotonic" } else { "none" });
  };
}

// Emits one swapchain generation record whenever the nested swapchain is opened or resized.
//
// **Parameters**
//
// - `info` — Swapchain generation, extent, format, and creation duration.
// - `trace_bytes` — Running observer output byte counter.
fn emit_trace_output(info: OutputTrace, trace_bytes: u64&) {
  trace_bytes += log::write_record("trace_output") {
    it.uint("out_gen", info.out_gen)
      .uint("width", info.width)
      .uint("height", info.height)
      .uint("images", info.images)
      .int("format", info.format)
      .int("recreate_ns", info.recreate_ns);
  };
}

// Emits one atomic single-write joined record for a completed frame.
//
// **Parameters**
//
// - `t` — Completed host and GPU stage measurements.
// - `trace_bytes` — Running observer output byte counter.
fn emit_frame_trace(t: const FrameTrace&, trace_bytes: u64&) {
  let kind = if !t.handoff.active {
    "redraw"
  } else if t.handoff.is_clear {
    "clear"
  } else {
    "commit"
  };

  trace_bytes += log::write_record("trace_frame") {
    it.str("kind", kind)
      .uint("out_gen", t.out_gen)
      .uint("frame", t.frame)
      .uint("commit", t.commit)
      .uint("image", t.image)
      .uint("prev", t.prev)
      .int("slot", t.slot)
      .uint("gen", t.gen)
      .int("cleared", t.cleared)
      .int("drawn", t.drawn)
      .int("bytes", t.handoff.commit.copied_bytes)
      .int("input", t.handoff.commit.read_bytes)
      .flag("direct", t.direct)
      .int("upload", t.upload_bytes)
      .uint("replaced", t.handoff.replaced)
      .int("arrival_ns", t.handoff.commit.arrival_ns)
      .int("fstat_ns", t.handoff.commit.fstat_ns)
      .int("alloc_ns", t.handoff.commit.alloc_ns)
      .int("pread_ns", t.handoff.commit.pread_ns)
      .int("release_ns", t.handoff.commit.release_ns)
      .int("latch_ns", t.handoff.latch_ns)
      .int("qcopy_ns", t.handoff.qcopy_ns)
      .int("enqueue_ns", t.handoff.enqueue_ns)
      .int("wake_ns", t.wake_ns)
      .int("retire_prev_ns", t.acquisition.retire_prev_ns)
      .int("recreate_ns", t.acquisition.recreate_ns)
      .int("dequeue_ns", t.dequeue_ns)
      .int("qpoll_ns", 0)
      .int("tex_close_ns", t.tex_close_ns)
      .int("tex_alloc_ns", t.tex_alloc_ns)
      .int("stage_ns", t.stage_ns)
      .uint("retries", t.acquisition.acq_retries)
      .int("retry_wait_ns", t.acquisition.acq_retry_wait_ns)
      .int("acq_call_ns", t.acquisition.acq_call_ns)
      .int("acq_fence_ns", t.acquisition.acq_fence_ns)
      .int("record_ns", t.record_ns)
      .int("submit_call_ns", t.submit_call_ns)
      .int("submit_ns", t.submit_ns)
      .int("render_fence_ns", t.render_fence_ns)
      .int("observed_ns", t.observed_ns)
      .flag("gpu_avail", t.gpu_avail)
      .int("gpu_upload_ns", t.gpu_upload_ns)
      .int("gpu_draw_ns", t.gpu_draw_ns)
      .int("gpu_total_ns", t.gpu_total_ns)
      .flag("cal_ok", t.cal_ok)
      .int("cal_dev_ns", t.cal_dev_ns)
      .int("gpu_start_ns", t.gpu_start_ns)
      .int("gpu_end_ns", t.gpu_end_ns);
  };
}

// Emits final frame-trace counters and byte volume on renderer teardown.
//
// **Parameters**
//
// - `summary` — Final aggregate counts.
fn emit_trace_summary(summary: const TraceSummary&) {
  let _ = log::write_record("trace_summary") {
    it.uint("submitted", summary.frames_submitted)
      .uint("completed", summary.frames_completed)
      .uint("unresolved", summary.frames_unresolved)
      .uint("retries", summary.acquire_retries)
      .uint("replaced", summary.replaced_total)
      .uint("gpu_ts_ok", summary.gpu_ts_ok)
      .uint("gpu_ts_missed", summary.gpu_ts_missed)
      .uint("cal_ok", summary.cal_ok)
      .uint("cal_failed", summary.cal_failed)
      .uint("trace_bytes", summary.trace_bytes);
  };
}
