#!/usr/bin/env bash
# Run a long job detached, and make sure the thread hears how it ended - including
# when nothing survives to say so.
#
# An agent that starts a build and ends its turn has no waiter left. The shell holding
# the job dies with the session, so a build that finishes tells nobody, and a build
# that is killed tells nobody either; the agent sits idle until a human notices. That
# is the expensive case, because it looks exactly like work in progress.
#
# So the job is recorded on disk instead of in a live shell. The watcher polls with
# --check once per cycle and posts the outcome into the thread, which re-summons the
# agent: the message @-mentions it, and the watcher's own-message filter lets this one
# post through (every other message under the agent's own key is dropped).
#
#   agent-job.sh --label "alpha build" -- make ios-build
#   agent-job.sh --check          # the watcher, once per poll cycle
#
# The thread root carries an hourglass while a job is outstanding, so "waiting on a
# build" and "stalled" do not look the same from the channel.
#
# --channel/--thread default to BUZZ_CHANNEL/BUZZ_THREAD, which the watcher exports
# into every turn, so an agent normally passes neither.
set -uo pipefail

AGENT_NAME="${AGENT_NAME:?set AGENT_NAME}"
JOBS="$HOME/.buzz/agents/$AGENT_NAME/jobs"
BUZZ="${BUZZ:-$(command -v buzz || echo "$HOME/.buzz/bin/buzz")}"
MAX_SEND_ATTEMPTS="${MAX_JOB_SEND_ATTEMPTS:-10}"
BACKOFF_BASE="${JOB_BACKOFF_BASE:-60}"
mkdir -p "$JOBS"
# (repo-hash helper lives inside the runner string below - the runner is a separate
# bash -c child and cannot call functions defined here.)

# Our pubkey. Passed as an explicit --mention below, it makes the literal
# "@$AGENT_NAME" in the outcome text presentation-only - the relay rejects any
# @token that does not match a channel member, and AGENT_NAME can drift from the
# profile name (the ledger rename, 2026-09: every outcome post failed and the
# watcher hot-looped on retries). The re-summon never depended on the mention:
# the watcher lets its own job-outcome posts through by content match.
me_pub=""
if command -v nak >/dev/null 2>&1; then
    job_key="${BUZZ_PRIVATE_KEY:-$(cat "$HOME/.buzz/agents/$AGENT_NAME-bot.key" 2>/dev/null)}"
    [ -n "$job_key" ] && me_pub="$(nak key public "$job_key" 2>/dev/null)"
fi

field() { sed -n "s/^$2=//p" "$1" | tail -1; }

# Stable key for a repo top-level path, shared by killed-job markers and --check.
repo_key() {
    if command -v md5 >/dev/null 2>&1; then printf %s "$1" | md5 -q
    else printf %s "$1" | md5sum | cut -d" " -f1; fi
}

write_kill_marker() {  # $1=job record path
    local top key marker
    top="$(field "$1" top)"; [ -n "$top" ] || top="$(field "$1" cwd)"
    [ -n "$top" ] || return 0
    key="$(repo_key "$top")"
    mkdir -p "$HOME/.buzz/locks" 2>/dev/null || true
    marker="$HOME/.buzz/locks/killed-$key.marker"
    printf 'time=%s\nlabel=%s\nlog=%s\npid=%s\ntop=%s\n' \
        "$(date +%s)" "$(field "$1" label)" "$(field "$1" log)" \
        "$(field "$1" pid)" "$top" > "$marker" 2>/dev/null || true
}

# Two records can end up pointing at one pid when a job is re-armed or copied.
# Only the record whose rc the wrapper writes is real; the other must not later
# post a bogus "stopped without verdict". When the pid is still live leave both
# alone; once an rc appears or the pid dies, keep the winner and drop duplicates.
prune_duplicate_jobs() {
    local job other pid
    for job in "$JOBS"/*.job; do
        [ -f "$job" ] || continue
        pid="$(field "$job" pid)"
        [ -n "$pid" ] || continue
        for other in "$JOBS"/*.job; do
            [ -f "$other" ] || continue
            [ "$other" = "$job" ] && continue
            [ "$(field "$other" pid)" = "$pid" ] || continue
            if [ -f "${other%.job}.rc" ] && [ ! -f "${job%.job}.rc" ]; then
                rm -f "$job"
                break
            fi
            if [ ! -f "${job%.job}.rc" ] && ! kill -0 "$pid" 2>/dev/null && [[ "$other" > "$job" ]]; then
                rm -f "$job"
                break
            fi
        done
    done
}

# Report every job that has stopped, one message each, then forget it. A job is over
# when its rc file exists (it ran to the end) or when its pid is gone without one (it
# was killed, and nothing else anywhere will report that).
check() {
    prune_duplicate_jobs
    for job in "$JOBS"/*.job; do
        [ -f "$job" ] || continue
        # A failed post retries with linear backoff (attempts * BACKOFF_BASE) and is
        # given up on after MAX_SEND_ATTEMPTS - a permanently failing send must not
        # retry every poll cycle forever. The give-up is recorded in gave-up.log.
        now="$(date +%s)"; next="$(field "$job" next)"
        [ -n "$next" ] && [ "$next" -gt "$now" ] && continue
        rc="$(cat "${job%.job}.rc" 2>/dev/null)"
        if [ -z "$rc" ]; then
            # ponytail: pid liveness only. A recycled pid keeps a dead job looking
            # alive; check the ppid chain if that ever actually bites.
            kill -0 "$(field "$job" pid)" 2>/dev/null && continue
            rc="killed"
            write_kill_marker "$job"
        fi
        label="$(field "$job" label)"; log="$(field "$job" log)"
        if [ "$rc" = "killed" ]; then
            msg="@$AGENT_NAME job \"$label\" stopped without a verdict - its shell died. Log: $log"
        else
            msg="@$AGENT_NAME job \"$label\" finished rc=$rc. Log: $log"
        fi
        channel="$(field "$job" channel)"; thread="$(field "$job" thread)"
        if "$BUZZ" messages send --channel "$channel" --reply-to "$thread" \
             ${me_pub:+--mention "$me_pub"} --content "$msg" >/dev/null 2>&1; then
            rm -f "$job" "${job%.job}.rc"
            # Drop the hourglass only once nothing else is outstanding on this thread,
            # or the first of two builds to finish would report the thread as idle.
            grep -lF "thread=$thread" "$JOBS"/*.job >/dev/null 2>&1 ||
                "$BUZZ" reactions remove --event "$thread" --emoji '⏳' >/dev/null 2>&1 || true
        else
            attempts=$(( $(field "$job" attempts) + 1 ))
            if [ "$attempts" -ge "$MAX_SEND_ATTEMPTS" ]; then
                { printf '%s thread=%s label=%s attempts=%s msg=%s\n' \
                    "$(date +%s)" "$thread" "$label" "$attempts" "$msg"; } >> "$JOBS/gave-up.log"
                rm -f "$job" "${job%.job}.rc"
                grep -lF "thread=$thread" "$JOBS"/*.job >/dev/null 2>&1 ||
                    "$BUZZ" reactions remove --event "$thread" --emoji '⏳' >/dev/null 2>&1 || true
                echo "[$AGENT_NAME job] gave up posting the outcome of \"$label\" after $attempts attempts (recorded in $JOBS/gave-up.log)" >&2
            else
                wait=$(( attempts * BACKOFF_BASE ))
                printf 'attempts=%s\nnext=%s\n' "$attempts" "$(( now + wait ))" >> "$job"
                echo "[$AGENT_NAME job] post failed (attempt $attempts/$MAX_SEND_ATTEMPTS), retrying in ${wait}s" >&2
            fi
        fi
    done
}

stop_all() {  # $1=scope (thread|agent)
    local job pid label
    for job in "$JOBS"/*.job; do
        [ -f "$job" ] || continue
        if [ "$1" = "thread" ]; then
            [ "$(field "$job" channel)" = "$channel" ] || continue
            [ "$(field "$job" thread)" = "$thread" ] || continue
        fi
        pid="$(field "$job" pid)"; label="$(field "$job" label)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
            sleep 0.3
            if kill -0 "$pid" 2>/dev/null; then
                kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
            fi
        fi
        rm -f "$job" "${job%.job}.rc"
        echo "stopped pid=${pid:-?} label=${label:-?}"
    done
    "$BUZZ" reactions remove --event "$thread" --emoji '⏳' >/dev/null 2>&1 || true
}

label=""; log=""; stop_mode=""; stop_scope="thread"
channel="${BUZZ_CHANNEL:-}"; thread="${BUZZ_THREAD:-}"
while [ $# -gt 0 ]; do
    case "$1" in
        --check)   check; exit 0 ;;
        --stop-all) stop_mode=1; shift ;;
        --all)     stop_scope="agent"; shift ;;
        --label)   label="$2"; shift 2 ;;
        --channel) channel="$2"; shift 2 ;;
        --thread)  thread="$2"; shift 2 ;;
        --log)     log="$2"; shift 2 ;;
        --)        shift; break ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
if [ -n "$stop_mode" ]; then
    : "${channel:?pass --channel, or run where BUZZ_CHANNEL is set}"
    : "${thread:?pass --thread, or run where BUZZ_THREAD is set}"
    stop_all "$stop_scope"
    exit 0
fi
[ $# -gt 0 ] || { echo "usage: agent-job.sh [--label L] [--log F] [--stop-all [--all]] -- <command>" >&2; exit 2; }
: "${channel:?pass --channel, or run where BUZZ_CHANNEL is set}"
: "${thread:?pass --thread, or run where BUZZ_THREAD is set}"

id="$(date +%s)-$$"
job="$JOBS/$id.job"
log="${log:-$JOBS/$id.log}"
: > "$log"

# The job gets its own session, not just nohup: a harness that kills its turn's whole
# process group takes a merely-nohup'd child with it, which was observed twice. macOS
# ships no setsid(1), so fall back to python3 - already a watcher dependency.
# Backgrounding the detacher directly, rather than a subshell around it, is what makes
# $! the pid that actually holds the job - which is what --check tests for liveness.
#
# The rc lands in its own file, never in the job file: the job file is written once and
# moved into place, and a child appending to it would race that move.
#
# Per-repo, per-tool serialization: two concurrent runs of the SAME tool in one repo
# contend for shared state - a simulator, build cache, or package store - and kill
# each other's runs (2026-10 cafe-app, runs 12-26: two xcodebuilds, one sim). So a
# job holds a mkdir mutex keyed on repo top-level + the tool it runs; a second job of
# the same tool queues in the detached runner (never in the agent's turn), a dead
# holder's lock is stolen via pid liveness, and different tools run concurrently.
# Stack-agnostic: no tool list, the key is whatever binary the command invokes.
# ponytail: first-token keying, not a dependency graph - `make ios-build` and
# `make clean` queue behind each other. Key on targets too if that ever hurts.
runner='log="$1"; rcf="$2"; jobsdir="$3"; shift 3
c="$*"
top="$(git rev-parse --show-toplevel 2>/dev/null || pwd -P)"
if command -v md5 >/dev/null 2>&1; then rkey="$(printf %s "$top" | md5 -q)"
else rkey="$(printf %s "$top" | md5sum | cut -d" " -f1)"; fi
rmarker="$HOME/.buzz/locks/killed-$rkey.marker"
while :; do   # strip wrapper shells so `bash -c "xcodebuild ..."` keys on xcodebuild
  case "$c" in
    bash\ -c\ *|sh\ -c\ *|bash\ *|sh\ *|env\ *|setsid\ *|nohup\ *|nice\ *|sudo\ *|command\ *|timeout\ *|-c\ *|exec\ *)
      c="${c#* }" ;;
    # `cd somewhere && xcodebuild ...` must key on xcodebuild, not cd (observed
    # stale tool-cd.lock dirs from wrapped commands).
    cd\ *)
      c="${c#*&&}"; c="${c# }" ;;
    *) break ;;
  esac
done
tool="$(basename "${c%% *}")"
tool="${tool//[^A-Za-z0-9._-]/}"
# Heavy build tools get a HOST-WIDE lock, keyed on tool class, in a dir shared by
# every agent. The per-agent $JOBS dir hid coffee-shop and gatekeeper
# concurrent xcodebuilds on the same repo from each other (2026-10 handoff:
# 47 min at "Resolve Package Graph", ~0% CPU). Keying on class, not repo, also
# makes cross-repo swift test / xcodebuild runs queue instead of racing.
# Non-heavy tools keep the per-repo lock: unrelated jobs (deploy, cargo) must
# not queue behind each other. No host-wide load cap here on purpose - the class
# locks already cap the contending case, and warm-slots.sh owns the idle-load
# gate for prewarming.
class=""
case "$tool" in
  xcodebuild*|xcrun) class=xcodebuild ;;
  swift*)            class=swift ;;
  gradle*)           class=gradle ;;
esac
# Wrappers like `just deploy` / `just beta` run xcodebuild inside a recipe, so the
# first token is `just`. Without this they bypass the heavy seat and deadlock with
# a direct xcodebuild on the shared SwiftPM repositories cache (2026-12-21).
if [ -z "$class" ]; then
  case "$tool" in
    just|make)
      args=" ${c#"$tool"} "
      case "$args" in
        *" deploy"*|*" beta"*|*" archive"*|*" build"*|*" test"*|*" snapshots"*|*" release"*|*" pre-push"*|*" testflight"*|*" ios-"*)
          class=xcodebuild ;;
      esac ;;
  esac
fi
lock=""
if [ -n "$class" ]; then
  hlocks="$HOME/.buzz/locks"
  mkdir -p "$hlocks" 2>/dev/null
  lock="$hlocks/heavy-${class}.lock"
elif [ -n "$tool" ]; then
  # Hash a STRING (not a file path - md5/md5sum error on directories). md5(1) -q is
  # macOS-only; fall back to md5sum on Linux. Inline here: the runner is its own
  # bash -c child and cannot call functions defined in the parent script.
  top="$(git rev-parse --show-toplevel 2>/dev/null)" \
    && lock="$jobsdir/repo-$(if command -v md5 >/dev/null 2>&1; then printf %s "$top" | md5 -q; else printf %s "$top" | md5sum | cut -d" " -f1; fi)-tool-${tool}.lock"
fi
if [ -n "$lock" ]; then
  echo "agent-job: waiting for a seat, another $tool job is running in this repo" > "$log"
  while ! mkdir "$lock" 2>/dev/null; do
    p="$(sed -n "s/^pid=//p" "$lock/pid" 2>/dev/null)"
    if [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null; then rm -rf "$lock"; continue; fi
    sleep 10
  done
  echo "pid=$$" > "$lock/pid"; : > "$log"
fi
cleanup_lock() { [ -n "$lock" ] && rm -rf "$lock"; }
mark_killed() {
  mkdir -p "$HOME/.buzz/locks" 2>/dev/null
  printf "time=%s\nlabel=%s\nlog=%s\npid=%s\ntop=%s\n" "$(date +%s)" "$tool" "$log" "$$" "$top" > "$rmarker" 2>/dev/null || true
}
on_signal() { mark_killed; cleanup_lock; exit 143; }
trap cleanup_lock EXIT
trap on_signal TERM INT HUP
if [ -f "$rmarker" ]; then
  echo "agent-job: previous job in this repo was killed; clearing stale build state" >> "$log"
  if [ -x "$top/.buzz/job-cleanup" ]; then
    if (cd "$top" && ./.buzz/job-cleanup) >> "$log" 2>&1; then
      echo "agent-job: cleanup hook completed" >> "$log"
    else
      crc=$?
      echo "agent-job: cleanup hook failed rc=$crc" >> "$log"
      printf "%s" "$crc" > "$rcf"; exit "$crc"
    fi
  else
    echo "agent-job: no executable .buzz/job-cleanup hook in $top; continuing without cleanup" >> "$log"
  fi
  rm -f "$rmarker"
fi
"$@" >"$log" 2>&1; printf "%s" "$?" > "$rcf"'
detach='import os, sys
try:
    os.setsid()
except OSError:
    pass          # already a group leader, so already out of the caller group
os.execvp(sys.argv[1], sys.argv[1:])'
if command -v setsid >/dev/null 2>&1; then
    setsid bash -c "$runner" _ "$log" "${job%.job}.rc" "$JOBS" "$@" >/dev/null 2>&1 &
else
    python3 -c "$detach" bash -c "$runner" _ "$log" "${job%.job}.rc" "$JOBS" "$@" >/dev/null 2>&1 &
fi

job_top="$(git rev-parse --show-toplevel 2>/dev/null || pwd -P)"
printf 'channel=%s\nthread=%s\nlabel=%s\nlog=%s\npid=%s\ncwd=%s\ntop=%s\n' \
    "$channel" "$thread" "${label:-$1}" "$log" "$!" "$(pwd -P)" "$job_top" > "$job.tmp"
mv "$job.tmp" "$job"   # only now is it visible to --check, pid included

# The watcher's 👀 means a turn is running, and the turn is about to end. ⏳ on the
# thread root is what tells the owner the difference between waiting on a job and
# stalled. --check clears it when the last job on the thread reports.
"$BUZZ" reactions add --event "$thread" --emoji '⏳' >/dev/null 2>&1 || true

echo "started (pid $!): ${label:-$1}"
echo "log: $log"
echo "The thread gets a message when it ends. Do not wait on it - end the turn."
