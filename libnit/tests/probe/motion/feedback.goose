// Per-commit evidence kept in memory until the observation cutoff.
namespace motion;

import binary;
import dictionary;
import std;

enum Outcome {
  Unavailable,
  Outstanding,
  Presented,
  Discarded,
}

// Callback times are opaque milliseconds. Only the advertised clock can time presentation.
struct Sample {
  x: i32,
  callback_ms: i64 = -1,
  commit_ns: i64 = -1,
  feedback: u32 = 0,
  outcome: Outcome = Outcome.Unavailable,
  output: u32 = 0,
  presented_ns: i64 = -1,
  refresh_ns: u32 = 0,
  sequence: u64 = 0,
  flags: u32 = 0,
}

// Feedback can outlive the paced frame and complete out of order.
root struct Run {
  shm: u32 = 0,
  presentation: u32 = 0,
  clock_id: i64 = -1,
  outputs: u32[>..] = [],
  callback: u32 = 0,
  samples: Sample[>..] = [],
  pending: dictionary<u32, i64> = dictionary<u32, i64> {},
  presented: i64 = 0,
  discarded: i64 = 0,
}

// Decodes a terminal presentation event without overflowing a nanosecond timestamp.
//
// **Parameters**
//
// - `sample` — Commit receiving the event.
// - `reader` — Presented event payload.
//
// **Returns**
//
// True on a complete timestamp and metadata, false for invalid data.
fn presented(sample: Sample&, reader: binary::Reader&) -> bool {
  var words = default<u32[7]>();
  for &word in words {
    let value, ok = reader.read_u32le();
    guard ok else { return false; }
    word = value;
  }
  let seconds = (words[0] as u64 << 32) | words[1];
  let nanos = words[2];
  guard wire::expect_empty(reader)
    && nanos < 1_000_000_000
    && seconds <= (0x7fffffffffffffff - nanos as u64) / 1_000_000_000 else { return false; }

  sample.presented_ns = (seconds * 1_000_000_000 + nanos) as i64;
  sample.refresh_ns = words[3];
  sample.sequence = (words[4] as u64 << 32) | words[5];
  sample.flags = words[6];
  sample.outcome = Outcome.Presented;
  return true;
}

// Matches one event to a live feedback object and retires it only on a terminal event.
//
// **Parameters**
//
// - `run` — Collected samples.
// - `index` — Index of the matched sample.
// - `op` — Feedback opcode.
// - `reader` — Event payload.
//
// **Returns**
//
// True on sync_output, presented or discarded, false on malformed input.
fn feedback_event(run: Run&, index: i64, op: u16, reader: binary::Reader&) -> bool {
  let sample .= run.samples[index];
  match op {
    wp::PRESENTATION_FEEDBACK_EVT_SYNC_OUTPUT => {
      let output, ok = reader.read_u32le();
      guard ok && wire::expect_empty(reader) && position(run.outputs, output) >= 0 else { return false; }
      sample.output = output;
      return true;
    },
    wp::PRESENTATION_FEEDBACK_EVT_PRESENTED => {
      guard sample.presented(reader) else { return false; }
      run.presented += 1;
    },
    wp::PRESENTATION_FEEDBACK_EVT_DISCARDED => {
      guard wire::expect_empty(reader) else { return false; }
      sample.outcome = Outcome.Discarded;
      run.discarded += 1;
    },
    _ => { return false; },
  }
  run.pending.remove(sample.feedback);
  return true;
}

// Computes the interval only for ordered timestamps on the presentation clock.
//
// **Parameters**
//
// - `sample` — One content commit.
//
// **Returns**
//
// Elapsed nanoseconds, or -1 for absent, unreadable or reversed timestamps.
fn latency_ns(sample: const Sample&) -> i64 {
  guard sample.commit_ns >= 0 && sample.presented_ns >= sample.commit_ns else { return -1; }
  return sample.presented_ns - sample.commit_ns;
}

// Prints machine-readable records after pacing ends, including partial runs.
//
// **Parameters**
//
// - `run` — Final samples and capability information.
fn report(run: Run&) {
  print(
    "fixture=shm-square-v1 width=",
    WIDTH,
    " height=",
    HEIGHT,
    " side=",
    SIDE,
    " step=",
    STEP,
    " presentation=",
    run.presentation != 0,
    " clock_id=",
    run.clock_id
  );
  var timed: i64 = 0;
  for sample, index in run.samples {
    let status = match sample.outcome {
      Unavailable => "unavailable",
      Outstanding => "outstanding",
      Presented => "presented",
      Discarded => "discarded",
    };
    let latency = sample.latency_ns();
    if latency >= 0 { timed += 1; }
    print(
      "sample=",
      index + 1,
      " x=",
      sample.x,
      " callback_ms=",
      sample.callback_ms,
      " feedback=",
      status,
      " output=",
      sample.output,
      " commit_ns=",
      sample.commit_ns,
      " presented_ns=",
      sample.presented_ns,
      " latency_ns=",
      latency,
      " refresh_ns=",
      sample.refresh_ns,
      " sequence=",
      sample.sequence,
      " flags=",
      sample.flags
    );
  }
  print("commits=", run.samples.len, " callbacks=", run.samples.len - (if run.callback == 0 { 0 } else { 1 }),
    " presented=", run.presented, " discarded=", run.discarded,
    " outstanding=", run.pending.count, " timed=", timed);
}
