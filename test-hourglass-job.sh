#!/usr/bin/env bash
# A background agent-job sets the hourglass on its thread root. The watcher must not
# clear it when the launching turn finishes; it stays until agent-job --check clears it.
# Run: bash test-hourglass-job.sh
set -u
cd "$(dirname "$0")"
bash -n agent-watcher.sh || { echo "FAIL: agent-watcher.sh does not parse"; exit 1; }

# Extract the live-jobs helpers and verify they distinguish live from dead pids.
helpers="$(sed -n '/^live_jobs() {/,/^}/p; /^job_live_for_thread()/p' agent-watcher.sh)"
[ -n "$helpers" ] || { echo "FAIL: live job helpers not found"; exit 1; }
eval "$helpers"

T=$(mktemp -d)
JOBS="$T/jobs"; mkdir -p "$JOBS"
sleep 30 & live_pid=$!
dead_pid=999999
printf 'thread=liveroot\npid=%s\n' "$live_pid" > "$JOBS/live.job"
printf 'thread=deadroot\npid=%s\n' "$dead_pid" > "$JOBS/dead.job"
fail=0
job_live_for_thread liveroot || { echo "FAIL: live job not detected"; fail=1; }
job_live_for_thread deadroot && { echo "FAIL: dead job treated as live"; fail=1; }
kill "$live_pid" 2>/dev/null || true
wait "$live_pid" 2>/dev/null || true
rm -rf "$T"

# The final reaction must preserve or restore the hourglass while a job is live.
grep -Fq 'if ! job_live_for_thread "$root_id"; then' agent-watcher.sh \
  || { echo "FAIL: watcher still clears hourglass unconditionally"; fail=1; }
grep -Fq 'if [ "$watcher_action" = "wait" ] || job_live_for_thread "$root_id"; then' agent-watcher.sh \
  || { echo "FAIL: final hourglass does not account for live jobs"; fail=1; }

[ "$fail" -eq 0 ] && echo "ok"
exit "$fail"
