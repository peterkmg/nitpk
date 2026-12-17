// Per-frame nested latency attribution, asynchronous GPU timestamps, and trace output.
namespace render;

import os;
import std;

import native.vulkan;
import src.log.log;
import src.scene.latch;

namespace vk = vulkan;

const TRACE_BUF_CAP: i64 = 1536;
const TRACE_TEXT_CAP: i64 = 1535;
const TIMESTAMP_QUERIES: u32 = 3;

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

// Host submission and presentation timings recorded for one queued frame.
struct PresentTiming {
  index: u32 = 0,
  prev_rev: u64 = 0,
  submit_call_ns: i64 = 0,
  submit_ns: i64 = 0,
  present_call_ns: i64 = 0,
  present_res: i32 = 0,
}

// Complete joined host and GPU stage measurements for one nested presentation.
struct FrameTrace {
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
  handoff: scene::HandoffTrace = scene::HandoffTrace {},
  wake_ns: i64 = 0,
  retire_prev_ns: i64 = 0,
  recreate_ns: i64 = 0,
  dequeue_ns: i64 = 0,
  qpoll_ns: i64 = 0,
  tex_close_ns: i64 = 0,
  tex_alloc_ns: i64 = 0,
  stage_ns: i64 = 0,
  acq_retries: u64 = 0,
  acq_retry_start_ns: i64 = 0,
  acq_retry_wait_ns: i64 = 0,
  acq_call_ns: i64 = 0,
  acq_fence_ns: i64 = 0,
  record_ns: i64 = 0,
  submit_call_ns: i64 = 0,
  submit_ns: i64 = 0,
  present_call_ns: i64 = 0,
  present_res: i32 = 0,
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
  if valid_bits >= 64 { return 0xFFFFFFFFFFFFFFFF; }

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
  guard scaled >= 0.0 && scaled < 9223372036854774784.0 else { return -1; }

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
  tick: u64, cal_dev: u64, cal_host_ns: i64, valid_bits: u32, period_ns: f32,
) -> i64 {
  let mask = timestamp_mask(valid_bits);
  guard mask != 0 && period_ns > 0.0 && cal_host_ns >= 0 else { return -1; }

  let raw_diff = (tick - cal_dev) & mask;
  let signed_ticks: i64 = if valid_bits >= 64 {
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
  device: const Device&, pool: vk::QueryPool, trace: FrameTrace&, summary: TraceSummary&,
) {
  let caps = device.timestamps;
  guard pool != 0 && caps.valid_bits > 0 && caps.period_ns > 0.0 else { return; }

  var values: u64[3] = [0; 3];
  var avail: u64[3] = [0; 3];
  let status = vk::read_timestamps(device.handle, pool, 0, values, avail);

  guard (status == vk::SUCCESS || status == vk::NOT_READY)
    && avail[0] != 0 && avail[1] != 0 && avail[2] != 0 else {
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

  guard cal_status == vk::SUCCESS && cal_host <= 0x7FFFFFFFFFFFFFFF else {
    summary.cal_failed += 1;
    return;
  }

  let host_ns = cal_host as i64;
  trace.gpu_start_ns = map_calibrated_gpu_ns(values[0], cal_dev, host_ns, caps.valid_bits, caps.period_ns);
  trace.gpu_end_ns = map_calibrated_gpu_ns(values[2], cal_dev, host_ns, caps.valid_bits, caps.period_ns);
  trace.cal_dev_ns = if cal_max_dev <= 0x7FFFFFFFFFFFFFFF { cal_max_dev as i64 } else { -1 };
  trace.cal_ok = trace.gpu_start_ns >= 0 && trace.gpu_end_ns >= 0;

  if trace.cal_ok {
    summary.cal_ok += 1;
  } else {
    summary.cal_failed += 1;
  }
}

// Appends text safely into a stack trace buffer, clipping before the final newline slot.
fn trace_append(buf: u8[..1536]&, text: const u8[:]) {
  let avail = TRACE_TEXT_CAP - buf.len;
  guard avail > 0;
  buf.append(text[..min(text.len, avail)]);
}

// Appends ` key=val` for a string field into the trace buffer.
fn trace_str(buf: u8[..1536]&, key: const u8[:], val: const u8[:]) {
  trace_append(buf, " ");
  trace_append(buf, key);
  trace_append(buf, "=");
  trace_append(buf, val);
}

// Appends ` key=val` for a signed integer field into the trace buffer.
fn trace_int(buf: u8[..1536]&, key: const u8[:], val: i64) {
  var tmp: u8[..32] = [];
  format(tmp, val);
  trace_str(buf, key, tmp);
}

// Appends ` key=val` for an unsigned integer field into the trace buffer.
fn trace_uint(buf: u8[..1536]&, key: const u8[:], val: u64) {
  var tmp: u8[..32] = [];
  format(tmp, val);
  trace_str(buf, key, tmp);
}

// Appends ` key=true|false` into the trace buffer.
fn trace_flag(buf: u8[..1536]&, key: const u8[:], val: bool) {
  trace_str(buf, key, if val { "true" } else { "false" });
}

// Flushes a single newline-terminated trace line to stderr and charges its byte length.
fn trace_flush(buf: u8[..1536]&, trace_bytes: u64&) {
  buf.push('\n');
  write_stderr(buf);
  trace_bytes += buf.len as u64;
}

// Emits GPU timestamp and calibration capabilities once when tracing opens a nested presenter.
//
// **Parameters**
//
// - `caps` — Detected device timestamp capabilities.
// - `trace_bytes` — Running observer output byte counter.
fn emit_trace_caps(caps: const TimestampCaps&, trace_bytes: u64&) {
  var buf: u8[..1536] = [];
  trace_append(buf, "trace_caps");
  trace_flag(buf, "gpu_ts", caps.valid_bits > 0 && caps.period_ns > 0.0);
  trace_uint(buf, "valid_bits", caps.valid_bits);

  let period_ps: u64 = if caps.period_ns > 0.0 {
    (caps.period_ns * 1000.0 + 0.5) as! u64
  } else {
    0
  };
  trace_uint(buf, "period_ps", period_ps);
  trace_flag(buf, "calibrated", caps.calibrated);
  trace_str(
    buf,
    "cal_ext",
    if !caps.calibrated {
      "none"
    } else if caps.cal_is_khr {
      "khr"
    } else {
      "ext"
    },
  );
  trace_str(buf, "cal_domain", if caps.calibrated { "monotonic" } else { "none" });
  trace_flush(buf, trace_bytes);
}

// Emits one swapchain generation record whenever the nested swapchain is opened or resized.
//
// **Parameters**
//
// - `info` — Swapchain generation, extent, format, and creation duration.
// - `trace_bytes` — Running observer output byte counter.
fn emit_trace_output(info: OutputTrace, trace_bytes: u64&) {
  var buf: u8[..1536] = [];
  trace_append(buf, "trace_output");
  trace_uint(buf, "out_gen", info.out_gen);
  trace_uint(buf, "width", info.width);
  trace_uint(buf, "height", info.height);
  trace_uint(buf, "images", info.images);
  trace_int(buf, "format", info.format);
  trace_int(buf, "recreate_ns", info.recreate_ns);
  trace_flush(buf, trace_bytes);
}

// Emits one atomic single-write joined record for a completed nested frame.
//
// **Parameters**
//
// - `t` — Completed host and GPU stage measurements.
// - `trace_bytes` — Running observer output byte counter.
fn emit_frame_trace(t: const FrameTrace&, trace_bytes: u64&) {
  var buf: u8[..1536] = [];
  let kind = if !t.handoff.active {
    "redraw"
  } else if t.handoff.is_clear {
    "clear"
  } else {
    "commit"
  };

  trace_append(buf, "trace_frame");
  trace_str(buf, "kind", kind);
  trace_uint(buf, "out_gen", t.out_gen);
  trace_uint(buf, "frame", t.frame);
  trace_uint(buf, "commit", t.commit);
  trace_uint(buf, "image", t.image);
  trace_uint(buf, "prev", t.prev);
  trace_int(buf, "slot", t.slot);
  trace_uint(buf, "gen", t.gen);
  trace_int(buf, "cleared", t.cleared);
  trace_int(buf, "drawn", t.drawn);
  trace_int(buf, "bytes", t.handoff.commit.copied_bytes);
  trace_int(buf, "input", t.handoff.commit.read_bytes);
  trace_flag(buf, "direct", t.direct);
  trace_int(buf, "upload", t.upload_bytes);
  trace_uint(buf, "replaced", t.handoff.replaced);
  trace_int(buf, "arrival_ns", t.handoff.commit.arrival_ns);
  trace_int(buf, "fstat_ns", t.handoff.commit.fstat_ns);
  trace_int(buf, "alloc_ns", t.handoff.commit.alloc_ns);
  trace_int(buf, "pread_ns", t.handoff.commit.pread_ns);
  trace_int(buf, "release_ns", t.handoff.commit.release_ns);
  trace_int(buf, "latch_ns", t.handoff.latch_ns);
  trace_int(buf, "qcopy_ns", t.handoff.qcopy_ns);
  trace_int(buf, "enqueue_ns", t.handoff.enqueue_ns);
  trace_int(buf, "wake_ns", t.wake_ns);
  trace_int(buf, "retire_prev_ns", t.retire_prev_ns);
  trace_int(buf, "recreate_ns", t.recreate_ns);
  trace_int(buf, "dequeue_ns", t.dequeue_ns);
  trace_int(buf, "qpoll_ns", t.qpoll_ns);
  trace_int(buf, "tex_close_ns", t.tex_close_ns);
  trace_int(buf, "tex_alloc_ns", t.tex_alloc_ns);
  trace_int(buf, "stage_ns", t.stage_ns);
  trace_uint(buf, "retries", t.acq_retries);
  trace_int(buf, "retry_wait_ns", t.acq_retry_wait_ns);
  trace_int(buf, "acq_call_ns", t.acq_call_ns);
  trace_int(buf, "acq_fence_ns", t.acq_fence_ns);
  trace_int(buf, "record_ns", t.record_ns);
  trace_int(buf, "submit_call_ns", t.submit_call_ns);
  trace_int(buf, "submit_ns", t.submit_ns);
  trace_int(buf, "present_call_ns", t.present_call_ns);
  trace_int(buf, "present_res", t.present_res);
  trace_int(buf, "render_fence_ns", t.render_fence_ns);
  trace_int(buf, "observed_ns", t.observed_ns);
  trace_flag(buf, "gpu_avail", t.gpu_avail);
  trace_int(buf, "gpu_upload_ns", t.gpu_upload_ns);
  trace_int(buf, "gpu_draw_ns", t.gpu_draw_ns);
  trace_int(buf, "gpu_total_ns", t.gpu_total_ns);
  trace_flag(buf, "cal_ok", t.cal_ok);
  trace_int(buf, "cal_dev_ns", t.cal_dev_ns);
  trace_int(buf, "gpu_start_ns", t.gpu_start_ns);
  trace_int(buf, "gpu_end_ns", t.gpu_end_ns);
  trace_flush(buf, trace_bytes);
}

// Emits final frame-trace counters and byte volume on nested presenter teardown.
//
// **Parameters**
//
// - `summary` — Final aggregate counts.
fn emit_trace_summary(summary: const TraceSummary&) {
  var buf: u8[..1536] = [];
  var ignored: u64 = 0;
  trace_append(buf, "trace_summary");
  trace_uint(buf, "submitted", summary.frames_submitted);
  trace_uint(buf, "completed", summary.frames_completed);
  trace_uint(buf, "unresolved", summary.frames_unresolved);
  trace_uint(buf, "retries", summary.acquire_retries);
  trace_uint(buf, "replaced", summary.replaced_total);
  trace_uint(buf, "gpu_ts_ok", summary.gpu_ts_ok);
  trace_uint(buf, "gpu_ts_missed", summary.gpu_ts_missed);
  trace_uint(buf, "cal_ok", summary.cal_ok);
  trace_uint(buf, "cal_failed", summary.cal_failed);
  trace_uint(buf, "trace_bytes", summary.trace_bytes);
  trace_flush(buf, ignored);
}
