#!/usr/bin/env bash
# Reclaim build-cache space from agent worktree slots whose build output has gone
# cold. Slot worktrees are recycled rather than deleted so build output stays
# warm, but nothing bounded that output: coffee-shop alone accumulated 119 slots
# and ~92 GB of SwiftPM .build caches by 2026-12-21. This removes ONLY cache
# directories (.build, .derivedData, DerivedData, .swiftpm) that have had no
# file written for SLOT_CACHE_AGE_DAYS. It never deletes worktree source,
# branches, or .git. A live build writes into its cache, so age keeps active
# work safe.
#
# Usage:
#   slot-cache-gc.sh [--dry-run] [--age-days N] [state-dir ...]
# With no state-dir args, scans every ~/.buzz/agents/*/ directory.
set -uo pipefail

AGE_DAYS="${SLOT_CACHE_AGE_DAYS:-3}"
DRY=0
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --age-days) shift; AGE_DAYS="${1:-3}" ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) args+=("$1") ;;
  esac
  shift
done

if [ ${#args[@]} -eq 0 ]; then
  for d in "$HOME/.buzz/agents"/*/; do
    [ -d "$d" ] && args+=("${d%/}")
  done
fi

# Remove cold cache dirs under one slot; echoes freed KB.
gc_slot() {
  local slot="$1" kb=0 d sz recent
  while IFS= read -r -d '' d; do
    recent="$(find "$d" -type f -mtime "-${AGE_DAYS}" -print -quit 2>/dev/null)"
    [ -n "$recent" ] && continue  # cache written recently, keep it warm
    sz="$(du -sk "$d" 2>/dev/null | awk '{print $1}')"
    kb=$((kb + ${sz:-0}))
    if [ "$DRY" = 1 ]; then
      echo "[dry-run] rm -rf $d (${sz:-0} KB)" >&2
    else
      rm -rf "$d"
    fi
  done < <(find "$slot" \
    \( -name .git -o -name node_modules \) -prune -o \
    -type d \( -name .build -o -name .derivedData -o -name DerivedData -o -name .swiftpm \) -prune -print0 2>/dev/null)
  echo "$kb"
}

total_kb=0
slots_gc=0
for state in "${args[@]}"; do
  [ -d "$state" ] || continue
  # Slot worktrees live in a *-worktrees sibling dir under the agent state dir
  # (see agent-watcher.sh create_worktree).
  while IFS= read -r -d '' base; do
    while IFS= read -r -d '' slot; do
      kb="$(gc_slot "$slot" | tail -1)"
      [ "${kb:-0}" -gt 0 ] || continue
      total_kb=$((total_kb + kb))
      slots_gc=$((slots_gc + 1))
    done < <(find "$base" -mindepth 1 -maxdepth 1 -type d -name '*-slot-*' -print0 2>/dev/null)
  done < <(find "$state" -mindepth 1 -maxdepth 1 -type d -name '*-worktrees' -print0 2>/dev/null)
done

echo "slot-cache-gc: caches cleared on $slots_gc idle slots, ${total_kb} KB reclaimable$([ "$DRY" = 1 ] && echo ' (dry-run)' || echo ' freed')"
