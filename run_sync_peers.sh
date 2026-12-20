#!/usr/bin/env bash
# Run Experiment 1 with the sync-peer selection mitigation.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(cd "$SCRIPT_DIR/.." && pwd)

export SYNC_MITIGATION_BSC_BRANCH=experiment/sync-peers
export SYNC_MITIGATION_OUTPUT_DIR=${SYNC_PEERS_OUTPUT_DIR:-"$ROOT_DIR/data/sync_peers"}
export SYNC_MITIGATION_STATE_DIR=${SYNC_PEERS_STATE_DIR:-.local/sync_peers}

exec "$SCRIPT_DIR/run_sync_mitigation.sh" "$@"
