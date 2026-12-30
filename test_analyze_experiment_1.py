"""Regression checks for BSC Experiment 1 events and peer-count merging."""
import csv
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace

from analyze_experiment_1 import finalize


class EventMergeTest(unittest.TestCase):
    def analyze(self, events, snapshots=None):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            runtime = base / "runtime"
            out = base / "out"
            (runtime / "victim").mkdir(parents=True)
            out.mkdir()
            peer_id = "abcd" * 16
            (runtime / "peer_manifest.csv").write_text(
                "peer_id,label,cohort,role\n" + peer_id + ",evil-01,active,malicious\n"
            )
            (runtime / "victim/bsc.log.2026-11-07").write_text(events.replace("{peer}", peer_id))
            (out / "sync_height.csv").touch()
            header = "elapsed_seconds,total_peers,inbound_peers,outbound_peers,honest_peers,malicious_peers,max_peers\n"
            rows = snapshots if snapshots is not None else "0,0,0,0,0,0,50\n1,1,1,0,1,0,50\n"
            (out / "peer_counts.csv").write_text(header + rows)
            args = SimpleNamespace(
                runtime_dir=runtime, out_dir=out, duration=70,
                start_epoch=datetime(2026, 11, 7, tzinfo=timezone.utc).timestamp(),
            )
            finalize(args)
            first = (out / "peer_counts.csv").read_text()
            first_attempts = (out / "sync_attempts.csv").read_text()
            finalize(args)
            self.assertEqual(first, (out / "peer_counts.csv").read_text())
            self.assertEqual(first_attempts, (out / "sync_attempts.csv").read_text())
            with (out / "sync_attempts.csv").open(newline="") as source:
                attempts = list(csv.DictReader(source))
            with (out / "peer_counts.csv").open(newline="") as source:
                counts = list(csv.DictReader(source))
            return attempts, counts

    def test_peer_events_merge_and_rerun_is_idempotent(self):
        events = (
            't=11-07|00:00:01.000 lvl=info msg="[DL-ATTACK-EXP] p2p_peer_added" peer={peer} dir=inbound peercount=1\n'
            't=11-07|00:00:01.000 lvl=info msg="[DL-ATTACK-EXP] sync_start" peer={peer} td=10000001\n'
            't=11-07|00:00:31.000 lvl=info msg="[DL-ATTACK-EXP] sync_end" peer={peer} err="timeout"\n'
            't=11-07|00:00:32.000 lvl=info msg="[DL-ATTACK-EXP] p2p_peer_removed" peer={peer} dir=inbound peercount=0\n'
        )
        attempts, counts = self.analyze(events)
        self.assertEqual(len(attempts), 1)
        self.assertEqual(attempts[0]["sync_outcome"], "timeout")
        self.assertEqual(attempts[0]["sync_start_seconds"], "1.0")
        self.assertEqual(attempts[0]["sync_end_seconds"], "31.0")
        self.assertIn("1.000", [row["elapsed_seconds"] for row in counts])
        self.assertIn("32.000", [row["elapsed_seconds"] for row in counts])

if __name__ == "__main__":
    unittest.main()
