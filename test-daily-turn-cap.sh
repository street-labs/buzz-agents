#!/usr/bin/env bash
# Daily turn cap: AGENT_DAILY_TURN_CAP turns per local day, logged to turns.tsv; unset
# means no cap. Run: bash test-daily-turn-cap.sh
set -u
cd "$(dirname "$0")"
bash -n agent-watcher.sh || { echo "FAIL: agent-watcher.sh does not parse"; exit 1; }
eval "$(awk '/^daily_turn_ok\(\) \{/,/^}/' agent-watcher.sh)"
type daily_turn_ok >/dev/null 2>&1 || { echo "FAIL: daily_turn_ok missing"; exit 1; }
STATE="$(mktemp -d)"; fail=0
# Yesterday's turns do not count against today.
printf '1999-01-01\t00:00:00\tc\tr\tm%s\n' 1 2 3 > "$STATE/turns.tsv"
AGENT_DAILY_TURN_CAP=2
daily_turn_ok c r a || { echo "FAIL: turn 1 refused"; fail=1; }
daily_turn_ok c r b || { echo "FAIL: turn 2 refused"; fail=1; }
daily_turn_ok c r x && { echo "FAIL: turn 3 allowed at cap 2"; fail=1; }
[ "$(grep -c "^$(date +%F)	" "$STATE/turns.tsv")" = 2 ] || { echo "FAIL: expected 2 logged turns today"; fail=1; }
unset AGENT_DAILY_TURN_CAP
daily_turn_ok c r y || { echo "FAIL: unset cap refused a turn"; fail=1; }
[ "$(grep -c "	y$" "$STATE/turns.tsv")" = 1 ] || { echo "FAIL: uncapped turn not logged"; fail=1; }
# The worker must actually consult it, before the turn runs.
python3 - <<'PY' || { echo "FAIL: worker does not gate on daily_turn_ok before running"; fail=1; }
import re; s = open("agent-watcher.sh").read()
w = s[s.index("\nworker() {"):]
assert w.index("daily_turn_ok") < w.index('verb="handling"')
PY
rm -rf "$STATE"
[ "$fail" -eq 0 ] && echo "ok"
exit "$fail"
