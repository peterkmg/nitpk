"""Unit tests for scripts/bench.py parsing, validation, and invariant checks."""

import os
import tempfile
import unittest

import bench


class BenchHelperTests(unittest.TestCase):
    def test_parse_trace_and_summary_and_stats(self) -> None:
        trace_line = (
            "trace_frame kind=commit out_gen=1 frame=7 direct=true arrival_ns=1000000 "
            "submit_ns=1200000 gpu_start_ns=1250000 gpu_end_ns=1500000 gpu_total_ns=250000 observed_ns=1550000"
        )
        parsed = bench.parse_trace_line(trace_line)
        self.assertIsNotNone(parsed)
        assert parsed is not None
        self.assertEqual(parsed["kind"], "commit")
        self.assertEqual(parsed["frame"], 7)
        self.assertIs(parsed["direct"], True)
        self.assertEqual(parsed["gpu_end_ns"], 1500000)

        summary = bench.parse_summary_line("trace_summary submitted=10 completed=10 unresolved=0")
        self.assertEqual(summary, {"submitted": 10, "completed": 10, "unresolved": 0})

        stats = bench.parse_stats_line("nitpk stats: live_core_objects=0 live_wire_objects=0 live_fds=0")
        self.assertEqual(stats, {"live_core_objects": 0, "live_wire_objects": 0, "live_fds": 0})

    def test_summarize_frames_and_invariants(self) -> None:
        frames = [
            {"kind": "commit", "frame": 1, "arrival_ns": 0, "submit_ns": 100_000, "gpu_start_ns": 120_000, "gpu_end_ns": 5_000_000, "gpu_total_ns": 4_880_000, "observed_ns": 5_100_000},
            {"kind": "commit", "frame": 2, "arrival_ns": 1_000_000, "submit_ns": 1_200_000, "gpu_start_ns": 1_220_000, "gpu_end_ns": 1_500_000, "gpu_total_ns": 280_000, "observed_ns": 1_600_000},
            {"kind": "commit", "frame": 3, "arrival_ns": 2_000_000, "submit_ns": 2_300_000, "gpu_start_ns": 2_320_000, "gpu_end_ns": 2_700_000, "gpu_total_ns": 380_000, "observed_ns": 2_800_000},
            {"kind": "clear", "frame": 4, "arrival_ns": 3_000_000, "submit_ns": 3_100_000, "gpu_start_ns": 3_110_000, "gpu_end_ns": 3_200_000, "gpu_total_ns": 90_000, "observed_ns": 3_250_000},
        ]
        res = bench.summarize_frames(frames, warmup=1)
        self.assertEqual(res["frames"], 2)
        self.assertEqual(res["calibrated"], 2)
        self.assertEqual(res["observed"], 2)
        self.assertAlmostEqual(float(res["p50_ms"]), 0.6, places=3)
        self.assertAlmostEqual(float(res["max_ms"]), 0.7, places=3)
        self.assertEqual(res["over_1ms"], 0)

        # Missing required leak counters must fail verify_invariants.
        with self.assertRaises(RuntimeError):
            bench.verify_invariants({"submitted": 2, "completed": 2, "unresolved": 0}, {"batches": 1}, "", False)

        # Validation error on stdout/stderr must fail when validate=True.
        clean_stats = {k: 0 for k in bench.REQUIRED_LEAK_KEYS}
        with self.assertRaises(RuntimeError):
            bench.verify_invariants({"submitted": 2, "completed": 2, "unresolved": 0}, clean_stats, "SYNC-HAZARD", True)

    def test_validate_args_and_no_fd_leak_on_missing_binary(self) -> None:
        with self.assertRaises(ValueError):
            bench.validate_args("1280x720", ["bogus"], 1, 10, 2, "bench")
        with self.assertRaises(ValueError):
            bench.validate_args("0x720", ["full"], 1, 10, 2, "bench")
        with self.assertRaises(ValueError):
            bench.validate_args("1280x720", ["full"], 1, 4, 4, "bench")

        before = len(os.listdir("/proc/self/fd"))
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(FileNotFoundError):
                with bench.open_compositor("/nonexistent/nitpk-missing", "1280x720", tmp, "wayland-x", False):
                    pass
        after = len(os.listdir("/proc/self/fd"))
        self.assertEqual(before, after)


if __name__ == "__main__":
    unittest.main()
