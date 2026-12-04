#!/usr/bin/env bash
# Install development dependencies on Ubuntu 24.04.
set -euo pipefail

sudo apt-get update
sudo apt-get install -y build-essential golang-1.25-go python3-venv
