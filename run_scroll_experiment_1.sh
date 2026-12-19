#!/usr/bin/env bash
# Run Experiment 1 against scroll-geth main on an isolated Clique PoA chain.

set -euo pipefail
export TZ=UTC

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
SCROLL_DIR=${SCROLL_GETH_SOURCE_DIR:-"$ROOT_DIR/scroll-geth"}
cd "$SCRIPT_DIR"
. "$SCRIPT_DIR/experiment_setup.sh"
prepare_go_path
prepare_python_env

PYTHON="$SCRIPT_DIR/genesis/.venv/bin/python"
BIN_DIR="$SCRIPT_DIR/.local/scroll-geth-bin"
OUT_DIR=${SCROLL_EXPERIMENT_1_OUTPUT_DIR:-"$ROOT_DIR/data/scroll_experiment_1"}
STATE_DIR=${SCROLL_EXPERIMENT_1_STATE_DIR:-.local/scroll_experiment_1}
CHAIN_ID=${SCROLL_EXPERIMENT_1_CHAIN_ID:-1714}
DURATION=${SCROLL_EXPERIMENT_1_DURATION:-300}
TD_OFFSET=${SCROLL_EXPERIMENT_1_TD_OFFSET:-10000000}
MAX_PEERS=50
DIAL_RATIO=3
MANIFEST="$STATE_DIR/peer_manifest.csv"
COLLECTOR_PID=
SUCCESS=false

usage() {
    echo "Usage: $0 [--duration SECONDS]"
    echo "Default observation window: 300 seconds"
}
while (($#)); do
    case "$1" in
        --duration) (($# >= 2)) || { usage >&2; exit 2; }; DURATION=$2; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done
if ! [[ "$DURATION" =~ ^[1-9][0-9]*$ ]] || ((DURATION > 3600)); then
    echo "duration must be an integer between 1 and 3600 seconds" >&2; exit 2
fi
if [[ -L "$OUT_DIR" || -L "$STATE_DIR" ]]; then echo "refusing symlink output/runtime directory" >&2; exit 2; fi
STATE_DIR=$(realpath -m -- "$STATE_DIR")
OUT_DIR=$(realpath -m -- "$OUT_DIR")
if [[ ! -d "$SCROLL_DIR/.git" && ! -f "$SCROLL_DIR/.git" ]]; then
    echo "scroll-geth source is missing: $SCROLL_DIR" >&2; exit 2
fi
checkout_source_branch "$SCROLL_DIR" develop
"$PYTHON" - "$ROOT_DIR" "$SCROLL_DIR" "$STATE_DIR" "$OUT_DIR" <<'PY'
import sys
from pathlib import Path
root, source, state, out = map(lambda value: Path(value).resolve(), sys.argv[1:])
for path in (state, out):
    if path in (root, *root.parents, source, *source.parents):
        raise SystemExit(f"unsafe runtime/output path: {path}")
if state == out or state in out.parents or out in state.parents:
    raise SystemExit("runtime and output must be separate")
if state.exists() and any(state.iterdir()):
    raise SystemExit(f"runtime exists and is not empty: {state}")
if out.exists() and any(out.iterdir()):
    raise SystemExit(f"experiment output already exists at {out}; archive it before rerunning")
PY
mkdir -p "$OUT_DIR" "$BIN_DIR"

SOURCE_BRANCH=$(git -C "$SCROLL_DIR" branch --show-current)
[[ "$SOURCE_BRANCH" == develop ]] || { echo "scroll-geth must be checked out on develop (current: ${SOURCE_BRANCH:-detached})" >&2; exit 2; }
SOURCE_COMMIT=$(git -C "$SCROLL_DIR" rev-parse HEAD)
if [[ "${SCROLL_GETH_REBUILD:-false}" == true || ! -x "$BIN_DIR/geth" || ! -x "$BIN_DIR/bootnode" ]]; then
    echo "[scroll-geth-experiment-1] building scroll-geth $(git -C "$SCROLL_DIR" rev-parse --short HEAD)"
    (cd "$SCROLL_DIR" && go build -o "$BIN_DIR/geth" ./cmd/geth && go build -o "$BIN_DIR/bootnode" ./cmd/bootnode)
    printf '%s\n' "$SOURCE_COMMIT" > "$BIN_DIR/source_commit"
elif [[ ! -f "$BIN_DIR/source_commit" || $(<"$BIN_DIR/source_commit") != "$SOURCE_COMMIT" ]]; then
    echo "existing scroll-geth binary was built from another commit; rebuild with SCROLL_GETH_REBUILD=1" >&2; exit 2
fi
GETH="$BIN_DIR/geth"
BOOTNODE="$BIN_DIR/bootnode"
IDENTITY_HELPER="$BIN_DIR/scroll-experiment-identity"
(cd "$SCROLL_DIR" && go build -o "$IDENTITY_HELPER" "$SCRIPT_DIR/scroll_experiment_identity.go")

stop_pidfile() {
    local file=$1 pid
    [[ -f "$file" ]] || return 0
    pid=$(<"$file")
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        for _ in $(seq 1 10); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
        kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$file"
}

stop_runtime_nodes() {
    local file pid
    local -a files=() pids=()
    if [[ -d "$STATE_DIR" ]]; then
        while IFS= read -r file; do
            files+=("$file")
            pid=$(cat "$file" 2>/dev/null || true)
            if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
                kill "$pid" 2>/dev/null || true
                pids+=("$pid")
            fi
        done < <(find "$STATE_DIR" -type f -name pid -print)
    fi
    if ((${#pids[@]})); then
        sleep 2
        for pid in "${pids[@]}"; do
            if kill -0 "$pid" 2>/dev/null && [[ -r "/proc/$pid/cmdline" ]] && grep -aqF "$STATE_DIR" "/proc/$pid/cmdline"; then
                kill -9 "$pid" 2>/dev/null || true
            fi
        done
    fi
    for file in "${files[@]}"; do rm -f "$file"; done
}

cleanup() {
    local status=$?
    trap - EXIT INT TERM
    if [[ -n "$COLLECTOR_PID" ]] && kill -0 "$COLLECTOR_PID" 2>/dev/null; then
        kill "$COLLECTOR_PID" 2>/dev/null || true
        wait "$COLLECTOR_PID" 2>/dev/null || true
    fi
    if [[ -f "$STATE_DIR/.scroll_runtime" ]]; then
        if [[ "$SUCCESS" != true ]]; then
            echo '[scroll-geth-experiment-1] invalid/incomplete run; key node log tails:' >&2
            for file in "$STATE_DIR/validator/console.log" "$STATE_DIR/normal-sync/console.log" "$STATE_DIR/victim/console.log" "$STATE_DIR/db-peers/db-malicious-00/console.log" "$STATE_DIR/active-peers/active-malicious-00/console.log"; do
                [[ -f "$file" ]] || continue
                echo "--- $file" >&2
                tail -n 15 "$file" >&2
            done
        fi
        stop_runtime_nodes
        rm -rf -- "$STATE_DIR"
    fi
    if [[ "$status" -ne 0 || "$SUCCESS" != true ]]; then
        find "$OUT_DIR" -mindepth 1 -maxdepth 1 ! -name .gitkeep -exec rm -rf -- {} +
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

rpc() {
    curl -fsS -m 3 -X POST "http://127.0.0.1:$1" -H 'Content-Type: application/json' \
        -d "{\"jsonrpc\":\"2.0\",\"method\":\"$2\",\"params\":[],\"id\":1}"
}
add_peer() {
    local port=$1 enode_url=$2
    curl -fsS -m 4 -X POST "http://127.0.0.1:$port" -H 'Content-Type: application/json' \
        -d "{\"jsonrpc\":\"2.0\",\"method\":\"admin_addPeer\",\"params\":[\"$enode_url\"],\"id\":1}" \
        | "$PYTHON" -c 'import json,sys; result=json.load(sys.stdin); assert result.get("result") is True, result'
}
wait_rpc() {
    local port=$1 method=$2 tries=${3:-90}
    for _ in $(seq 1 "$tries"); do
        if rpc "$port" "$method" >/dev/null 2>&1; then return 0; fi
        sleep 1
    done
    echo "RPC $method on port $port did not become ready" >&2; return 1
}
node_height() {
    rpc "$1" eth_blockNumber | "$PYTHON" -c 'import json,sys; print(int(json.load(sys.stdin)["result"],16))'
}
wait_for_normal_sync() {
    local port=$1 reference current
    for _ in $(seq 1 300); do
        reference=$(node_height 8545) || { sleep 1; continue; }
        current=$(node_height "$port") || { sleep 1; continue; }
        if ((current >= reference - 10)); then return 0; fi
        sleep 1
    done
    echo "honest peer at RPC $port did not catch up with validator" >&2; return 1
}

write_node_config() {
    :
}

prepare_peer() {
    local label=$1 cohort=$2 role=$3 datadir=$4 p2p=$5 http=$6 nodiscover=$7 static_json=$8
    local nodekey="$datadir/geth/nodekey" identity peer_id enode_url
    mkdir -p "$datadir/geth"
    "$BOOTNODE" -genkey "$nodekey"
    identity=$("$IDENTITY_HELPER" "$nodekey" "$p2p")
    read -r peer_id enode_url <<< "$identity"
    "$GETH" --datadir "$datadir" init "$STATE_DIR/genesis.json" > "$datadir/init.log" 2>&1
    printf '%s,%s,%s,%s,%s,%s,%s\n' "$peer_id" "$label" "$cohort" "$role" "$enode_url" "$p2p" "$http" >> "$MANIFEST"
    PREPARED_DIR=$datadir
    PREPARED_ENODE=$enode_url
}

start_peer() {
    local datadir=$1 p2p=$2 http=$3 role=$4 discovery_mode=$5
    local peer_limit=$MAX_PEERS
    local -a attack_env=() discovery_args=()
    [[ "$datadir" != "$STATE_DIR/validator" ]] || peer_limit=100
    case "$discovery_mode" in
        bootnode) discovery_args=(--bootnodes "$BOOT_ENODE") ;;
        discovery) discovery_args=() ;;
        nodiscover) discovery_args=(--nodiscover) ;;
        *) echo "invalid discovery mode: $discovery_mode" >&2; return 2 ;;
    esac
    if [[ "$role" == malicious ]]; then
        attack_env=(SCROLL_DOWNLOADER_EXPERIMENT_ENABLED=1
            SCROLL_DOWNLOADER_EXPERIMENT_NETWORK_ID="$CHAIN_ID"
            SCROLL_DOWNLOADER_EXPERIMENT_VICTIM_IDS="$VICTIM_NODE_ID"
            SCROLL_DOWNLOADER_EXPERIMENT_TD_OFFSET="$TD_OFFSET")
    fi
    if [[ "$datadir" == "$STATE_DIR/victim" ]]; then
        attack_env+=(SCROLL_DOWNLOADER_EXPERIMENT_OBSERVE_SYNC=1)
    fi
    local -a args=(--datadir "$datadir" --nodekey "$datadir/geth/nodekey" --ipcdisable --port "$p2p"
        --http --http.addr 127.0.0.1 --http.port "$http" --http.api eth,net,admin,debug --http.vhosts '*'
        --networkid "$CHAIN_ID" --maxpeers "$peer_limit" --syncmode full --cache 64 --nat none --netrestrict 127.0.0.0/8 --verbosity 3 "${discovery_args[@]}")
    if [[ "$datadir" == "$STATE_DIR/validator" ]]; then
        args+=(--unlock "$VALIDATOR_ADDRESS" --password "$PASSWORD_FILE" --allow-insecure-unlock --mine --miner.allowempty --miner.etherbase "$VALIDATOR_ADDRESS")
    fi
    nohup env "${attack_env[@]}" "$GETH" "${args[@]}" \
        >> "$datadir/console.log" 2>&1 &
    echo $! > "$datadir/pid"
}

archive_logs() {
    local source relative destination archive="$OUT_DIR/logs"
    mkdir -p "$archive"
    cp -p "$STATE_DIR/bootnode.log" "$archive/bootnode.log"
    for node in validator normal-sync victim db-peers active-peers; do
        [[ -d "$STATE_DIR/$node" ]] || continue
        while IFS= read -r -d '' source; do
            relative=${source#"$STATE_DIR"/}
            destination="$archive/$relative"
            mkdir -p "$(dirname "$destination")"
            cp -p -- "$source" "$destination"
        done < <(find "$STATE_DIR/$node" -type f \( -name console.log -o -name init.log \) -print0)
    done
    cp -p "$MANIFEST" "$archive/peer_manifest.csv"
    cp -p "$STATE_DIR/genesis.json" "$archive/genesis.json"
}

echo "[scroll-geth-experiment-1] output=$OUT_DIR duration=${DURATION}s chain=$CHAIN_ID TD-offset=$TD_OFFSET source=$SOURCE_COMMIT"
echo "[scroll-geth-experiment-1] stopping prior nodes and preparing a fresh Clique chain"
stop_runtime_nodes
if [[ -d "$STATE_DIR" ]]; then rm -rf -- "$STATE_DIR"; fi
mkdir -p "$STATE_DIR" "$OUT_DIR/logs"
touch "$STATE_DIR/.scroll_runtime"

mkdir -p "$STATE_DIR/validator/geth"
PASSWORD_FILE="$STATE_DIR/password.txt"
openssl rand -hex 16 > "$PASSWORD_FILE"
ACCOUNT_OUTPUT=$("$GETH" --datadir "$STATE_DIR/validator" account new --password "$PASSWORD_FILE" 2>&1)
printf '%s\n' "$ACCOUNT_OUTPUT" > "$STATE_DIR/account-create.log"
VALIDATOR_ADDRESS=$(sed -n 's/.*Public address of the key: *\(0x[0-9A-Fa-f]*\).*/\1/p' <<< "$ACCOUNT_OUTPUT" | head -n 1)
[[ "$VALIDATOR_ADDRESS" =~ ^0x[0-9A-Fa-f]{40}$ ]] || { echo "failed to parse Clique signer address" >&2; exit 1; }
"$BOOTNODE" -genkey "$STATE_DIR/validator/geth/nodekey"

GENESIS_HELPER="$STATE_DIR/generate-genesis"
(cd "$SCROLL_DIR" && go build -o "$GENESIS_HELPER" "$SCRIPT_DIR/generate_scroll_experiment_genesis.go")
"$GENESIS_HELPER" "$STATE_DIR/genesis.json" "$CHAIN_ID" "$VALIDATOR_ADDRESS"

BOOTNODE_KEY="$STATE_DIR/bootnode/bootnode.key"
mkdir -p "$(dirname "$BOOTNODE_KEY")"
"$BOOTNODE" -genkey "$BOOTNODE_KEY"
nohup "$BOOTNODE" -nodekey "$BOOTNODE_KEY" -addr 127.0.0.1:30301 -netrestrict 127.0.0.0/8 -nat none -verbosity 3 \
    > "$STATE_DIR/bootnode.log" 2>&1 &
BOOTNODE_PID=$!
echo "$BOOTNODE_PID" > "$STATE_DIR/bootnode/pid"
sleep 1
kill -0 "$BOOTNODE_PID"
BOOT_PUBKEY=$("$BOOTNODE" -nodekey "$BOOTNODE_KEY" -writeaddress)
BOOT_ENODE="enode://${BOOT_PUBKEY}@127.0.0.1:0?discport=30301"

"$GETH" --datadir "$STATE_DIR/validator" init "$STATE_DIR/genesis.json" > "$STATE_DIR/validator/init.log" 2>&1
write_node_config "$STATE_DIR/validator" 30303 8545 false '[]'
start_peer "$STATE_DIR/validator" 30303 8545 honest bootnode
wait_rpc 8545 eth_blockNumber 120
for _ in $(seq 1 120); do
    if (( $(node_height 8545) >= 10 )); then break; fi
    sleep 1
done
VALIDATOR_HEIGHT=$(node_height 8545)
((VALIDATOR_HEIGHT >= 10)) || { echo "Clique validator did not produce blocks" >&2; exit 1; }
GENESIS_HASH=$("$PYTHON" - <<'PY'
import json
from urllib.request import Request, urlopen
request = Request("http://127.0.0.1:8545", data=b'{"jsonrpc":"2.0","method":"eth_getBlockByNumber","params":["0x0",false],"id":1}', headers={"Content-Type":"application/json"})
with urlopen(request, timeout=3) as response:
    print(json.load(response)["result"]["hash"])
PY
)
VALIDATOR_IDENTITY=$("$IDENTITY_HELPER" "$STATE_DIR/validator/geth/nodekey" 30303)
read -r VALIDATOR_ID VALIDATOR_ENODE <<< "$VALIDATOR_IDENTITY"

VICTIM_KEY="$STATE_DIR/victim-nodekey"
"$BOOTNODE" -genkey "$VICTIM_KEY"
VICTIM_IDENTITY=$("$IDENTITY_HELPER" "$VICTIM_KEY" 30401)
read -r VICTIM_NODE_ID VICTIM_ENODE <<< "$VICTIM_IDENTITY"
printf 'peer_id,label,cohort,role,enode,p2p_port,http_port\n' > "$MANIFEST"
printf '%s,%s,%s,%s,%s,%s,%s\n' "$VALIDATOR_ID" db-honest-validator db honest "$VALIDATOR_ENODE" 30303 8545 >> "$MANIFEST"

DB_SEED_URLS=("$VALIDATOR_ENODE")
DB_PEER_PORTS=()
DB_HONEST_PORTS=(8545)
for index in $(seq 0 5); do
    label=$(printf 'db-malicious-%02d' "$index"); p2p=$((31000 + index)); http=$((8800 + index))
    dir="$STATE_DIR/db-peers/$label"
    prepare_peer "$label" db malicious "$dir" "$p2p" "$http" false "$("$PYTHON" -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$VALIDATOR_ENODE")"
    DB_SEED_URLS+=("$PREPARED_ENODE"); DB_PEER_PORTS+=("$http")
    start_peer "$PREPARED_DIR" "$p2p" "$http" malicious nodiscover
    wait_rpc "$http" eth_blockNumber
    add_peer "$http" "$VALIDATOR_ENODE"
done
for index in $(seq 1 9); do
    label=$(printf 'db-honest-%02d' "$index"); p2p=$((31005 + index)); http=$((8805 + index))
    dir="$STATE_DIR/db-peers/$label"
    prepare_peer "$label" db honest "$dir" "$p2p" "$http" false "$("$PYTHON" -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$VALIDATOR_ENODE")"
    DB_SEED_URLS+=("$PREPARED_ENODE"); DB_PEER_PORTS+=("$http"); DB_HONEST_PORTS+=("$http")
    start_peer "$PREPARED_DIR" "$p2p" "$http" honest nodiscover
    wait_rpc "$http" eth_blockNumber
    add_peer "$http" "$VALIDATOR_ENODE"
done

CONTROL_DIR="$STATE_DIR/normal-sync"
prepare_peer normal-sync-control control honest "$CONTROL_DIR" 30601 8665 true "$("$PYTHON" -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$VALIDATOR_ENODE")"
CONTROL_ENODE=$PREPARED_ENODE
start_peer "$PREPARED_DIR" 30601 8665 honest nodiscover
wait_rpc 8665 eth_blockNumber
add_peer 8665 "$VALIDATOR_ENODE"

ACTIVE_PEER_PORTS=()
ACTIVE_EVIL_DIRS=()
ACTIVE_ENODES=()
for index in $(seq 1 33); do
    label=$(printf 'active-malicious-%02d' "$index"); p2p=$((31100 + index - 1)); http=$((8900 + index - 1))
    dir="$STATE_DIR/active-peers/$label"
    prepare_peer "$label" active malicious "$dir" "$p2p" "$http" true '[]'
    ACTIVE_EVIL_DIRS+=("$PREPARED_DIR:$p2p:$http"); ACTIVE_PEER_PORTS+=("$http")
    ACTIVE_ENODES+=("$PREPARED_ENODE")
done
ACTIVE_HONEST_DIR="$STATE_DIR/active-peers/active-honest-01"
prepare_peer active-honest-01 active honest "$ACTIVE_HONEST_DIR" 31133 8933 true '[]'
ACTIVE_PEER_PORTS+=(8933)
ACTIVE_ENODES+=("$PREPARED_ENODE")
for entry in "${ACTIVE_EVIL_DIRS[@]}"; do
    IFS=: read -r dir p2p http <<< "$entry"
    start_peer "$dir" "$p2p" "$http" malicious nodiscover
    wait_rpc "$http" eth_blockNumber
    add_peer "$http" "$VALIDATOR_ENODE"
done
start_peer "$ACTIVE_HONEST_DIR" 31133 8933 honest nodiscover
wait_rpc 8933 eth_blockNumber
add_peer 8933 "$VALIDATOR_ENODE"

for port in "${DB_PEER_PORTS[@]}" "${ACTIVE_PEER_PORTS[@]}"; do wait_rpc "$port" eth_blockNumber 30; done
wait_for_normal_sync 8665
for port in "${DB_PEER_PORTS[@]}" "${ACTIVE_PEER_PORTS[@]}"; do wait_for_normal_sync "$port"; done

VICTIM_DIR="$STATE_DIR/victim"
mkdir -p "$VICTIM_DIR/geth"
cp "$VICTIM_KEY" "$VICTIM_DIR/geth/nodekey"
write_node_config "$VICTIM_DIR" 30401 8645 false '[]'
"$GETH" --datadir "$VICTIM_DIR" init "$STATE_DIR/genesis.json" > "$VICTIM_DIR/init.log" 2>&1
SEEDER="$STATE_DIR/seed-discovery-db"
(cd "$SCROLL_DIR" && go build -o "$SEEDER" "$SCRIPT_DIR/seed_discovery_db_scroll.go")
"$SEEDER" "$VICTIM_DIR/geth/nodes" "${DB_SEED_URLS[@]}"

{
    printf 'client=scroll-geth\nsource_commit=%s\nchain_id=%s\nconsensus=clique\n' "$SOURCE_COMMIT" "$CHAIN_ID"
    printf 'clique_signer=%s\ngenesis_hash=%s\nvalidator_height_before_victim=%s\n' "$VALIDATOR_ADDRESS" "$GENESIS_HASH" "$VALIDATOR_HEIGHT"
    printf 'victim_max_peers=%s\nvictim_dial_ratio=%s\nmalicious_td_offset=%s\n' "$MAX_PEERS" "$DIAL_RATIO" "$TD_OFFSET"
    printf 'protocol=eth/66\nsync_architecture=geth_td_downloader\n'
    printf 'db_malicious=6\ndb_honest_including_validator=10\nactive_malicious=33\nactive_honest=1\n'
} > "$OUT_DIR/logs/run_metadata.txt"
cp -p "$MANIFEST" "$OUT_DIR/logs/peer_manifest.csv"

echo "[scroll-geth-experiment-1] ready: validator=$VALIDATOR_HEIGHT, seeds=6 malicious+10 honest, dialers=33 malicious+1 honest"
T0_EPOCH=$(date +%s.%N)
SCROLL_EXPERIMENT_1_RUNTIME_DIR="$STATE_DIR" "$PYTHON" ./analyze_scroll_experiment_1.py collect \
    --start-epoch "$T0_EPOCH" --duration "$DURATION" --max-peers "$MAX_PEERS" \
    --runtime-dir "$STATE_DIR" --out-dir "$OUT_DIR" --validator-port 8545 --normal-port 8665 --victim-port 8645 &
COLLECTOR_PID=$!
start_peer "$VICTIM_DIR" 30401 8645 honest discovery
wait_rpc 8645 eth_blockNumber
for enode_url in "${DB_SEED_URLS[@]}"; do add_peer 8645 "$enode_url"; done
for index in "${!ACTIVE_PEER_PORTS[@]}"; do add_peer "${ACTIVE_PEER_PORTS[$index]}" "$VICTIM_ENODE"; done
wait "$COLLECTOR_PID"
COLLECTOR_PID=
SCROLL_EXPERIMENT_1_RUNTIME_DIR="$STATE_DIR" "$PYTHON" ./analyze_scroll_experiment_1.py finalize \
    --start-epoch "$T0_EPOCH" --duration "$DURATION" --runtime-dir "$STATE_DIR" --out-dir "$OUT_DIR"
stop_runtime_nodes
archive_logs

[[ -s "$OUT_DIR/peer_counts.csv" && -s "$OUT_DIR/sync_height.csv" && -s "$OUT_DIR/sync_attempts.csv" ]]
[[ -s "$OUT_DIR/logs/validator/console.log" && -s "$OUT_DIR/logs/victim/console.log" && -s "$OUT_DIR/logs/normal-sync/console.log" ]]
SUCCESS=true
echo "[scroll-geth-experiment-1] complete: $OUT_DIR"
