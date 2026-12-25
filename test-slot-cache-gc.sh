#!/usr/bin/env bash
# Fixture test for slot-cache-gc.sh: cold caches are removed, freshly-written
# caches and all source files are kept.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
slot_idle="$T/agent/worktree-worktrees/agent-slot-0"
slot_live="$T/agent/worktree-worktrees/agent-slot-1"
for s in "$slot_idle" "$slot_live"; do
  mkdir -p "$s/.git" "$s/engineering/apps/core/.build" "$s/.derivedData" "$s/src"
  echo keep > "$s/src/main.swift"
  echo cache > "$s/engineering/apps/core/.build/out"
  echo cache > "$s/.derivedData/out"
done
# Old cache in the idle slot; fresh cache in the live slot.
find "$slot_idle/engineering/apps/core/.build" "$slot_idle/.derivedData" -exec touch -t 202001010000 {} +
touch "$slot_live/engineering/apps/core/.build/out" "$slot_live/.derivedData/out"
"$here/slot-cache-gc.sh" --age-days 3 "$T/agent" >/dev/null
[ ! -d "$slot_idle/engineering/apps/core/.build" ] || { echo "FAIL: cold .build kept"; exit 1; }
[ ! -d "$slot_idle/.derivedData" ] || { echo "FAIL: cold .derivedData kept"; exit 1; }
[ -f "$slot_idle/src/main.swift" ] || { echo "FAIL: source deleted"; exit 1; }
[ -d "$slot_live/engineering/apps/core/.build" ] || { echo "FAIL: warm .build deleted"; exit 1; }
[ -d "$slot_live/.derivedData" ] || { echo "FAIL: warm .derivedData deleted"; exit 1; }
echo "ok"
