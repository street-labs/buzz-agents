#!/usr/bin/env bash
# The wedged-job alert fires for a job that is silent, not for one that is queued or still
# writing, and it wakes the agent as well as the owner. Run: bash test-wedged-job.sh
set -u
cd "$(dirname "$0")"
T=$(mktemp -d); pids=""
trap 'for p in $pids; do kill -- -"$p"; done 2>/dev/null; wait 2>/dev/null; rm -rf "$T"' EXIT
python3 - > "$T/fns.sh" <<'PY'
import re
s = open("agent-watcher.sh").read()
for f in ("live_jobs", "job_live_for_thread", "job_progressing", "stall_delete", "stall_check"):
    m = re.search(r"^%s\(\) \{.*?(?:\}  # \$1=root\n|^\}\n)" % f, s, re.S | re.M)
    if m: print(m.group(0))
PY
. "$T/fns.sh"
JOBS="$T/jobs"; WORKERS="$T/workers"; STALL="$T/stall.tsv"; mkdir -p "$JOBS" "$WORKERS"
AGENT_NAME=builder; OWNER=ffff; BOT_PUB=aaaa; STALL_MARGIN=0; MAX_STALL_RESUMES=2
BUZZ="$T/buzz"; printf '#!/bin/sh\necho "$@" >> "%s"\n' "$T/sent" > "$BUZZ"; chmod +x "$BUZZ"
fail=0
start() { # name, command: run it as its own process group, like agent-job.sh does
  : > "$T/sent"; : > "$JOBS/$1.log"
  python3 -c 'import os,sys; os.setsid(); os.execvp("bash", ["bash", "-c", sys.argv[1]])' "$2" > "$JOBS/$1.log" 2>&1 &
  pids="$pids $!"; printf 'thread=%s\nlabel=alpha build\nlog=%s\npid=%s\n' "$1" "$JOBS/$1.log" "$!" > "$JOBS/$1.job"
  printf '%s\tchan\t0\t0\t\n' "$1" > "$STALL"; sleep 1
}
checks() { for _ in 1 2 3 4 5 6; do stall_check >/dev/null; "$@"; done; }
alerted() { grep -q "may be wedged" "$T/sent"; }

start queued "echo 'build: 3 already running, waiting for a seat' > '$T/inner.log'; exec sleep 60 2>> '$T/inner.log'"
checks true
alerted && { echo "FAIL: alerted on a queued job"; fail=1; }

start growing "exec sleep 60 > '$T/inner2.log'"
checks sh -c "echo compiling >> '$T/inner2.log'"
alerted && { echo "FAIL: alerted on a job that is still writing"; fail=1; }

start wedged "echo started; exec sleep 60"
checks true
alerted || { echo "FAIL: no alert for a silent job"; fail=1; }
grep -q -- "--mention ffff --mention aaaa --content @builder job \"alpha build\"" "$T/sent" || { echo "FAIL: alert does not tag both the owner and the agent: $(cat "$T/sent")"; fail=1; }
[ "$fail" = 0 ] && echo ok
exit "$fail"
