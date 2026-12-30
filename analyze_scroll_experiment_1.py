#!/usr/bin/env python3
"""Collect and derive Scroll Geth Experiment 1 data."""

import argparse
import csv
import json
import re
import sys
import time
from collections import defaultdict, deque
from datetime import datetime
from pathlib import Path
from urllib.error import URLError
from urllib.request import Request, urlopen


LOG_TIME = re.compile(r'(?:t=|\[)(?P<stamp>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{4})?|\d{2}-\d{2}\|\d{2}:\d{2}:\d{2}(?:\.\d+)?)(?:\])?')
SYNC_EVENT = re.compile(r'(?:msg=")?\[DL-ATTACK-EXP\] (?P<event>sync_candidate|sync_start|sync_end|p2p_peer_added|p2p_peer_removed)(?:")?')
KV = re.compile(r'(?P<key>[A-Za-z][A-Za-z0-9_]*)=(?P<value>"[^"\\]*(?:\\.[^"\\]*)*"|[^\s]+)')


def rpc(port, method, params=None, timeout=3):
    payload = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params or []}).encode()
    request = Request(f"http://127.0.0.1:{port}", data=payload, headers={"Content-Type": "application/json"})
    with urlopen(request, timeout=timeout) as response:
        result = json.loads(response.read())
    if "error" in result:
        raise RuntimeError(result["error"].get("message", "RPC error"))
    return result.get("result")


def height(port):
    value = rpc(port, "eth_blockNumber")
    return int(value, 16) if isinstance(value, str) and value.startswith("0x") else ""


def read_manifest(path):
    return {row["peer_id"].lower().removeprefix("0x"): row for row in csv.DictReader(Path(path).open(newline=""))}


def peer_snapshot(port, manifest):
    result = {}
    for peer in rpc(port, "admin_peers") or []:
        peer_id = str(peer.get("id", "")).lower().removeprefix("0x")
        if not peer_id:
            continue
        meta = manifest.get(peer_id, {})
        network = peer.get("network") or {}
        result[peer_id] = {
            "label": meta.get("label", "unclassified"),
            "cohort": meta.get("cohort", "unclassified"),
            "role": meta.get("role", "unclassified"),
            "direction": "inbound" if network.get("inbound") else "outbound",
        }
    return result


def collect(args):
    out = Path(args.out_dir)
    runtime = Path(args.runtime_dir)
    manifest = read_manifest(runtime / "peer_manifest.csv")
    out.mkdir(parents=True, exist_ok=True)
    (out / "logs").mkdir(exist_ok=True)
    height_fields = ["elapsed_seconds", "consensus_height", "normal_sync_height", "victim_height"]
    peer_fields = ["elapsed_seconds", "total_peers", "inbound_peers", "outbound_peers", "honest_peers", "malicious_peers", "max_peers"]
    started = float(args.start_epoch)
    count = 0
    next_tick = time.monotonic()
    with (out / "sync_height.csv").open("w", newline="") as hf, (out / "peer_counts.csv").open("w", newline="") as pf:
        hw, pw = csv.DictWriter(hf, height_fields), csv.DictWriter(pf, peer_fields)
        hw.writeheader(); pw.writeheader()
        while True:
            elapsed = min(args.duration, max(0, int(time.time() - started)))
            heights = {"elapsed_seconds": elapsed}
            for name, port in (("consensus", args.validator_port), ("normal_sync", args.normal_port), ("victim", args.victim_port)):
                try: heights[f"{name}_height"] = height(port)
                except Exception: heights[f"{name}_height"] = ""
            hw.writerow(heights); hf.flush()
            peers = None
            row = {field: "" for field in peer_fields}
            row.update({"elapsed_seconds": elapsed, "max_peers": args.max_peers})
            try:
                peers = peer_snapshot(args.victim_port, manifest)
                counts = defaultdict(int)
                for field in ("inbound_peers", "outbound_peers", "honest_peers", "malicious_peers"):
                    row[field] = 0
                for peer in peers.values():
                    counts[f"{peer['direction']}_peers"] += 1
                    if peer["role"] in ("honest", "malicious"):
                        counts[f"{peer['role']}_peers"] += 1
                for field, value in counts.items(): row[field] = value
                row["total_peers"] = len(peers)
            except Exception:
                pass
            pw.writerow(row); pf.flush()
            count += 1
            if elapsed >= args.duration: break
            next_tick += 1
            time.sleep(max(0.05, next_tick - time.monotonic()))
    with (out / "sync_height.csv").open(newline="") as source:
        rows = list(csv.DictReader(source))
    if len(rows) < args.duration * 0.8: raise SystemExit(f"incomplete height sampling: {len(rows)} rows")
    for name in ("consensus", "normal_sync"):
        values = [int(row[f"{name}_height"]) for row in rows if row[f"{name}_height"]]
        if len(values) < args.duration * 0.8 or values[-1] <= values[0]:
            raise SystemExit(f"invalid environment: {name} chain did not advance ({values[0] if values else 'missing'} -> {values[-1] if values else 'missing'})")
    with (out / "peer_counts.csv").open(newline="") as source:
        peer_rows = list(csv.DictReader(source))
    available = [row for row in peer_rows if row["total_peers"] != ""]
    if len(available) < args.duration * 0.8 or not any(int(row["total_peers"]) for row in available):
        raise SystemExit("invalid environment: victim peer RPC or connections unavailable")
    for row in available:
        total = int(row["total_peers"])
        if total != int(row["inbound_peers"]) + int(row["outbound_peers"]) or total > args.max_peers:
            raise SystemExit("invalid environment: inconsistent victim peer counts")
        if total != int(row["honest_peers"]) + int(row["malicious_peers"]):
            raise SystemExit("invalid environment: a victim peer is not in the manifest")
    print(f"Collected {count} Scroll Geth samples")


def event_elapsed(line, start, duration):
    match = LOG_TIME.search(line)
    if not match: return None
    value = match.group("stamp")
    if "T" in value:
        stamp = datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    else:
        start_date = datetime.fromtimestamp(start).astimezone()
        parsed = datetime.strptime(f"{start_date.year}-{value}", "%Y-%m-%d|%H:%M:%S.%f" if "." in value else "%Y-%m-%d|%H:%M:%S").replace(tzinfo=start_date.tzinfo)
        candidates = [parsed.replace(year=parsed.year + year_delta) for year_delta in (-1, 0, 1)]
        stamp = min(candidates, key=lambda item: abs(item.timestamp() - start)).timestamp()
    elapsed = stamp - start
    return max(0.0, elapsed) if -2 <= elapsed <= duration else None


def parse_fields(line):
    if line.lstrip().startswith("{"):
        return {key: str(value) if value is not None else "" for key, value in json.loads(line).items()}
    return {m.group("key"): m.group("value").strip('"') for m in KV.finditer(line)}


def resolve_peer_id(raw_id, manifest):
    peer_id = raw_id.lower().removeprefix("0x")
    if peer_id in manifest:
        return peer_id
    candidates = [full_id for full_id in manifest if full_id.startswith(peer_id)] if peer_id else []
    return candidates[0] if len(candidates) == 1 else peer_id


def read_count_rows(path):
    with path.open(newline="") as source:
        return list(csv.DictReader(source))


def write_count_rows(path, rows):
    fields = [
        "elapsed_seconds", "total_peers", "inbound_peers", "outbound_peers",
        "honest_peers", "malicious_peers", "max_peers",
    ]
    with path.open("w", newline="") as output:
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
    out, runtime = Path(args.out_dir), Path(args.runtime_dir)
    manifest = read_manifest(runtime / "peer_manifest.csv")
    events = []
    peer_events = []
    log_path = runtime / "victim/console.log"
    with log_path.open(errors="replace") as source:
        for line in source:
            match = SYNC_EVENT.search(line)
            if not match: continue
            elapsed = event_elapsed(line, args.start_epoch, args.duration)
            if elapsed is None: continue
            values = parse_fields(line)
            peer_id = values.get("peer", "").lower().removeprefix("0x")
            if peer_id not in manifest:
                peer_id = resolve_peer_id(peer_id, manifest)
            info = manifest.get(peer_id, {})
            if match.group("event").startswith("p2p_"):
                peer_events.append({"elapsed_seconds": round(elapsed, 3), "seq": len(peer_events),
                                    "kind": match.group("event"), "peer_id": peer_id, "direction": values.get("dir", ""),
                                    "peercount": values.get("peercount", ""), "role": info.get("role", "unclassified"),
                                    "cohort": info.get("cohort", "unclassified")})
            else:
                events.append({"elapsed_seconds": elapsed, "event": match.group("event"), "peer_id": peer_id,
                               "peer_label": info.get("label", "unclassified"), "cohort": info.get("cohort", "unclassified"),
                               "role": info.get("role", "unclassified"), "td": values.get("td", ""), "error": values.get("err", "")})
    events.sort(key=lambda e: e["elapsed_seconds"])
    active, attempts, sequences = defaultdict(deque), [], defaultdict(int)
    for event in events:
        peer_id = event["peer_id"]
        if event["event"] == "sync_start":
            sequences[peer_id] += 1
            row = {"peer_id": peer_id, "peer_label": event["peer_label"], "cohort": event["cohort"], "role": event["role"],
                   "attempt": sequences[peer_id], "sync_start_seconds": round(event["elapsed_seconds"], 3), "sync_end_seconds": "",
                   "sync_outcome": "pending", "td": event["td"], "error": ""}
            attempts.append(row); active[peer_id].append(row)
        elif event["event"] == "sync_end" and active[peer_id]:
            err = event["error"].strip()
            if "syncing canceled (requested)" in err.lower():
                continue
            row = active[peer_id].popleft()
            row["sync_end_seconds"] = round(event["elapsed_seconds"], 3)
            if not err or err.lower() in ("<nil>", "nil"): row["sync_outcome"] = "cycle_ended"
            elif "timeout" in err.lower(): row["sync_outcome"] = "timeout"; row["error"] = err
            elif "cancel" in err.lower(): row["sync_outcome"] = "canceled"; row["error"] = err
            else: row["sync_outcome"] = "failed"; row["error"] = err
    attempts.sort(key=lambda row: row["sync_start_seconds"])
    fields = ["switch_order", "peer_id", "peer_label", "cohort", "role", "attempt", "sync_start_seconds", "sync_end_seconds", "sync_outcome", "td", "error"]
    with (out / "sync_attempts.csv").open("w", newline="") as target:
        writer = csv.DictWriter(target, fields); writer.writeheader()
        for i, row in enumerate(attempts, 1): row["switch_order"] = i; writer.writerow(row)
    with (out / "sync_height.csv").open(newline="") as source: heights = list(csv.DictReader(source))
    victim = [int(row["victim_height"]) for row in heights if row["victim_height"]]
    summary = {"valid_environment": True, "samples": len(heights), "victim_max_height": max(victim), "victim_final_height": victim[-1],
               "validator_final_height": int(heights[-1]["consensus_height"]), "normal_sync_final_height": int(heights[-1]["normal_sync_height"]),
               "attack_success": max(victim) == 0, "attack_success_definition": "victim height stayed zero for the full window",
               "client": "scroll-geth", "protocol": "eth/66 with TD handshake"}
    (out / "logs/result.json").write_text(json.dumps(summary, indent=2) + "\n")
    merged = merge_peer_count_events(out, peer_events)
    print(json.dumps(summary, indent=2))
    print(f"Wrote {len(attempts)} sync attempts")
    print(f"Merged {merged['events']} p2p peer events into peer_counts.csv")


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    c = sub.add_parser("collect")
    c.add_argument("--start-epoch", required=True, type=float); c.add_argument("--duration", required=True, type=int)
    c.add_argument("--runtime-dir", required=True); c.add_argument("--out-dir", required=True)
    c.add_argument("--validator-port", type=int, default=18545); c.add_argument("--normal-port", type=int, default=18546)
    c.add_argument("--victim-port", type=int, default=18547); c.add_argument("--max-peers", type=int, default=50)
    f = sub.add_parser("finalize")
    f.add_argument("--start-epoch", required=True, type=float); f.add_argument("--duration", required=True, type=int)
    f.add_argument("--runtime-dir", required=True); f.add_argument("--out-dir", required=True)
    args = parser.parse_args()
    collect(args) if args.command == "collect" else finalize(args)


if __name__ == "__main__": main()
