#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
RELEASE=v1.8.2-hotfix
BIN_DIR="$SCRIPT_DIR/bin"
GETH_BIN="$BIN_DIR/geth-$RELEASE"
STATE_DIR="$SCRIPT_DIR/.local/mainnet_sync_reference"
NODE_DATA_DIR="$STATE_DIR/node"
DATA_DIR="$ROOT_DIR/data/mainnet_sync_reference"
RUN_DIR="$DATA_DIR/attempt"
LOG_DIR="$RUN_DIR/logs"
NODE_PID_FILE="$STATE_DIR/node.pid"
COLLECTOR_PID_FILE="$STATE_DIR/collector.pid"
CSV_FILE="$RUN_DIR/peer_samples.csv"
SUMMARY_FILE="$RUN_DIR/stage_summary.csv"
METADATA_FILE="$RUN_DIR/run_metadata.txt"
GETH_SHA256=a718cb4adadd66bb313b0ad7092dfcff4ede5d2c252c6c7a2e66fac4c200ce6f
GETH_URL="https://github.com/bnb-chain/bsc/releases/download/$RELEASE/geth_linux"

usage() {
    cat <<'EOF'
Usage: run_mainnet_sync_reference.sh start|stop|status

start downloads the pinned BSC binary when needed, starts it without a config
file, and starts a 10-second IPC sampler. stop leaves the node database intact.
Each start replaces the previous data/mainnet_sync_reference/attempt directory.
The client may re-enable snap sync and skip early block intervals. Completed
runs write per-stage statistics to stage_summary.csv.
EOF
}

ensure_binary() {
    mkdir -p "$BIN_DIR"
    if [[ -x "$GETH_BIN" ]] && echo "$GETH_SHA256  $GETH_BIN" | sha256sum --check --status; then
        return
    fi

    local partial="$GETH_BIN.download"
    echo "Downloading BSC $RELEASE binary..."
    curl --fail --location --retry 3 "$GETH_URL" --output "$partial"
    echo "$GETH_SHA256  $partial" | sha256sum --check
    chmod 755 "$partial"
    mv -f "$partial" "$GETH_BIN"
}

pid_is_running() {
    local pid_file=$1 pid
    [[ -f "$pid_file" ]] || return 1
    pid=$(cat "$pid_file")
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null
}

start_node() {
    if pid_is_running "$NODE_PID_FILE"; then
        echo "Node is already running with PID $(cat "$NODE_PID_FILE")." >&2
        return 1
    fi
    if [[ -L "$RUN_DIR" ]]; then
        echo "Refusing symlink run directory: $RUN_DIR" >&2
        return 1
    fi

    python3 - "$RUN_DIR" <<'PY'
import shutil
import sys
from pathlib import Path

path = Path(sys.argv[1])
if path.exists():
    if not path.is_dir() or path.is_symlink():
        raise SystemExit(f"refusing to replace non-directory run path: {path}")
    shutil.rmtree(path)
PY

    ensure_binary
    mkdir -p "$NODE_DATA_DIR" "$LOG_DIR"
    nohup "$GETH_BIN" --datadir "$NODE_DATA_DIR" --syncmode full --snapshot=false >> "$LOG_DIR/bsc-node.log" 2>&1 </dev/null &
    echo "$!" > "$NODE_PID_FILE"

    local ipc_path="$NODE_DATA_DIR/geth.ipc"
    local ready=false
    for _ in $(seq 1 180); do
        if [[ -S "$ipc_path" ]] && "$GETH_BIN" attach --exec 'eth.blockNumber' "$ipc_path" >/dev/null 2>&1; then
            ready=true
            break
        fi
        if ! pid_is_running "$NODE_PID_FILE"; then
            echo "BSC node exited during startup. See $LOG_DIR/bsc-node.log" >&2
            return 1
        fi
        sleep 1
    done
    if [[ "$ready" != true ]]; then
        echo "BSC IPC did not become ready. See $LOG_DIR/bsc-node.log" >&2
        return 1
    fi

    cat > "$CSV_FILE" <<'EOF'
timestamp_utc,sync_progress_block,local_block_number,blocks_from_start,stage,inbound_peers,outbound_peers,total_peers
EOF
    {
        printf 'release=%s\n' "$RELEASE"
        printf 'network=bsc-mainnet\n'
        printf 'config_file=none\n'
        printf 'sync_mode_requested=full\n'
        printf 'snapshot_database=false\n'
        printf 'sync_progress_source=eth.syncing.currentBlock_fallback_eth.blockNumber\n'
        printf 'p2p_defaults=client_builtin\n'
        printf 'sample_interval_seconds=10\n'
        printf 'stage_width_blocks=500\n'
        printf 'observation_window_blocks=4000\n'
        printf 'node_data_dir=%s\n' "$NODE_DATA_DIR"
        printf 'csv_file=%s\n' "$CSV_FILE"
        printf 'node_binary_sha256=%s\n' "$GETH_SHA256"
        printf 'started_at_utc=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    } > "$METADATA_FILE"

    nohup "$SCRIPT_DIR/run_mainnet_sync_reference.sh" collect >> "$LOG_DIR/collector.log" 2>&1 </dev/null &
    echo "$!" > "$COLLECTOR_PID_FILE"
    echo "Node PID $(cat "$NODE_PID_FILE"), collector PID $(cat "$COLLECTOR_PID_FILE")."
    echo "Current run is under $RUN_DIR. Node data is under $NODE_DATA_DIR."
}

collect_samples() {
    local ipc_path="$NODE_DATA_DIR/geth.ipc"
    local baseline= previous_stage= response parsed block local_block inbound outbound

    while :; do
        if ! pid_is_running "$NODE_PID_FILE"; then
            echo "Node is not running. Collector stopped." >&2
            return 1
        fi

        response=$("$GETH_BIN" attach --exec \
            'JSON.stringify((function(){var s=eth.syncing;var p=admin.peers;return {syncBlock:(s&&s.currentBlock)?parseInt(s.currentBlock,16):eth.blockNumber,localBlock:eth.blockNumber,inbound:p.filter(function(x){return x.network.inbound;}).length,outbound:p.filter(function(x){return !x.network.inbound;}).length};})())' \
            "$ipc_path" 2>/dev/null) || { sleep 10; continue; }

        parsed=$(python3 -c '
import json,sys
raw=sys.stdin.read().strip()
try:
    data=json.loads(raw)
except json.JSONDecodeError:
    data=json.loads(json.loads(raw))
if isinstance(data, str):
    data=json.loads(data)
sync_block=int(data["syncBlock"])
local_block=int(data["localBlock"])
print(sync_block, local_block, int(data["inbound"]), int(data["outbound"]))
' <<< "$response") || { sleep 10; continue; }
        read -r block local_block inbound outbound <<< "$parsed"

        if [[ -z "$baseline" ]]; then
            baseline=$block
            printf 'start_height=%s\n' "$baseline" >> "$METADATA_FILE"
        fi
        local offset=$((block - baseline)) stage now
        ((offset < 0)) && offset=0
        if ((offset >= 4000)); then
            if [[ -n "$previous_stage" ]] && ((previous_stage < 8)); then
                printf 'crossed_without_sample=%s-3999\n' "$((previous_stage * 500))" >> "$METADATA_FILE"
            fi
            stage=complete
        else
            stage=$((offset / 500 + 1))
            if [[ -n "$previous_stage" ]] && ((stage > previous_stage + 1)); then
                printf 'crossed_without_sample=%s-%s\n' "$((previous_stage * 500))" "$(((stage - 1) * 500 - 1))" >> "$METADATA_FILE"
            fi
            previous_stage=$stage
        fi

        now=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
        printf '%s,%s,%s,%s,%s,%s,%s,%s\n' \
            "$now" "$block" "$local_block" "$offset" "$stage" \
            "$inbound" "$outbound" "$((inbound + outbound))" >> "$CSV_FILE"
        echo "$now block=$block offset=$offset stage=$stage inbound=$inbound outbound=$outbound"

        if ((offset >= 4000)); then
            printf 'completed_at_utc=%s\n' "$now" >> "$METADATA_FILE"
            printf 'stopped_sync_progress_block=%s\n' "$block" >> "$METADATA_FILE"
            write_stage_summary
            stop_node_after_window
            break
        fi
        sleep 10
    done
}

stop_node_after_window() {
    local pid
    if ! pid_is_running "$NODE_PID_FILE"; then
        return 0
    fi
    pid=$(cat "$NODE_PID_FILE")
    kill -INT "$pid" 2>/dev/null || true
    for _ in $(seq 1 30); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
    fi
    rm -f "$NODE_PID_FILE"
}

write_stage_summary() {
    python3 - "$CSV_FILE" "$SUMMARY_FILE" <<'PY'
import csv
import statistics
import sys
from datetime import datetime

samples_path, summary_path = sys.argv[1:]
with open(samples_path, newline="", encoding="utf-8") as source:
    rows = list(csv.DictReader(source))

columns = [
    "stage", "height_offset_start", "height_offset_end", "sample_count", "inbound_median", "inbound_min",
    "inbound_max", "outbound_median", "outbound_min", "outbound_max",
    "first_sample_utc", "last_sample_utc", "sampled_span_seconds",
    "first_sync_progress_block", "last_sync_progress_block",
    "first_local_block", "last_local_block",
]
with open(summary_path, "w", newline="", encoding="utf-8") as target:
    writer = csv.DictWriter(target, fieldnames=columns)
    writer.writeheader()
    for stage in range(1, 9):
        group = [row for row in rows if row["stage"] == str(stage)]
        if group:
            inbound = [int(row["inbound_peers"]) for row in group]
            outbound = [int(row["outbound_peers"]) for row in group]
            first_time, last_time = group[0]["timestamp_utc"], group[-1]["timestamp_utc"]
            fmt = "%Y-%m-%dT%H:%M:%SZ"
            span = int((datetime.strptime(last_time, fmt) - datetime.strptime(first_time, fmt)).total_seconds())
            values = {
                "sample_count": len(group),
                "inbound_median": statistics.median(inbound),
                "inbound_min": min(inbound),
                "inbound_max": max(inbound),
                "outbound_median": statistics.median(outbound),
                "outbound_min": min(outbound),
                "outbound_max": max(outbound),
                "first_sample_utc": first_time,
                "last_sample_utc": last_time,
                "sampled_span_seconds": span,
                "first_sync_progress_block": group[0]["sync_progress_block"],
                "last_sync_progress_block": group[-1]["sync_progress_block"],
                "first_local_block": group[0]["local_block_number"],
                "last_local_block": group[-1]["local_block_number"],
            }
        else:
            values = {key: "" for key in columns}
            values["sample_count"] = 0
        low = (stage - 1) * 500
        values.update({
            "stage": stage,
            "height_offset_start": low,
            "height_offset_end": low + 499,
        })
        writer.writerow(values)
PY
}

stop_node() {
    local pid_file pid
    for pid_file in "$COLLECTOR_PID_FILE" "$NODE_PID_FILE"; do
        [[ -f "$pid_file" ]] || continue
        pid=$(cat "$pid_file")
        if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
            kill -TERM "$pid" 2>/dev/null || true
            for _ in $(seq 1 30); do
                kill -0 "$pid" 2>/dev/null || break
                sleep 1
            done
        fi
        rm -f "$pid_file"
    done
    echo "Stopped experiment processes. Node database remains in $NODE_DATA_DIR."
}

show_status() {
    if pid_is_running "$NODE_PID_FILE"; then
        echo "Node is running with PID $(cat "$NODE_PID_FILE")."
    else
        echo "Node is stopped."
    fi
    if pid_is_running "$COLLECTOR_PID_FILE"; then
        echo "Collector is running with PID $(cat "$COLLECTOR_PID_FILE")."
    else
        echo "Collector is stopped or has completed the 4,000-block window."
    fi
    [[ -f "$CSV_FILE" ]] && echo "Samples: $CSV_FILE"
    [[ -f "$SUMMARY_FILE" ]] && echo "Stage summary: $SUMMARY_FILE"
}

case "${1:-}" in
    start) start_node ;;
    stop) stop_node ;;
    status) show_status ;;
    collect) collect_samples ;;
    -h|--help|help) usage ;;
    *) usage >&2; exit 2 ;;
esac
