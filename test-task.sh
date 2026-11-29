#!/usr/bin/env bash
# Tests task.sh: the claim race (two concurrent claims, exactly one wins) and
# lease expiry (expired lease is taken over; live lease blocks; renew needs the
# holder). Run: bash test-task.sh
set -u
cd "$(dirname "$0")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export TASK_DB="$tmp/tasks.db" TASK_ACTOR=alice

fails=0
check() { # check <desc> <expected-substr> <actual>
  if [[ "$3" == *"$2"* ]]; then echo "ok: $1"; else echo "FAIL: $1"; echo "  expected substring: $2"; echo "  got: $3"; fails=$((fails+1)); fi
}

t1="$(bash task.sh create "parent task")"
t2="$(bash task.sh create "child task" --needs "$t1")"
check "create echoes id" "t" "$t1"

# claim blocked by incomplete prerequisite
out="$(bash task.sh claim "$t2" bob 2>&1)" && true
check "claim blocked by open prerequisite" "blocked by 1 incomplete" "$out"

# finish prerequisite, then concurrent claim race: exactly one winner
bash task.sh complete "$t1" >/dev/null
( TASK_ACTOR=alice bash task.sh claim "$t2" > "$tmp/a" 2>&1 ) &
( TASK_ACTOR=bob   bash task.sh claim "$t2" > "$tmp/b" 2>&1 ) &
wait
a=$(cat "$tmp/a"); b=$(cat "$tmp/b")
winners=0
[[ "$a" == claimed* ]] && winners=$((winners+1))
[[ "$b" == claimed* ]] && winners=$((winners+1))
[ "$winners" -eq 1 ] || { echo "FAIL: claim race winners=$winners (a=$a b=$b)"; fails=$((fails+1)); }
echo "ok: claim race has exactly one winner"

# renew: holder ok (winner of the race above), other actor rejected
holder="$(sqlite3 "$TASK_DB" "SELECT assignee FROM tasks WHERE id='$t2'")"
other=$([[ "$holder" = bob ]] && echo alice || echo bob)
out="$(TASK_ACTOR=$other bash task.sh renew "$t2" 2>&1)" && true
check "renew rejected for non-holder" "claimed by $holder, not $other" "$out"
out="$(TASK_ACTOR=$holder bash task.sh renew "$t2" 2>&1)"
check "renew by holder" "renewed" "$out"

# live lease blocks a third claimant
out="$(TASK_ACTOR=carol bash task.sh claim "$t2" 2>&1)" && true
check "live lease blocks claim" "already claimed" "$out"

# expired lease is taken over (lazy expiry)
sqlite3 "$TASK_DB" "UPDATE tasks SET lease_until=$(date +%s) - 10 WHERE id='$t2';"
out="$(TASK_ACTOR=carol bash task.sh claim "$t2" 2>&1)"
check "expired lease taken over" "claimed $t2 by carol" "$out"

# non-holder cannot complete; holder can
out="$(TASK_ACTOR=alice bash task.sh complete "$t2" 2>&1)" && true
check "complete rejected for non-holder" "claimed by carol" "$out"
out="$(TASK_ACTOR=carol bash task.sh complete "$t2" done 2>&1)"
check "complete by holder" "-> completed" "$out"

[ "$fails" -eq 0 ] && echo "all ok" || { echo "$fails failure(s)"; exit 1; }
