#!/usr/bin/env python3
"""Collect chart-ready Ronin Experiment 1 CSVs and derive sync attempts."""

import argparse
import csv
import json
import os
import re
import sys
import time
from collections import defaultdict, deque
from datetime import datetime
from pathlib import Path
from urllib.error import URLError
from urllib.request import Request, urlopen


DEPLOY = Path(__file__).resolve().parent
ROOT = DEPLOY.parent
RUNTIME = Path(os.environ.get("RONIN_EXPERIMENT_1_RUNTIME_DIR", DEPLOY / ".local/ronin_experiment_1"))
RPCS = {"consensus": 8545, "normal_sync": 8665, "victim": 8645}
LOG_TIME = re.compile(r"(?:t=|\[)(?P<stamp>\d{2}-\d{2}\|\d{2}:\d{2}:\d{2}(?:\.\d+)?|\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{4})?)(?:\])?")
SYNC_EVENT = re.compile(r'(?:msg=")?\[DL-ATTACK-EXP\] (?P<event>sync_candidate|sync_start|sync_end|p2p_peer_added|p2p_peer_removed)')
KV = re.compile(r'(?P<key>[A-Za-z][A-Za-z0-9_]*)=(?P<value>"[^"]*"|[^\s]+)')


def rpc(port, method, params=None, timeout=2):
    payload = json.dumps({"jsonrpc": "2.0", "method": method, "params": params or [], "id": 1}).encode()
    request = Request(f"http://127.0.0.1:{port}", data=payload, headers={"Content-Type": "application/json"})
    with urlopen(request, timeout=timeout) as response:
        result = json.loads(response.read())
    if "error" in result:
        raise RuntimeError(result["error"].get("message", "RPC error"))
    return result.get("result")


def node_height(port):
    value = rpc(port, "eth_blockNumber")
    return int(value, 16) if isinstance(value, str) and value.startswith("0x") else ""


def read_manifest(path):
    peers = {}
    with Path(path).open(newline="") as source:
        for row in csv.DictReader(source):
            peers[row["peer_id"].lower().removeprefix("0x")] = row
    return peers


def peer_snapshot(manifest):
    peers = rpc(RPCS["victim"], "admin_peers") or []
    normalized = {}
    for peer in peers:
        peer_id = str(peer.get("id", "")).lower().removeprefix("0x")
        if not peer_id:
            continue
        networks = peer.get("networks") or []
        network = networks[0] if networks else (peer.get("network") or {})
        info = manifest.get(peer_id, {})
        normalized[peer_id] = {
            "label": info.get("label", "unclassified"),
            "cohort": info.get("cohort", "unclassified"),
            "role": info.get("role", "unclassified"),
            "direction": "inbound" if network.get("inbound") else "outbound",
        }
    return normalized


def resolve_peer_id(raw_id, manifest):
    peer_id = raw_id.lower().removeprefix("0x")
    if peer_id in manifest:
        return peer_id
    candidates = [full_id for full_id in manifest if full_id.startswith(peer_id)] if peer_id else []
    if len(candidates) != 1:
        raise SystemExit(f"unmapped or ambiguous peer ID: {peer_id}")
    return candidates[0]


def resolve_p2p_peer_id(raw_id, manifest):
    """Map a p2p event peer ID but keep unknown peers as unclassified."""
    peer_id = raw_id.lower().removeprefix("0x")
    if peer_id in manifest:
        return peer_id
    candidates = [full_id for full_id in manifest if full_id.startswith(peer_id)] if peer_id else []
    return candidates[0] if len(candidates) == 1 else peer_id


def collect(args):
    out_dir = Path(args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    manifest = read_manifest(Path(args.runtime_dir) / "peer_manifest.csv")
    started_wall = float(args.start_epoch)
    started_mono = time.monotonic() - max(0, time.time() - started_wall)
    height_path = out_dir / "sync_height.csv"
    counts_path = out_dir / "peer_counts.csv"
    height_fields = ["elapsed_seconds", "consensus_height", "normal_sync_height", "victim_height"]
    count_fields = [
        "elapsed_seconds", "total_peers", "inbound_peers", "outbound_peers",
        "honest_peers", "malicious_peers", "max_peers",
    ]
    sample_count = 0
    next_tick = started_mono
    (out_dir / "logs").mkdir(exist_ok=True)

    with height_path.open("w", newline="") as height_file, counts_path.open("w", newline="") as count_file:
        height_writer = csv.DictWriter(height_file, fieldnames=height_fields)
        count_writer = csv.DictWriter(count_file, fieldnames=count_fields)
        height_writer.writeheader()
        count_writer.writeheader()
        while True:
            elapsed = min(args.duration, max(0, int(time.time() - started_wall)))
            heights = {"elapsed_seconds": elapsed}
            for role, port in RPCS.items():
                try:
                    heights[f"{role}_height"] = node_height(port)
                except (URLError, TimeoutError, OSError, ValueError, RuntimeError, json.JSONDecodeError):
                    heights[f"{role}_height"] = ""
            height_writer.writerow(heights)
            height_file.flush()

            try:
                current = peer_snapshot(manifest)
                available = True
            except (URLError, TimeoutError, OSError, ValueError, RuntimeError, json.JSONDecodeError):
                current = None
                available = False
            row = {field: "" for field in count_fields}
            row.update({"elapsed_seconds": elapsed, "max_peers": args.max_peers})
            if available:
                for field in count_fields:
                    if field not in ("elapsed_seconds", "max_peers"):
                        row[field] = 0
                counts = defaultdict(int)
                for peer in current.values():
                    if peer["role"] in ("honest", "malicious"):
                        counts[f"{peer['cohort']}_{peer['role']}_peers"] += 1
                        counts[f"{peer['role']}_peers"] += 1
                    else:
                        counts["unclassified_peers"] += 1
                    counts[f"{peer['direction']}_peers"] += 1
                for field in count_fields:
                    if field in counts:
                        row[field] = counts[field]
                row["total_peers"] = len(current)

            count_writer.writerow(row)
            count_file.flush()
            sample_count += 1

            if elapsed >= args.duration:
                break
            next_tick += 1
            time.sleep(max(0, next_tick - time.monotonic()))

    if sample_count < args.duration * 0.9:
        raise SystemExit(f"incomplete sampling: {sample_count} rows for {args.duration}s")
    with counts_path.open(newline="") as source:
        count_rows = list(csv.DictReader(source))
    available_samples = sum(row.get("total_peers", "") != "" for row in count_rows)
    if available_samples < args.duration * 0.8:
        raise SystemExit(f"victim peer RPC available for only {available_samples}/{args.duration + 1} samples")
    if not any(int(row["total_peers"]) > 0 for row in count_rows if row["total_peers"] != ""):
        raise SystemExit("invalid environment: victim never established a peer connection")
    for row in count_rows:
        if row["total_peers"] == "":
            continue
        total = int(row["total_peers"])
        if total != int(row["honest_peers"]) + int(row["malicious_peers"]):
            raise SystemExit("invalid environment: unclassified victim peer")
        if total != int(row["inbound_peers"]) + int(row["outbound_peers"]) or total > args.max_peers:
            raise SystemExit("invalid environment: inconsistent peer counts")
    with height_path.open(newline="") as source:
        height_rows = list(csv.DictReader(source))
    for role in RPCS:
        heights = [int(row[f"{role}_height"]) for row in height_rows if row[f"{role}_height"] != ""]
        if len(heights) < args.duration * 0.9 or height_rows[-1][f"{role}_height"] == "":
            raise SystemExit(f"insufficient height observations for {role}")
        if role != "victim" and (heights[0] <= 0 or heights[-1] <= heights[0]):
            raise SystemExit(f"invalid environment: {role} did not advance during the window")
    print(f"Collected {sample_count} chart samples")


def event_elapsed(line, started_epoch, duration):
    if line.lstrip().startswith("{"):
        record = json.loads(line)
        stamp_epoch = datetime.fromisoformat(record["t"].replace("Z", "+00:00")).timestamp()
        seconds = stamp_epoch - started_epoch
        return max(0.0, seconds) if -2 <= seconds <= duration else None
    match = LOG_TIME.search(line)
    if not match:
        return None
    raw_stamp = match.group("stamp")
    if "T" in raw_stamp:
        try:
            parsed = datetime.fromisoformat(raw_stamp.replace("Z", "+00:00"))
            stamp_epoch = parsed.timestamp()
        except ValueError:
            return None
        seconds = stamp_epoch - started_epoch
    else:
        local_start = datetime.fromtimestamp(started_epoch).astimezone()
        stamp = f"{local_start.year}-{raw_stamp}"
        fmt = "%Y-%m-%d|%H:%M:%S.%f" if "." in stamp else "%Y-%m-%d|%H:%M:%S"
        try:
            parsed = datetime.strptime(stamp, fmt).astimezone()
        except ValueError:
            return None
        candidates = [parsed.replace(year=parsed.year + offset) for offset in (-1, 0, 1)]
        seconds = min(candidates, key=lambda item: abs(item.timestamp() - started_epoch)).timestamp() - started_epoch
    if seconds < -2 or seconds > duration:
        return None
    return max(0.0, seconds)


def fields_from_log(line):
    if line.lstrip().startswith("{"):
        return {k: str(v) if v is not None else "" for k, v in json.loads(line).items()}
    return {item.group("key"): item.group("value").strip('"') for item in KV.finditer(line)}


def read_count_rows(path):
    with Path(path).open(newline="") as source:
        return list(csv.DictReader(source))


def write_count_rows(path, rows):
    fields = [
        "elapsed_seconds", "total_peers", "inbound_peers", "outbound_peers",
        "honest_peers", "malicious_peers", "max_peers",
    ]
    with Path(path).open("w", newline="") as output:
        writer = csv.DictWriter(output, fieldnames=fields)
        writer.writeheader()
        for row in rows:
            writer.writerow({field: row.get(field, "") for field in fields})


def merge_peer_count_events(out_dir, peer_events):
    """Insert sub-second peer add/remove rows into the per-second peer_counts.csv.

    A file that already contains sub-second event rows is left untouched, so
    re-running finalize is idempotent. Event rows keep the original seven columns.
    """
    counts_path = out_dir / "peer_counts.csv"
    snapshot_rows = read_count_rows(counts_path)
    if peer_events and any("." in str(row.get("elapsed_seconds", "")) for row in snapshot_rows):
        print(
            "peer_counts.csv already contains sub-second rows; leaving it unchanged to avoid a duplicate merge",
            file=sys.stderr,
        )
        return {"events": 0, "mismatches": 0}
    if not peer_events:
        return {"events": 0, "mismatches": 0}

    max_peers = ""
    for row in snapshot_rows:
        if row.get("max_peers"):
            max_peers = row["max_peers"]
            break

    peer_events.sort(key=lambda event: (event["elapsed_seconds"], event["seq"]))
    live = {}
    warnings = []
    mismatches = 0
    event_rows = []
    for event in peer_events:
        peer_id = event["peer_id"]
        if event["kind"] == "p2p_peer_added":
            if not peer_id:
                warnings.append(f"{event['elapsed_seconds']:.3f}s: peer_added event missing peer id")
            else:
                live[peer_id] = {
                    "direction": event["direction"],
                    "role": event["role"],
                    "cohort": event["cohort"],
                }
        elif peer_id in live:
            del live[peer_id]
        else:
            warnings.append(
                f"{event['elapsed_seconds']:.3f}s: peer_removed for a peer never added ({peer_id[:12] or 'unknown'})"
            )
        total = len(live)
        inbound = sum(1 for p in live.values() if p["direction"] == "inbound")
        outbound = sum(1 for p in live.values() if p["direction"] == "outbound")
        honest = sum(1 for p in live.values() if p["role"] == "honest")
        malicious = sum(1 for p in live.values() if p["role"] == "malicious")
        reported = event["peercount"]
        if reported:
            try:
                if int(reported) != total:
                    mismatches += 1
                    warnings.append(
                        f"{event['elapsed_seconds']:.3f}s: node peercount={reported} != reconstructed {total}"
                    )
            except ValueError:
                warnings.append(f"{event['elapsed_seconds']:.3f}s: unparseable peercount={reported!r}")
        event_rows.append({
            "elapsed_seconds": f"{event['elapsed_seconds']:.3f}",
            "total_peers": total,
            "inbound_peers": inbound,
            "outbound_peers": outbound,
            "honest_peers": honest,
            "malicious_peers": malicious,
            "max_peers": max_peers,
        })

    def sort_key(item):
        try:
            elapsed = float(item[1]["elapsed_seconds"])
        except (TypeError, ValueError):
            elapsed = 0.0
        return (elapsed, item[0])

    combined = [(0, row) for row in snapshot_rows] + [(1, row) for row in event_rows]
    combined.sort(key=sort_key)
    write_count_rows(counts_path, [row for _, row in combined])

    for warning in warnings[:20]:
        print(f"WARNING peer_counts: {warning}", file=sys.stderr)
    if len(warnings) > 20:
        print(f"WARNING peer_counts: ... and {len(warnings) - 20} more", file=sys.stderr)
    tolerance = max(3, len(peer_events) // 100)
    if mismatches > tolerance:
        raise SystemExit(
            f"peer_counts reconstruction disagrees with node peercount on {mismatches}/{len(peer_events)} "
            f"events (tolerance {tolerance}); investigate missing log lines before trusting the merged CSV"
        )
    return {"events": len(event_rows), "mismatches": mismatches}


def finalize(args):
    out_dir = Path(args.out_dir).resolve()
    manifest = read_manifest(Path(args.runtime_dir) / "peer_manifest.csv")
    events = []
    peer_events = []
    logs = sorted((Path(args.runtime_dir) / "victim").glob("console.log"))
    for log_path in logs:
        if log_path.is_symlink():
            continue
        with log_path.open(errors="replace") as source:
            for line in source:
                match = SYNC_EVENT.search(line)
                if not match:
                    continue
                elapsed = event_elapsed(line, float(args.start_epoch), args.duration)
                if elapsed is None:
                    continue
                values = fields_from_log(line)
                event_name = match.group("event")
                if event_name.startswith("p2p_"):
                    peer_id = resolve_p2p_peer_id(values.get("peer", ""), manifest)
                else:
                    peer_id = resolve_peer_id(values.get("peer", ""), manifest)
                info = manifest.get(peer_id, {})
                if event_name.startswith("p2p_"):
                    peer_events.append({
                        "elapsed_seconds": round(elapsed, 3),
                        "seq": len(peer_events),
                        "kind": match.group("event"),
                        "peer_id": peer_id,
                        "direction": values.get("dir", ""),
                        "peercount": values.get("peercount", ""),
                        "role": info.get("role", "unclassified"),
                        "cohort": info.get("cohort", "unclassified"),
                    })
                else:
                    events.append({
                        "elapsed_seconds": round(elapsed, 3),
                        "event": match.group("event"),
                        "peer_id": peer_id,
                        "peer_label": info.get("label", "unclassified"),
                        "cohort": info.get("cohort", "unclassified"),
                        "role": info.get("role", "unclassified"),
                        "td": values.get("td", ""),
                        "error": values.get("err", ""),
                    })
    # Preserve log order on timestamp ties: a start and end may share a millisecond.
    events.sort(key=lambda row: row["elapsed_seconds"])
    starts = defaultdict(deque)
    attempts = []
    sequence = defaultdict(int)
    for event in events:
        peer_id = event["peer_id"]
        if event["event"] == "sync_start":
            sequence[peer_id] += 1
            attempt = {
                "peer_id": peer_id,
                "peer_label": event["peer_label"],
                "cohort": event["cohort"],
                "role": event["role"],
                "attempt": sequence[peer_id],
                "sync_start_seconds": event["elapsed_seconds"],
                "sync_end_seconds": "",
                "sync_outcome": "pending",
                "error": "",
                "td": event["td"],
            }
            attempts.append(attempt)
            starts[peer_id].append(attempt)
        elif event["event"] == "sync_end" and starts[peer_id]:
            error = event["error"].strip()
            if "syncing canceled (requested)" in error.lower():
                continue
            attempt = starts[peer_id].popleft()
            attempt["sync_end_seconds"] = event["elapsed_seconds"]
            if not error or error.lower() in ("<nil>", "nil"):
                attempt["sync_outcome"] = "cycle_ended"
            elif "timeout" in error.lower():
                attempt["sync_outcome"] = "timeout"
                attempt["error"] = error
            elif "cancel" in error.lower():
                attempt["sync_outcome"] = "canceled"
                attempt["error"] = error
            else:
                attempt["sync_outcome"] = "failed"
                attempt["error"] = error

    attempts.sort(key=lambda attempt: float(attempt["sync_start_seconds"]))
    for switch_order, attempt in enumerate(attempts, 1):
        attempt["switch_order"] = switch_order

    fields = [
        "switch_order", "peer_id", "peer_label", "cohort", "role", "attempt",
        "sync_start_seconds", "sync_end_seconds", "sync_outcome", "td", "error",
    ]
    with (out_dir / "sync_attempts.csv").open("w", newline="") as output:
        writer = csv.DictWriter(output, fieldnames=fields)
        writer.writeheader()
        writer.writerows(attempts)
    if not (out_dir / "sync_height.csv").is_file() or not (out_dir / "peer_counts.csv").is_file():
        raise SystemExit("sampling CSVs are missing")
    merged = merge_peer_count_events(out_dir, peer_events)
    print(f"Wrote {len(attempts)} sync attempts to {out_dir / 'sync_attempts.csv'}")
    print(f"Merged {merged['events']} p2p peer events into {out_dir / 'peer_counts.csv'}")


def main():
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)
    collect_parser = subparsers.add_parser("collect")
    collect_parser.add_argument("--start-epoch", required=True, type=float)
    collect_parser.add_argument("--duration", required=True, type=int)
    collect_parser.add_argument("--max-peers", type=int, default=50)
    collect_parser.add_argument("--runtime-dir", default=str(RUNTIME))
    collect_parser.add_argument("--out-dir", default=str(Path(os.environ.get("RONIN_EXPERIMENT_1_OUTPUT_DIR", ROOT / "data/ronin_experiment_1"))))
    finalize_parser = subparsers.add_parser("finalize")
    finalize_parser.add_argument("--start-epoch", required=True, type=float)
    finalize_parser.add_argument("--duration", required=True, type=int)
    finalize_parser.add_argument("--runtime-dir", default=str(RUNTIME))
    finalize_parser.add_argument("--out-dir", default=str(Path(os.environ.get("RONIN_EXPERIMENT_1_OUTPUT_DIR", ROOT / "data/ronin_experiment_1"))))
    args = parser.parse_args()
    if args.command == "collect":
        collect(args)
    else:
        finalize(args)


if __name__ == "__main__":
    main()
