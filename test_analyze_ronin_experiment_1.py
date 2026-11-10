"""Regression checks for observed sync events (synthetic fixtures, no nodes)."""
import csv
import json
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace

from analyze_ronin_experiment_1 import finalize


class SyncEventsTest(unittest.TestCase):
    def analyze(self, events):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            (base / "victim").mkdir()
            (base / "peer_manifest.csv").write_text(
                "peer_id,label,cohort,role\n" + "abcd" * 16 + ",evil-01,db,malicious\n"
            )
            (base / "victim/console.log").write_text(events)
            (base / "sync_height.csv").touch()
            (base / "peer_counts.csv").touch()
            finalize(SimpleNamespace(
                runtime_dir=base, out_dir=base, duration=70,
                start_epoch=datetime(2026, 11, 7, tzinfo=timezone.utc).timestamp(),
            ))
            with (base / "sync_attempts.csv").open(newline="") as source:
                return list(csv.DictReader(source))

    def test_native_json_timestamps_and_outcome(self):
        events = [
            {"t": "2026-11-07T00:00:00.123456789Z", "msg": "[DL-ATTACK-EXP] sync_start", "peer": "abcd" * 16, "td": "10000001"},
            {"t": "2026-11-07T00:01:00.124456789Z", "msg": "[DL-ATTACK-EXP] sync_end", "peer": "abcd" * 16, "err": "timeout"},
        ]
        rows = self.analyze("\n".join(map(json.dumps, events)))
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["sync_outcome"], "timeout")
        self.assertAlmostEqual(float(rows[0]["sync_start_seconds"]), .123, places=3)
        self.assertAlmostEqual(float(rows[0]["sync_end_seconds"]), 60.124, places=3)

    def test_same_millisecond_order_and_short_peer_id(self):
        rows = self.analyze(
            't=2026-11-07T00:00:01.000Z [DL-ATTACK-EXP] sync_start peer=abcdabcdabcdabcd td=10000001\n'
            't=2026-11-07T00:00:01.000Z [DL-ATTACK-EXP] sync_end peer=abcdabcdabcdabcd err="timeout"\n'
            't=2026-11-07T00:01:01.000Z [DL-ATTACK-EXP] sync_start peer=abcdabcdabcdabcd td=10000001\n'
        )
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["peer_id"], "abcd" * 16)
        self.assertEqual(rows[0]["sync_outcome"], "timeout")
        self.assertEqual(rows[0]["sync_start_seconds"], rows[0]["sync_end_seconds"])
        self.assertEqual(rows[1]["sync_outcome"], "pending")
        self.assertEqual(rows[1]["attempt"], "2")

    def test_shutdown_outside_window_is_pending(self):
        rows = self.analyze(
            't=2026-11-07T00:01:00.000Z [DL-ATTACK-EXP] sync_start peer=abcdabcdabcdabcd td=10000001\n'
            't=2026-11-07T00:01:10.100Z [DL-ATTACK-EXP] sync_end peer=abcdabcdabcdabcd err="block download canceled (requested)"\n'
        )
        self.assertEqual(rows[0]["sync_outcome"], "pending")
        self.assertEqual(rows[0]["sync_end_seconds"], "")

    def test_real_cancellation_within_window_is_kept(self):
        rows = self.analyze(
            't=2026-11-07T00:00:01.000Z [DL-ATTACK-EXP] sync_start peer=abcdabcdabcdabcd td=10000001\n'
            't=2026-11-07T00:00:11.000Z [DL-ATTACK-EXP] sync_end peer=abcdabcdabcdabcd err="block download canceled (requested)"\n'
        )
        self.assertEqual(rows[0]["sync_outcome"], "canceled")

    def test_unknown_peer_is_rejected(self):
        with self.assertRaises(SystemExit):
            self.analyze('t=2026-11-07T00:00:01.000Z [DL-ATTACK-EXP] sync_start peer=deadbeef td=10000001\n')


if __name__ == "__main__":
    unittest.main()
