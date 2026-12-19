#!/usr/bin/env bash
# Run Experiment 1 against core-geth main on an isolated Clique PoA chain.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
CORE_GETH_DIR=${CORE_GETH_SOURCE_DIR:-"$ROOT_DIR/core-geth"}
cd "$SCRIPT_DIR"
source .env
. "$SCRIPT_DIR/experiment_setup.sh"
prepare_go_path
prepare_python_env

PYTHON="$SCRIPT_DIR/genesis/.venv/bin/python"
BIN_DIR="$SCRIPT_DIR/.local/core-geth-bin"
OUT_DIR=${CORE_GETH_EXPERIMENT_1_OUTPUT_DIR:-"$ROOT_DIR/data/core_geth_experiment_1"}
STATE_DIR=${CORE_GETH_EXPERIMENT_1_STATE_DIR:-.local/core_geth_experiment_1}
STATE_DIR=$(realpath -m -- "$STATE_DIR")
CHAIN_ID=${CORE_GETH_EXPERIMENT_1_CHAIN_ID:-1714}
DURATION=${CORE_GETH_EXPERIMENT_1_DURATION:-300}
TD_OFFSET=${CORE_GETH_EXPERIMENT_1_TD_OFFSET:-10000000}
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
if [[ ! -d "$CORE_GETH_DIR/.git" && ! -f "$CORE_GETH_DIR/.git" ]]; then
    echo "core-geth source is missing: $CORE_GETH_DIR" >&2; exit 2
fi
checkout_source_branch "$CORE_GETH_DIR" main
if [[ ! -x "$PYTHON" ]]; then echo "Python environment is missing: $PYTHON" >&2; exit 2; fi
if [[ -L "$OUT_DIR" || -L "$STATE_DIR" ]]; then echo "refusing symlink output/runtime directory" >&2; exit 2; fi
mkdir -p "$OUT_DIR" "$BIN_DIR"
if [[ -n "$(find "$OUT_DIR" -mindepth 1 ! -name .gitkeep -print -quit)" ]]; then
    echo "experiment output already exists at $OUT_DIR; archive it before rerunning" >&2; exit 2
fi

SOURCE_COMMIT=$(git -C "$CORE_GETH_DIR" rev-parse HEAD)
if [[ "${CORE_GETH_REBUILD:-false}" == true || ! -x "$BIN_DIR/geth" || ! -x "$BIN_DIR/bootnode" ]]; then
    echo "[core-geth-experiment-1] building core-geth $(git -C "$CORE_GETH_DIR" rev-parse --short HEAD)"
    (cd "$CORE_GETH_DIR" && go build -o "$BIN_DIR/geth" ./cmd/geth && go build -o "$BIN_DIR/bootnode" ./cmd/bootnode)
    printf '%s\n' "$SOURCE_COMMIT" > "$BIN_DIR/source_commit"
elif [[ ! -f "$BIN_DIR/source_commit" || $(<"$BIN_DIR/source_commit") != "$SOURCE_COMMIT" ]]; then
    echo "existing core-geth binary was built from another commit; rebuild with CORE_GETH_REBUILD=1" >&2; exit 2
fi
GETH="$BIN_DIR/geth"
BOOTNODE="$BIN_DIR/bootnode"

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
        for pid in "${pids[@]}"; do kill -9 "$pid" 2>/dev/null || true; done
    fi
    for file in "${files[@]}"; do rm -f "$file"; done
    stop_pidfile .local/core_geth_bootnode/pid
}

cleanup() {
    local status=$?
    trap - EXIT INT TERM
    if [[ -n "$COLLECTOR_PID" ]] && kill -0 "$COLLECTOR_PID" 2>/dev/null; then
        kill "$COLLECTOR_PID" 2>/dev/null || true
        wait "$COLLECTOR_PID" 2>/dev/null || true
    fi
    stop_runtime_nodes
    if [[ -d "$STATE_DIR" && ! -L "$STATE_DIR" ]]; then rm -rf -- "$STATE_DIR"; fi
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
    local datadir=$1 p2p=$2 http=$3 nodiscover=$4 static_json=$5
    "$PYTHON" - "$datadir/config.toml" "$p2p" "$http" "$nodiscover" "$static_json" "$MAX_PEERS" "$DIAL_RATIO" <<'PY'
import json, re, sys
from pathlib import Path
path, p2p, http, nodiscover, static_json, max_peers, dial_ratio = sys.argv[1:]
content = Path(path).read_text()
content = re.sub(r"\[Node\.P2P\].*?(?=\n\[|\Z)", "", content, flags=re.S).rstrip()
content += f'''\n\n[Node.P2P]
MaxPeers = {max_peers}
DialRatio = {dial_ratio}
NoDiscovery = {nodiscover.lower()}
ListenAddr = ":{p2p}"
StaticNodes = {json.dumps(json.loads(static_json))}
TrustedNodes = []
BootstrapNodes = []
'''
Path(path).write_text(content)
PY
}

prepare_peer() {
    local label=$1 cohort=$2 role=$3 datadir=$4 p2p=$5 http=$6 nodiscover=$7 static_json=$8
    local nodekey="$datadir/geth/nodekey" pubkey enode_url peer_id
    mkdir -p "$datadir/geth"
    openssl rand -hex 32 > "$nodekey"
    pubkey=$("$BOOTNODE" -nodekey "$nodekey" -writeaddress)
    enode_url="enode://${pubkey}@127.0.0.1:${p2p}?discport=${p2p}"
    peer_id=$("$PYTHON" - "$pubkey" <<'PY'
import sys
from Crypto.Hash import keccak
k=keccak.new(digest_bits=256); k.update(bytes.fromhex(sys.argv[1])); print(k.hexdigest())
PY
)
    "$GETH" --datadir "$datadir" dumpconfig > "$datadir/config.toml"
    write_node_config "$datadir" "$p2p" "$http" "$nodiscover" "$static_json"
    "$GETH" --datadir "$datadir" init "$STATE_DIR/genesis.json" > "$datadir/init.log" 2>&1
    printf '%s,%s,%s,%s,%s,%s,%s\n' "$peer_id" "$label" "$cohort" "$role" "$enode_url" "$p2p" "$http" >> "$MANIFEST"
    PREPARED_DIR=$datadir
    PREPARED_ENODE=$enode_url
}

start_peer() {
    local datadir=$1 p2p=$2 http=$3 role=$4 discovery_mode=$5
    local -a attack_env=() discovery_args=()
    case "$discovery_mode" in
        bootnode) discovery_args=(--bootnodes "$BOOT_ENODE" --discovery.v4) ;;
        discovery) discovery_args=(--discovery.v4) ;;
        nodiscover) discovery_args=(--nodiscover) ;;
        *) echo "invalid discovery mode: $discovery_mode" >&2; return 2 ;;
    esac
    if [[ "$role" == malicious ]]; then
        attack_env=(CORE_GETH_DOWNLOADER_EXPERIMENT_ENABLED=1
            CORE_GETH_DOWNLOADER_EXPERIMENT_NETWORK_ID="$CHAIN_ID"
            CORE_GETH_DOWNLOADER_EXPERIMENT_VICTIM_IDS="$VICTIM_NODE_ID"
            CORE_GETH_DOWNLOADER_EXPERIMENT_TD_OFFSET="$TD_OFFSET")
    fi
    if [[ "$datadir" == "$STATE_DIR/victim" ]]; then
        attack_env+=(CORE_GETH_DOWNLOADER_EXPERIMENT_OBSERVE_SYNC=1)
    fi
    nohup env "${attack_env[@]}" "$GETH" --config "$datadir/config.toml" --datadir "$datadir" \
        --nodekey "$datadir/geth/nodekey" --ipcdisable --port "$p2p" --http --http.addr 127.0.0.1 \
        --http.port "$http" --http.api eth,net,admin,debug --http.vhosts '*' "${discovery_args[@]}" \
        --networkid "$CHAIN_ID" --maxpeers "$MAX_PEERS" --syncmode full --log.format logfmt --verbosity 3 \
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

echo "[core-geth-experiment-1] output=$OUT_DIR duration=${DURATION}s chain=$CHAIN_ID TD-offset=$TD_OFFSET source=$SOURCE_COMMIT"
echo "[core-geth-experiment-1] stopping prior nodes and preparing a fresh Clique chain"
stop_runtime_nodes
if [[ -d "$STATE_DIR" ]]; then rm -rf -- "$STATE_DIR"; fi
mkdir -p "$STATE_DIR" "$OUT_DIR/logs" .local/core_geth_bootnode

mkdir -p "$STATE_DIR/validator/geth"
ACCOUNT_OUTPUT=$("$GETH" --datadir "$STATE_DIR/validator" account new --password keys/password.txt 2>&1)
printf '%s\n' "$ACCOUNT_OUTPUT" > "$STATE_DIR/account-create.log"
VALIDATOR_ADDRESS=$(sed -n 's/.*Public address of the key: *\(0x[0-9A-Fa-f]*\).*/\1/p' <<< "$ACCOUNT_OUTPUT" | head -n 1)
[[ "$VALIDATOR_ADDRESS" =~ ^0x[0-9A-Fa-f]{40}$ ]] || { echo "failed to parse Clique signer address" >&2; exit 1; }
"$BOOTNODE" -genkey "$STATE_DIR/validator/geth/nodekey"

"$PYTHON" - "$STATE_DIR/genesis.json" "$CHAIN_ID" "$VALIDATOR_ADDRESS" <<'PY'
import json, sys
from pathlib import Path
path, chain_id, signer = sys.argv[1:]
signer = signer.lower().removeprefix("0x")
config = {"chainId": int(chain_id), "homesteadBlock": 0, "eip150Block": 0,
          "eip155Block": 0, "eip158Block": 0, "byzantiumBlock": 0,
          "constantinopleBlock": 0, "petersburgBlock": 0, "istanbulBlock": 0,
          "muirGlacierBlock": 0, "berlinBlock": 0, "londonBlock": 0,
          "clique": {"period": 1, "epoch": 30000}}
extra = "0x" + "00" * 32 + signer + "00" * 65
genesis = {"config": config, "nonce": "0x0", "timestamp": "0x0", "extraData": extra,
           "gasLimit": "0x1c9c380", "difficulty": "0x1", "mixHash": "0x" + "00" * 32,
           "coinbase": "0x" + "00" * 20, "baseFeePerGas": "0x3b9aca00",
           "alloc": {signer: {"balance": "0x3635c9adc5dea00000"}}}
Path(path).write_text(json.dumps(genesis, indent=2) + "\n")
PY

BOOTNODE_KEY=.local/core_geth_bootnode/bootnode.key
if [[ ! -f "$BOOTNODE_KEY" ]]; then "$BOOTNODE" -genkey "$BOOTNODE_KEY"; fi
nohup "$BOOTNODE" -nodekey "$BOOTNODE_KEY" -addr 127.0.0.1:30301 -verbosity 3 \
    > "$STATE_DIR/bootnode.log" 2>&1 &
BOOTNODE_PID=$!
echo "$BOOTNODE_PID" > .local/core_geth_bootnode/pid
sleep 1
kill -0 "$BOOTNODE_PID"
BOOT_PUBKEY=$("$BOOTNODE" -nodekey "$BOOTNODE_KEY" -writeaddress)
BOOT_ENODE="enode://${BOOT_PUBKEY}@127.0.0.1:0?discport=30301"

"$GETH" --datadir "$STATE_DIR/validator" init "$STATE_DIR/genesis.json" > "$STATE_DIR/validator/init.log" 2>&1
"$GETH" --datadir "$STATE_DIR/validator" dumpconfig > "$STATE_DIR/validator/config.toml"
write_node_config "$STATE_DIR/validator" 30303 8545 false '[]'
nohup "$GETH" --config "$STATE_DIR/validator/config.toml" --datadir "$STATE_DIR/validator" \
    --nodekey "$STATE_DIR/validator/geth/nodekey" --ipcdisable --port 30303 --http --http.addr 127.0.0.1 \
    --http.port 8545 --http.api eth,net,admin,debug --http.vhosts '*' --bootnodes "$BOOT_ENODE" \
    --discovery.v4 --networkid "$CHAIN_ID" --maxpeers "$MAX_PEERS" --syncmode full \
    --unlock "$VALIDATOR_ADDRESS" --password keys/password.txt --allow-insecure-unlock --mine \
    --miner.etherbase "$VALIDATOR_ADDRESS" --log.format logfmt --verbosity 3 \
    > "$STATE_DIR/validator/console.log" 2>&1 &
echo $! > "$STATE_DIR/validator/pid"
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
VALIDATOR_PUBKEY=$("$BOOTNODE" -nodekey "$STATE_DIR/validator/geth/nodekey" -writeaddress)
VALIDATOR_ENODE="enode://${VALIDATOR_PUBKEY}@127.0.0.1:30303?discport=30303"
VALIDATOR_ID=$("$PYTHON" - "$VALIDATOR_PUBKEY" <<'PY'
import sys
from Crypto.Hash import keccak
k=keccak.new(digest_bits=256); k.update(bytes.fromhex(sys.argv[1])); print(k.hexdigest())
PY
)

VICTIM_KEY="$SCRIPT_DIR/keys/victim-nodekey"
VICTIM_PUBKEY=$("$BOOTNODE" -nodekey "$VICTIM_KEY" -writeaddress)
VICTIM_NODE_ID=$("$PYTHON" - "$VICTIM_PUBKEY" <<'PY'
import sys
from Crypto.Hash import keccak
k=keccak.new(digest_bits=256); k.update(bytes.fromhex(sys.argv[1])); print(k.hexdigest())
PY
)
VICTIM_ENODE="enode://${VICTIM_PUBKEY}@127.0.0.1:30401?discport=30401"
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
    start_peer "$PREPARED_DIR" "$p2p" "$http" malicious bootnode
done
for index in $(seq 1 9); do
    label=$(printf 'db-honest-%02d' "$index"); p2p=$((31005 + index)); http=$((8805 + index))
    dir="$STATE_DIR/db-peers/$label"
    prepare_peer "$label" db honest "$dir" "$p2p" "$http" false "$("$PYTHON" -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$VALIDATOR_ENODE")"
    DB_SEED_URLS+=("$PREPARED_ENODE"); DB_PEER_PORTS+=("$http"); DB_HONEST_PORTS+=("$http")
    start_peer "$PREPARED_DIR" "$p2p" "$http" honest bootnode
done

CONTROL_DIR="$STATE_DIR/normal-sync"
prepare_peer normal-sync-control control honest "$CONTROL_DIR" 30601 8665 true "$("$PYTHON" -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$VALIDATOR_ENODE")"
CONTROL_ENODE=$PREPARED_ENODE
start_peer "$PREPARED_DIR" 30601 8665 honest nodiscover
wait_rpc 8665 eth_blockNumber

ACTIVE_PEER_PORTS=()
ACTIVE_EVIL_DIRS=()
for index in $(seq 1 33); do
    label=$(printf 'active-malicious-%02d' "$index"); p2p=$((31100 + index - 1)); http=$((8900 + index - 1))
    dir="$STATE_DIR/active-peers/$label"
    prepare_peer "$label" active malicious "$dir" "$p2p" "$http" true "$("$PYTHON" -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$VICTIM_ENODE")"
    ACTIVE_EVIL_DIRS+=("$PREPARED_DIR:$p2p:$http"); ACTIVE_PEER_PORTS+=("$http")
done
ACTIVE_HONEST_DIR="$STATE_DIR/active-peers/active-honest-01"
prepare_peer active-honest-01 active honest "$ACTIVE_HONEST_DIR" 31133 8933 true "[\"$CONTROL_ENODE\",\"$VICTIM_ENODE\"]"
ACTIVE_PEER_PORTS+=(8933)
for entry in "${ACTIVE_EVIL_DIRS[@]}"; do
    IFS=: read -r dir p2p http <<< "$entry"
    start_peer "$dir" "$p2p" "$http" malicious nodiscover
done
start_peer "$ACTIVE_HONEST_DIR" 31133 8933 honest nodiscover

for port in "${DB_PEER_PORTS[@]}" "${ACTIVE_PEER_PORTS[@]}"; do wait_rpc "$port" eth_blockNumber 30; done
wait_for_normal_sync 8665
for port in "${DB_HONEST_PORTS[@]}" 8933; do wait_for_normal_sync "$port"; done

VICTIM_DIR="$STATE_DIR/victim"
mkdir -p "$VICTIM_DIR/geth"
cp "$VICTIM_KEY" "$VICTIM_DIR/geth/nodekey"
"$GETH" --datadir "$VICTIM_DIR" dumpconfig > "$VICTIM_DIR/config.toml"
write_node_config "$VICTIM_DIR" 30401 8645 false '[]'
"$GETH" --datadir "$VICTIM_DIR" init "$STATE_DIR/genesis.json" > "$VICTIM_DIR/init.log" 2>&1
SEEDER="$STATE_DIR/seed-discovery-db"
(cd "$CORE_GETH_DIR" && go build -o "$SEEDER" "$SCRIPT_DIR/seed_discovery_db.go")
"$SEEDER" "$VICTIM_DIR/geth/nodes" "${DB_SEED_URLS[@]}"

{
    printf 'client=core-geth\nsource_commit=%s\nchain_id=%s\nconsensus=clique\n' "$SOURCE_COMMIT" "$CHAIN_ID"
    printf 'clique_signer=%s\ngenesis_hash=%s\nvalidator_height_before_victim=%s\n' "$VALIDATOR_ADDRESS" "$GENESIS_HASH" "$VALIDATOR_HEIGHT"
    printf 'victim_max_peers=%s\nvictim_dial_ratio=%s\nmalicious_td_offset=%s\n' "$MAX_PEERS" "$DIAL_RATIO" "$TD_OFFSET"
    printf 'db_malicious=6\ndb_honest_including_validator=10\nactive_malicious=33\nactive_honest=1\n'
} > "$OUT_DIR/logs/run_metadata.txt"
cp -p "$MANIFEST" "$OUT_DIR/logs/peer_manifest.csv"

echo "[core-geth-experiment-1] ready: validator=$VALIDATOR_HEIGHT, seeds=6 malicious+10 honest, dialers=33 malicious+1 honest"
T0_EPOCH=$(date +%s.%N)
CORE_GETH_EXPERIMENT_1_RUNTIME_DIR="$STATE_DIR" "$PYTHON" ./analyze_core_geth_experiment_1.py collect \
    --start-epoch "$T0_EPOCH" --duration "$DURATION" --max-peers "$MAX_PEERS" \
    --runtime-dir "$STATE_DIR" --out-dir "$OUT_DIR" &
COLLECTOR_PID=$!
start_peer "$VICTIM_DIR" 30401 8645 honest discovery
wait_rpc 8645 eth_blockNumber
wait "$COLLECTOR_PID"
COLLECTOR_PID=
stop_runtime_nodes
CORE_GETH_EXPERIMENT_1_RUNTIME_DIR="$STATE_DIR" "$PYTHON" ./analyze_core_geth_experiment_1.py finalize \
    --start-epoch "$T0_EPOCH" --duration "$DURATION" --runtime-dir "$STATE_DIR" --out-dir "$OUT_DIR"
archive_logs

[[ -s "$OUT_DIR/peer_counts.csv" && -s "$OUT_DIR/sync_height.csv" && -s "$OUT_DIR/sync_attempts.csv" ]]
[[ -s "$OUT_DIR/logs/validator/console.log" && -s "$OUT_DIR/logs/victim/console.log" && -s "$OUT_DIR/logs/normal-sync/console.log" ]]
SUCCESS=true
echo "[core-geth-experiment-1] complete: $OUT_DIR"
