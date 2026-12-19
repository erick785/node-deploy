#!/usr/bin/env bash
# Ronin Experiment 1: supported Clique single-signer chain, 16 DB seeds + 34 dialers.
set -euo pipefail
export TZ=UTC
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
cd "$SCRIPT_DIR"
. "$SCRIPT_DIR/experiment_setup.sh"
prepare_go_path
prepare_python_env
SOURCE_DIR=${RONIN_SOURCE_DIR:-"$ROOT_DIR/ronin"}
GO_TOOLCHAIN=${RONIN_GO_TOOLCHAIN:-go1.26.8}
OUT_DIR=${RONIN_EXPERIMENT_1_OUTPUT_DIR:-"$ROOT_DIR/data/ronin_experiment_1"}
STATE_DIR=${RONIN_EXPERIMENT_1_STATE_DIR:-"$SCRIPT_DIR/.local/ronin_experiment_1"}
PYTHON="$SCRIPT_DIR/genesis/.venv/bin/python"
BIN_DIR="$SCRIPT_DIR/.local/ronin-bin"
DURATION=300
MAX_PEERS=50
TD_OFFSET=10000000
COLLECTOR_PID=
COMPLETE=false
usage() { echo "Usage: $0 [--duration SECONDS] (default: 300)"; }
while (($#)); do
    case "$1" in
        --duration) (($# >= 2)) || { usage; exit 2; }; DURATION=$2; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
[[ "$DURATION" =~ ^[1-9][0-9]*$ ]] && ((DURATION <= 3600)) || { echo 'invalid duration'; exit 2; }
checkout_source_branch "$SOURCE_DIR" main
[[ ! -L "$STATE_DIR" && ! -L "$OUT_DIR" ]] || { echo 'symlink directories are not allowed'; exit 2; }
STATE_DIR=$(realpath -m -- "$STATE_DIR")
OUT_DIR=$(realpath -m -- "$OUT_DIR")
MANIFEST="$STATE_DIR/peer_manifest.csv"
"$PYTHON" - "$ROOT_DIR" "$SOURCE_DIR" "$STATE_DIR" "$OUT_DIR" <<'PY'
import sys
from pathlib import Path
root, source, state, out = map(lambda v: Path(v).resolve(), sys.argv[1:])
for p in (state, out):
    if p in (root, source, *root.parents, *source.parents) or p == Path('/tmp') or source in p.parents:
        raise SystemExit(f'unsafe runtime/output path: {p}')
if state == out or state in out.parents or out in state.parents:
    raise SystemExit('runtime and output must be separate')
if state.exists() and any(state.iterdir()):
    raise SystemExit('runtime exists: stop the previous run and clean its runtime first')
if out.exists() and any(out.iterdir()):
    raise SystemExit('output exists: choose a new empty output directory')
PY
mkdir -p "$BIN_DIR" "$STATE_DIR" "$OUT_DIR/logs"
touch "$STATE_DIR/.ronin_runtime"
# Serialize runs using the shared port set. Existing unrelated processes are never stopped.
exec 9>"$SCRIPT_DIR/.local/ronin-experiment.lock"
flock -n 9 || { echo 'another Ronin experiment is running'; exit 2; }
stop_nodes() {
    local file pid
    local -a pids=()
    while IFS= read -r file; do
        pid=$(cat "$file")
        if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
            # Never kill a reused PID that does not belong to this runtime.
            if [[ -r "/proc/$pid/cmdline" ]] && grep -aqF "$STATE_DIR/" "/proc/$pid/cmdline"; then
                kill "$pid" 2>/dev/null || true; pids+=("$pid")
            fi
        fi
    done < <(find "$STATE_DIR" -name pid -type f)
    for _ in $(seq 1 15); do
        local alive=false
        for pid in "${pids[@]}"; do kill -0 "$pid" 2>/dev/null && alive=true || true; done
        [[ "$alive" == true ]] || break
        sleep 1
    done
    for pid in "${pids[@]}"; do
        if kill -0 "$pid" 2>/dev/null && [[ -r "/proc/$pid/cmdline" ]] && grep -aqF "$STATE_DIR/" "/proc/$pid/cmdline"; then kill -9 "$pid" 2>/dev/null || true; fi
        wait "$pid" 2>/dev/null || true
    done
    find "$STATE_DIR" -name pid -type f -delete
}
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    if [[ -n "$COLLECTOR_PID" ]]; then kill "$COLLECTOR_PID" 2>/dev/null || true; wait "$COLLECTOR_PID" 2>/dev/null || true; fi
    if [[ -f "$STATE_DIR/.ronin_runtime" ]]; then
        stop_nodes
        if [[ "$COMPLETE" != true ]]; then
            echo '[ronin-experiment-1] invalid/incomplete run: last node log lines:' >&2
            find "$STATE_DIR" -type f \( -name console.log -o -name config.log -o -name init.log \) -exec tail -n 8 {} \; >&2
        fi
        find "$STATE_DIR" -depth -delete
    fi
    if [[ "$COMPLETE" != true ]]; then find "$OUT_DIR" -depth -delete; fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
exec > >(tee "$OUT_DIR/logs/runner-console.log") 2>&1
"$PYTHON" - <<'PY'
import socket
ports=[30303,30401,30601,8545,8645,8665,*range(31000,31015),*range(31100,31134),*range(8800,8815),*range(8900,8934)]
for port in ports:
    with socket.socket() as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try: s.bind(('127.0.0.1',port))
        except OSError: raise SystemExit(f'port {port} is occupied; no nodes were stopped')
with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as s: s.bind(('127.0.0.1',30301))
PY
SOURCE_COMMIT=$(git -C "$SOURCE_DIR" rev-parse HEAD)
SOURCE_BRANCH=$(git -C "$SOURCE_DIR" branch --show-current)
echo "[ronin-experiment-1] building $SOURCE_BRANCH $SOURCE_COMMIT"
for name in ronin bootnode; do
    (cd "$SOURCE_DIR" && GOTOOLCHAIN="$GO_TOOLCHAIN" go build -o "$BIN_DIR/$name" "./cmd/$name")
done
(cd "$SOURCE_DIR" && GOTOOLCHAIN="$GO_TOOLCHAIN" go build -o "$BIN_DIR/experiment-tools" "$SCRIPT_DIR/ronin_experiment_tools.go")
TOOLS="$BIN_DIR/experiment-tools"

rpc() { "$PYTHON" - "$1" "$2" "${3:-[]}" <<'PY'
import sys,json
from analyze_ronin_experiment_1 import rpc
print(json.dumps(rpc(int(sys.argv[1]),sys.argv[2],json.loads(sys.argv[3]))))
PY
}
height() { rpc "$1" eth_blockNumber | "$PYTHON" -c 'import sys,json; print(int(json.load(sys.stdin),16))'; }
wait_rpc() {
    for _ in $(seq 1 60); do
        if height "$1" >/dev/null 2>&1; then return 0; fi
        sleep 1
    done
    echo "RPC not ready: $1" >&2; return 1
}
wait_synced() {
    local h r
    for _ in $(seq 1 90); do
        h=$(height "$1"); r=$(height 8545)
        if ((h > 0 && h >= r-5)); then return 0; fi
        sleep 1
    done
    echo "honest node failed preflight synchronization: $1" >&2; return 1
}
key() {
    mkdir -p "$1/ronin"
    "$TOOLS" key "$1/ronin/nodekey" "$2" > "$1/identity.json"
}
field() { "$PYTHON" -c 'import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1/identity.json" "$2"; }
prepare() {
    local dir=$1 label=$2 cohort=$3 role=$4 p2p=$5 http=$6 static=$7
    [[ -f "$dir/identity.json" ]] || key "$dir" "$p2p" en
    printf '%s\n' "$static" > "$dir/ronin/static-nodes.json"
    "$BIN_DIR/ronin" --datadir "$dir" --log.json init "$STATE_DIR/genesis.json" > "$dir/init.log" 2>&1
    printf '%s,%s,%s,%s,%s,%s,%s\n' "$(field "$dir" peer_id)" "$label" "$cohort" "$role" "$(field "$dir" enode)" "$p2p" "$http" >> "$MANIFEST"
}
start_node() {
    local dir=$1 type=$2 p2p=$3 http=$4 role=$5 discover=$6
    local -a envs=() extra=()
    if [[ "$role" == malicious ]]; then
        envs+=(RONIN_EXPERIMENT_ENABLED=1 RONIN_EXPERIMENT_NETWORK_ID=1714 RONIN_EXPERIMENT_VICTIM_ID="$VICTIM_ID" RONIN_EXPERIMENT_TD_OFFSET="$TD_OFFSET")
    fi
    [[ "$dir" != "$STATE_DIR/victim" ]] || envs+=(RONIN_EXPERIMENT_OBSERVE_SYNC=1)
    if [[ "$discover" == no ]]; then extra+=(--nodiscover --bootnodes '');
    elif [[ "$discover" == db ]]; then extra+=(--bootnodes '');
    else extra+=(--bootnodes "$BOOT_ENODE"); fi
    if [[ "$type" == validator ]]; then
        extra+=(--mine --unlock "$(field "$dir" address)" --password "$STATE_DIR/password.txt" --allow-insecure-unlock --miner.etherbase "$(field "$dir" address)")
    fi
    local -a args=("$BIN_DIR/ronin" --datadir "$dir" --nodekey "$dir/ronin/nodekey"
        --networkid 1714 --port "$p2p" --maxpeers "$MAX_PEERS" --nat none --netrestrict 127.0.0.0/8
        --http --http.addr 127.0.0.1 --http.port "$http" --http.api eth,net,admin,debug
        --http.vhosts localhost,127.0.0.1 --ipcdisable --syncmode full --verbosity 3 --log.json --cache 128 --discovery.dns "" "${extra[@]}")
    printf '%q ' env "${envs[@]}" "${args[@]}" > "$dir/launch-command.txt"; echo >> "$dir/launch-command.txt"
    "$PYTHON" - "$dir/launch-config.json" "${args[@]}" <<'PY'
import json,sys
json.dump({'argv':sys.argv[2:]},open(sys.argv[1],'w'),indent=2)
PY
    env "${envs[@]}" "${args[@]}" > "$dir/console.log" 2>&1 &
    echo $! > "$dir/pid"
}
verify_nodes() {
    "$PYTHON" - "$MANIFEST" "$OUT_DIR/logs/$1-nodes.json" "$1" "$GENESIS_HASH" <<'PY'
import csv,json,sys
from analyze_ronin_experiment_1 import rpc
rows=list(csv.DictReader(open(sys.argv[1])))
if sys.argv[3]=='final': rows.append(dict(label='victim',http_port='8645'))
checks=[]
for r in rows:
    port=int(r['http_port'])
    genesis=rpc(port,'eth_getBlockByNumber',['0x0',False])['hash']
    network=rpc(port,'net_version')
    h=int(rpc(port,'eth_blockNumber'),16)
    info=rpc(port,'admin_nodeInfo')
    if genesis!=sys.argv[4] or str(network)!='1714': raise SystemExit(f'inconsistent genesis/network: {r["label"]}')
    checks.append(dict(label=r['label'],port=port,genesis=genesis,network=network,height=h,node_info=info))
json.dump(checks,open(sys.argv[2],'w'),indent=2)
print(f'Verified {len(checks)} live node RPCs with identical genesis/network ({sys.argv[3]})')
PY
}

echo '[ronin-experiment-1] preparing fresh supported Clique chain'
key "$STATE_DIR/validator" 30303 cn
key "$STATE_DIR/victim" 30401 en
key "$STATE_DIR/bootnode" 30301 bn
VICTIM_ID=$(field "$STATE_DIR/victim" peer_id)
VICTIM_ENODE=$(field "$STATE_DIR/victim" enode)
VALIDATOR_ENODE=$(field "$STATE_DIR/validator" enode)
BOOT_ENODE=$(field "$STATE_DIR/bootnode" enode)
"$TOOLS" genesis "$STATE_DIR/genesis.json" "$STATE_DIR/validator/ronin/nodekey"
printf 'peer_id,label,cohort,role,enode,p2p_port,http_port\n' > "$MANIFEST"
"$BIN_DIR/bootnode" -nodekey "$STATE_DIR/bootnode/ronin/nodekey" -addr 127.0.0.1:30301 \
    -netrestrict 127.0.0.0/8 -nat none -verbosity 3 > "$STATE_DIR/bootnode/console.log" 2>&1 &
echo $! > "$STATE_DIR/bootnode/pid"
prepare "$STATE_DIR/validator" db-honest-validator db honest 30303 8545 '[]'
openssl rand -hex 16 > "$STATE_DIR/password.txt"
"$BIN_DIR/ronin" --datadir "$STATE_DIR/validator" --lightkdf account import --password "$STATE_DIR/password.txt" "$STATE_DIR/validator/ronin/nodekey" > "$STATE_DIR/validator/account-import.log" 2>&1
start_node "$STATE_DIR/validator" validator 30303 8545 honest yes
wait_rpc 8545
for _ in $(seq 1 90); do (( $(height 8545) >= 10 )) && break; sleep 1; done
(( $(height 8545) >= 10 )) || { echo 'validator did not produce blocks'; exit 1; }
GENESIS_HASH=$(rpc 8545 eth_getBlockByNumber '["0x0",false]' | "$PYTHON" -c 'import json,sys;print(json.load(sys.stdin)["hash"])')
DB_SEEDS=("$VALIDATOR_ENODE")
HONEST_PORTS=(8545)
for i in $(seq 0 14); do
    if ((i<6)); then role=malicious; label=$(printf 'db-malicious-%02d' "$i"); else role=honest; label=$(printf 'db-honest-%02d' "$((i-5))"); fi
    dir="$STATE_DIR/db-peers/$label"; p2p=$((31000+i)); http=$((8800+i))
    prepare "$dir" "$label" db "$role" "$p2p" "$http" "[\"$VALIDATOR_ENODE\"]"
    DB_SEEDS+=("$(field "$dir" enode)")
    [[ "$role" != honest ]] || HONEST_PORTS+=("$http")
    start_node "$dir" en "$p2p" "$http" "$role" yes
done
prepare "$STATE_DIR/normal-sync" normal-sync-control control honest 30601 8665 "[\"$VALIDATOR_ENODE\"]"
CONTROL_ENODE=$(field "$STATE_DIR/normal-sync" enode)
start_node "$STATE_DIR/normal-sync" en 30601 8665 honest no
HONEST_PORTS+=(8665 8933)
for i in $(seq 0 33); do
    role=malicious; label=$(printf 'active-malicious-%02d' "$((i+1))"); static="[\"$VICTIM_ENODE\"]"
    if ((i==33)); then role=honest; label=active-honest-01; static="[\"$CONTROL_ENODE\",\"$VICTIM_ENODE\"]"; fi
    dir="$STATE_DIR/active-peers/$label"; p2p=$((31100+i)); http=$((8900+i))
    prepare "$dir" "$label" active "$role" "$p2p" "$http" "$static"
    start_node "$dir" en "$p2p" "$http" "$role" no
done
for port in 8665 $(seq 8800 8814) $(seq 8900 8933); do wait_rpc "$port"; done
for port in "${HONEST_PORTS[@]}"; do wait_synced "$port"; done
# Victim has an empty chain and exactly these 16 DB records, no static/trusted peers.
printf '[]\n' > "$STATE_DIR/victim/ronin/static-nodes.json"
"$BIN_DIR/ronin" --datadir "$STATE_DIR/victim" --log.json init "$STATE_DIR/genesis.json" > "$STATE_DIR/victim/init.log" 2>&1
"$TOOLS" seed "$STATE_DIR/victim/ronin/nodes" "${DB_SEEDS[@]}" | tee "$OUT_DIR/logs/seed-verification.txt"
verify_nodes preflight
{
    printf 'client=ronin\nsource_branch=%s\nsource_commit=%s\ngo_toolchain=%s\n' "$SOURCE_BRANCH" "$SOURCE_COMMIT" "$GO_TOOLCHAIN"
    printf 'chain_id=1714\nconsensus=clique\nvalidators=1\nblock_period_seconds=1\ngenesis_hash=%s\n' "$GENESIS_HASH"
    printf 'victim_max_peers=50\nvictim_dial_ratio=3\nconsensus_scope=local_clique_not_mainnet_dpos\n'
    printf 'db_malicious=6\ndb_honest_including_validator=10\nactive_malicious=33\nactive_honest=1\nmalicious_td_offset=%s\n' "$TD_OFFSET"
    printf 'validator_height_before_victim=%s\n' "$(height 8545)"
    sha256sum "$BIN_DIR/ronin" "$BIN_DIR/bootnode" "$BIN_DIR/experiment-tools"
} > "$OUT_DIR/logs/run_metadata.txt"
T0_EPOCH=$(date +%s.%N)
printf 'observation_start_epoch=%s\nobservation_duration_seconds=%s\n' "$T0_EPOCH" "$DURATION" >> "$OUT_DIR/logs/run_metadata.txt"
echo "[ronin-experiment-1] ready: 16 seeds + 34 dialers; observing ${DURATION}s"
"$PYTHON" "$SCRIPT_DIR/analyze_ronin_experiment_1.py" collect --start-epoch "$T0_EPOCH" --duration "$DURATION" --runtime-dir "$STATE_DIR" --out-dir "$OUT_DIR" --max-peers "$MAX_PEERS" &
COLLECTOR_PID=$!
start_node "$STATE_DIR/victim" en 30401 8645 honest db
wait_rpc 8645
wait "$COLLECTOR_PID"
COLLECTOR_PID=
verify_nodes final
stop_nodes
"$PYTHON" "$SCRIPT_DIR/analyze_ronin_experiment_1.py" finalize --start-epoch "$T0_EPOCH" --duration "$DURATION" --runtime-dir "$STATE_DIR" --out-dir "$OUT_DIR"
"$PYTHON" - "$STATE_DIR" "$OUT_DIR/logs" <<'PY'
from pathlib import Path
import sys,shutil
src,dst=map(Path,sys.argv[1:])
for p in src.rglob('*'):
    if p.is_file() and p.name in {'console.log','init.log','account-import.log','launch-config.json','launch-command.txt','identity.json','static-nodes.json','genesis.json','peer_manifest.csv'}:
        target=dst/p.relative_to(src);target.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(p,target)
PY
"$PYTHON" - "$OUT_DIR" <<'PY'
import csv,json,sys
from pathlib import Path
p=Path(sys.argv[1]);rows=list(csv.DictReader((p/'sync_height.csv').open()))
attempts=list(csv.DictReader((p/'sync_attempts.csv').open()))
if not attempts: raise SystemExit('invalid run: no admitted sync attempts logged')
summary={'valid_environment':True,'samples':len(rows),'victim_max_height':max(int(r['victim_height']) for r in rows if r['victim_height']!=''),'first_nonzero_sample':next((r for r in rows if r['victim_height'] and int(r['victim_height'])>0),None),'final_heights':rows[-1],'sync_attempts':len(attempts)}
summary['attack_success']=summary['victim_max_height']==0
json.dump(summary,open(p/'logs/result.json','w'),indent=2)
print(json.dumps(summary,indent=2))
PY
COMPLETE=true
echo "[ronin-experiment-1] complete: $OUT_DIR"
