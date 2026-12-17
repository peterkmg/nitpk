"""Unit tests for scripts/bench.py parsing and aggregation helpers."""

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

    def test_summarize_frames_and_percentile(self) -> None:
        frames = [
            {"kind": "commit", "frame": 1, "arrival_ns": 0, "submit_ns": 100_000, "gpu_start_ns": 120_000, "gpu_end_ns": 5_000_000, "gpu_total_ns": 4_880_000},
            {"kind": "commit", "frame": 2, "arrival_ns": 1_000_000, "submit_ns": 1_200_000, "gpu_start_ns": 1_220_000, "gpu_end_ns": 1_500_000, "gpu_total_ns": 280_000},
            {"kind": "commit", "frame": 3, "arrival_ns": 2_000_000, "submit_ns": 2_300_000, "gpu_start_ns": 2_320_000, "gpu_end_ns": 2_700_000, "gpu_total_ns": 380_000},
            {"kind": "clear", "frame": 4, "arrival_ns": 3_000_000, "submit_ns": 3_100_000, "gpu_start_ns": 3_110_000, "gpu_end_ns": 3_200_000, "gpu_total_ns": 90_000},
        ]
        res = bench.summarize_frames(frames, warmup=1)
        self.assertEqual(res["frames"], 2)
        self.assertEqual(res["calibrated"], 2)
        self.assertAlmostEqual(float(res["p50_ms"]), 0.6, places=3)
        self.assertAlmostEqual(float(res["max_ms"]), 0.7, places=3)
        self.assertEqual(res["over_1ms"], 0)


if __name__ == "__main__":
    unittest.main()
