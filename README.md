# Deployment tools of BSC


## Installation
Before proceeding to the next steps, please ensure that the following packages and softwares are well installed in your local machine: 
- nodejs: v16.15.0
- npm: 6.14.6
- go: 1.24+
- foundry
- python3 3.12.x
- poetry
- jq


## Quick Start
1. Clone this repository
```bash
git clone https://github.com/bnb-chain/node-deploy.git
```

2. For the first time, please execute the following command
```bash
pip3 install -r requirements.txt
```

3. `bsc_cluster.sh reset` builds `create-validator`, then waits for each StakeHub registration transaction to be mined and verifies the validator has positive voting power before finishing reset.

4. Configure the cluster
```
  You can configure the cluster by modifying the following files:
   - `config.toml`
   - `genesis/genesis-template.json`
   - `genesis/scripts/init_holders.template`
   - `.env`
```

5. Setup all nodes.
two different ways, choose as you like.
```bash
bash -x ./bsc_cluster.sh reset # will reset the cluster and start
# The 'vidx' parameter is optional. If provided, its value must be in the range [0, ${BSC_CLUSTER_SIZE}). If omitted, it affects all clusters.
bash -x ./bsc_cluster.sh stop [vidx] # Stops the cluster
bash -x ./bsc_cluster.sh start [vidx] # only start the cluster
bash -x ./bsc_cluster.sh restart [vidx] # start the cluster after stopping it
```

6. Setup a full node.
If you want to run a full node to test snap/full syncing, you can run:

> Attention: it relies on the validator cluster, so you should set up validators by `bsc_cluster.sh` firstly.

```bash
# reset a full sync node0
bash +x ./bsc_fullnode.sh reset 0 full
# reset a snap sync node1
bash +x ./bsc_fullnode.sh reset 1 snap
# restart the snap sync node1
bash +x ./bsc_fullnode.sh restart 1 snap
# stop the snap sync node1
bash +x ./bsc_fullnode.sh stop 1 snap
# clean the snap sync node1
bash +x ./bsc_fullnode.sh clean 1 snap
# reset a full sync node as fast node
bash +x ./bsc_fullnode.sh reset 2 full "--tries-verify-mode none"
# reset a snap sync node with prune ancient
bash +x ./bsc_fullnode.sh reset 3 snap "--pruneancient"
```

You can see the logs in `.local/fullnode`.

Generally, you need to wait for the validator to produce a certain amount of blocks before starting the full/snap syncing test, such as 1000 blocks.

## Downloader Experiment 1

Experiment 1 uses the unified 52-node Bootnode-discovery topology. The 16 honest discovery nodes include the validator and normal-sync control, with 14 additional honest nodes. There are also 33 malicious and one honest active dialer. The victim starts with an empty node database and no static peers. Active dialers retry failed dials every 200 ms. The Bootnode provides discovery only. Set `BSC_CLUSTER_SIZE=1` in `.env`, then run:

```bash
./run_experiment_1.sh
./run_experiment_1.sh --duration 20  # short smoke run
```

The victim uses `MaxPeers=50` and `DialRatio=3`; actual connections are recorded. The runner resets and initializes the one-validator chain and samples for 300 seconds. Results, reset logs, node logs, peer manifest, and run metadata are saved under `../data/experiment_1/`. The runner refuses to overwrite an existing successful run. Failed-run output is cleaned automatically.

## Core-geth Downloader Experiment 1

The core-geth comparison uses the same peer topology and success criterion, with a single-signer Clique validator in place of BSC's Parlia/contract setup. It builds the checked-out core-geth `main` source into the ignored `.local/core-geth-bin/`, creates an isolated Clique genesis and runtime, verifies the validator produces blocks and the honest control catches up, then samples the victim for 300 seconds.

```bash
./run_core_geth_experiment_1.sh
./run_core_geth_experiment_1.sh --duration 20  # short smoke run
```

The three CSVs, node logs, peer manifest, source commit, genesis hash and topology metadata are written under `../data/core_geth_experiment_1/`. The runner refuses to overwrite existing output. Set `CORE_GETH_REBUILD=true` to rebuild after changing core-geth source. Field definitions are in `../CORE_GETH_EXPERIMENT_1_CSV_FIELDS.md`.

## vic-geth Downloader Experiment 1

This comparison uses the configured `vic-geth` `sync-attack` branch (go-ethereum v1.9.25 baseline) on a local one-signer Clique chain. It rebuilds with Go 1.21.4 and runs the same 300-second Experiment 1 topology and height-0 success criterion.

```bash
./run_vic_geth_experiment_1.sh
VIC_GETH_EXPERIMENT_1_OUTPUT_DIR=/tmp/vic-geth-smoke \
  ./run_vic_geth_experiment_1.sh --duration 70
```

The three CSVs, logs, genesis and peer manifest are written under `../data/vic_geth_experiment_1/`. Fields and limitations are documented in `../VIC_GETH_EXPERIMENT_1_CSV_FIELDS.md`. The November 7, 2026 run kept the victim at height 0 for 300 seconds; final peer composition was 36 malicious and 11 honest. This result is from the local Clique setup, not Viction PoSV mainnet.

## Bor Downloader Experiment 1

This comparison uses Bor's native `consensus/bor` engine on an isolated Bor development chain based on its integration-test genesis. `bor.withoutheimdall` is enabled for the local test, the repository's test signer is used, and fake-author is disabled. It does not test Polygon mainnet's Heimdall or production validator topology.

```bash
./run_bor_experiment_1.sh
BOR_EXPERIMENT_1_OUTPUT_DIR=/tmp/bor-smoke ./run_bor_experiment_1.sh --duration 70
```

The three CSVs, node logs, genesis and peer manifest are in `../data/bor_experiment_1/`. Field definitions and limitations are documented in `../BOR_EXPERIMENT_1_CSV_FIELDS.md`. The November 8, 2026 run kept victim height at 0 for 300 seconds; validator and honest control both ended at height 332. Final peer composition was 33 malicious and 11 honest. By the full-window criterion, the local Bor-chain experiment succeeded.

## Downloader Experiment 2

Experiment 2 runs five external malicious-to-honest peer compositions with 10 valid trials per group. Every trial resets the one-validator chain and rebuilds a fresh topology. The active dialers are `12/24`, `18/18`, `30/6`, `40/4`, and `33/1`. Each round has 16 honest Bootnode-discovered candidates, including the validator and normal-sync control. The victim's node database is empty. The default observation window is 300 seconds.

```bash
./run_experiment_2.sh
./run_experiment_2.sh --group group_01 --trials 1 --duration 20  # short smoke run
```

The top-level output contains `success_rate.csv` and `final_peer_composition.csv`; per-trial samples, peer snapshots, manifests, metadata, and node logs are stored under `../data/experiment_2/runs/`. Any victim height increase from genesis makes that trial an attack failure. Invalid environments are deleted and retried; only valid trials count toward the 10-run denominator. A run can resume from already completed valid trials when the stored configuration matches.

## Downloader Experiment 3

Experiment 3 compares candidate peer pools of 40, 50, 60, and 70, with 10 valid trials per group. Every trial resets the one-validator chain and rebuilds its nodes:

| Candidate peers | Local malicious/honest seeds (validator included) | External malicious/honest dialers |
| ---: | ---: | ---: |
| 40 | 13 honest discovery candidates | 13 / 14 |
| 50 | 16 honest discovery candidates | 17 / 17 |
| 60 | 20 honest discovery candidates | 20 / 20 |
| 70 | 23 honest discovery candidates | 23 / 24 |

Honest discovery candidates include the validator and normal-sync control. The victim starts with an empty node database and discovers peers through the Bootnode. Active dialers use 200 ms failed-dial retry. Victim `MaxPeers` is 40/50/60/70 per group and `DialRatio=3`. The default observation is 300 seconds. A trial is an attack success only if the victim remains at genesis height for the entire window.

```bash
./run_experiment_3.sh
./run_experiment_3.sh --group group_01 --trials 1 --duration 20  # short smoke run
```

`../data/experiment_3/success_rate.csv` stores one row per valid trial with the cumulative success rate. Per-trial samples and logs are under `../data/experiment_3/runs/`; the runner resumes completed trials when the stored configuration matches.

## Background transactions
```bash
## normal tx
cd txbot
go build
./air-drops

## blob tx
cd txblob
go build
./txblob
```

## Ronin Experiment 1

```bash
./run_ronin_experiment_1.sh
RONIN_EXPERIMENT_1_OUTPUT_DIR=/tmp/ronin-smoke-new ./run_ronin_experiment_1.sh --duration 75
```

Uses `ronin/main` and its `chainSyncer` scheduler with a local, single-signer Clique chain. The result is not a Ronin mainnet DPoS/Consortium result. The runner builds the client, generates a fresh environment, checks all nodes share genesis/network IDs, samples for 300 seconds, preserves CSV/RPC snapshots/node logs, and removes runtime data afterward. Results are written to `../data/ronin_experiment_1/`; see `../RONIN_EXPERIMENT_1_CSV_FIELDS.md`.

## Ronin Experiment 1

```bash
./run_ronin_experiment_1.sh
RONIN_EXPERIMENT_1_OUTPUT_DIR=/tmp/ronin-smoke-new ./run_ronin_experiment_1.sh --duration 75
```

Uses Ronin main and its `chainSyncer` with a local single-signer Clique chain. This is not a Ronin mainnet DPoS result. The runner builds `ronin`/`bootnode`, generates fresh keys and genesis, writes the victim's 16 seeds with Ronin's native discovery DB, and starts 52 full nodes plus one bootnode. It checks all candidate/control RPCs and final genesis/network IDs, records three CSVs and node logs under `../data/ronin_experiment_1/`, then stops the processes and deletes runtime data.

## Scroll Geth Experiment 1

Uses `scroll-geth/develop` with `eth/66` and its TD-based Geth downloader on a local single-signer Clique chain. The topology is 16 local candidates (6 malicious, 10 honest including the validator) plus 34 active dialers (33 malicious, 1 honest). The malicious hook only affects the exact victim ID: it raises the advertised TD and suppresses block-header replies.

```bash
./run_scroll_experiment_1.sh
SCROLL_EXPERIMENT_1_OUTPUT_DIR=/tmp/scroll-smoke ./run_scroll_experiment_1.sh --duration 20
```

The 2026-11-09 300-second run kept victim height at 0; validator and normal-sync both reached 381. The victim held 50 peers: 34 inbound, 16 outbound, 39 malicious and 11 honest. Five malicious sync attempts were recorded, with four 60-second timeouts and one pending at the end. Results and logs are in `../data/scroll_experiment_1/`. This is an execution-layer Clique test, not a complete Scroll L2 batch/DA synchronization test.
