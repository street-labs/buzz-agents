#!/usr/bin/env bash
# Config assignments must reach child processes (RPC daemon, harness adapters).
# Regression: PI_MAX_TURNS=150 in coffee-shop.env stayed unexported, so live
# steering kept the 60-call default and stopped mid-task. Run: bash test-config-export.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
bash -n agent-watcher.sh

block="$(awk '/^# Export every config value/{f=1} f{print} /^set \+a$/{if(f) exit}' agent-watcher.sh)"
printf '%s' "$block" | grep -q '^set -a$'
printf '%s' "$block" | grep -q '^\. "\$CONFIG"$'
printf '%s' "$block" | grep -q '^set +a$'

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
printf 'PI_MAX_TURNS=150\nPI_MAX_COST_USD=5\n' > "$TMP/agent.env"
CONFIG="$TMP/agent.env"
eval "$block"
got="$(python3 -c 'import os; print(os.environ.get("PI_MAX_TURNS"), os.environ.get("PI_MAX_COST_USD"))')"
[ "$got" = "150 5" ] || { echo "FAIL: config values not exported to children (got: $got)"; exit 1; }
echo "config export checks passed"
