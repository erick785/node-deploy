#!/usr/bin/env bash
# Run Experiment 1 against Bor develop on a local Bor PoA chain.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
BOR_DIR=${BOR_SOURCE_DIR:-"$ROOT_DIR/bor"}
GO_TOOLCHAIN=${BOR_GO_TOOLCHAIN:-go1.26.10}
cd "$SCRIPT_DIR"
. "$SCRIPT_DIR/experiment_setup.sh"
prepare_go_path
prepare_python_env

PYTHON="$SCRIPT_DIR/genesis/.venv/bin/python"
BIN_DIR="$SCRIPT_DIR/.local/bor-bin"
OUT_DIR=${BOR_EXPERIMENT_1_OUTPUT_DIR:-"$ROOT_DIR/data/bor_experiment_1"}
STATE_DIR=${BOR_EXPERIMENT_1_STATE_DIR:-.local/bor_experiment_1}
CHAIN_ID=${BOR_EXPERIMENT_1_CHAIN_ID:-1714}
DURATION=${BOR_EXPERIMENT_1_DURATION:-300}
TD_OFFSET=${BOR_EXPERIMENT_1_TD_OFFSET:-10000000}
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
if [[ ! -d "$BOR_DIR/.git" && ! -f "$BOR_DIR/.git" ]]; then
    echo "bor source is missing: $BOR_DIR" >&2; exit 2
fi
checkout_source_branch "$BOR_DIR" codex/bor-experiment-1
if [[ ! -x "$PYTHON" ]]; then echo "Python environment is missing: $PYTHON" >&2; exit 2; fi
if [[ -L "$OUT_DIR" || -L "$STATE_DIR" ]]; then echo "refusing symlink output/runtime directory" >&2; exit 2; fi
STATE_DIR=$(realpath -m -- "$STATE_DIR")
OUT_DIR=$(realpath -m -- "$OUT_DIR")
MANIFEST="$STATE_DIR/peer_manifest.csv"
"$PYTHON" - "$ROOT_DIR" "$STATE_DIR" "$OUT_DIR" <<'PY'
import sys
from pathlib import Path
root, state, out = (Path(value).resolve() for value in sys.argv[1:])
if state in (root, *root.parents) or out in (root, *root.parents):
    raise SystemExit("refusing a repository/ancestor directory as runtime or output")
if state == out or state in out.parents or out in state.parents:
    raise SystemExit("runtime and output must be separate directories")
if state.is_dir() and any(state.iterdir()) and not (state / ".bor_runtime").is_file():
    raise SystemExit(f"refusing to clear an unrecognized runtime directory: {state}")
PY
mkdir -p "$OUT_DIR" "$BIN_DIR"
if [[ -n "$(find "$OUT_DIR" -mindepth 1 ! -name .gitkeep -print -quit)" ]]; then
    echo "experiment output already exists at $OUT_DIR; archive it before rerunning" >&2; exit 2
fi

SOURCE_COMMIT=$(git -C "$BOR_DIR" rev-parse HEAD)
SOURCE_BRANCH=$(git -C "$BOR_DIR" branch --show-current)
if [[ "$SOURCE_BRANCH" != codex/bor-experiment-1 ]]; then
    echo "bor must be checked out on codex/bor-experiment-1 (current: ${SOURCE_BRANCH:-detached})" >&2; exit 2
fi
echo "[bor-experiment-1] building bor $(git -C "$BOR_DIR" rev-parse --short HEAD) from $SOURCE_BRANCH"
(cd "$BOR_DIR" && GOTOOLCHAIN="$GO_TOOLCHAIN" go build -o "$BIN_DIR/geth" ./cmd/cli)
chmod u+x "$BIN_DIR/geth"
(cd "$BOR_DIR" && GOTOOLCHAIN="$GO_TOOLCHAIN" go build -o "$BIN_DIR/nodekey" "$SCRIPT_DIR/bor_experiment_nodekey.go")
chmod u+x "$BIN_DIR/nodekey"
CLIENT_SHA256=$(sha256sum "$BIN_DIR/geth" | awk '{print $1}')
GETH="$BIN_DIR/geth"
NODEKEY="$BIN_DIR/nodekey"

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
        if ((current > 0 && current >= reference - 10)); then return 0; fi
        sleep 1
    done
    echo "honest peer at RPC $port did not catch up with validator" >&2; return 1
}

write_node_config() {
    local datadir=$1 p2p=$2 http=$3 nodiscover=$4 static_json=$5
    "$GETH" dumpconfig --datadir "$datadir" > "$datadir/config.default.toml"
    "$PYTHON" - "$datadir" "$p2p" "$http" "$nodiscover" "$static_json" "$STATE_DIR" "$BOOT_ENODE" <<'CONFIG'
import json, sys, tomllib
from pathlib import Path

datadir, p2p, http, nodiscover, static_json, state, boot = sys.argv[1:]
datadir = Path(datadir)
data = tomllib.loads((datadir / "config.default.toml").read_text())
data["chain"] = str(Path(state) / "genesis.json")
data["datadir"] = str(datadir)
data["syncmode"] = "full"
data["p2p"].update({"maxpeers": 50, "bind": "127.0.0.1", "port": int(p2p), "nodiscover": nodiscover == "true", "nat": "none", "netrestrict": "127.0.0.0/8", "nodekey": str(datadir / "bor/nodekey")})
data["p2p"]["discovery"].update({"v4disc": True, "v5disc": False, "bootnodes": [boot] if nodiscover == "false" and datadir.name != "victim" else [], "static-nodes": json.loads(static_json), "trusted-nodes": [], "dns": []})
data["heimdall"]["bor.without"] = True
data["devfakeauthor"] = False
validator = datadir.name == "validator"
data["miner"].update({"mine": validator, "etherbase": "0x71562b71999873DB5b286dF957af199Ec94617F7", "blocktime": "1s", "recommit": "1s"})
data["accounts"].update({"unlock": ["0x71562b71999873DB5b286dF957af199Ec94617F7"] if validator else [], "password": str(Path(state) / "password.txt"), "allow-insecure-unlock": True})
data["jsonrpc"]["ipcdisable"] = True
data["jsonrpc"]["http"].update({"enabled": True, "host": "127.0.0.1", "port": int(http), "api": ["eth", "net", "admin", "debug", "bor"], "vhosts": ["*"]})
data["grpc"]["addr"] = ""

def key(name):
    return name if name.replace("-", "").replace("_", "").isalnum() else json.dumps(name)

def value(item):
    if isinstance(item, bool): return "true" if item else "false"
    if isinstance(item, str): return json.dumps(item)
    if isinstance(item, list): return "[" + ", ".join(value(part) for part in item) + "]"
    if isinstance(item, dict): return "{ " + ", ".join(f"{key(k)} = {value(v)}" for k, v in item.items()) + " }"
    return str(item)

lines = []
def emit(section, prefix=()):
    if prefix: lines.append("[" + ".".join(key(part) for part in prefix) + "]")
    lines.extend(f"{key(k)} = {value(v)}" for k, v in section.items() if not isinstance(v, dict))
    for name, table in section.items():
        if isinstance(table, dict):
            lines.append("")
            emit(table, prefix + (name,))

emit(data)
(datadir / "config.toml").write_text("\n".join(lines) + "\n")
CONFIG
}

prepare_peer() {
    local label=$1 cohort=$2 role=$3 datadir=$4 p2p=$5 http=$6 nodiscover=$7 static_json=$8
    local nodekey="$datadir/bor/nodekey" pubkey enode_url peer_id
    mkdir -p "$datadir/bor"
    openssl rand -hex 32 > "$nodekey"
    pubkey=$("$NODEKEY" public-key "$nodekey")
    enode_url="enode://${pubkey}@127.0.0.1:${p2p}?discport=${p2p}"
    peer_id=$("$PYTHON" - "$pubkey" <<'PY'
import sys
from Crypto.Hash import keccak
k=keccak.new(digest_bits=256); k.update(bytes.fromhex(sys.argv[1])); print(k.hexdigest())
PY
)
    write_node_config "$datadir" "$p2p" "$http" "$nodiscover" "$static_json"
    printf "Genesis will be initialized by bor server from %s\n" "$STATE_DIR/genesis.json" > "$datadir/init.log"
    printf '%s,%s,%s,%s,%s,%s,%s\n' "$peer_id" "$label" "$cohort" "$role" "$enode_url" "$p2p" "$http" >> "$MANIFEST"
    PREPARED_DIR=$datadir
    PREPARED_ENODE=$enode_url
}

start_peer() {
    local datadir=$1 p2p=$2 http=$3 role=$4 discovery_mode=$5
    local -a attack_env=() discovery_args=()
    case "$discovery_mode" in
        bootnode) discovery_args=(--bootnodes "$BOOT_ENODE") ;;
        discovery) discovery_args=() ;;
        nodiscover) discovery_args=(--nodiscover) ;;
        *) echo "invalid discovery mode: $discovery_mode" >&2; return 2 ;;
    esac
    if [[ "$role" == malicious ]]; then
        attack_env=(BOR_DOWNLOADER_EXPERIMENT_ENABLED=1
            BOR_DOWNLOADER_EXPERIMENT_NETWORK_ID="$CHAIN_ID"
            BOR_DOWNLOADER_EXPERIMENT_VICTIM_IDS="$VICTIM_NODE_ID"
            BOR_DOWNLOADER_EXPERIMENT_TD_OFFSET="$TD_OFFSET")
    fi
    if [[ "$datadir" == "$STATE_DIR/victim" ]]; then
        attack_env+=(BOR_DOWNLOADER_EXPERIMENT_OBSERVE_SYNC=1)
    fi
    nohup env "${attack_env[@]}" "$GETH" server --config "$datadir/config.toml" \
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
        done < <(find "$STATE_DIR/$node" -type f \( -name console.log -o -name init.log -o -name config.log -o -name config.toml -o -name config.default.toml \) -print0)
    done
    cp -p "$MANIFEST" "$archive/peer_manifest.csv"
    cp -p "$STATE_DIR/genesis.json" "$archive/genesis.json"
}

verify_nodes() {
    local phase=$1
    "$PYTHON" - "$MANIFEST" "$GENESIS_HASH" "$CHAIN_ID" "$phase" "$OUT_DIR/logs/$phase-nodes.json" <<'PY'
import csv, json, sys
from urllib.request import Request, urlopen
manifest, genesis, network, phase, output = sys.argv[1:]
with open(manifest, newline="") as source:
    rows = list(csv.DictReader(source))
if len(rows) != 51:
    raise SystemExit(f"expected 50 candidates and one control, got {len(rows)}")
if phase == "final":
    rows.append({"label": "victim", "http_port": "8645"})
def rpc(port, method, params):
    body = json.dumps({"jsonrpc":"2.0", "id":1, "method":method, "params":params}).encode()
    request = Request(f"http://127.0.0.1:{port}", data=body, headers={"Content-Type":"application/json"})
    with urlopen(request, timeout=3) as response:
        return json.load(response)["result"]
observed = []
for row in rows:
    port = row["http_port"]
    actual_genesis = rpc(port, "eth_getBlockByNumber", ["0x0", False])["hash"]
    actual_network = rpc(port, "net_version", [])
    if actual_genesis != genesis or actual_network != network:
        raise SystemExit(f"chain mismatch at {row['label']}")
    observed.append({"label":row["label"], "port":port, "genesis":actual_genesis,
                     "network":actual_network, "height":int(rpc(port, "eth_blockNumber", []), 16)})
with open(output, "w") as target:
    json.dump(observed, target, indent=2)
    target.write("\n")
print(f"Verified {len(observed)} live node RPCs with the same genesis/network ({phase})")
PY
}

echo "[bor-experiment-1] output=$OUT_DIR duration=${DURATION}s chain=$CHAIN_ID TD-offset=$TD_OFFSET source=$SOURCE_COMMIT"
echo "[bor-experiment-1] stopping prior nodes and preparing a fresh Bor chain"
stop_runtime_nodes
if [[ -d "$STATE_DIR" ]]; then rm -rf -- "$STATE_DIR"; fi
mkdir -p "$STATE_DIR/bootnode" "$OUT_DIR/logs"
touch "$STATE_DIR/.bor_runtime"

mkdir -p "$STATE_DIR/validator/bor"
# The Bor integration-test contracts authorize these public fixture signers.
"$PYTHON" - "$BOR_DIR/tests/bor/bor_test.go" "$STATE_DIR/validator.key" <<'KEY'
import re, sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
match = re.search(r'pkey1, _ = crypto.HexToECDSA\("([0-9a-f]{64})"\)', text)
if not match:
    raise SystemExit("Bor integration-test signer fixture is missing")
Path(sys.argv[2]).write_text(match[1] + "\n")
Path(sys.argv[2]).chmod(0o600)
KEY
cp keys/password.txt "$STATE_DIR/password.txt"
VALIDATOR_ADDRESS=$("$NODEKEY" import-account "$STATE_DIR/validator" "$STATE_DIR/validator.key" "$STATE_DIR/password.txt" 2> "$STATE_DIR/account-create.log")
[[ "$VALIDATOR_ADDRESS" =~ ^0x[0-9A-Fa-f]{40}$ ]] || { echo "failed to import Bor development signer" >&2; exit 1; }
"$NODEKEY" generate "$STATE_DIR/validator/bor/nodekey"

GENESIS_HELPER="$STATE_DIR/generate-genesis"
(cd "$BOR_DIR" && GOTOOLCHAIN="$GO_TOOLCHAIN" go build -o "$GENESIS_HELPER" "$SCRIPT_DIR/generate_bor_experiment_genesis.go")
"$GENESIS_HELPER" "$BOR_DIR/tests/bor/testdata/genesis_2val.json" "$STATE_DIR/genesis.json" "$CHAIN_ID" 10000 "$VALIDATOR_ADDRESS"

BOOTNODE_KEY="$STATE_DIR/bootnode/bootnode.key"
if [[ ! -f "$BOOTNODE_KEY" ]]; then "$NODEKEY" generate "$BOOTNODE_KEY"; fi
nohup "$GETH" bootnode --node-key "$BOOTNODE_KEY" --listen-addr 127.0.0.1:30301 --nat none --metrics=false --verbosity 3 \
    > "$STATE_DIR/bootnode.log" 2>&1 &
BOOTNODE_PID=$!
echo "$BOOTNODE_PID" > "$STATE_DIR/bootnode/pid"
sleep 1
kill -0 "$BOOTNODE_PID"
BOOT_PUBKEY=$("$NODEKEY" public-key "$BOOTNODE_KEY")
BOOT_ENODE="enode://${BOOT_PUBKEY}@127.0.0.1:0?discport=30301"

write_node_config "$STATE_DIR/validator" 30303 8545 false '[]'
printf 'Genesis initialized on startup\n' > "$STATE_DIR/validator/init.log"
start_peer "$STATE_DIR/validator" 30303 8545 honest bootnode
wait_rpc 8545 eth_blockNumber 120
for _ in $(seq 1 120); do
    if (( $(node_height 8545) >= 10 )); then break; fi
    sleep 1
done
VALIDATOR_HEIGHT=$(node_height 8545)
((VALIDATOR_HEIGHT >= 10)) || { echo "Bor validator did not produce blocks" >&2; exit 1; }
GENESIS_HASH=$("$PYTHON" - <<'PY'
import json
from urllib.request import Request, urlopen
request = Request("http://127.0.0.1:8545", data=b'{"jsonrpc":"2.0","method":"eth_getBlockByNumber","params":["0x0",false],"id":1}', headers={"Content-Type":"application/json"})
with urlopen(request, timeout=3) as response:
    print(json.load(response)["result"]["hash"])
PY
)
VALIDATOR_PUBKEY=$("$NODEKEY" public-key "$STATE_DIR/validator/bor/nodekey")
VALIDATOR_ENODE="enode://${VALIDATOR_PUBKEY}@127.0.0.1:30303?discport=30303"
VALIDATOR_ID=$("$PYTHON" - "$VALIDATOR_PUBKEY" <<'PY'
import sys
from Crypto.Hash import keccak
k=keccak.new(digest_bits=256); k.update(bytes.fromhex(sys.argv[1])); print(k.hexdigest())
PY
)

VICTIM_KEY="$SCRIPT_DIR/keys/victim-nodekey"
VICTIM_PUBKEY=$("$NODEKEY" public-key "$VICTIM_KEY")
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
mkdir -p "$VICTIM_DIR/bor"
cp "$VICTIM_KEY" "$VICTIM_DIR/bor/nodekey"
write_node_config "$VICTIM_DIR" 30401 8645 false '[]'
printf "Genesis initialized on startup\n" > "$VICTIM_DIR/init.log"
SEEDER="$STATE_DIR/seed-discovery-db"
(cd "$BOR_DIR" && GOTOOLCHAIN="$GO_TOOLCHAIN" go build -o "$SEEDER" "$SCRIPT_DIR/seed_discovery_db_bor.go")
"$SEEDER" "$VICTIM_DIR/bor/nodes" "${DB_SEED_URLS[@]}"
VALIDATOR_HEIGHT=$(node_height 8545)

{
    printf 'client=bor\nsource_branch=%s\nsource_commit=%s\nclient_sha256=%s\ngo_toolchain=%s\nchain_id=%s\nconsensus=bor\n' "$SOURCE_BRANCH" "$SOURCE_COMMIT" "$CLIENT_SHA256" "$GO_TOOLCHAIN" "$CHAIN_ID"
    printf 'bor_signer=%s\ngenesis_hash=%s\nvalidator_height_before_victim=%s\n' "$VALIDATOR_ADDRESS" "$GENESIS_HASH" "$VALIDATOR_HEIGHT"
    printf 'victim_max_peers=%s\nvictim_dial_ratio=%s\nmalicious_td_offset=%s\n' "$MAX_PEERS" "$DIAL_RATIO" "$TD_OFFSET"
    printf 'sprint_length=10000\nwithout_heimdall=true\ndev_fake_author=false\nauthorized_signers=2\nlive_block_producers=1\ndb_malicious=6\ndb_honest_including_validator=10\nactive_malicious=33\nactive_honest=1\n'
} > "$OUT_DIR/logs/run_metadata.txt"
cp -p "$MANIFEST" "$OUT_DIR/logs/peer_manifest.csv"
verify_nodes preflight
VALIDATOR_HEIGHT=$(node_height 8545)

echo "[bor-experiment-1] ready: validator=$VALIDATOR_HEIGHT, seeds=6 malicious+10 honest, dialers=33 malicious+1 honest"
T0_EPOCH=$(date +%s.%N)
printf 'observation_start_epoch=%s\nobservation_duration_seconds=%s\n' "$T0_EPOCH" "$DURATION" >> "$OUT_DIR/logs/run_metadata.txt"
BOR_EXPERIMENT_1_RUNTIME_DIR="$STATE_DIR" "$PYTHON" ./analyze_bor_experiment_1.py collect \
    --start-epoch "$T0_EPOCH" --duration "$DURATION" --max-peers "$MAX_PEERS" \
    --runtime-dir "$STATE_DIR" --out-dir "$OUT_DIR" &
COLLECTOR_PID=$!
start_peer "$VICTIM_DIR" 30401 8645 honest discovery
wait_rpc 8645 eth_blockNumber
wait "$COLLECTOR_PID"
COLLECTOR_PID=
verify_nodes final
stop_runtime_nodes
BOR_EXPERIMENT_1_RUNTIME_DIR="$STATE_DIR" "$PYTHON" ./analyze_bor_experiment_1.py finalize \
    --start-epoch "$T0_EPOCH" --duration "$DURATION" --runtime-dir "$STATE_DIR" --out-dir "$OUT_DIR"
archive_logs

[[ -s "$OUT_DIR/peer_counts.csv" && -s "$OUT_DIR/sync_height.csv" && -s "$OUT_DIR/sync_attempts.csv" ]]
[[ -s "$OUT_DIR/logs/validator/console.log" && -s "$OUT_DIR/logs/victim/console.log" && -s "$OUT_DIR/logs/normal-sync/console.log" ]]
SUCCESS=true
echo "[bor-experiment-1] complete: $OUT_DIR"
