#!/usr/bin/env bash
# Install development dependencies on Ubuntu 24.04.
set -euo pipefail

sudo apt-get update
sudo apt-get install -y build-essential golang-1.25-go python3-venv python3-dev nodejs npm

user_home=$(getent passwd "$(id -u)" | cut -d: -f6)
foundry_bin="$user_home/.foundry/bin"
if [ ! -x "$foundry_bin/forge" ]; then
    curl -L https://foundry.paradigm.xyz | bash
    "$foundry_bin/foundryup"
fi
