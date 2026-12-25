#!/usr/bin/env bash
# Killed jobs leave a per-repo marker; the next job in that repo runs the repo's
# .buzz/job-cleanup hook before the command. --stop-all kills tracked jobs.
# Run: bash test-job-kill-cleanup.sh
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
T=$(mktemp -d)
export HOME="$T/home" AGENT_NAME=builder BUZZ_CHANNEL=chan BUZZ_THREAD=t1
JOBS="$HOME/.buzz/agents/builder/jobs"
mkdir -p "$JOBS" "$T/bin" "$T/repo"
git -C "$T/repo" init -q
cat > "$T/bin/buzz" <<'INNER'
#!/bin/sh
[ "$1" = reactions ] && exit 0
echo "$*" >> "$SENT"
INNER
chmod +x "$T/bin/buzz"
export BUZZ="$T/bin/buzz" SENT="$T/sent.log"; : > "$SENT"
fail() { echo "FAIL: $1"; exit 1; }
wait_rc() {
    local id
    for _ in $(seq 1 50); do
        id="$(ls "$JOBS"/*.job 2>/dev/null | head -1)"
        [ -n "$id" ] && [ -f "${id%.job}.rc" ] && return 0
        sleep 0.1
    done
    return 1
}

cd "$T/repo"
mkdir -p .buzz
cat > .buzz/job-cleanup <<'CLEAN'
#!/bin/sh
echo cleaned > cleaned.flag
rm -f stale-artifact
CLEAN
chmod +x .buzz/job-cleanup

# A job that leaves partial output and is hard-killed.
"$DIR/agent-job.sh" --label victim -- bash -c 'echo partial > stale-artifact; sleep 30' >/dev/null 2>&1
for _ in $(seq 1 30); do [ -f stale-artifact ] && break; sleep 0.1; done
[ -f stale-artifact ] || fail "victim job never started"
sleep 0.3
vpid="$(ls "$JOBS"/*.job | head -1 | xargs sed -n 's/^pid=//p')"
kill -KILL "$vpid" 2>/dev/null || fail "could not kill victim pid $vpid"
sleep 0.3
"$DIR/agent-job.sh" --check >/dev/null 2>&1
grep -q 'stopped without a verdict' "$SENT" || fail "killed job outcome not posted"
repo_top="$(cd "$T/repo" && git rev-parse --show-toplevel)"
key="$(printf %s "$repo_top" | { command -v md5 >/dev/null 2>&1 && md5 -q || md5sum | cut -d' ' -f1; })"
marker="$HOME/.buzz/locks/killed-$key.marker"
[ -f "$marker" ] || fail "kill marker not written"

# Next job in the same repo runs the cleanup hook first.
"$DIR/agent-job.sh" --label next -- bash -c 'echo ok > next-ran' >/dev/null 2>&1
wait_rc || fail "next job never finished"
[ -f next-ran ] || fail "next job did not run"
[ -f cleaned.flag ] || fail "job-cleanup hook did not run after killed job"
[ ! -f stale-artifact ] || fail "stale artifact was not cleaned"
[ ! -f marker ] || fail "kill marker not cleared after cleanup"

# --stop-all kills the current thread's jobs and leaves other threads alone.
: > "$SENT"
"$DIR/agent-job.sh" --label t1-job -- bash -c 'sleep 30' >/dev/null 2>&1
"$DIR/agent-job.sh" --label t2-job --thread t2 -- bash -c 'sleep 30' >/dev/null 2>&1
for _ in $(seq 1 30); do [ "$(ls "$JOBS"/*.job 2>/dev/null | wc -l | tr -d ' ')" = "2" ] && break; sleep 0.1; done
out="$("$DIR/agent-job.sh" --thread t1 --stop-all)"
printf '%s\n' "$out" | grep -q 'label=t1-job' || fail "--stop-all did not report t1-job: $out"
printf '%s\n' "$out" | grep -q 'label=t2-job' && fail "--stop-all killed another thread's job"
[ "$(ls "$JOBS"/*.job 2>/dev/null | wc -l | tr -d ' ')" = "1" ] || fail "expected t2 job to remain"
t2pid="$(sed -n 's/^pid=//p' "$JOBS"/*.job)"
kill -KILL -- "-$t2pid" 2>/dev/null || kill -KILL "$t2pid" 2>/dev/null || true
rm -f "$JOBS"/*.job "$JOBS"/*.rc

rm -rf "$T"
echo "ok"
