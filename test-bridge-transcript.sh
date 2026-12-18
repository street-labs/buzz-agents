#!/usr/bin/env bash
# The fallback bridge finds a session's transcript by id, whatever worktree slug it sits
# under: a thread that moved slots keeps its session id but not its directory.
# Run: bash test-bridge-transcript.sh
set -u
cd "$(dirname "$0")"
fn="$(sed -n '/^bridge_from_transcript() {/,/^}/p' agent-watcher.sh)"
[ -n "$fn" ] || { echo "FAIL: could not extract bridge_from_transcript"; exit 1; }
eval "$fn"
HOME="$(mktemp -d)"; export HOME
mkdir -p "$HOME/.claude/projects/-wt-slot-31"
printf '%s\n' '{"type":"user","message":{"content":"fix the lint rule"}}' \
  '{"type":"assistant","message":{"content":[{"type":"text","text":"pushed bb4981c"}]}}' \
  > "$HOME/.claude/projects/-wt-slot-31/8e29b5c2.jsonl"
fail=0
out="$(bridge_from_transcript 8e29b5c2)"
case "$out" in *"pushed bb4981c"*) ;; *) echo "FAIL: transcript under another slot's slug not found"; fail=1 ;; esac
[ -z "$(bridge_from_transcript nope)" ] || { echo "FAIL: unknown session produced a bridge"; fail=1; }
[ -z "$(bridge_from_transcript '')" ] || { echo "FAIL: empty session id produced a bridge"; fail=1; }
rm -rf "$HOME"
[ "$fail" -eq 0 ] && echo ok
exit "$fail"
