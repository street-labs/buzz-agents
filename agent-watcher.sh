#!/usr/bin/env bash
# Concurrent Buzz agent watcher (config-driven; one script, many agents).
#
# Spawns one worker per message (up to MAX_WORKERS, default 8) instead of processing
# sequentially, so a long-running task in one thread never blocks the others. Each
# worker gets an isolated per-thread worktree and resumes the harness session for that
# thread. Replies are posted back to the originating channel.
#
# What makes this a "full" agent (vs a one-shot):
#   - Per-thread session memory: the first message in a thread starts a session;
#     later messages in that thread resume it, so the agent remembers what it already
#     did (no amnesiac "I already added you" mistakes).
#   - Verify-before-claim + own-branch/PR guardrail come from the base system
#     prompt (setup/agents/base-agent-prompt.md), appended to every turn.
#
# Architecture:
#   - Main loop: polls channels for @mentions, spawns a worker per message
#   - Worker: isolated bash process handling one message (worktree + harness session)
#   - State: shared TSV files track sessions/worktrees, workers use flock for safety
#   - Cleanup: reaps finished workers, enforces the concurrency cap
#
# Usage: agent-watcher.sh /path/to/<name>.env      (or set AGENT_CONFIG=...)
# The .env is sourced and must define at least: AGENT_NAME, AGENT_KEY_FILE, AGENT_REPO.
set -uo pipefail
export PATH="$HOME/.local/bin:/opt/homebrew/bin:$HOME/.claude/local:$HOME/.buzz/bin:/usr/bin:/bin:$PATH"

# launchd starts us with no locale, so Ruby and Python default to US-ASCII. Build
# tooling that pipes through Ruby dies on the first non-ASCII byte of compiler
# output — xcpretty raises "invalid byte sequence in US-ASCII", and because
# fastlane pipes xcodebuild through it under `set -o pipefail`, a build that
# compiled cleanly is reported as a failure. It never reproduces in a terminal,
# where the locale is already set.
export LANG="${LANG:-en_US.UTF-8}"
export LC_ALL="${LC_ALL:-en_US.UTF-8}"

# PPQ_API_KEY: pi's ppq provider reads it ONLY from the environment - it does NOT fall
# back to ~/.pi/agent/auth.json (a turn with no key returns an empty assistant message,
# which the bot then posts). Agents launched from a `tmux new-session`,
# which inherits the tmux server's environment - often WITHOUT PPQ_API_KEY when the
# server was (re)started from a non-login context (e.g. a relay/primary restart). So
# resolve the key from the macOS keychain here, self-healing regardless of launch env:
# the user's login keychain first, then the System keychain (auto-unlocked at boot,
# readable over SSH). Learned from a production
# empty-reply outage after a relay upgrade.
resolve_ppq_key() {
  [ -n "${PPQ_API_KEY:-}" ] && return 0
  PPQ_API_KEY="$(security find-generic-password -s buzz-agents-ppq -w 2>/dev/null || true)"
  [ -z "$PPQ_API_KEY" ] && PPQ_API_KEY="$(security find-generic-password -s buzz-agents-ppq -w /Library/Keychains/System.keychain 2>/dev/null || true)"
  # Keychain ACLs can deny non-interactive contexts (tmux server, launchd) even
  # for items the same user can read in a login shell (rc=36). A 600 key file is
  # the context-independent fallback of last resort.
  [ -z "$PPQ_API_KEY" ] && [ -r "$HOME/.buzz/agents/ppq-api-key" ] && \
    PPQ_API_KEY="$(tr -d '[:space:]' < "$HOME/.buzz/agents/ppq-api-key")"
  export PPQ_API_KEY
}
resolve_ppq_key

# Use 1h cache TTL (instead of default 5min ephemeral) so cache survives gaps between
# agent turns. Without this, multiple concurrent agents thrash the 5min cache, causing
# ~18% of calls to miss cache and pay full price (see 2026-07-18 token-efficiency work).
export PI_CACHE_RETENTION=long

# Do not inherit agent identity or workflow policy from the parent shell or the
# shared tmux server environment. A guardrail or cap exported by one agent's
# launcher leaks into any config that omits that key. Each config must be
# authoritative.
unset AGENT_GUARDRAIL AGENT_GUARDRAIL_EXTRA AGENT_NAME AGENT_KEY_FILE AGENT_REPO \
      AGENT_PERSONA_FILE AGENT_MODEL AGENT_HARNESS AGENT_ALIASES AGENT_HOME_CHANNELS \
      AGENT_EXCLUDE_FILE AGENT_BASE_PROMPT_FILE AGENT_JEV_TRIAGE AGENT_TURN_CAP_RELAYS

CONFIG="${1:-${AGENT_CONFIG:-}}"
[ -z "$CONFIG" ] && { echo "usage: agent-watcher.sh <config.env>"; exit 2; }
[ -f "$CONFIG" ] || { echo "config not found: $CONFIG"; exit 2; }
# Export every config value so child processes (the RPC daemon, harness
# adapters, gather scripts) see the same knobs the watcher shell sees. Without
# this, unexported assignments like PI_MAX_TURNS are dead for live steering.
set -a
# shellcheck disable=SC1090
. "$CONFIG"
set +a

# Load harness adapters
HARNESS_ADAPTERS="${HARNESS_ADAPTERS:-$HOME/.buzz/agents/harness-adapters.sh}"
[ -f "$HARNESS_ADAPTERS" ] && . "$HARNESS_ADAPTERS" || { echo "harness-adapters.sh not found: $HARNESS_ADAPTERS"; exit 2; }

# PPQ billing helpers: turn a silent 402 (drained balance) into a Buzz alert with a
# top-up invoice instead of a dark agent. Optional - fall back to no-ops if absent.
# Detached long jobs (builds, test suites). agent-job.sh records them on disk; the
# poll loop below asks it once per cycle whether any has ended, so a build that
# finishes - or dies - after the agent's turn still gets reported into the thread.
AGENT_JOB="${AGENT_JOB:-$HOME/.buzz/agents/agent-job.sh}"
export AGENT_NAME

PPQ_BILLING="${PPQ_BILLING:-$HOME/.buzz/agents/ppq-billing.sh}"
[ -f "$PPQ_BILLING" ] && . "$PPQ_BILLING"
type ppq_output_is_402 >/dev/null 2>&1 || ppq_output_is_402() { return 1; }
type ppq_alert         >/dev/null 2>&1 || ppq_alert()         { return 0; }

: "${AGENT_NAME:?config must set AGENT_NAME}"
: "${AGENT_KEY_FILE:?config must set AGENT_KEY_FILE}"
: "${AGENT_REPO:?config must set AGENT_REPO}"

# Per-agent PPQ keys are for spend attribution. They are optional: agents without
# a buzz-agents-ppq-<agent> keychain item keep using the shared buzz-agents-ppq key resolved above.
if type ppq_agent_key >/dev/null 2>&1; then
  agent_ppq_key="$(ppq_agent_key "$AGENT_NAME" 2>/dev/null || true)"
  [ -n "$agent_ppq_key" ] && export PPQ_API_KEY="$agent_ppq_key"
fi
# An env file that resolves its own keychain item can clobber PPQ_API_KEY to
# empty on a transient lookup failure (e.g. borg.env at a boot-time restart);
# that silently runs every live-steer turn keyless and posts empty replies.
# Re-resolve the shared key and refuse to start keyless instead.
# PPQ is one provider among several, never a requirement: pi falls back to its own
# auth.json, and claude/codex/cursor do not use it. Warn, do not refuse.
resolve_ppq_key
[ -z "${PPQ_API_KEY:-}" ] && echo "agent-watcher: no PPQ_API_KEY - PPQ-backed models will fail, others are unaffected" >&2

AGENT_HARNESS="${AGENT_HARNESS:-claude}"                # claude (default) | pi | goose
# No default model. A silent fallback to sonnet once drained the PPQ balance (2026-07-16);
# fail closed instead - the env must name the model so cost is always an explicit choice.
: "${AGENT_MODEL:?config must set AGENT_MODEL (no default - refusing to fall back to an expensive model)}"
# router-* profiles are a pi feature. Because AGENT_HARNESS defaults to claude, an env
# that sets a router model but forgets AGENT_HARNESS="pi" passes the name straight
# through to Claude Code, which rejects it on the first mention. Fail at startup
# instead.  (learned the hard way from a production outage).
case "$AGENT_MODEL:$AGENT_HARNESS" in
  router-*:pi) ;;
  router-*:*)
    echo "[${AGENT_NAME:-agent}] config error: AGENT_MODEL=\"$AGENT_MODEL\" is a pi router profile but AGENT_HARNESS=\"$AGENT_HARNESS\". Set AGENT_HARNESS=\"pi\"." >&2
    exit 2
    ;;
esac
# Same trap for codex model ids. Claude Code rejects an unknown model on the first mention,
# so without this the agent looks healthy at startup and dies on its first real message.
case "$AGENT_MODEL:$AGENT_HARNESS" in
  gpt-*:codex|codex*:codex) ;;
  gpt-*:*|codex-*:*)
    echo "[${AGENT_NAME:-agent}] config error: AGENT_MODEL=\"$AGENT_MODEL\" is an OpenAI/Codex model but AGENT_HARNESS=\"$AGENT_HARNESS\". Set AGENT_HARNESS=\"codex\"." >&2
    exit 2
    ;;
esac
AGENT_BASE_PROMPT_FILE="${AGENT_BASE_PROMPT_FILE:-$HOME/.buzz/agents/base-agent-prompt.md}"
AGENT_PERSONA_FILE="${AGENT_PERSONA_FILE:-}"
AGENT_GUARDRAIL="${AGENT_GUARDRAIL:-branch-pr}"
AGENT_CHANNELS="${AGENT_CHANNELS:-}"
AGENT_EXCLUDE_FILE="${AGENT_EXCLUDE_FILE:-}"
# HOME channels: where this agent is PRIMARY and follows threads normally (space/newline
# separated ids). If set, the agent is SUMMON-ONLY in every OTHER channel it watches -
# it answers a direct @mention there, then bows out. New channels are summon-only by
# default (they are not home), so no per-channel wiring is needed as channels grow.
AGENT_HOME_CHANNELS="${AGENT_HOME_CHANNELS:-}"
# Legacy explicit summon-only denylist (still honored). Prefer AGENT_HOME_CHANNELS.
AGENT_MENTION_ONLY_FILE="${AGENT_MENTION_ONLY_FILE:-}"
# Shared: pubkeys of "assist" agents that never claim the active-follow-up slot in
# ANY channel, so summoning one for one-off context does not silence the channel's
# own agent. Read by every watcher.
AGENT_ASSIST_FILE="${AGENT_ASSIST_FILE:-$HOME/.buzz/agents/assist.txt}"
AGENT_PEERS_FILE="${AGENT_PEERS_FILE:-$HOME/.buzz/agents/peers.txt}"
MODEL_TIMEOUT="${MODEL_TIMEOUT:-600}"

# Opt-in Jev triage (TypeSafe System One): drop high-confidence "ignore" noise
# before spawning a worker. Off by default; any failure (no key, network error,
# low confidence) = no verdict = behave exactly as today. See jev-triage.py.
JEV_TRIAGE_SCRIPT="${JEV_TRIAGE_SCRIPT:-$(cd "$(dirname "$0")" && pwd)/jev-triage.py}"
# Opt-in Jev stall verdict: classifies a reply as done/wip/blocked so the stall
# watch keeps only genuinely mid-task threads. Regex heuristics (stall_is_open_ended,
# is_thread_resolved) are the fallback when Jev is off or returns no verdict.
JEV_STALL_SCRIPT="${JEV_STALL_SCRIPT:-$(cd "$(dirname "$0")" && pwd)/jev-stall.py}"

# --- Salon mode (opt-in multi-agent conversation; see product/salon.md) ---
# AGENT_SALON_CHANNELS: space-separated salon channel ids (empty = off; every
# non-salon path is untouched). AGENT_SALON_ARBITER: agent name whose watcher
# arbitrates the salon channels (one arbiter per channel -> one winner).
# AGENT_SALON_BLACKBOARD: scratch channel id where tap records and dropped
# replies are posted (audit trail, invisible to the salon channel).
AGENT_SALON_CHANNELS="${AGENT_SALON_CHANNELS:-}"
AGENT_SALON_ARBITER="${AGENT_SALON_ARBITER:-}"
AGENT_SALON_BLACKBOARD="${AGENT_SALON_BLACKBOARD:-}"
SALON_SPEAK_MIN="${SALON_SPEAK_MIN:-0.8}"
SALON_CONF_MIN="${SALON_CONF_MIN:-0.8}"
# export: salon-arbiter.py reads these from os.environ; unexported they are dead
# knobs (2026-09-19: arbiter tapped nobody at default 0.8 while env said 0.55).
SALON_AGENT_CONF_MIN="${SALON_AGENT_CONF_MIN:-0.9}"   # higher bar when the trigger is an agent
SALON_AGENT_TURN_CAP="${SALON_AGENT_TURN_CAP:-3}"      # consecutive agent turns before a human is required
export AGENT_TURN_CAP_RELAYS="${AGENT_TURN_CAP_RELAYS:-}"  # roster names of relay bots, read by FILTER
export SALON_SPEAK_MIN SALON_CONF_MIN SALON_AGENT_CONF_MIN
SALON_TAP_PREFIX="${SALON_TAP_PREFIX:-[salon tap]}"
SALON_ARBITER_SCRIPT="${SALON_ARBITER_SCRIPT:-$(cd "$(dirname "$0")" && pwd)/salon-arbiter.py}"
SALON_LLM_RUNG="${SALON_LLM_RUNG:-1}"   # fall back to a one-shot harness call when Jev is unavailable
is_salon_channel() {  # $1=channel id
  case " $AGENT_SALON_CHANNELS " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}
AMBIENT_COUNT="${AMBIENT_COUNT:-8}"
MAX_WORKERS="${MAX_WORKERS:-8}"  # max concurrent claude sessions

# Live steering (setup/agents/STEERING.md): route active-thread follow-ups into a
# live per-thread pi RPC owner instead of queueing a second one-shot turn. One
# daemon holds one `pi --mode rpc` process per (agent, channel, root); owner
# follow-ups steer, peer traffic follows up, explicit stop clears + aborts.
# LIVE_STEERING=0 restores the one-shot path (rollback flag, kept for one release).
LIVE_STEERING="${LIVE_STEERING:-0}"
STEER_HARNESSES="pi claude codex"   # harnesses pi_rpc_owner.py has a backend for
steers() {  # $1=harness: true when its turns go through the live RPC owner
  [ "${LIVE_STEERING:-0}" = "1" ] && case " $STEER_HARNESSES " in *" $1 "*) return 0 ;; esac
  return 1
}
RPC_OWNER_SCRIPT="${RPC_OWNER_SCRIPT:-$(cd "$(dirname "$0")" && pwd)/pi_rpc_owner.py}"

# Stop any live RPC owner for a root (searches channels; used by /fresh, recycle,
# worktree teardown - never leave a second process against a torn-down session).
rpc_stop_owners_for_root() {  # $1=root_id
  local d ch
  for d in "$RPC_STATE"/owners/"$AGENT_NAME"/*/*"$1"; do
    [ -d "$d" ] || continue
    ch="${d#$RPC_STATE/owners/$AGENT_NAME/}"; ch="${ch%/*}"
    python3 "$RPC_OWNER_SCRIPT" stop-owner --state-dir "$RPC_STATE" \
      --agent "$AGENT_NAME" --channel "$ch" --root "$1" >/dev/null 2>&1 || true
  done
}
BOOT_GRACE="${BOOT_GRACE_SECONDS:-600}"  # on boot, only suppress history OLDER than this; recent unanswered mentions survive a restart

# The concurrent watcher serializes shared-state writes with flock, which macOS does
# not ship by default. Without it, workers write unlocked and can race/corrupt state.
command -v flock >/dev/null 2>&1 || echo "[$AGENT_NAME] WARNING: 'flock' not found - install it (brew install flock). Concurrent state writes will run UNLOCKED and may race." >&2

# Singleton: exactly one watcher per agent, enforced by the watcher itself (not just
# the launcher). a launcher's pgrep guard once raced in production (four duplicate watchers
# spawned in one second; quadruple replies to every mention), and manual launches in
# tmux bypass the launcher entirely. flock is NOT usable here: homebrew flock 0.4.0
# on macOS does not enforce `flock -n <fd>` exclusion (see note above), so we use an
# atomic mkdir mutex with PID-liveness for stale-lock recovery - it lives below,
# anchored to the fixed $STATE dir (see "Second singleton guard"). A second
# instance exits immediately instead of double-replying.

unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
export BUZZ_RELAY_URL="${BUZZ_RELAY_URL:-http://localhost:3000}"
export BUZZ_PRIVATE_KEY="$(cat "$AGENT_KEY_FILE")"
BUZZ="$(command -v buzz || echo "$HOME/.buzz/bin/buzz")"
export OWNER="${OWNER:?Set OWNER to the human owner hex pubkey (nak key public <your-nsec>)}"  # agents add this key on channel create
BOT_PUB="$(nak key public "$(cat "$AGENT_KEY_FILE")" 2>/dev/null)"

# Owner attestation (NIP-OA): AGENT_AUTH_TAG is OWNER's signature over this bot's pubkey,
# written by claim-agent.py. The buzz CLI attaches BUZZ_AUTH_TAG to everything it sends,
# and fails every command if the tag is bad, so check it here and run unclaimed instead.
# Always cleared first: a watcher started from another agent's shell inherits that bot's tag.
unset BUZZ_AUTH_TAG
if [ -n "${AGENT_AUTH_TAG:-}" ]; then
  if _why="$(python3 "${CLAIM_AGENT:-$HOME/.buzz/agents/claim-agent.py}" --check "$AGENT_AUTH_TAG" "$BOT_PUB" "$OWNER" 2>&1)"; then
    export BUZZ_AUTH_TAG="$AGENT_AUTH_TAG"
  else
    echo "[$AGENT_NAME] ignoring AGENT_AUTH_TAG, running unclaimed: $_why" >&2
  fi
fi

# Buzz reads a bot's owner from its profile, so republish the profile if the tag is not on
# it yet. set-profile keeps the other fields; it needs one passed, so pass the name back.
publish_owner_tag() {
  [ -n "${BUZZ_AUTH_TAG:-}" ] || return 0
  local owned prof name
  owned="$("$BUZZ" users get --name "$AGENT_NAME" --owner "$OWNER" 2>/dev/null)" || return 0
  prof="$("$BUZZ" users get --pubkey "$BOT_PUB" 2>/dev/null)" || return 0
  name="$(python3 -c '
import sys, json
owned, prof, me, name = json.loads(sys.argv[1]), json.loads(sys.argv[2]), sys.argv[3], sys.argv[4]
if not any(p.get("pubkey") == me and p.get("verification") == "verified" for p in owned):
    p = prof[0] if prof else {}
    print(p.get("display_name") or p.get("name") or name)' "$owned" "$prof" "$BOT_PUB" "$AGENT_NAME" 2>/dev/null)"
  [ -n "$name" ] || return 0
  if "$BUZZ" users set-profile --name "$name" >/dev/null 2>&1; then
    echo "[$AGENT_NAME] published owner tag on profile"
  else
    echo "[$AGENT_NAME] could not publish owner tag on profile - will retry at next start" >&2
  fi
}

STATE="$HOME/.buzz/agents/$AGENT_NAME"; mkdir -p "$STATE"
RPC_STATE="$STATE/rpc-owners"; mkdir -p "$RPC_STATE"

# Second singleton guard (macOS flock(1) does not enforce fd locks, so this is
# the effective one): anchor the mkdir mutex to the FIXED state dir, not
# AGENTS_DIR. production had 3 watchers for one env because each was launched
# with a different AGENTS_DIR (worktree slots), giving each its own mutex path,
# while the flock below never excluded any of them. Moved here so $STATE exists.
_single_dir="$STATE/.watcher.lock"
_single_try() { mkdir "$_single_dir" 2>/dev/null && { echo $$ > "$_single_dir/pid"; return 0; }; return 1; }
if ! _single_try; then
  _single_pid=$(cat "$_single_dir/pid" 2>/dev/null || true)
  if [ -n "$_single_pid" ] && kill -0 "$_single_pid" 2>/dev/null; then
    echo "[$AGENT_NAME] watcher already running (pid $_single_pid) - refusing to start a duplicate" >&2
    exit 0
  fi
  # Stale lock from a crashed/killed watcher - reclaim once. If we lose the
  # reclaim race to a peer, bow out; it is the live one.
  rm -rf "$_single_dir"
  if ! _single_try; then
    echo "[$AGENT_NAME] lost stale-lock reclaim race - refusing to start a duplicate" >&2
    exit 0
  fi
fi
trap 'rm -rf "$_single_dir"; [ -n "${stream_pid:-}" ] && kill "$stream_pid" 2>/dev/null' EXIT

# Singleton guard: one watcher per agent. A second copy (duplicate tmux session,
# relaunch before the old one died) takes the lock non-blocking and exits instead
# of double-handling messages. flock(2) is released automatically when the holder
# dies, so a crashed watcher never wedges the lock.
exec 9>"$STATE/watcher.lock"
if ! flock -n 9; then
  echo "[$AGENT_NAME] another watcher already holds $STATE/watcher.lock - exiting" >&2
  exit 0
fi

SEEN="$STATE/seen.txt"; touch "$SEEN"
THREADS="$STATE/threads.txt"; touch "$THREADS"
SESSIONS="$STATE/sessions.tsv"; touch "$SESSIONS"
WORKTREES="$STATE/worktrees.tsv"; touch "$WORKTREES"
# Append-only record of where a released slot's work went: root_id, branch, sha,
# timestamp. A slot's path is reused by the next thread, so this is how a thread
# that comes back after its slot was recycled finds its own code again.
ARCHIVE="$STATE/slot-archive.tsv"; touch "$ARCHIVE"
WORKERS="$STATE/workers"; mkdir -p "$WORKERS"  # worker pid files: $WORKERS/<msg_id>.pid
COSTS="$STATE/costs.tsv"; touch "$COSTS"        # root_id \t cumulative_cost_usd \t cumulative_tokens
LASTTURN="$STATE/lastturn.tsv"; touch "$LASTTURN"  # root_id \t created_at of last answered msg (delta-context key)
FRESHNEXT="$STATE/freshnext.txt"; touch "$FRESHNEXT"  # roots whose next turn starts a fresh harness session
CARRY="$STATE/carry"; mkdir -p "$CARRY"        # per-root compaction summaries seeded into the next turn
LIMITED="$STATE/limited-until"                  # epoch until which the primary harness is rate-limited
# Stall watch: threads the agent left mid-commitment. root_id \t channel_id \t
# deadline_epoch \t attempts \t base64(last reply). The stall checker resumes the
# session when the deadline lapses and escalates to the owner after MAX_STALL_RESUMES.
JOBS="$STATE/jobs"; mkdir -p "$JOBS"   # background agent-jobs (agent-job.sh), keyed by thread
STALL="$STATE/stall.tsv"; touch "$STALL"
STALL_MARGIN="${STALL_MARGIN:-600}"            # grace after a declared/heuristic wait, seconds
STALL_DEFAULT_WAIT="${STALL_DEFAULT_WAIT:-900}" # heuristic match with no declared wait, seconds
MAX_STALL_RESUMES="${MAX_STALL_RESUMES:-2}"
# name<TAB>id map of channels this bot can read, for cross-channel references
# (#name or buzz:// links). Inherited by the Claude subprocess via the env.
export BUZZ_CHANNELS_TSV="$STATE/channels.tsv"; touch "$BUZZ_CHANNELS_TSV"

# System prompt (same as sequential version)
case "$AGENT_GUARDRAIL" in
  direct-main)
    GUARDRAIL="## Git workflow (this OVERRIDES any default 'if on the default branch, branch first' guidance)
You are the \"$AGENT_NAME\" agent. This repo is single-writer and uses direct-to-main:
commit your work directly to \`main\` and push to origin/main frequently, and pull to
stay in sync. Do NOT create a branch and do NOT open a PR - that default does not
apply here. Verify each push landed (git log origin/main) before claiming it did."
    [ -n "${AGENT_GUARDRAIL_EXTRA:-}" ] && GUARDRAIL="$GUARDRAIL
$AGENT_GUARDRAIL_EXTRA" ;;
  *)
    GUARDRAIL="## Git guardrail: your own branch, never main
You are the \"$AGENT_NAME\" agent. Work on a branch, never \`main\`. Your worktree starts
on \`agent/$AGENT_NAME-<id>\`, but if the repo documents a branch naming convention
(CLAUDE.md, AGENTS.md, CONTRIBUTING) that convention wins - rename to it with
\`git branch -m <name>\` before your first push. The watcher tracks whichever branch the
worktree is actually on, so renaming is safe.
Commit there and push it (SSH push works headlessly). When a unit of work is ready,
open a PR with \`gh pr create\` for a human to merge - never merge to \`main\` yourself.
If \`gh\` is not authed, push the branch and report the branch name + a PR summary." ;;
esac
SYSTEM_PROMPT="$(cat "$AGENT_BASE_PROMPT_FILE" 2>/dev/null)

$GUARDRAIL"
[ -n "$AGENT_PERSONA_FILE" ] && [ -f "$AGENT_PERSONA_FILE" ] && \
  SYSTEM_PROMPT="${SYSTEM_PROMPT}

$(cat "$AGENT_PERSONA_FILE")"

# Multi-agent awareness: name the other agents so this one does not treat messages
# aimed at them (or at the room in general) as its own instructions.
AGENT_ROSTER_FILE="${AGENT_ROSTER_FILE:-$HOME/.buzz/agents/roster.tsv}"  # pubkey<TAB>name
OTHER_AGENTS="$(awk -F'\t' -v me="$AGENT_NAME" 'NF>=2 && $2!=me{printf "%s%s",(n++?", ":""),$2} END{print ""}' "$AGENT_ROSTER_FILE" 2>/dev/null)"
SYSTEM_PROMPT="${SYSTEM_PROMPT}

## Shared workspace - not every message is for you
You are the \"$AGENT_NAME\" agent. Other agents share these same channels and threads${OTHER_AGENTS:+ (currently: $OTHER_AGENTS)}. the owner talks to all of you here. A message that @-mentions or is clearly aimed at a DIFFERENT agent is NOT an instruction for you - it is background context so you can follow the conversation. Act only on messages addressed to you by name, or ones unmistakably meant for everyone. When a message looks aimed at another agent, do not act on it and do not answer on their behalf. The thread history is labelled with who said what and, for the owner's messages, who they were directed to."

# --- FILTER: new owner messages worth answering; resolve thread root ---
# Acts when the message directly addresses this agent (@name in text, or a p-tag to
# our pubkey) OR is in a thread we already track. While merely FOLLOWING a thread we
# were pulled into, only the thread OWNER keeps it going; guests defer. Output adds a
# trailing `directly` flag. (Kept identical to the sequential agent-watcher.sh.)
FILTER='
import sys, os, json, base64
seen = set(open(sys.argv[1]).read().split())
owner = sys.argv[2]
name = sys.argv[3].lower()
threads = {}   # root_id -> role ("owner" starts the thread; "guest" was pulled in)
try:
    for line in open(sys.argv[4]):
        p = line.split()
        if p:
            threads[p[0]] = p[1] if len(p) > 1 else "owner"
except:
    threads = {}
try:
    peers = set(open(sys.argv[5]).read().split())
except:
    peers = set()
me = sys.argv[6] if len(sys.argv) > 6 else ""
# mention_only: in this channel we answer ONLY a direct address and never auto-follow
# untagged thread activity (summon-then-bow-out). assist: agent pubkeys that never
# claim the "active" slot, so summoning one does not silence the channel agent.
mention_only = (len(sys.argv) > 7 and sys.argv[7] == "1")
assist = set()
try:
    if len(sys.argv) > 8 and sys.argv[8]:
        assist = set(open(sys.argv[8]).read().split())
except:
    assist = set()
follow_peer_threads = (len(sys.argv) > 9 and sys.argv[9] == "1")
# Loop cap input: roster = agent pubkeys only (peers can include humans).
agents = set(); relays = set()
try:
    if len(sys.argv) > 10 and sys.argv[10]:
        roster = [l.rstrip("\n").split("\t") for l in open(sys.argv[10]) if l.strip()]
        agents = {r[0] for r in roster}
        # Relay bots (AGENT_TURN_CAP_RELAYS, roster names) post GitHub/Jira events, not
        # agent turns: they never count toward the cap and they end a chain like a human.
        relay_names = set(os.environ.get("AGENT_TURN_CAP_RELAYS", "").lower().split())
        relays = {r[0] for r in roster if len(r) > 1 and r[1].lower() in relay_names}
except:
    agents = set()
try:
    msgs = json.load(sys.stdin)
except:
    msgs = []
by_id = {m.get("id", ""): m for m in msgs}

def find_root(m, depth=0):
    if depth > 5:
        return (m.get("id", ""), True)
    root_id = None; reply_to = None
    for tag in m.get("tags", []):
        if len(tag) >= 2 and tag[0] == "e":
            marker = tag[3] if len(tag) > 3 else ""
            if marker == "root": root_id = tag[1]
            elif marker == "reply": reply_to = tag[1]
            elif not marker and reply_to is None: reply_to = tag[1]
    if root_id: return (root_id, True)
    if reply_to:
        parent = by_id.get(reply_to)
        if parent:
            pr, _ = find_root(parent, depth + 1); return (pr, True)
        return (reply_to, True)
    return (m.get("id", ""), False)

for m in msgs:
    mid = m.get("id", ""); pub = m.get("pubkey", ""); c = (m.get("content", "") or "")
    if mid in seen:
        continue
    # Never our own message. We are usually in our own peers file, so a reply
    # that quotes "@name" would otherwise re-summon us once per reply. The one
    # exception is a job post under our key (agent-job.sh outcome, wedged-job alert): it is
    # written by the script, not a model reply, and it is what wakes us.
    job_post = c.startswith("@" + name + " job \"") and any(
        s in c for s in ("finished rc=", "stopped without a verdict", "may be wedged"))
    if me and pub == me and not job_post:
        continue
    ptags =[t[1] for t in m.get("tags", []) if len(t) >= 2 and t[0] == "p"]
    peer_ptags = [p for p in ptags if p in peers]
    peer_ptags_other = [p for p in peer_ptags if p != me]
    # Multi-summon (2+ agents p-tagged) is allowed: each watcher independently
    # sees its own p-tag below (`explicitly`) and answers once. A former blanket
    # skip here meant tagging two bots summoned NEITHER.
    root_id, threaded = find_root(m)
    cl = c.lower()
    # explicitly = a DELIBERATE summon: a p-tag to us or a literal "@name". directly
    # also honors a bare name mention and the generic @builder/@agent (looser, for
    # normal channels where the agent follows along).
    explicitly = (me and me in ptags) or (("@" + name) in cl)
    # A p-tag to a peer settles who the message is for: the looser matches yield to it.
    directly = explicitly or (not peer_ptags_other and ((name in cl) or ("@builder" in cl) or ("@agent" in cl)))
    # Allow owner messages always, OR peer messages that explicitly summon us (bot-to-bot
    # coordination). AGENT_THREAD_FOLLOW_PEERS=1 additionally lets peer messages keep a
    # thread we track going without a fresh summon (human members replying in a thread).
    in_thread = threaded and root_id in threads
    if pub != owner:
        if pub not in peers or (not explicitly and not (follow_peer_threads and in_thread)):
            continue
    if mention_only:
        # Summon-only channel: act ONLY on a deliberate @mention / p-tag, then bow out.
        # A bare mention of the name (third person) or a generic @builder/@agent aimed
        # at the channel own agent does NOT summon us.
        if not explicitly:
            continue
    else:
        if not directly and not in_thread:
            continue
        if in_thread and not directly:
            # Defer if this message explicitly p-tags a different agent.
            if peer_ptags_other:
                continue
            # Otherwise only the "active" agent answers an untagged follow-up: the peer
            # the owner most recently addressed in this thread. Someone else -> stand
            # down; me (or nobody was ever addressed here) -> answer. Assist agents
            # (e.g. an ops agent summoned for one-off context) never count as "active", so
            # summoning one does not hand it the thread or silence the channel agent.
            mt = m.get("created_at", 0); active = None; active_t = -1
            for x in msgs:
                if x.get("pubkey") != owner or x.get("created_at", 0) > mt:
                    continue
                if find_root(x)[0] != root_id:
                    continue
                xp = [p for p in (t[1] for t in x.get("tags", []) if len(t) >= 2 and t[0] == "p") if p in peers and p not in assist]
                if len(xp) == 1 and x.get("created_at", 0) > active_t:
                    active_t = x.get("created_at", 0); active = xp[0]
            if active is not None and active != me:
                continue
    # Consecutive agent turns in this thread since the last human message, this one
    # included. A run of posts by one agent (progress updates, then the reply) is one
    # turn. Owner messages, relay posts and our own job posts are never capped, and a
    # human post after this message releases it (the watcher leaves capped ones unseen).
    turns = 0
    if pub != owner and pub not in relays and not job_post and agents:
        thread = sorted((x for x in msgs if find_root(x)[0] == root_id), key=lambda x: x.get("created_at", 0))
        ids = [x.get("id") for x in thread]
        at = ids.index(mid) + 1 if mid in ids else len(thread)
        released = any(x.get("pubkey", "") not in agents and x.get("pubkey", "") != me for x in thread[at:])
        last = None
        for x in ([] if released else reversed(thread[:at])):
            xp = x.get("pubkey", "")
            if (xp not in agents and xp != me) or xp in relays:
                break
            if xp != last:
                turns += 1; last = xp
    print(mid + "\t" + base64.b64encode(c.encode()).decode() + "\t" + root_id + "\t" + str(int(threaded)) + "\t" + str(int(bool(directly))) + "\t" + str(turns))
'

# Every message in the thread as fetched for this turn: they are all in this turn's
# prompt, newer ones included, so they count as answered. Without this an untagged
# message skipped in a muted thread stayed unseen and was answered a second time after a
# re-tag, and messages queued behind a long turn each got their own turn after it.
# Usage: printf '%s' "$THREAD_JSON" | python3 -c "$EARLIER_IN_THREAD" <msg_id>
EARLIER_IN_THREAD='
import sys, json
try:
    msgs = json.load(sys.stdin)
except Exception:
    msgs = []
if any(m.get("id") == sys.argv[1] for m in msgs):
    for m in msgs:
        if m.get("id"):
            print(m["id"])
'

FORMAT_CONTEXT='
import sys, json
owner = sys.argv[1]; me = sys.argv[2]; myname = sys.argv[3]
roster = {}
try:
    for line in open(sys.argv[4]):
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 2: roster[parts[0]] = parts[1]
except: pass
def name_of(pub):
    if pub == owner: return "the owner"
    if pub == me: return myname
    return roster.get(pub, pub[:8])
def who_line(m):
    pub = m.get("pubkey",""); w = name_of(pub)
    to = [roster[t[1]] for t in m.get("tags", []) if len(t) >= 2 and t[0] == "p" and t[1] in roster]
    if to:
        if pub == owner:
            w = "the owner -> " + ", ".join(to)
        else:
            w = w + " -> " + ", ".join(to)
    return w
def fmt(msgs, skip=None):
    skip = skip or set(); out = []
    for m in msgs:
        if m.get("id","") in skip: continue
        c = (m.get("content","") or "")
        if not c.strip(): continue
        out.append("[" + who_line(m) + "] " + c)
    return out
lines = sys.stdin.read().strip().split("\n")
thread_msgs = json.loads(lines[0]) if len(lines) > 0 and lines[0] else []
recent_msgs = json.loads(lines[1]) if len(lines) > 1 and lines[1] else []
current = json.loads(lines[2]) if len(lines) > 2 and lines[2] else {}
cid = current.get("id",""); parts = []
since = int(sys.argv[5]) if len(sys.argv) > 5 and sys.argv[5] else 0
notes = sys.argv[6] if len(sys.argv) > 6 and sys.argv[6] else ""
if notes:
    # Salon blackboard: shared scratch decisions visible to every participant
    # (FR-salon-arbiter-reads-blackboard / late-joiner catch-up).
    parts.append("## Shared scratch notes (salon blackboard, newest last)\n" + notes)
if thread_msgs:
    if since > 0:
        # Resumed session: only messages that arrived AFTER the last turn we answered.
        # The session already holds prior conversation history; re-sending it bloats
        # context (cost + latency + accuracy drag). File/session state carries the rest.
        thread_msgs = [m for m in thread_msgs if m.get("created_at", 0) > since]
    tl = fmt(thread_msgs, {cid})
    if tl: parts.append(("## New messages since your last turn\n" if since > 0 else "## Thread history (oldest first)\n") + "\n\n".join(tl))
tids = {m.get("id","") for m in thread_msgs}
if since == 0:
    # Ambient room context only on the FIRST turn of a thread. On resume the session
    # has context, and cross-thread ambient caused context bleed (decision 2026-07-13).
    rl = fmt(recent_msgs, tids | {cid})
    if rl: parts.append("## Recent channel messages (ambient)\n" + "\n\n".join(rl))
parts.append("## Current message from " + who_line(current) + "\n" + (current.get("content","") or ""))
print("\n\n".join(parts))
'

extract_field() {
  python3 -c '
import sys, json
s = open(sys.argv[1]).read(); i = s.find("{");
try:
    print(json.loads(s[i:]).get(sys.argv[2], "") or "")
except: print("")
' "$1" "$2"
}

get_msg_by_id() {
  printf '%s' "$2" | python3 -c "
import sys, json
t = sys.argv[1]
try:
    for m in json.load(sys.stdin):
        if m.get('id') == t: print(json.dumps(m)); break
except: pass
" "$1"
}

list_channel_ids() {
  if [ -n "$AGENT_CHANNELS" ]; then
    printf '%s\n' $AGENT_CHANNELS
    return
  fi
  "$BUZZ" channels list 2>/dev/null | python3 -c '
import sys, json
excl = set()
if len(sys.argv) > 1:
    try: excl = set(open(sys.argv[1]).read().split())
    except: pass
try:
    for c in json.load(sys.stdin):
        cid = c.get("channel_id") or c.get("id")
        if cid and cid not in excl: print(cid)
except: pass' "$AGENT_EXCLUDE_FILE"
}

# Is this channel summon-only for this agent (answer direct @mentions, bow out of
# untagged follow-ups)? True when AGENT_HOME_CHANNELS is set and this channel is NOT in
# it (the agent is a guest here), OR the channel is in the legacy AGENT_MENTION_ONLY_FILE.
is_summon_only() {  # $1=channel id
  if [ -n "$AGENT_HOME_CHANNELS" ]; then
    case " $(printf '%s' "$AGENT_HOME_CHANNELS" | tr '\n' ' ') " in
      *" $1 "*) : ;;              # home channel -> primary, follow threads
      *) return 0 ;;              # not home -> summon-only
    esac
  fi
  [ -n "$AGENT_MENTION_ONLY_FILE" ] && [ -f "$AGENT_MENTION_ONLY_FILE" ] || return 1
  grep -v '^#' "$AGENT_MENTION_ONLY_FILE" 2>/dev/null | tr -d '[:blank:]' | grep -qxF "$1"
}

# The channel's name and description, as a prompt section, so an agent tagged into a
# channel knows what it is for without being told. Empty when the channel has no
# description or this bot cannot read it (not a member).
channel_context() {  # $1=channel id
  "$BUZZ" channels get --channel "$1" 2>/dev/null | python3 -c '
import sys, json
try:
    c = json.load(sys.stdin) or {}
    d = " ".join((c.get("description") or "").split())
    if d: print("\n\n## This channel\nThis thread is in #%s. Channel purpose: %s" % (c.get("name") or "?", d))
except Exception: pass'
}

write_channel_map() {  # refresh name<TAB>id map of channels this bot can read
  "$BUZZ" channels list 2>/dev/null | python3 -c '
import sys, json
try:
    rows = []
    for c in json.load(sys.stdin):
        cid = c.get("channel_id") or c.get("id"); nm = c.get("name") or c.get("slug") or ""
        if cid: rows.append((nm, cid))
    sys.stdout.write("".join(f"{n}\t{i}\n" for n, i in rows))
except: pass' > "$BUZZ_CHANNELS_TSV.tmp" 2>/dev/null && mv "$BUZZ_CHANNELS_TSV.tmp" "$BUZZ_CHANNELS_TSV" 2>/dev/null || true
}

# Thread-safe TSV accessors using flock
get_session() {
  flock "$SESSIONS" awk -F'\t' -v r="$1" '$1==r{print $2; exit}' "$SESSIONS"
}

set_session() {
  local tmp; tmp="$(mktemp)"
  (
    flock 200
    awk -F'\t' -v r="$1" '$1!=r' "$SESSIONS" > "$tmp" 2>/dev/null || true
    printf '%s\t%s\n' "$1" "$2" >> "$tmp"
    mv "$tmp" "$SESSIONS"
  ) 200>"$SESSIONS.lock"
}

get_worktree() {
  flock "$WORKTREES" awk -F'\t' -v r="$1" '$1==r{print $2; exit}' "$WORKTREES"
}

get_worktree_branch() {
  flock "$WORKTREES" awk -F'\t' -v r="$1" '$1==r{print $3; exit}' "$WORKTREES"
}

set_worktree() {
  local tmp; tmp="$(mktemp)"
  (
    flock 200
    awk -F'\t' -v r="$1" '$1!=r' "$WORKTREES" > "$tmp" 2>/dev/null || true
    printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$tmp"
    mv "$tmp" "$WORKTREES"
  ) 200>"$WORKTREES.lock"
}

# Cost tracking (thread-safe; workers run concurrently so flock every read/write).
get_cost() {
  flock "$COSTS" awk -F'\t' -v r="$1" '$1==r{print $2":"$3; exit}' "$COSTS"
}
add_cost() {  # $1=root $2=cost_usd $3=tokens
  local root="$1" new_cost="$2" new_tokens="$3"
  local prev; prev="$(get_cost "$root")"
  local prev_cost="0.0" prev_tokens="0"
  if [ -n "$prev" ]; then prev_cost="${prev%%:*}"; prev_tokens="${prev##*:}"; fi
  local total_cost total_tokens
  total_cost="$(python3 -c "print($prev_cost + $new_cost)" 2>/dev/null || echo "$new_cost")"
  total_tokens="$(( prev_tokens + new_tokens ))"
  local tmp; tmp="$(mktemp)"
  (
    flock 200
    awk -F'\t' -v r="$root" '$1!=r' "$COSTS" > "$tmp" 2>/dev/null || true
    printf '%s\t%s\t%s\n' "$root" "$total_cost" "$total_tokens" >> "$tmp"
    mv "$tmp" "$COSTS"
  ) 200>"$COSTS.lock"
  echo "$total_cost:$total_tokens"
}

# Last-turn tracking (thread-safe): created_at of the last message we answered in a
# thread. On resume, only messages newer than this are sent to the harness.
get_lastturn() {
  flock "$LASTTURN" awk -F'\t' -v r="$1" '$1==r{print $2; exit}' "$LASTTURN"
}
set_lastturn() {  # $1=root $2=ts
  local tmp; tmp="$(mktemp)"
  (
    flock 200
    awk -F'\t' -v r="$1" '$1!=r' "$LASTTURN" > "$tmp" 2>/dev/null || true
    printf '%s\t%s\n' "$1" "$2" >> "$tmp"
    mv "$tmp" "$LASTTURN"
  ) 200>"$LASTTURN.lock"
}

# Daily turn cap (AGENT_DAILY_TURN_CAP): turns per agent per local day. Every turn is
# logged to $STATE/turns.tsv (day, time, channel, root, message) so usage is visible
# with or without a cap. Unset = no cap.
daily_turn_ok() {  # $1=channel $2=root $3=msg id; logs the turn, or returns 1 at the cap
  local day; day="$(date +%F)"
  (
    flock 200
    n="$(grep -c "^$day	" "$STATE/turns.tsv" 2>/dev/null)"
    [ -n "${AGENT_DAILY_TURN_CAP:-}" ] && [ "${n:-0}" -ge "$AGENT_DAILY_TURN_CAP" ] && exit 1
    printf '%s\t%s\t%s\t%s\t%s\n' "$day" "$(date +%T)" "$1" "$2" "$3" >> "$STATE/turns.tsv"
  ) 200>"$STATE/turns.tsv.lock"
}

# Drop the harness session and delta-context watermark for a thread. The worktree
# stays intact; durable state should already be on disk there.
reset_thread_session() {  # $1=root
  local tmp_s tmp_l
  # Stop the thread's live RPC owner first: a stale owner must never survive a
  # session reset or /fresh teardown (STEERING.md routing rule 5).
  [ "${LIVE_STEERING:-0}" = "1" ] && rpc_stop_owners_for_root "$1"
  local tmp_s tmp_l
  tmp_s="$(mktemp)"; tmp_l="$(mktemp)"
  (
    flock 200
    awk -F'\t' -v r="$1" '$1!=r' "$SESSIONS" > "$tmp_s" 2>/dev/null || true
    mv "$tmp_s" "$SESSIONS"
  ) 200>"$SESSIONS.lock"
  (
    flock 200
    awk -F'\t' -v r="$1" '$1!=r' "$LASTTURN" > "$tmp_l" 2>/dev/null || true
    mv "$tmp_l" "$LASTTURN"
  ) 200>"$LASTTURN.lock"
}

# --- Primary-harness session limit -------------------------------------------------
#
# Claude Code does not error on a usage limit; it returns the limit notice as the turn
# RESULT, so it sails through as a normal reply and gets posted to the channel. Builder did
# exactly that twice on 2026-08-31:
#
#   You've hit your session limit · resets 3:10pm (Europe/London)
#   You've hit your 5-hour limit · resets 11:50am (Europe/London)
#
# The notice carries a reset time, so the switch back needs no polling and no timer - just
# compare the clock on the next turn.

# Print the epoch the limit resets at, or nothing if the reply is not a limit notice.
session_limit_until() {  # $1=reply text
  printf '%s' "$1" | python3 -c '
import sys, re, datetime
try: from zoneinfo import ZoneInfo
except ImportError: sys.exit(0)
t = sys.stdin.read()
# Claude Code has shipped several wordings for the same notice: "session limit",
# "5-hour limit", "weekly limit". Matching one literal silently stopped the fallback
# when the wording changed (2026-10-09 to 2026-11-10), and the notice got posted as
# the answer instead.
if not re.search(r"hit your (?:session|\d+-hour|weekly) limit", t, re.I): sys.exit(0)
# On the hour the minutes are dropped: "resets 4pm".
m = re.search(r"resets\s+(\d{1,2})(?::(\d{2}))?\s*([ap]m)\s*\(([^)]+)\)", t, re.I)
if not m: sys.exit(0)
h, mi, ampm, tz = int(m.group(1)), int(m.group(2) or 0), m.group(3).lower(), m.group(4)
if ampm == "pm" and h != 12: h += 12
if ampm == "am" and h == 12: h = 0
try: z = ZoneInfo(tz)
except Exception: sys.exit(0)
now = datetime.datetime.now(z)
r = now.replace(hour=h, minute=mi, second=0, microsecond=0)
# A reset time already past today means it is tomorrow.
if r <= now: r += datetime.timedelta(days=1)
print(int(r.timestamp()))
' 2>/dev/null
}

primary_is_limited() {
  local until; until="$(cat "$LIMITED" 2>/dev/null)"
  [ -n "$until" ] || return 1
  [ "$(date +%s)" -lt "$until" ] || { rm -f "$LIMITED"; return 1; }
}

# The fallback harness cannot resume the primary's session, so carry the conversation over
# by hand. Claude Code writes every turn to ~/.claude/projects/<path-slug>/<sid>.jsonl.
# Find it by session id alone: a thread that moved to another worktree slot keeps its
# session, but the transcript stays under the slug of the slot it started in;
# the last handful of exchanges is ~1k tokens, small enough to prepend directly. This is
# mechanical on purpose - you cannot ask the limited harness to summarise itself.
bridge_from_transcript() {  # $1=session_id
  [ -n "$1" ] || return 0
  python3 -c '
import sys, json, pathlib
sid = sys.argv[1]
f = next((pathlib.Path.home() / ".claude" / "projects").glob(f"*/{sid}.jsonl"), None)
if f is None: sys.exit(0)
rows = []
for line in f.open():
    try: d = json.loads(line)
    except Exception: continue
    if d.get("type") not in ("user", "assistant"): continue
    c = (d.get("message") or {}).get("content")
    if isinstance(c, list):
        c = " ".join(x.get("text", "") for x in c if isinstance(x, dict) and x.get("type") == "text")
    if isinstance(c, str) and c.strip():
        rows.append((d["type"], c.strip()))
if not rows: sys.exit(0)
print("Carried over from the previous session (the primary harness hit its usage limit):\n")
for role, text in rows[-20:]:
    print(f"{role}: {text[:1500]}\n")
' "$1" 2>/dev/null
}

# Harness-agnostic compaction. Only pi exposes a native compact call; claude, codex and
# cursor do not. But compaction is just "summarise, then start clean", and both halves
# already exist here: invoke_harness can run a summary turn in the live session, and the
# /fresh machinery already knows how to start the next turn clean. So the fallback is one
# implementation that works for every harness rather than four adapters that mostly cannot
# be written.
#
# Costs one model turn, unlike pi's RPC compaction. That is the price of generality.
# $1=root $2=sid $3=harness_model $4=work_dir $5=focus
generic_compact() {
  local root="$1" sid="$2" hmodel="$3" wdir="$4" focus="$5"
  local out summary pid wpid ask
  out="$(mktemp)"
  ask="Write a handoff summary of this session so a fresh session can continue the work without re-reading the thread.

Cover: what was decided and why, the current state of the work, exact file paths touched, any command that fails and how it fails, and every open loop.
${focus:+Preserve above all else: $focus}

Output only the summary. No preamble, no sign-off, and do not post anything to Buzz."

  invoke_harness "$AGENT_HARNESS" "$out" "$ask" "$hmodel" "$sid" "$wdir" "$SYSTEM_PROMPT" &
  pid=$!
  ( sleep "$MODEL_TIMEOUT"; kill -TERM "$pid" 2>/dev/null; sleep 3; kill -KILL "$pid" 2>/dev/null ) &
  wpid=$!
  wait "$pid" 2>/dev/null
  kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null

  summary="$(extract_harness_field "$AGENT_HARNESS" "$out" result)"
  rm -f "$out"
  if [ -z "$summary" ] || [ "$summary" = "null" ]; then
    printf 'error\t0\t0\tthe summary turn produced no output; session left unchanged\n'
    return 1
  fi

  printf '%s\n' "$summary" > "$CARRY/$root.md"
  reset_thread_session "$root"
  mark_fresh_next "$root"
  printf 'ok-seeded\t0\t%s\tsummarised into a carry-over seed\n' "$(( $(printf '%s' "$summary" | wc -c | tr -d ' ') / 4 ))"
}

# Try the harness's own compaction, fall back to the generic path when it has none.
# $1=harness $2=root $3=sid $4=harness_model $5=work_dir $6=focus
compact_session_any() {
  local result
  result="$(compact_harness_session "$1" "$3" "$4" "$5" "$6")"
  case "$(printf '%s' "$result" | cut -f4-)" in
    *"not supported"*) generic_compact "$2" "$3" "$4" "$5" "$6" ;;
    *) printf '%s\n' "$result" ;;
  esac
}

mark_fresh_next() {  # $1=root
  local tmp; tmp="$(mktemp)"
  (
    flock 200
    grep -v "^$1$" "$FRESHNEXT" > "$tmp" 2>/dev/null || true
    printf '%s\n' "$1" >> "$tmp"
    mv "$tmp" "$FRESHNEXT"
  ) 200>"$FRESHNEXT.lock"
}

consume_fresh_next() {  # $1=root; returns 0 and clears when marked
  local tmp found_file found
  tmp="$(mktemp)"; found_file="$(mktemp)"
  (
    flock 200
    if grep -qxF "$1" "$FRESHNEXT" 2>/dev/null; then
      grep -v "^$1$" "$FRESHNEXT" > "$tmp" 2>/dev/null || true
      mv "$tmp" "$FRESHNEXT"
      echo 0 > "$found_file"
    else
      echo 1 > "$found_file"
    fi
  ) 200>"$FRESHNEXT.lock"
  found="$(cat "$found_file" 2>/dev/null || echo 1)"
  rm -f "$found_file" "$tmp"
  [ "$found" = 0 ]
}

# A worktree path that no live thread claims, or empty if there is none.
#
# Slots are recycled rather than deleted because a worktree's path is what makes
# a build incremental: Xcode keys DerivedData on absolute source paths, and npm
# and CocoaPods install into the tree itself. A fresh path throws all of that
# away, which on a large iOS repo is a 40 minute cold build and several GB, every
# thread. Reusing the path keeps node_modules, Pods and DerivedData warm.
#
archive_slot() {
  local root="$1" wt="$2" branch="$3" sha
  [ -n "$branch" ] || return 0
  sha="$(git -C "$wt" rev-parse "$branch" 2>/dev/null || echo "")"
  [ -n "$sha" ] || return 0
  ( flock 200; printf '%s\t%s\t%s\t%s\n' "$root" "$branch" "$sha" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$ARCHIVE" ) 200>"$ARCHIVE.lock"
}

# The branch a returning thread should be put back on, or empty to start from
# origin/main. Prefers the archive; falls back to the name the watcher would have
# assigned, which covers threads whose slot was reclaimed without ever being
# released through cleanup_worktree.
resurrect_branch() {
  local root="$1" short_id="${1:0:8}" branch
  branch="$(flock "$ARCHIVE" awk -F'\t' -v r="$root" '$1==r{b=$2} END{print b}' "$ARCHIVE")"
  [ -z "$branch" ] && branch="agent/$AGENT_NAME-$short_id"
  git -C "$AGENT_REPO" rev-parse --verify --quiet "$branch" >/dev/null 2>&1 || return 1
  # Refuse if some other worktree still has it checked out.
  git -C "$AGENT_REPO" worktree list --porcelain 2>/dev/null | grep -qx "branch refs/heads/$branch" && return 1
  echo "$branch"
}

# Reclaim happens in two tiers, because refusing outright to touch a slot holding
# unpushed work would leak slots forever: most threads never open a PR, so their
# slot is never released by cleanup_worktree and would sit poisoned for good.
#
#   fresh  - clean, everything pushed. Reclaim and drop the old branch.
#   stale  - untouched for SLOT_STALE_DAYS. Reclaim, but first commit anything
#            uncommitted and keep the branch, so the work survives in the repo as
#            a ref even though the path is reused. Nothing is ever deleted, it
#            just stops occupying a slot.
#
# A slot the current thread list still claims is never touched at either tier.
SLOT_STALE_DAYS="${SLOT_STALE_DAYS:-3}"
# Keep at most this many slot worktrees per agent. Clean, stale slots beyond
# the cap are removed (their branch is kept); caches alone still added up to
# tens of GB across 100+ slots. See prune_excess_slots.
SLOT_MAX_SLOTS="${SLOT_MAX_SLOTS:-12}"
# How often the periodic prune (boot prune + orphan sweep) re-runs in the main loop.
PRUNE_INTERVAL="${PRUNE_INTERVAL:-600}"

slot_is_stale() {
  # No file modified inside the window. -mtime, not -newermt: find here may be
  # bfs, which rejects relative timestamps and would exit non-zero, and an
  # erroring find prints nothing, which reads as "stale" - the unsafe direction.
  local slot="$1" recent
  recent="$(find "$slot" -type f -mtime "-${SLOT_STALE_DAYS}" -not -path '*/.git/*' -print 2>/dev/null | head -1)"
  [ -z "$recent" ]
}

# Atomically claim $slot for $root: under one flock, verify no row claims the
# path and write a placeholder row. The TOCTOU bug this fixes: claim_free_slot
# used to lock only the grep, while set_worktree wrote the row much later (after
# fetch/reset), so two watchers in the same poll cycle both passed the free-check
# and got the same slot, then clobbered each other's harness edits in one tree.
reserve_slot() {
  local slot="$1" root="$2" tmp; tmp="$(mktemp)"
  (
    flock 200
    grep -qF "	$slot	" "$WORKTREES" && exit 1
    awk -F'\t' -v r="$root" '$1!=r' "$WORKTREES" > "$tmp" 2>/dev/null || true
    printf '%s	%s	reserving	\n' "$root" "$slot" >> "$tmp"
    mv "$tmp" "$WORKTREES"
  ) 200>"$WORKTREES.lock"
}

# Atomically pick and reserve a fresh slot path: the [ -e ] scan plus the
# worktrees.tsv row happen under one flock, so two concurrent watchers cannot
# both pick the same unused slot-n and race their git worktree add.
claim_new_slot() {  # base_dir root -> path
  local base_dir="$1" root="$2" n=0 p tmp
  (
    flock 200
    while [ -e "$base_dir/$AGENT_NAME-slot-$n" ] ||
          grep -qF "	$base_dir/$AGENT_NAME-slot-$n	" "$WORKTREES"; do n=$((n + 1)); done
    p="$base_dir/$AGENT_NAME-slot-$n"
    tmp="$(mktemp)"
    awk -F'\t' -v r="$root" '$1!=r' "$WORKTREES" > "$tmp" 2>/dev/null || true
    printf '%s	%s	reserving	\n' "$root" "$p" >> "$tmp"
    mv "$tmp" "$WORKTREES"
    echo "$p"
  ) 200>"$WORKTREES.lock"
}

del_worktree() {  # drop a root's row (releases a reservation the caller abandons)
  local tmp; tmp="$(mktemp)"
  (
    flock 200
    awk -F'\t' -v r="$1" '$1!=r' "$WORKTREES" > "$tmp" 2>/dev/null || true
    mv "$tmp" "$WORKTREES"
  ) 200>"$WORKTREES.lock"
}

# The row-holder thread of a tracked slot, or empty if no row names $1=slot.
tracked_slot_root() {
  flock "$WORKTREES" awk -F'\t' -v s="$1" '$2==s{print $1; exit}' "$WORKTREES"
}

# True if the thread owning $1=slot still has a live worker (its root-*.pid exists
# and the pid is running). A row whose thread is gone is reclaimable by the
# stale tier; without this check a slot whose thread never opened a PR is held
# forever, because cleanup_worktree only releases rows on MERGED/CLOSED.
tracked_slot_thread_alive() {  # $1=slot
  local row_root pidfile
  row_root="$(tracked_slot_root "$1")"
  [ -n "$row_root" ] || return 1
  pidfile="$WORKERS/root-$row_root.pid"
  [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile" 2>/dev/null)" 2>/dev/null
}

claim_free_slot() {
  local base_dir="$1" root="$2" slot stale_candidate="" tracked_stale_candidate=""
  for slot in "$base_dir/$AGENT_NAME-slot-"*; do
    [ -d "$slot" ] || continue
    if grep -qF "	$slot	" "$WORKTREES"; then
      # Tracked slot: skipped by the fresh tier, but the stale tier may take it
      # once its thread is gone and the tree has gone quiet. Untracked stale
      # candidates are preferred so a tracked slot is only touched when no
      # rowless slot qualifies.
      if [ -z "$tracked_stale_candidate" ] && slot_is_stale "$slot" && ! tracked_slot_thread_alive "$slot"; then
        tracked_stale_candidate="$slot"
      fi
      continue  # fast path; reserve_slot is the real gate
    fi

    if [ -z "$(git -C "$slot" status --porcelain 2>/dev/null)" ] &&
       [ -z "$(git -C "$slot" log --oneline HEAD --not --remotes 2>/dev/null)" ]; then
      reserve_slot "$slot" "$root" && { echo "$slot"; return 0; }
      continue  # lost the reserve race to a concurrent watcher
    fi

    # Holds work. Usable only once it has gone quiet, and preferred least.
    [ -z "$stale_candidate" ] && slot_is_stale "$slot" && stale_candidate="$slot"
  done

  [ -n "$stale_candidate" ] || stale_candidate="$tracked_stale_candidate"
  [ -n "$stale_candidate" ] || return 1

  # Reclaiming a tracked slot means retiring its row first; under one flock so a
  # row we just decided was dead cannot sneak a fresh reservation in between.
  if [ -n "$(tracked_slot_root "$stale_candidate")" ]; then
    local tmp row_root
    row_root="$(tracked_slot_root "$stale_candidate")"
    tmp="$(mktemp)"
    (
      flock 200
      grep -qF "	$stale_candidate	" "$WORKTREES" || exit 1
      awk -F'\t' -v r="$row_root" '$1!=r' "$WORKTREES" > "$tmp" 2>/dev/null || true
      printf '%s	%s	reserving	\n' "$root" "$stale_candidate" >> "$tmp"
      mv "$tmp" "$WORKTREES"
    ) 200>"$WORKTREES.lock" || return 1
    # The flock block already wrote our reservation row; reserve_slot would
    # bounce off it, so the slot is ours.
    echo "[$AGENT_NAME] reclaiming stale slot $stale_candidate (work kept on $(git -C "$stale_candidate" branch --show-current 2>/dev/null))" >&2
    echo "$stale_candidate"
    return 0
  fi
  reserve_slot "$stale_candidate" "$root" || return 1

  # Park uncommitted work on the branch so reusing the path cannot lose it.
  if [ -n "$(git -C "$stale_candidate" status --porcelain 2>/dev/null)" ]; then
    git -C "$stale_candidate" add -A >/dev/null 2>&1 || true
    git -C "$stale_candidate" commit -qm \
      "WIP: parked by watcher before reclaiming slot after ${SLOT_STALE_DAYS}d idle" >/dev/null 2>&1 || true
  fi
  echo "[$AGENT_NAME] reclaiming stale slot $stale_candidate (work kept on $(git -C "$stale_candidate" branch --show-current 2>/dev/null))" >&2
  echo "$stale_candidate"
}

# Build output that outlives the main it was built against goes bad: an incremental
# build over three weeks of main failed on ambiguous types from a module that had
# moved, and each hit cost a 45 minute clean rebuild. So when a
# slot is recycled onto a main more than SLOT_BUILD_STALE_DAYS past the one it last
# started from, drop its build dir. SLOT_BUILD_DIR names that dir, with {slot} for
# the slot's basename (e.g. $HOME/dd/{slot}/Build); unset, this does nothing.
# Only the products go: package checkouts and caches beside them stay warm.
SLOT_BUILD_STALE_DAYS="${SLOT_BUILD_STALE_DAYS:-3}"

# A slot's .artifacts/ belongs to the thread that just left it, but a demo there may
# not be attached or shared yet. Move it to ~/.buzz/artifacts/<label>/ instead of
# deleting it, and prune anything there older than 7 days. Fails (and keeps the
# original) if the copy fails, so a recycle never loses the only copy.
stash_artifacts() {  # $1 = worktree, $2 = label (branch or slot name)
  local src="$1/.artifacts" root="$HOME/.buzz/artifacts" dest
  dest="$root/$(printf '%s' "$2" | tr '/ ' '--')"
  if [ -n "$(ls -A "$src" 2>/dev/null)" ]; then
    mkdir -p "$dest" && cp -Rp "$src/." "$dest/" && touch "$dest" || return 1
  fi
  rm -rf "$src"
  find "$root" -mindepth 1 -maxdepth 1 -mtime +7 -exec rm -rf {} + 2>/dev/null
  return 0
}

# The other half of stash_artifacts: a thread resurrected onto its branch gets
# back the .artifacts/ its slot's recycle moved out (build scripts, fixtures).
restore_artifacts() {  # $1 = worktree, $2 = branch
  local src; src="$HOME/.buzz/artifacts/$(printf '%s' "$2" | tr '/ ' '--')"
  [ -d "$src" ] || return 0
  mkdir -p "$1/.artifacts" && cp -Rpn "$src/." "$1/.artifacts/"
}

drop_stale_build() {  # $1 = slot path, before its reset; $2 = the sha it moves to
  local slot="$1" to="$2" dir gitdir from from_t to_t
  [ -n "${SLOT_BUILD_DIR:-}" ] || return 0
  dir="${SLOT_BUILD_DIR//\{slot\}/$(basename "$slot")}"
  [ -d "$dir" ] || return 0
  gitdir="$(git -C "$slot" rev-parse --absolute-git-dir 2>/dev/null)" || return 0
  # The base recorded at the last recycle or warm; without one, what HEAD forked from.
  from="$(cat "$gitdir/agent-base-sha" 2>/dev/null)"
  [ -n "$from" ] || from="$(git -C "$slot" merge-base HEAD "$to" 2>/dev/null)"
  from_t="$(git -C "$slot" log -1 --format=%ct "$from" 2>/dev/null)"
  to_t="$(git -C "$slot" log -1 --format=%ct "$to" 2>/dev/null)"
  [ -n "$from_t" ] && [ -n "$to_t" ] || return 0
  [ $((to_t - from_t)) -gt $((SLOT_BUILD_STALE_DAYS * 86400)) ] || return 0
  rm -rf "$dir" && echo "[$AGENT_NAME] dropped $dir: built against main $(( (to_t - from_t) / 86400 ))d behind" >&2
}

# fetch / worktree add serialised per repo: parallel thread starts racing on
# .git locks (index.lock, ref locks, packed-refs) is the suspected cause of the
# "worktree creation failed" bursts. git's stderr flows to the caller.
repo_git_locked() {  # git args... (run in $AGENT_REPO under the repo lock)
  local lock; lock="$(git -C "$AGENT_REPO" rev-parse --absolute-git-dir 2>/dev/null)/buzz-watcher.lock"
  ( cd "$AGENT_REPO" && flock 200 && git "$@" ) 200>"$lock"
}

add_worktree() {  # path branch; one locked fetch + add. -b fails if the branch
  # already exists (a thread whose worktree was deleted out from under it), so
  # attach the existing branch instead.
  repo_git_locked fetch origin >/dev/null || return 1
  repo_git_locked worktree prune  # a missing-but-registered path blocks add
  repo_git_locked worktree add "$1" -b "$2" origin/main >/dev/null 2>&1 ||
    repo_git_locked worktree add "$1" "$2" >/dev/null
}

# Prints the worktree path on success. On failure prints NOTHING and returns 1:
# a branch-pr agent must never fall back to $AGENT_REPO, which is the owner's own
# checkout (on main, with their uncommitted changes).
create_worktree() {
  local root="$1" repo_name base_dir wt_path branch short_id existing old_branch n prior=""
  repo_name="$(basename "$AGENT_REPO")"
  base_dir="$(dirname "$AGENT_REPO")/${repo_name}-worktrees"
  mkdir -p "$base_dir"
  short_id="${root:0:8}"
  branch="agent/$AGENT_NAME-$short_id"

  # This thread already has one (including pre-slot worktrees named by root id).
  existing="$(get_worktree "$root")"
  [ -n "$existing" ] && [ -d "$existing" ] && { echo "$existing"; return 0; }
  [ -d "$base_dir/$short_id" ] && { echo "$base_dir/$short_id"; return 0; }

  if wt_path="$(claim_free_slot "$base_dir" "$root")"; then
    old_branch="$(git -C "$wt_path" branch --show-current 2>/dev/null || echo "")"
    # -fd without -x: drops stray tracked-adjacent files but keeps ignored build
    # output, which is the entire point of recycling the slot. .artifacts/ is the
    # one ignored dir that belongs to the old thread, not the build, so it is stashed.
    repo_git_locked fetch origin >/dev/null 2>&1 || true
    # A thread that lost its slot gets put back on its own branch, not origin/main.
    if prior="$(resurrect_branch "$root")"; then
      branch="$prior"
      echo "[$AGENT_NAME] resurrecting $root onto $branch" >&2
    fi
    drop_stale_build "$wt_path" "$(git -C "$AGENT_REPO" rev-parse origin/main 2>/dev/null)"
    if ! ( git -C "$wt_path" checkout -B "$branch" "${prior:-origin/main}" >/dev/null 2>&1 && \
           git -C "$wt_path" reset --hard "${prior:-origin/main}" >/dev/null 2>&1 && \
           git -C "$wt_path" clean -fd >/dev/null 2>&1 && stash_artifacts "$wt_path" "${old_branch:-$(basename "$wt_path")}" ); then
      echo "[$AGENT_NAME] slot reset failed for $wt_path, cutting a new one" >&2
      del_worktree "$root"  # release the reservation; the slot did not get reset
      wt_path=""
    else
      # Only drop the old branch if it holds nothing a remote does not already
      # have. A reclaimed stale slot keeps its branch so the work stays findable.
      if [ -n "$old_branch" ] && [ "$old_branch" != "$branch" ] &&
         [ -z "$(git -C "$wt_path" log --oneline "$old_branch" --not --remotes 2>/dev/null)" ]; then
        ( cd "$AGENT_REPO" && git branch -D "$old_branch" >/dev/null 2>&1 ) || true
      fi
      git -C "$AGENT_REPO" rev-parse origin/main > "$(git -C "$wt_path" rev-parse --absolute-git-dir)/agent-base-sha" 2>/dev/null || true
      echo "[$AGENT_NAME] recycled slot: $wt_path (branch $branch)" >&2
    fi
  else
    wt_path=""
  fi

  # No free slot, or the reset failed. Cut a new slot rather than block: running
  # out of slots must never stop a new thread from starting work.
  if [ -z "$wt_path" ]; then
    wt_path="$(claim_new_slot "$base_dir" "$root")"
    local git_err; git_err="$(add_worktree "$wt_path" "$branch" 2>&1 >/dev/null)" || {
      # Retry once. The path was ours and empty, so clear any half-made add.
      echo "[$AGENT_NAME] worktree add failed for $root, retrying: $git_err" >&2
      rm -rf "$wt_path"; sleep 2
      git_err="$(add_worktree "$wt_path" "$branch" 2>&1 >/dev/null)"
    } || {
      del_worktree "$root"  # release the reservation the add did not consume
      echo "[$AGENT_NAME] worktree creation failed for $root: $git_err" >&2
      return 1
    }
    echo "[$AGENT_NAME] created worktree: $wt_path (branch $branch)" >&2  # log to stderr; stdout is the captured path
  fi

  # Initialize submodules (if the repo has any) so hooks and scripts are present;
  # git worktree add does not auto-init submodules.
  git -C "$wt_path" submodule update --init --recursive >/dev/null 2>&1 || true

  [ -n "$prior" ] && { restore_artifacts "$wt_path" "$branch" || echo "[$AGENT_NAME] artifact restore failed for $branch" >&2; }
  set_worktree "$root" "$wt_path" "$branch"
  echo "$wt_path"
}

# Cleanup worktree if its PR merged/closed. Robust to agents that rename their
# branch: checks PR state on BOTH the watcher-assigned branch AND the branch the
# worktree is actually on (HEAD). If either is merged/closed, tear down the worktree
# and delete both branches. Without this, an agent that PRs from a custom-named
# branch leaves the worktree forever (the assigned-branch PR check finds nothing).
# $1=root_id
cleanup_worktree() {
  local root="$1" wt_path branch actual pr_state pr_state_actual
  [ "${LIVE_STEERING:-0}" = "1" ] && rpc_stop_owners_for_root "$root"
  wt_path="$(get_worktree "$root")"
  branch="$(get_worktree_branch "$root")"
  [ -z "$wt_path" ] && return 0
  [ ! -d "$wt_path" ] && return 0

  pr_state="$(cd "$wt_path" && gh pr view "$branch" --json state -q .state 2>/dev/null || echo "")"
  # The agent may have abandoned the assigned branch and PR'd from a custom-named
  # one (one agent of ours accumulated 45 stale worktrees). Check the branch the worktree
  # is actually on now.
  actual="$(git -C "$wt_path" branch --show-current 2>/dev/null || echo "")"
  pr_state_actual=""
  if [ -n "$actual" ] && [ "$actual" != "$branch" ]; then
    pr_state_actual="$(cd "$wt_path" && gh pr view "$actual" --json state -q .state 2>/dev/null || echo "")"
  fi

  if [ "$pr_state" = "MERGED" ] || [ "$pr_state" = "CLOSED" ] || [ "$pr_state_actual" = "MERGED" ] || [ "$pr_state_actual" = "CLOSED" ]; then
    echo "[$AGENT_NAME] cleaning up worktree $wt_path (assigned=$branch:${pr_state:-none}${actual:+ actual=$actual:${pr_state_actual:-none}})"
    # Slots are released, not deleted: dropping the tsv row makes the path
    # claimable by the next thread with its build output still warm. Only the
    # older root-id-named worktrees are actually removed.
    case "$(basename "$wt_path")" in
      *-slot-*)
        archive_slot "$root" "$wt_path" "${actual:-$branch}"
        # Back to origin/main, not HEAD: the PR is merged or closed either way, and
        # leaving the branch's commits in place would make the slot look like it
        # holds unpushed work once the remote branch is pruned, so it would never
        # be reclaimed.
        git -C "$wt_path" reset --hard origin/main >/dev/null 2>&1 || true
        git -C "$wt_path" clean -fd >/dev/null 2>&1 || true
        stash_artifacts "$wt_path" "${actual:-$branch}" || true
        ;;
      *)
        stash_artifacts "$wt_path" "${actual:-$branch}" || true
        ( cd "$AGENT_REPO" && git worktree remove "$wt_path" --force >/dev/null 2>&1 )
        ;;
    esac
    ( cd "$AGENT_REPO" && git branch -D "$branch" >/dev/null 2>&1 )
    [ -n "$actual" ] && [ "$actual" != "$branch" ] && ( cd "$AGENT_REPO" && git branch -D "$actual" >/dev/null 2>&1 )
    local tmp; tmp="$(mktemp)"
    (
      flock 200
      awk -F'\t' -v r="$root" '$1!=r' "$WORKTREES" > "$tmp" 2>/dev/null || true
      mv "$tmp" "$WORKTREES"
    ) 200>"$WORKTREES.lock"
  fi
}

# Boot prune: sweep every tracked worktree and tear down any whose PR (assigned or
# actual branch) has merged/closed since last boot. cleanup_worktree only runs when a
# thread resolves, so without this sweep an agent that renames branches accumulates
# stale worktrees indefinitely. Runs once on startup; cheap (one gh pr view per
# tracked worktree, and only while there is a backlog).
prune_worktrees() {
  local root n=0
  while IFS=$'\t' read -r root _ _; do
    [ -n "$root" ] || continue
    cleanup_worktree "$root" && n=$((n + 1))
  done < "$WORKTREES"
  sweep_orphan_slot_dirs
  # Bound recycled-slot build caches: slots idle for SLOT_STALE_DAYS lose their
  # .build/.derivedData/DerivedData/.swiftpm output (source and branches stay).
  local gc
  gc="$(cd "$(dirname "$0")" && pwd)/slot-cache-gc.sh"
  if [ -x "$gc" ]; then
    "$gc" --age-days "$SLOT_STALE_DAYS" "$STATE" 2>&1 | tail -1 | sed "s/^/[$AGENT_NAME] /" >&2
  fi
  prune_excess_slots
  echo "[$AGENT_NAME] prune swept $n tracked worktrees"
}

# Remove clean, stale slot worktrees beyond SLOT_MAX_SLOTS, oldest first.
# "Clean" means no uncommitted files and no commits missing from a remote, so
# nothing is lost: git worktree remove drops the tree, the branch stays in the
# repo, and the WORKTREES row is cleared so the path no longer looks claimed.
# A slot with any file modified within SLOT_STALE_DAYS or any unpushed/dirty
# work is never touched.
prune_excess_slots() {
  local repo_name base_dir keep="$SLOT_MAX_SLOTS" slot removed=0 total
  repo_name="$(basename "$AGENT_REPO")"
  base_dir="$(dirname "$AGENT_REPO")/${repo_name}-worktrees"
  [ -d "$base_dir" ] || return 0
  total="$(find "$base_dir" -mindepth 1 -maxdepth 1 -type d -name '*-slot-*' 2>/dev/null | wc -l | tr -d ' ')"
  [ "$total" -gt "$keep" ] || return 0
  local candidates=()
  while IFS= read -r slot; do
    [ -d "$slot" ] || continue
    slot_is_stale "$slot" || continue
    [ -z "$(git -C "$slot" status --porcelain 2>/dev/null)" ] || continue
    [ -z "$(git -C "$slot" log --oneline HEAD --not --remotes 2>/dev/null)" ] || continue
    candidates+=("$slot")
  done < <(ls -dt "$base_dir"/*-slot-* 2>/dev/null)
  local n="${#candidates[@]}" i
  # ls -dt is newest first; candidates are newest first too, so keep the first
  # `keep` overall and only remove clean stale ones past the total cap.
  local removable=$(( total - keep ))
  [ "$removable" -gt 0 ] || return 0
  for ((i=n-1; i>=0 && removable>0; i--)); do
    slot="${candidates[$i]}"
    [ -d "$slot" ] || continue
    local tmp; tmp="$(mktemp)"
    (
      flock 200
      awk -F'\t' -v p="$slot" '$2!=p' "$WORKTREES" > "$tmp" 2>/dev/null || true
      mv "$tmp" "$WORKTREES"
    ) 200>"$WORKTREES.lock"
    ( cd "$AGENT_REPO" && git worktree remove --force "$slot" >/dev/null 2>&1 ) || rm -rf "$slot"
    removed=$((removed + 1)); removable=$((removable - 1))
  done
  echo "[$AGENT_NAME] pruned $removed excess stale slots (cap $keep)" >&2
}

# Sweep slot directories that no worktrees.tsv row claims (orphaned by a crashed
# watcher, manual deletion of the state file, or a worktree add that never wrote
# its row). These were the bulk of the cafe-app 320 GB pileup: invisible to
# prune_worktrees, which iterates only rows, and skipped by claim_free_slot only
# one path at a time. Same safety rules as the stale tier: a clean tree with
# nothing unpushed is reset to origin/main so the slot is claimable; anything
# else is left untouched - nothing is ever deleted, it just stops holding space
# hostage.
sweep_orphan_slot_dirs() {
  local repo_name base_dir slot n=0
  repo_name="$(basename "$AGENT_REPO")"
  base_dir="$(dirname "$AGENT_REPO")/${repo_name}-worktrees"
  [ -d "$base_dir" ] || return 0
  for slot in "$base_dir/$AGENT_NAME-slot-"*; do
    [ -d "$slot" ] || continue
    grep -qF "	$slot	" "$WORKTREES" && continue
    if [ -z "$(git -C "$slot" status --porcelain 2>/dev/null)" ] &&
       [ -z "$(git -C "$slot" log --oneline HEAD --not --remotes 2>/dev/null)" ]; then
      git -C "$slot" reset --hard origin/main >/dev/null 2>&1 || \
        git -C "$slot" reset --hard >/dev/null 2>&1 || true
      git -C "$slot" clean -fd >/dev/null 2>&1 || true
      echo "[$AGENT_NAME] swept orphan slot dir $slot (no worktrees.tsv row)"
      n=$((n + 1))
    else
      echo "[$AGENT_NAME] orphan slot $slot holds work, skipping sweep"
    fi
  done
  [ "$n" -eq 0 ] || echo "[$AGENT_NAME] orphan sweep reset $n slot dir(s)"
}

# Detect if reply signals thread completion
is_thread_resolved() {
  local reply="$1"
  # Resolved patterns: PR link, explicit completion, pushed/merged/done
  echo "$reply" | grep -qiE '(github\.com/[^/]+/[^/]+/pull/[0-9]+|^Done\.|Pushed to|PR #[0-9]+|Merged|✅.*complete)'
}

# A reply that hands the work to a human for review has finished the turn, whatever
# its last line says: "ready for your review ... I'll check that run then" ended in
# "then" and drew a stall alert on a turn that was over.
is_review_handoff() {  # $1 = reply text
  printf '%s' "$1" | grep -qiE "${STALL_HANDOFF_RE:-ready for (your )?review|for your review|over to you}"
}

stall_is_open_ended() {  # $1 = reply text
  local reply="$1" last
  last="$(printf '%s' "$reply" | grep -v '^[[:space:]]*$' | tail -1)"
  [ -n "$last" ] || return 1
  printf '%s' "$last" | grep -qiE "(${STALL_ENDWORDS})[.!,:]?[[:space:]]*$"
}

# Replies that explicitly say there was nothing to do are finished turns, not
# blocked ones. Jev otherwise reads "No output" / "Not addressed to me" as blocked
# and posts a spurious human-input stall alert.
is_noop_reply() {  # $1 = reply text
  printf '%s' "$1" | head -c 400 | grep -qiE '^[[:space:]]*(no output|not addressed to|nothing actionable|no action( needed)?|already (handled|merged|reviewed|done|fixed)|no further action|not my task|this (is|was) a (recap|status update|stale))'
}

# Print the job files of background agent-jobs (agent-job.sh) still running for this
# thread: job file present, no rc yet, pid alive. A dead-pid job is not live - --check
# will report it as killed, and the thread should get a resume, not silence.
live_jobs() {  # $1=root
  local jf pid
  for jf in "$JOBS"/*.job; do
    [ -f "$jf" ] || continue
    grep -qF "thread=$1" "$jf" 2>/dev/null || continue
    [ -f "${jf%.job}.rc" ] && continue
    pid="$(sed -n 's/^pid=//p' "$jf" | tail -1)"
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && printf '%s\n' "$jf"
  done
}
job_live_for_thread() { [ -n "$(live_jobs "$1")" ]; }  # $1=root

# True when a live job on this thread is queued behind a lock, or any of its output has
# grown since the last call. A job's script often redirects the build to a file of its
# own and leaves the job log empty, so this also reads whatever files the job's process
# group holds open as stdout/stderr (the job leads its own group, so pgid = pid).
# ponytail: output piped into something like `tail` is invisible here; such a job still
# alerts after MAX_STALL_DEFERS quiet checks.
job_progressing() {  # $1=root
  local jf f sizes="" queued=1 old state="$WORKERS/root-$1.joblogs"
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    sizes="$sizes$f $(wc -c < "$f");"
    tail -1 "$f" | grep -qE "${JOB_QUEUED_RE:-waiting for a seat|waiting on .* lock}" && queued=0
  done < <(live_jobs "$1" | while IFS= read -r jf; do
      sed -n 's/^log=//p' "$jf"
      lsof -w -a -g "$(sed -n 's/^pid=//p' "$jf" | tail -1)" -d 1,2 -Fn 2>/dev/null | sed -n 's/^n\//\//p'
    done | sort -u)
  old="$(cat "$state" 2>/dev/null)"
  printf '%s' "$sizes" > "$state"
  [ "$sizes" != "$old" ] || return "$queued"
}

stall_delete() {  # $1 = root_id
  (
    flock 200
    grep -v "^$1$(printf '\t')" "$STALL" > "$STALL.tmp" 2>/dev/null || true
    mv "$STALL.tmp" "$STALL"
  ) 200>"$STALL.lock"
}

# Called by the worker after a successful post. Keeps the thread on the stall watch
# if the reply is open-ended (declared wait or heuristic), records the deadline, and
# drops the watch for resolved or normally finished threads.
stall_watch_record() {  # $1=root $2=channel $3=reply $4=declared_wait_secs
  local root="$1" cid="$2" reply="$3" wsecs="${4:-0}" now deadline attempts b64 keep=0 v=""
  now="$(date +%s)"
  if [ "$wsecs" -gt 0 ]; then
    keep=1  # declared wait: the agent promised to report back, always watch
  elif is_noop_reply "$reply"; then
    keep=0  # a no-op reply is a finished turn, never a stall
  else
    # Jev is the decider (done -> drop, wip/blocked -> watch). Empty output
    # (flag off, no key, API error, low confidence) -> regex fallback.
    if [ "${AGENT_JEV_STALL:-0}" = "1" ] && [ -f "$JEV_STALL_SCRIPT" ]; then
      v="$(python3 "$JEV_STALL_SCRIPT" "$reply" 2>/dev/null)"
    fi
    if [ -n "$v" ]; then
      case "$(printf '%s' "$v" | sed -n 's/.*"state":[[:space:]]*"\([a-z]*\)".*/\1/p')" in
        wip|blocked) keep=1 ;;
      esac
    elif ! is_thread_resolved "$reply" && ! is_review_handoff "$reply" && stall_is_open_ended "$reply"; then
      keep=1
    fi
  fi
  if [ "$keep" = 0 ]; then
    stall_delete "$root"
    return
  fi
  [ "$wsecs" -gt 0 ] || wsecs="$STALL_DEFAULT_WAIT"
  deadline=$((now + wsecs + STALL_MARGIN))
  attempts="$(awk -F'\t' -v r="$root" '$1==r{print $4}' "$STALL")"
  attempts="${attempts:-0}"
  b64="$(printf '%s' "$reply" | base64 | tr -d '\n')"
  (
    flock 200
    grep -v "^$root$(printf '\t')" "$STALL" > "$STALL.tmp" 2>/dev/null || true
    printf '%s\t%s\t%s\t%s\t%s\n' "$root" "$cid" "$deadline" "$attempts" "$b64" >> "$STALL.tmp"
    mv "$STALL.tmp" "$STALL"
  ) 200>"$STALL.lock"
  echo "[$AGENT_NAME worker-$$] stall watch armed for $root until $(date -r "$deadline" +%H:%M) (attempts=$attempts)"
}

# Main-loop pass: resume threads whose deadline lapsed; escalate to the owner after
# MAX_STALL_RESUMES failed resumes. The resume reuses the worker machinery, so the
# same harness session picks the thread back up (proven by the 2026-10-15 hand-written
# resumes for cafe-app and ledger).
stall_check() {
  local now root cid deadline attempts b64 reply excerpt mid label
  now="$(date +%s)"
  while IFS=$'\t' read -r root cid deadline attempts b64; do
    [ -n "$root" ] || continue
    [ "$deadline" -gt "$now" ] && continue
    # A live worker on this thread (a real mention, or a resume in flight) owns it.
    if [ -f "$WORKERS/root-$root.pid" ] && kill -0 "$(cat "$WORKERS/root-$root.pid" 2>/dev/null)" 2>/dev/null; then continue; fi
    # Cap auto-resume while a background agent-job is live on this thread: resuming
    # re-spawns the harness mid-job, and the resumed turn relaunches the build the
    # job is already running (the 2026-10 cafe-app thrash, runs 12-26). The job's
    # own outcome post re-summons the agent, so just push the deadline out.
    if job_live_for_thread "$root"; then
      # Cap consecutive deferrals: a wedged-but-alive job would otherwise push the
      # deadline forever and the MAX_STALL_RESUMES escalation would never fire.
      dfile="$WORKERS/root-$root.defers"
      defers=$(($(cat "$dfile" 2>/dev/null || echo 0) + 1))
      job_progressing "$root" && defers=0  # queued or still writing: not wedged
      echo "$defers" > "$dfile"
      if [ "$defers" -ge "${MAX_STALL_DEFERS:-4}" ]; then
        echo "[$AGENT_NAME] stall escalate $root: job live across $defers deferrals"
        # Starts with "@name job" so our own filter lets it through: the agent that
        # started the job has to wake up and check it, not just the owner.
        label="$(live_jobs "$root" | head -1 | xargs -I{} sed -n 's/^label=//p' {})"
        "$BUZZ" messages send --channel "$cid" --reply-to "$root" --mention "$OWNER" --mention "$BOT_PUB" --content "@$AGENT_NAME job \"$label\" may be wedged: still running, but no new output across $defers checks. Read its log, then kill it or say why it should keep going." >/dev/null 2>&1 \
          || echo "[$AGENT_NAME] stall escalation post failed for $root"
        rm -f "$dfile" "$WORKERS/root-$root.joblogs"
        stall_delete "$root"
        continue
      fi
      (
        flock 200
        deadline=$((now + STALL_MARGIN))
        grep -v "^$root$(printf '\t')" "$STALL" > "$STALL.tmp" 2>/dev/null || true
        printf '%s\t%s\t%s\t%s\t%s\n' "$root" "$cid" "$deadline" "$attempts" "$b64" >> "$STALL.tmp"
        mv "$STALL.tmp" "$STALL"
      ) 200>"$STALL.lock"
      echo "[$AGENT_NAME] stall check: job live on $root - resume deferred ($defers)"
      continue
    fi
    rm -f "$WORKERS/root-$root.defers" "$WORKERS/root-$root.joblogs"
    attempts=$((attempts + 1))
    reply="$(printf '%s' "$b64" | base64 -d 2>/dev/null)"
    excerpt="$(printf '%s' "$reply" | tail -c 300 | tr '\n' ' ')"
    if [ "$attempts" -gt "$MAX_STALL_RESUMES" ]; then
      echo "[$AGENT_NAME] stall escalate $root after $MAX_STALL_RESUMES failed resumes"
      "$BUZZ" messages send --channel "$cid" --reply-to "$root" --mention "$OWNER" --content "Stall alert (watcher): $AGENT_NAME went silent mid-task and $MAX_STALL_RESUMES auto-resume attempts did not produce a follow-up. Last message ended: \"...$excerpt\" - human attention needed." >/dev/null 2>&1 \
        || echo "[$AGENT_NAME] stall escalation post failed for $root"
      stall_delete "$root"
      continue
    fi
    mid="stall-resume-$root-$attempts-$now"
    worker "$mid" "$cid" "Auto-resume (watcher): your last message ended mid-task and you have been silent past your declared wait. Your last message ended: \"...$excerpt\" Pick up exactly where you left off: verify current state (files, git log, build output), finish the work, and post the result. If the work is actually done or you are blocked, say so plainly." "$root" 1 1 '[]' &
    echo $! > "$WORKERS/root-$root.pid"
    # Push the deadline out so a still-running resume does not refire each poll;
    # the worker's own stall_watch_record rewrites it on completion.
    (
      flock 200
      deadline=$((now + STALL_MARGIN))
      grep -v "^$root$(printf '\t')" "$STALL" > "$STALL.tmp" 2>/dev/null || true
      printf '%s\t%s\t%s\t%s\t%s\n' "$root" "$cid" "$deadline" "$attempts" "$b64" >> "$STALL.tmp"
      mv "$STALL.tmp" "$STALL"
    ) 200>"$STALL.lock"
    echo "[$AGENT_NAME] stall resume #$attempts spawned for $root"
  done < <(cat "$STALL" 2>/dev/null)
}

# Does this reply read as "work in progress, more coming"? Returns 0 if open-ended,
# 1 if a normal finished turn. Matches only the LAST non-empty line, so a closing
# summary that merely mentions "next steps" mid-message does not trip it.
STALL_ENDWORDS="${STALL_ENDWORDS:-then|next|will|building|running|testing|deploying|pushing|waiting|compiling|installing|implementing|rebuilding|working|shortly|back|standby|stay tuned|hang tight|report back|in (a )?few minutes|in ~?[0-9]+ ?min}"

# Worker: handle one message in the background (separate process)
# Wait for $1, killing it if it outlives MODEL_TIMEOUT. The sleep runs as its own job so
# the trap can kill it: killing only the timer subshell orphans the sleep, which holds the
# worker's output pipe open and stalls the thread for the full timeout.
wait_with_timeout() {  # $1=pid
  local tpid
  ( trap 'kill "$sp" 2>/dev/null; exit 0' TERM
    sleep "$MODEL_TIMEOUT" & sp=$!; wait "$sp"
    kill -TERM "$1" 2>/dev/null; sleep 3; kill -KILL "$1" 2>/dev/null ) &
  tpid=$!
  wait "$1" 2>/dev/null
  kill "$tpid" 2>/dev/null; wait "$tpid" 2>/dev/null
}

# Mirror intermediate assistant progress into the active thread while the harness
# streams its JSONL event stream (pi/omp, cursor) into out_file. Runs in the background; the
# worker kills it when the turn ends. Guarantees:
#   - only COMPLETED assistant text messages are candidates (message_end / assistant events);
#     thinking blocks and tool calls/results are never mirrored
#   - one-behind lag: an update is posted only once a LATER assistant message has
#     arrived, so the final reply is never mirrored here - the closing path posts
#     the final response exactly once
#   - identical consecutive updates post once (dedupe), and posts are throttled to
#     one per PROGRESS_MIRROR_MIN_SECS (repeats in between are dropped, not queued)
#   - explicit agent posts via `buzz messages send` are tool calls, not assistant
#     text, so they are never mirrored on top of
# Optional $4: a run-active flag file. When given, a candidate is only posted
# while the flag exists (the RPC owner removes it at settle) - this is the
# freshness check that keeps a superseded intermediate from posting after the
# final reply.
mirror_progress() {  # $1=out_file $2=channel_id $3=reply_to_root [$4=active_flag]
  local out_file="$1" cid="$2" root="$3" active_flag="${4:-}"
  local deadline=$(( $(date +%s) + ${MODEL_TIMEOUT:-600} + 300 ))
  local n_posted=0 last_hash="" last_post=0 total i text hash now
  # Multiple workers can mirror the same thread's live.jsonl (steered messages).
  # Keep the hash/timestamp in a shared flocked file so only one posts each update.
  local state_file="${STATE:-${TMPDIR:-/tmp}}/mirror-${AGENT_NAME:-agent}-$root.state"
  while [ "$(date +%s)" -lt "$deadline" ]; do
    sleep "${PROGRESS_MIRROR_POLL:-5}"
    [ -f "$out_file" ] || continue
    # Completed assistant texts, base64 per line to survive any bytes.
    local texts=()
    while IFS= read -r line; do texts+=("$line"); done < <(python3 - "$out_file" <<'PYEV'
import json, sys, base64
for line in open(sys.argv[1], errors='replace'):
    line = line.strip()
    if not line.startswith('{'):
        continue
    try:
        ev = json.loads(line)
    except Exception:
        continue
    if ev.get('type') not in ('message_end', 'assistant'):  # pi/omp, cursor
        continue
    msg = ev.get('message') or {}
    if msg.get('role') != 'assistant':
        continue
    text = ''.join(c.get('text', '') for c in msg.get('content', [])
                   if isinstance(c, dict) and c.get('type') == 'text').strip()
    if text:
        print(base64.b64encode(text.encode()).decode())
PYEV
)
    total=${#texts[@]}
    # One-behind lag: the most recent assistant message is the final reply (or its
    # direct predecessor) - the closing path posts it, so never mirror index total-1.
    for ((i = n_posted; i < total - 1; i++)); do
      text="$(printf '%s' "${texts[$i]}" | base64 -d 2>/dev/null)"
      printf '%s' "$text" | grep -qE '\[\[(WATCHER:|SKIP)' && continue
      hash="$(printf '%s' "$text" | cksum | cut -d' ' -f1)"
      # Freshness: the run settled (or hasn't started) - nothing here may post.
      [ -n "$active_flag" ] && [ ! -f "$active_flag" ] && continue
      n_posted=$((i + 1))
      [ "$hash" = "$last_hash" ] && continue               # dedupe repeated updates
      now="$(date +%s)"
      [ "$((now - last_post))" -lt "${PROGRESS_MIRROR_MIN_SECS:-45}" ] && continue  # throttle: drop
      ( flock 9
        prev_hash=""; prev_ts=0
        [ -f "$state_file" ] && read -r prev_hash prev_ts < "$state_file" || true
        if [ "$hash" = "${prev_hash:-}" ] && [ "$((now - ${prev_ts:-0}))" -lt 300 ]; then exit 3; fi
        printf '%s %s\n' "$hash" "$now" > "$state_file"
      ) 9>"$state_file.lock"
      [ $? -eq 3 ] && continue
      last_hash="$hash"; last_post="$now"
      text="$(printf '%s' "$text" | head -c 400)"
      "$BUZZ" messages send --channel "$cid" --reply-to "$root" --content "$text" >/dev/null 2>&1 \
        || echo "[$AGENT_NAME worker-$$] progress mirror post failed for $root"
    done
  done
}

# Rewrite the mentions a rejected send names, and print the new body. The CLI's own
# suggestion wins ("'@sam' would not show as a tag; write @Sam"); a name listed in
# OWNER_ALIASES (say, the owner's GitHub login) becomes @$OWNER_NAME; anything else goes in
# backticks, which the CLI does not read as a mention. Code in the body is left alone.
fix_rejected_mentions() {  # $1=body $2=CLI output
  OWNER_NAME="${OWNER_NAME:-}" OWNER_ALIASES="${OWNER_ALIASES:-}" python3 - "$1" "$2" <<'PY'
import os, re, sys
body, err = sys.argv[1:3]
owner = os.environ["OWNER_NAME"]
aliases = {"@" + a.lower() for a in os.environ["OWNER_ALIASES"].split()} if owner else set()
for m in re.finditer(r"""'(@[^']+)'(?: would not show as a tag; write ((?:@|nostr:)[^;"]+))?""", err):
    token, new = m.group(1), m.group(2)
    if not new:
        new = "@" + owner if token.lower() in aliases else "`" + token + "`"
    pat = re.compile(r"```.*?```|`[^`\n]*`|(?<!\w)" + re.escape(token) + r"(?!\w)", re.S)
    fixed = pat.sub(lambda t: t.group(0) if t.group(0)[0] == "`" else new, body)
    # Refused, yet only found inside what looks like code: drop the @ outright.
    body = fixed if fixed != body else body.replace(token, token[1:])
print(body, end="")
PY
}

# A reply that could not be sent must not look like silence: say so in the thread.
post_failure_notice() {  # $1=channel $2=reply_target $3=CLI output $4=saved reply
  local why; why="$(printf '%s' "$3" | tr '\n' ' ' | tr -d '@`' | cut -c1-300)"
  "$BUZZ" messages send --channel "$1" --reply-to "$2" --mention "$OWNER" \
    --content "Reply not posted (watcher): $AGENT_NAME finished this turn, but its reply could not be sent. It is saved at $4. Error: $why" >/dev/null 2>&1 \
    || { echo "[$AGENT_NAME worker-$$] failure notice did not post either"; return 1; }
}

# create_worktree failed: say so in the thread and skip the turn. No fallback.
worktree_failed() {  # channel root msg
  echo "[$AGENT_NAME worker-$$] no worktree for $2, skipping turn (no fallback to $AGENT_REPO)" >&2
  "$BUZZ" messages send --channel "$1" --reply-to "${2:-$3}" --content "Watcher: could not create a worktree for this thread, so $AGENT_NAME did not run. It will not fall back to the main checkout. The git error is in the $AGENT_NAME log. Tag $AGENT_NAME again to retry." >/dev/null 2>&1 \
    || echo "[$AGENT_NAME worker-$$] worktree-failure post failed for $3" >&2
  rm -f "$WORKERS/$3.pid" "$WORKERS/root-$2.pid"
}

worker() {
  local msg_id="$1" channel_id="$2" content="$3" root_id="$4" threaded="$5" directly="$6" msgs="$7"
  local quiet_ping=0; case "$3" in *"no need to reply here"*) quiet_ping=1 ;; esac

  # Mark worker as running
  echo $$ > "$WORKERS/$msg_id.pid"
  turn_t0="$(date +%s)"

  # Eject: owner directly tells us to leave -> drop the thread + session and go silent
  # (just a 👋). Prevents an agent from lingering/meddling in a thread it was told off.
  if [ "$directly" = "1" ] && printf '%s' "$content" | grep -qiE "get out|leave (this|the) thread|not needed|stay out|butt out|back off|stand down|go away|you.?re done here|drop (it|this)|stop (helping|working|messing)"; then
    echo "[$AGENT_NAME worker-$$] leaving thread $root_id (owner asked)"
    (
      flock 200
      echo "$msg_id" >> "$SEEN"
      grep -v "^$root_id" "$THREADS" > "$THREADS.ej" 2>/dev/null && mv "$THREADS.ej" "$THREADS" || true
      grep -v "^$root_id" "$SESSIONS" > "$SESSIONS.ej" 2>/dev/null && mv "$SESSIONS.ej" "$SESSIONS" || true
    ) 200>"$SEEN.lock"
    "$BUZZ" reactions add --event "$msg_id" --emoji '👋' >/dev/null 2>&1 || true
    rm -f "$WORKERS/$msg_id.pid" "$WORKERS/root-$root_id.pid"
    return
  fi

  # Context lifecycle commands. /fresh drops harness memory for this turn but keeps
  # the worktree. /compact summarizes the existing pi session via RPC and does not
  # spend a model turn on the command itself. Agents can also schedule these for the
  # next turn with hidden [[WATCHER: ...]] directives (parsed from their reply below).
  fresh_mode=0
  # Salon depth=message (FR-salon-depth): the tap grants only the current message -
  # drop any existing session for this thread so the turn is a cold spawn.
  if [ "${8:-}" = "message" ]; then
    reset_thread_session "$root_id"
  fi
  compact_mode=0
  compact_instructions=""
  if [ "$directly" = "1" ] && printf '%s' "$content" | grep -qiE '^(@[A-Za-z0-9_-]+[[:space:]]+)?/fresh([[:space:]:]|$)'; then
    fresh_mode=1
    content="$(printf '%s' "$content" | sed -E 's#/fresh[:[:space:]]*##')"
    reset_thread_session "$root_id"
    "$BUZZ" reactions add --event "$msg_id" --emoji '🧹' >/dev/null 2>&1 || true
    echo "[$AGENT_NAME worker-$$] /fresh: cleared session for $root_id (worktree kept)"
  elif [ "$directly" = "1" ] && printf '%s' "$content" | grep -qiE '^(@[A-Za-z0-9_-]+[[:space:]]+)?/compact([[:space:]:]|$)'; then
    compact_mode=1
    compact_instructions="$(printf '%s' "$content" | sed -E 's#^(@[A-Za-z0-9_-]+[[:space:]]+)?/compact[:[:space:]]*##')"
    content=""
    echo "[$AGENT_NAME worker-$$] /compact requested for $root_id"
  elif [ -n "$root_id" ] && consume_fresh_next "$root_id"; then
    fresh_mode=1
    reset_thread_session "$root_id"
    echo "[$AGENT_NAME worker-$$] auto-fresh: cleared session for $root_id (worktree kept)"
  fi

  # Claim this message NOW (at-most-once), before any long-running work. Previously
  # seen was written only after a successful post; if the watcher died mid-turn - a
  # crash, or the 180s self-heal watchdog restarting it - the reply might have landed
  # but the seen-write was lost, so the next boot re-answered the same message. With
  # BOOT_GRACE=600s > the 180s restart interval, any active thread got re-answered on
  # every restart, which spammed a thread on 2026-07-10. Claiming up front makes a
  # restart idempotent. Trade-off: a message whose post genuinely fails is not retried
  # (the owner re-asks) - strictly better than an infinite re-answer loop.
  (
    flock 200
    grep -qxF "$msg_id" "$SEEN" 2>/dev/null || echo "$msg_id" >> "$SEEN"
  ) 200>"$SEEN.lock"

  # Daily budget: at the cap, one budget line per thread per day, then silence until
  # midnight. The message stays seen, so it does not fire tomorrow.
  if ! daily_turn_ok "$channel_id" "$root_id" "$msg_id"; then
    echo "[$AGENT_NAME worker-$$] daily turn cap ($AGENT_DAILY_TURN_CAP) hit - skipping $msg_id"
    local note="$(date +%F) ${root_id:-$msg_id}"
    if ! grep -qxF "$note" "$STATE/cap-notified" 2>/dev/null; then
      echo "$note" >> "$STATE/cap-notified"
      "$BUZZ" messages send --channel "$channel_id" --reply-to "${root_id:-$msg_id}" --content "$AGENT_NAME: daily budget hit ($AGENT_DAILY_TURN_CAP turns), resets tomorrow." >/dev/null 2>&1 || true
    fi
    rm -f "$WORKERS/$msg_id.pid" "$WORKERS/root-$root_id.pid"
    return
  fi

  if [ "$directly" = "1" ]; then verb="handling"; else verb="following"; fi
  echo "[$AGENT_NAME worker-$$] $verb $msg_id (root=$root_id)"
  # 👀 = actively working (set on thread root, removed before posting reply)
  reaction_target="$root_id"; [ -z "$reaction_target" ] && reaction_target="$msg_id"
  "$BUZZ" reactions add --event "$reaction_target" --emoji '👀' >/dev/null 2>&1 || true
  # Clear any ⏳ from a previous wait-directive turn: a worker starting on this
  # thread (new message or stall auto-resume) means the wait is over. Keep it when
  # a background agent-job is still live, since the hourglass also represents that job.
  if ! job_live_for_thread "${root_id:-$msg_id}"; then
    "$BUZZ" reactions remove --event "$reaction_target" --emoji '⏳' >/dev/null 2>&1 || true
  fi

  # When only following a thread (not directly addressed), let the agent stay silent
  # by replying [[SKIP]] (suppressed below).
  # No abstain layer: the FILTER already yields on our behalf (guests and
  # peer-addressed turns are dropped before we get here), so a message reaching this
  # worker is either a direct address or the OWNER's own untagged follow-up - both of
  # which we should just answer. (A prior [[SKIP]] abstain made owners skip their own
  # follow-up questions and poisoned the resumed session, so it was removed.)

  # Give the agent the concrete means to post progress updates mid-task (channel + root
  # + command). Only when directly asked to do something (not while just following).
  local POST_HINT=""
  export BUZZ_CHANNEL="$channel_id" BUZZ_THREAD="$root_id"
  POST_HINT="$(channel_context "$channel_id")

## Progress updates (this thread)
If this is a multi-step task (edits, build, tests, PR), keep the owner posted as you go. After each milestone, run this to post into the thread (your key + relay are already in the env):
  buzz messages send --channel $channel_id --reply-to $root_id --content \"<one-line update>\"
Good moments: understood the task, found the code, building, tests pass, pushing, opened PR (include the link). Keep each to one line. Do NOT post your final summary this way - whatever you print as your final message is posted to the thread automatically, so self-posting it would duplicate.

Post at least one mid-work update for any task running more than ~2 minutes of tool activity. If you reach your final message without having posted one, you missed it. Quick answers (pure read + reply, no tool activity) are the exception - skip updates for those.

## Long jobs (builds, test suites)
Start anything slow with agent-job.sh and then END THE TURN. Do not sit in a polling loop - the loop dies when the turn does, and so does the only thing that would have told anyone the job finished.
  $AGENT_JOB --label \"alpha build\" -- make ios-build
It posts the exit code into this thread when the job ends, which re-summons you. If the job is killed without finishing, it posts that too."

  sid="$(get_session "$root_id")"
  work_dir="$(get_worktree "$root_id")"

  # HEAD guard: if the worktree exists but the agent switched it off the
  # watcher-assigned branch (e.g. created a custom-named branch), log it so the
  # misbehavior is visible. cleanup_worktree still handles teardown via the actual
  # branch. (one production agent did this, leaving 45 stale worktrees.)
  if [ -n "$work_dir" ] && [ -d "$work_dir" ]; then
    _assigned="$(get_worktree_branch "$root_id")"
    _actual="$(git -C "$work_dir" branch --show-current 2>/dev/null || echo "")"
    if [ -n "$_actual" ] && [ -n "$_assigned" ] && [ "$_actual" != "$_assigned" ]; then
      echo "[$AGENT_NAME worker-$$] note: worktree $work_dir on branch '$_actual', assigned '$_assigned' (renamed to the repo's scheme; cleanup handles both)"
    fi
  fi

  # Context budget: on a resumed session the harness session already holds the full
  # conversation history, so re-sending every prior message bloats context (cost,
  # latency, accuracy). Instead send only messages that arrived AFTER the last turn we
  # answered (peer bot messages + the current one), and drop ambient room context.
  # First turn of a thread: send full thread history. Always drop ambient to prevent
  # cross-thread context bleed (decision 2026-07-13); the agent can search old
  # messages via `buzz messages` tools if broader channel context is needed.
  THREAD_JSON="[]"
  if [ "$threaded" = "1" ] && [ -n "$root_id" ]; then
    THREAD_JSON="$("$BUZZ" messages thread --channel "$channel_id" --event "$root_id" 2>/dev/null || echo '[]')"
  fi
  # /fresh: start clean - no thread history in the prompt. The agent reads the spec
  # from disk in the worktree instead of carrying the discovery conversation forward.
  [ "${fresh_mode:-0}" = "1" ] && THREAD_JSON="[]"
  if [ "$THREAD_JSON" != "[]" ]; then
    earlier="$(printf '%s' "$THREAD_JSON" | python3 -c "$EARLIER_IN_THREAD" "$msg_id" 2>/dev/null)"
    if [ -n "$earlier" ]; then
      (
        flock 200
        printf '%s\n' "$earlier" | while IFS= read -r eid; do
          grep -qxF "$eid" "$SEEN" 2>/dev/null || echo "$eid" >> "$SEEN"
        done
      ) 200>"$SEEN.lock"
    fi
  fi
  CURRENT_JSON="$(get_msg_by_id "$msg_id" "$msgs")"
  [ -z "$CURRENT_JSON" ] && CURRENT_JSON="$(printf '%s' "$content" | python3 -c "
import sys, json
print(json.dumps({'id': sys.argv[1], 'content': sys.stdin.read(), 'pubkey': sys.argv[2]}))
" "$msg_id" "$OWNER")"
  # /fresh: strip the directive from the message the agent sees (the watcher already
  # acted on it). Preserve the real pubkey from the original message object.
  if [ "${fresh_mode:-0}" = "1" ]; then
    _orig_pub="$(printf '%s' "$CURRENT_JSON" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("pubkey",""))' 2>/dev/null || true)"
    [ -z "$_orig_pub" ] && _orig_pub="$OWNER"
    CURRENT_JSON="$(printf '%s' "$content" | python3 -c '
import sys, json
print(json.dumps({"id": sys.argv[1], "content": sys.stdin.read(), "pubkey": sys.argv[2]}))
' "$msg_id" "$_orig_pub")"
  fi

  SINCE_TS="0"
  lastturn="$(get_lastturn "$root_id")"
  if [ -n "$sid" ] && [ -n "$lastturn" ]; then
    SINCE_TS="$lastturn"
  fi
  RECENT_JSON="[]"

  if [ -n "$sid" ]; then
    # Resuming: run in the same dir the session was created in. direct-main agents
    # never made a worktree, so they resume in the main repo. A branch-pr thread
    # with no row lost its slot to a reclaim (or cleanup after a merge): never run
    # it in $AGENT_REPO, the owner's own checkout - restore it below like a gone path.
    [ -z "$work_dir" ] && [ "$AGENT_GUARDRAIL" = "direct-main" ] && work_dir="$AGENT_REPO"
    # The path can be gone while the row survives: an external reaper sweeps clean
    # worktrees, and a slot claimed by another thread is reset out from under this
    # one. cd into a missing dir kills the turn before the harness starts, so the
    # agent answers a follow-up with silence. Cut a replacement instead - the
    # session id does not depend on the path, so the resume still carries the
    # conversation, and create_worktree puts the thread back on its own branch.
    if [ -z "$work_dir" ] || [ ! -d "$work_dir" ]; then
      echo "[$AGENT_NAME worker-$$] worktree gone: ${work_dir:-<no row>} - cutting a replacement" >&2
      if [ "$AGENT_GUARDRAIL" = "direct-main" ]; then work_dir="$AGENT_REPO"; else work_dir="$(create_worktree "$root_id")" || { worktree_failed "$channel_id" "$root_id" "$msg_id"; return 0; }; fi
    fi
  else
    # New thread: direct-main agents work in the main repo; branch-pr
    # agents get an isolated per-thread worktree cut from fresh main.
    if [ -z "$work_dir" ]; then
      if [ "$AGENT_GUARDRAIL" = "direct-main" ]; then work_dir="$AGENT_REPO"; else work_dir="$(create_worktree "$root_id")" || { worktree_failed "$channel_id" "$root_id" "$msg_id"; return 0; }; fi
    fi
  fi

  # One session per worktree, enforced: a mkdir mutex in the slot refuses a second
  # live session in the same tree - two pi sessions in one worktree/simulator raced
  # for hours and killed each other's xcodebuild runs (2026-10 cafe-app). Slot
  # worktrees only; direct-main agents intentionally share the main repo. A live
  # holder blocks the newcomer (bounded); a dead holder's lock is stolen via pid
  # liveness. ponytail: after the cap we proceed anyway rather than fail the turn -
  # a wedged lock must not cost the thread its answer; per-holder watchdog if that
  # ever actually bites.
  # With live steering there is exactly one harness process per thread (the RPC
  # owner), so the lock has nothing to protect - skip it on that path.
  SLOT_SESSION_WAIT="${SLOT_SESSION_WAIT:-600}"
  _slot_lock=""
  if ! steers "$AGENT_HARNESS"; then
  case "$(basename "$work_dir")" in
    "$AGENT_NAME"-slot-*) _slot_lock="$work_dir/.buzz-session" ;;
  esac
  if [ -n "$_slot_lock" ]; then
    local _slept=0 _holder
    while ! mkdir "$_slot_lock" 2>/dev/null; do
      _holder="$(sed -n 's/^pid=//p' "$_slot_lock/owner" 2>/dev/null)"
      if [ -n "$_holder" ] && ! kill -0 "$_holder" 2>/dev/null; then
        rm -rf "$_slot_lock"; continue   # stale lock: holder died without releasing
      fi
      if [ "$_slept" -ge "$SLOT_SESSION_WAIT" ]; then
        echo "[$AGENT_NAME worker-$$] WARNING: session lock held by pid $_holder in $work_dir past ${SLOT_SESSION_WAIT}s - proceeding anyway" >&2
        _slot_lock=""   # do not steal, do not release someone else's lock
        break
      fi
      sleep 10; _slept=$((_slept + 10))
    done
    if [ -n "$_slot_lock" ]; then
      # $$ is the watcher's pid in a backgrounded function and bash 3.2 has no $BASHPID;
      # sh's $PPID is this worker subshell, so a dead holder gets stolen at once.
      sh -c 'printf "root=%s\npid=%s\n" "$1" "$PPID"' _ "$root_id" > "$_slot_lock/owner"
      # Keep the lock out of git status: untracked dirt there trips the slot-stale
      # checks and parks phantom "uncommitted work".
      _gd="$(git -C "$work_dir" rev-parse --absolute-git-dir 2>/dev/null)" \
        && { mkdir -p "$_gd/info"; grep -qxF '.buzz-session' "$_gd/info/exclude" 2>/dev/null \
               || echo '.buzz-session' >> "$_gd/info/exclude"; }
      echo "[$AGENT_NAME worker-$$] session lock taken on $work_dir (root $root_id)"
    fi
  fi   # live-steering lock bypass
  fi

  # Map canonical model name to harness-specific format. Compaction uses the same
  # model as the agent turn so the summary matches the session's reasoning style.
  # While the primary is limited, run on the fallback harness from the start. The window
  # expires on its own; primary_is_limited clears the marker once the clock passes it, so
  # reverting needs no timer and no separate job.
  local turn_harness="$AGENT_HARNESS" turn_model="$AGENT_MODEL" turn_sid="$sid" on_fallback=0
  if [ -n "${AGENT_FALLBACK_HARNESS:-}" ] && primary_is_limited; then
    turn_harness="$AGENT_FALLBACK_HARNESS"; turn_model="${AGENT_FALLBACK_MODEL:-$AGENT_MODEL}"
    turn_sid=""   # the fallback cannot resume the primary's session
    on_fallback=1
    echo "[$AGENT_NAME worker-$$] primary limited until $(cat "$LIMITED" 2>/dev/null); using $turn_harness"
  fi

  local harness_model
  harness_model="$(map_model_name "$turn_harness" "$turn_model")"

  # Manual /compact is watcher-only: compact the existing session, post the outcome,
  # and return without invoking the agent for a paid turn.
  if [ "${compact_mode:-0}" = "1" ]; then
    reply_target="$root_id"; [ -z "$reply_target" ] && reply_target="$msg_id"
    [ "${LIVE_STEERING:-0}" = "1" ] && rpc_stop_owners_for_root "$root_id"
    "$BUZZ" reactions remove --event "$reply_target" --emoji '👀' >/dev/null 2>&1 || true
    if [ -z "$sid" ]; then
      compact_result=$'noop\t0\t0\tno harness session exists yet'
    else
      compact_result="$(compact_session_any "$AGENT_HARNESS" "$root_id" "$sid" "$harness_model" "$work_dir" "$compact_instructions")"
    fi
    compact_status="$(printf '%s' "$compact_result" | awk -F'\t' '{print $1}')"
    compact_before="$(printf '%s' "$compact_result" | awk -F'\t' '{print $2}')"
    compact_after="$(printf '%s' "$compact_result" | awk -F'\t' '{print $3}')"
    compact_message="$(printf '%s' "$compact_result" | cut -f4-)"
    case "$compact_status" in
      ok) control_reply="Context compacted: ${compact_before} -> ${compact_after} estimated tokens." ;;
      ok-seeded) control_reply="Context compacted into a ~${compact_after} token carry-over summary. The next message in this thread starts a fresh session seeded with it." ;;
      noop) control_reply="No compaction needed: ${compact_message}." ;;
      *) control_reply="Context compaction failed: ${compact_message}. The session was left unchanged." ;;
    esac
    echo "[$AGENT_NAME worker-$$] compact $compact_status for $root_id: $compact_message"
    "$BUZZ" messages send --channel "$channel_id" --reply-to "$reply_target" --content "$control_reply" >/dev/null 2>&1 || echo "[$AGENT_NAME worker-$$] compact status post failed for $msg_id"
    "$BUZZ" reactions add --event "$reply_target" --emoji '🧹' >/dev/null 2>&1 || true
    rm -f "$WORKERS/$msg_id.pid" "$WORKERS/root-$root_id.pid"
    return 0
  fi

  prompt="$(printf '%s\n%s\n%s\n' "$THREAD_JSON" "$RECENT_JSON" "$CURRENT_JSON" | python3 -c "$FORMAT_CONTEXT" "$OWNER" "$BOT_PUB" "$AGENT_NAME" "$AGENT_ROSTER_FILE" "$SINCE_TS")$POST_HINT"

  # A compacted thread starts clean but not empty: the summary written by generic_compact
  # is prepended once, then consumed. Without this the compaction would just be a /fresh
  # that also cost a turn.
  if [ -n "$root_id" ] && [ -f "$CARRY/$root_id.md" ]; then
    prompt="$(printf 'Context carried over from the compacted session:\n\n%s\n\n---\n\n%s' "$(cat "$CARRY/$root_id.md")" "$prompt")"
    rm -f "$CARRY/$root_id.md"
    echo "[$AGENT_NAME worker-$$] seeded fresh session from carry-over for $root_id"
  fi

  # Already limited when this turn started: the fallback runs without the primary's
  # session, so carry the conversation over here too, as the mid-turn switch does.
  if [ "$on_fallback" = 1 ] && [ -n "$sid" ]; then
    bridge="$(bridge_from_transcript "$sid")"
    [ -n "$bridge" ] && prompt="$(printf '%s\n\n---\n\n%s' "$bridge" "$prompt")"
    echo "[$AGENT_NAME worker-$$] on $turn_harness while limited, bridge $(printf '%s' "$bridge" | wc -c | tr -d ' ') chars"
  fi

  # Record the timestamp of the message we're answering, so the next resume only pulls
  # messages newer than this (older history is already in the session).
  # The newest message in the fetched thread wins: it was in this prompt too.
  cur_ts="$(CUR="$CURRENT_JSON" THR="$THREAD_JSON" python3 -c "
import os, json
ts = [0]
for k in ('CUR', 'THR'):
    try: v = json.loads(os.environ.get(k) or 'null')
    except Exception: continue
    for m in (v if isinstance(v, list) else [v] if isinstance(v, dict) else []):
        ts.append(m.get('created_at', 0) or 0)
print(max(ts))" 2>/dev/null || echo 0)"
  [ -n "$cur_ts" ] && [ "$cur_ts" != "0" ] && set_lastturn "$root_id" "$cur_ts"

  out_file="$(mktemp)"

  # Progress mirroring: tail the harness event stream and post intermediate
  # assistant updates into the thread while the turn runs (PROGRESS_MIRROR=0 to
  # disable). Killed when the turn ends so the final reply posts exactly once
  # via the normal closing path below.
  mirror_pid=""
  # Not for claude: its stream is read only for the results.
  mirror_root="$root_id"; [ -z "$mirror_root" ] && mirror_root="$msg_id"
  if [ "${PROGRESS_MIRROR:-1}" = "1" ] && [ "$turn_harness" != "claude" ]; then
    mirror_progress "$out_file" "$channel_id" "$mirror_root" &
    mirror_pid=$!
  fi

  # Live steering path (LIVE_STEERING=1, a harness in STEER_HARNESSES, thread turns):
  # hand the turn to the thread's RPC owner. The daemon routes it as steer / followUp /
  # stop into the live harness process; wait blocks until the run settles with the
  # queue drained. Falls back to the one-shot path if the owner daemon rejects delivery.
  rpc_done=0; rpc_dup=0
  if steers "$turn_harness" && [ -n "$root_id" ]; then
    rpc_routing="steer"
    _rpc_pub="$(printf '%s' "$CURRENT_JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("pubkey",""))' 2>/dev/null || true)"
    _rpc_lc="$(printf '%s' "$content" | tr '[:upper:]' '[:lower:]')"
    if printf '%s' "$_rpc_lc" | grep -qE '^ *(stop|cancel|abort|wrong|no, stop|no stop)\b'; then
      rpc_routing="stop"
    fi
    [ "$rpc_routing" = "stop" ] || { [ "$_rpc_pub" = "$OWNER" ] || rpc_routing="followup"; }
    rpc_out="$(mktemp)"; rpc_run="$(mktemp)"; rpc_err="$(mktemp)"
    # Intermediate mirroring for the live-steer path: the owner streams each
    # completed assistant message to live.jsonl while the run is active.
    rpc_mirror_pid=""
    if [ -n "$mirror_pid" ]; then
      _live_dir="$RPC_STATE/owners/$AGENT_NAME/$channel_id/$root_id"
      mirror_progress "$_live_dir/live.jsonl" "$channel_id" "$mirror_root" \
        "$_live_dir/live-active" &
      rpc_mirror_pid=$!
    fi
    rpc_submitted=0
    if python3 "$RPC_OWNER_SCRIPT" submit --state-dir "$RPC_STATE" --agent "$AGENT_NAME" \
         --channel "$channel_id" --root "$root_id" --msg-id "$msg_id" \
         --routing "$rpc_routing" --text "$prompt" --session-id "${turn_sid:-}" \
         --work-dir "$work_dir" --harness "$turn_harness" --model "$harness_model" \
         --system-prompt "$SYSTEM_PROMPT" \
         --timeout "$MODEL_TIMEOUT" >"$rpc_out" 2>"$rpc_err"; then
      rpc_submitted=1
      # A live owner is not bound by MODEL_TIMEOUT: a real build or deploy can
      # outlast the one-shot turn limit, and the owner has its own run guards.
      # Keep waiting while it is live instead of dropping into a one-shot
      # process that cannot see the owner's session directory.
      rpc_deadline=$(( $(date +%s) + ${RPC_WAIT_TOTAL_TIMEOUT:-3600} ))
      while :; do
        _rpc_left=$(( rpc_deadline - $(date +%s) ))
        [ "$_rpc_left" -gt 0 ] || break
        _rpc_slice=600; [ "$_rpc_left" -lt "$_rpc_slice" ] && _rpc_slice="$_rpc_left"
        if python3 "$RPC_OWNER_SCRIPT" wait --state-dir "$RPC_STATE" \
             --agent "$AGENT_NAME" --channel "$channel_id" --root "$root_id" \
             --timeout "$_rpc_slice" >"$rpc_run" 2>>"$rpc_err"; then
          rpc_done=1
          break
        fi
        _rpc_pending="$(python3 "$RPC_OWNER_SCRIPT" pending --state-dir "$RPC_STATE" \
             --agent "$AGENT_NAME" --channel "$channel_id" --root "$root_id" \
             --timeout 5 2>/dev/null || true)"
        printf '%s' "$_rpc_pending" | grep -q '"live": true' || break
        echo "[$AGENT_NAME worker-$$] live-steer still running for $msg_id (root=$root_id) - extending wait"
      done
    fi
    if [ "$rpc_done" = 1 ]; then
      # The owner hands back the harness's own one-shot output, so extraction,
      # mirroring and cost accounting downstream work unchanged.
      RUNJSON="$(cat "$rpc_run")" OUTFILE="$out_file" python3 - <<'PY'
import json, os
run = json.loads(os.environ["RUNJSON"]).get("run") or {}
with open(os.environ["OUTFILE"], "w") as f:
    f.write(run.get("out") or "")
if run.get("last") is not None:
    with open(os.environ["OUTFILE"] + ".last", "w") as f:
        f.write(run["last"])
PY
      grep -q '"duplicate": true' "$rpc_run" && rpc_dup=1
      echo "[$AGENT_NAME worker-$$] live-steer $rpc_routing $msg_id (root=$root_id)"
    else
      echo "[$AGENT_NAME worker-$$] rpc owner delivery failed for $msg_id: $(tail -1 "$rpc_err" 2>/dev/null) $(tail -c 200 "$rpc_run" 2>/dev/null) - one-shot fallback"
    fi
    rm -f "$rpc_out" "$rpc_run" "$rpc_err"
    if [ -n "$rpc_mirror_pid" ]; then
      kill "$rpc_mirror_pid" 2>/dev/null; wait "$rpc_mirror_pid" 2>/dev/null || true
    fi
  fi

  if [ "$rpc_done" = 0 ]; then
    # The RPC owner stores its pi sessions in its own per-thread dir, not pi's
    # default project dir. Pass that dir to a pi one-shot fallback or --session
    # lookup fails ("No session found"), the reply guard kills the live owner,
    # and the thread goes silent.
    _fallback_sd=""
    if [ "$turn_harness" = "pi" ] && [ -n "$root_id" ] \
         && [ -d "$RPC_STATE/owners/$AGENT_NAME/$channel_id/$root_id" ]; then
      _fallback_sd="$RPC_STATE/owners/$AGENT_NAME/$channel_id/$root_id"
    fi
    # Run agent with timeout using harness adapter
    invoke_harness "$turn_harness" "$out_file" "$prompt" "$harness_model" "$turn_sid" "$work_dir" "$SYSTEM_PROMPT" "$_fallback_sd" &
    wait_with_timeout $!
    # A saved session id can outlive its session file (harness switch, pruned
    # session dir, stale state). Pi/Claude then exit without answering and the
    # thread goes silent on every later message. Clear the stale mapping and
    # rerun this turn once from a fresh session.
    if [ -n "$turn_sid" ] && [ -n "$root_id" ] && grep -qE "No session found matching|No conversation found" "$out_file" 2>/dev/null; then
      echo "[$AGENT_NAME worker-$$] saved session $turn_sid missing for $root_id - retrying fresh"
      reset_thread_session "$root_id"
      turn_sid=""; sid=""
      invoke_harness "$turn_harness" "$out_file" "$prompt" "$harness_model" "" "$work_dir" "$SYSTEM_PROMPT" &
      wait_with_timeout $!
    fi
  fi
  if [ -n "$mirror_pid" ]; then
    kill "$mirror_pid" 2>/dev/null; wait "$mirror_pid" 2>/dev/null || true
  fi
  # This message was steered into a run another worker already took: that worker
  # posts the one combined reply.
  if [ "$rpc_dup" = 1 ]; then
    echo "[$AGENT_NAME worker-$$] $msg_id answered by the thread's shared run - not posting twice"
    _dup_target="$root_id"; [ -z "$_dup_target" ] && _dup_target="$msg_id"
    "$BUZZ" reactions remove --event "$_dup_target" --emoji '👀' >/dev/null 2>&1 || true
    rm -f "$out_file" "$out_file.last" "$WORKERS/$msg_id.pid"
    return 0
  fi

  # Extract result and session using harness-aware extraction
  reply="$(extract_harness_field "$turn_harness" "$out_file" result)"
  new_sid="$(extract_harness_field "$turn_harness" "$out_file" session_id)"
  cost_data="$(extract_harness_field "$turn_harness" "$out_file" cost)"

  # The limit notice arrives as a normal-looking reply. Catch it before it is posted,
  # record the reset time, and re-run this turn on the fallback with the conversation
  # bridged across - otherwise the owner gets the notice instead of an answer.
  limit_until="$(session_limit_until "$reply")"
  if [ -n "$limit_until" ]; then
    printf '%s\n' "$limit_until" > "$LIMITED"
    echo "[$AGENT_NAME worker-$$] $turn_harness hit its session limit; resets $(date -r "$limit_until" +%H:%M)"
    if [ -n "${AGENT_FALLBACK_HARNESS:-}" ] && [ "$turn_harness" = "$AGENT_HARNESS" ]; then
      turn_harness="$AGENT_FALLBACK_HARNESS"; turn_model="${AGENT_FALLBACK_MODEL:-$AGENT_MODEL}"
      harness_model="$(map_model_name "$turn_harness" "$turn_model")"
      bridge="$(bridge_from_transcript "$sid")"
      out_file="$(mktemp)"
      echo "[$AGENT_NAME worker-$$] retrying on $turn_harness ($harness_model), bridge $(printf '%s' "$bridge" | wc -c | tr -d ' ') chars"
      invoke_harness "$turn_harness" "$out_file" "$(printf '%s\n\n---\n\n%s' "$bridge" "$prompt")" "$harness_model" "" "$work_dir" "$SYSTEM_PROMPT" &
      fallback_pid=$!
      # The primary's mirror is dead and watched the old out_file; give the retry its own.
      if [ "${PROGRESS_MIRROR:-1}" = "1" ] && [ "$turn_harness" != "claude" ]; then
        mirror_progress "$out_file" "$channel_id" "$mirror_root" &
        mirror_pid=$!
      fi
      wait_with_timeout "$fallback_pid"
      if [ -n "$mirror_pid" ]; then
        kill "$mirror_pid" 2>/dev/null; wait "$mirror_pid" 2>/dev/null || true
      fi
      reply="$(extract_harness_field "$turn_harness" "$out_file" result)"
      new_sid=""; on_fallback=1   # do not overwrite the primary's session id with the fallback's
      cost_data="$(extract_harness_field "$turn_harness" "$out_file" cost)"
    fi
  fi
  # A PPQ 402 (drained balance) produces an empty reply - flag it before the out_file goes.
  ppq_outage=0
  { [ -z "$reply" ] || [ "$reply" = "null" ]; } && ppq_output_is_402 "$out_file" && ppq_outage=1
  rm -f "$out_file"

  # A fallback session id is unusable by the primary: once the limit window expires the
  # primary resumes an id it has never heard of, every turn dies instantly with "No
  # conversation found", and the thread goes silent (2026-09-02). The fallback always
  # runs with turn_sid="" anyway, so there is nothing to keep.
  [ -n "$new_sid" ] && [ "$on_fallback" = 0 ] && set_session "$root_id" "$new_sid"

  # Track cost if the harness reports it (per-thread cumulative; thread-safe).
  cost_cents=""
  prev_cost_cents=""
  if [ -n "$cost_data" ] && [ "$cost_data" != "0.0:0" ]; then
    turn_cost="${cost_data%%:*}"; turn_tokens="${cost_data##*:}"
    # Capture previous cumulative BEFORE add_cost overwrites it (for reaction cleanup).
    prev="$(get_cost "$root_id")"
    if [ -n "$prev" ]; then
      prev_cum="${prev%%:*}"
      prev_cost_cents="$(python3 -c "print(int(round($prev_cum * 100)))" 2>/dev/null || echo "0")"
    fi
    cumulative="$(add_cost "$root_id" "$turn_cost" "$turn_tokens")"
    cum_cost="${cumulative%%:*}"; cum_tokens="${cumulative##*:}"
    cost_cents="$(python3 -c "print(int(round($cum_cost * 100)))" 2>/dev/null || echo "0")"
    echo "[$AGENT_NAME worker-$$] thread $root_id cost: \$${cum_cost} (${cum_tokens} tokens, ${cost_cents}c)"
  fi

  # 402 = drained balance, not a real turn. Post a debounced top-up alert (with a fresh
  # LN invoice) instead of the generic "(no reply produced)" and bail out of this worker.
  if [ "$ppq_outage" = 1 ]; then
    reply_target="$root_id"; [ -z "$reply_target" ] && reply_target="$msg_id"
    echo "[$AGENT_NAME worker-$$] PPQ 402 (balance drained) on $msg_id - posting top-up alert"
    ppq_alert "$BUZZ" "$channel_id" "$reply_target"
    "$BUZZ" reactions remove --event "$reply_target" --emoji '👀' >/dev/null 2>&1 || true
    rm -f "$WORKERS/$msg_id.pid" "$WORKERS/root-$root_id.pid"
    return 0
  fi

  # Hidden watcher directives let the agent manage its own context between turns.
  # They must be on their own final line and are stripped before posting.
  watcher_action=""
  watcher_action_instructions=""
  if [ -n "$reply" ]; then
    reply_in="$(mktemp)"; parsed_json="$(mktemp)"
    printf '%s' "$reply" > "$reply_in"
    python3 - "$reply_in" > "$parsed_json" <<'PY'
import json
import re
import sys

text = open(sys.argv[1]).read()
actions = []
pattern = re.compile(r"^\s*\[\[WATCHER:\s*(fresh|compact|mute|wait)(?:[:\s]\s*(.*?))?\]\]\s*$", re.IGNORECASE | re.MULTILINE)

def replace(match):
    if not actions:
        actions.append({
            "action": match.group(1).lower(),
            "instructions": (match.group(2) or "").strip()[:500],
        })
    return ""

clean = pattern.sub(replace, text).strip()
# A bare [[WATCHER: mute]] (nothing but the directive) is a deliberate silent turn:
# the agent answers nothing and bows out. Keep the reply empty; only invent fallback
# text when a fresh/compact directive consumed the whole reply by mistake.
if not clean and any(a["action"] != "mute" for a in actions):
    clean = "Context lifecycle update scheduled."
print(json.dumps({"reply": clean, "action": actions[0] if actions else None}))
PY
    reply="$(python3 -c 'import sys,json; print(json.load(open(sys.argv[1]))["reply"])' "$parsed_json" 2>/dev/null || cat "$reply_in")"
    watcher_action="$(python3 -c 'import sys,json; a=json.load(open(sys.argv[1])).get("action") or {}; print(a.get("action", ""))' "$parsed_json" 2>/dev/null || true)"
    watcher_action_instructions="$(python3 -c 'import sys,json; a=json.load(open(sys.argv[1])).get("action") or {}; print(a.get("instructions", ""))' "$parsed_json" 2>/dev/null || true)"
    rm -f "$reply_in" "$parsed_json"
    # [[WATCHER: wait ~20m reason]] = machine-readable bounded-wait declaration.
    stall_wait_secs=0
    if [ "$watcher_action" = "wait" ]; then
      # Read the unit next to the number: the reason text ("the build") has h's too.
      wu="$(printf '%s' "$watcher_action_instructions" | grep -oiE '[0-9]+ *[hm]' | head -1)"
      wn="${wu//[^0-9]/}"
      case "$wu" in
        *[hH]) stall_wait_secs=$(( ${wn:-0} * 3600 )) ;;
        *[mM]) stall_wait_secs=$(( ${wn:-0} * 60 )) ;;
        *)   stall_wait_secs="$STALL_DEFAULT_WAIT" ;;
      esac
      [ "$stall_wait_secs" -gt 0 ] || stall_wait_secs="$STALL_DEFAULT_WAIT"
    fi
  fi

  # Models sometimes answer the "produce NO OUTPUT" instruction literally. Treat a
  # bare NO OUTPUT reply as a silent bow-out instead of posting it or re-prompting.
  reply_compact="$(printf '%s' "${reply:-}" | tr -d '[:space:][:punct:]' | tr '[:upper:]' '[:lower:]')"
  if [ "$reply_compact" = "nooutput" ]; then
    reply=""
    [ -z "$watcher_action" ] && watcher_action="mute"
  fi

  # Reply guard (mirrors upstream buzz-agent's BUZZ_AGENT_REQUIRE_REPLY): a turn that
  # ran but produced no visible reply is almost always a silent model turn (deepseek
  # thinking-only turns, 2026-08-06). Nudge the same session once before acknowledging
  # the message without posting.
  # Only when this message addressed us: on a follow-along turn, silence is the right
  # answer to a message meant for someone else, and nudging it forces a "that's for
  # builder" post into the thread.
  [ "$reply" = "null" ] && reply=""
  # A ping that says "no need to reply here" (pr-watcher's CI and conflict relays)
  # wants the work, not an answer, so an empty reply ends the turn silently with no
  # re-prompt. A reply the agent did write still posts: it is news (pushed untested,
  # a declared wait that arms the stall watch), and dropping it hid exactly that.
  [ "$quiet_ping" = 1 ] && [ -z "$reply" ] && directly=0
  if [ -z "$reply" ] && [ "${REPLY_GUARD:-1}" = "1" ] && [ "$watcher_action" != "mute" ] && [ "$directly" = "1" ]; then
    echo "[$AGENT_NAME worker-$$] empty reply on $msg_id - re-prompting once (reply guard)"
    local retry_out retry_sid eff_sid
    [ "${LIVE_STEERING:-0}" = "1" ] && rpc_stop_owners_for_root "$root_id"
    eff_sid="${new_sid:-$sid}"; [ "$on_fallback" = 1 ] && eff_sid=""
    retry_out="$(mktemp)"
    local retry_sd=""
    [ "$turn_harness" = "pi" ] && [ -n "$root_id" ] \
      && [ -d "$RPC_STATE/owners/$AGENT_NAME/$channel_id/$root_id" ] \
      && retry_sd="$RPC_STATE/owners/$AGENT_NAME/$channel_id/$root_id"
    invoke_harness "$turn_harness" "$retry_out" "Your previous turn completed without posting any reply. The user is still waiting. Post your response now with the buzz CLI per your instructions. If you are blocked, say so plainly." "$harness_model" "$eff_sid" "$work_dir" "$SYSTEM_PROMPT" "$retry_sd" &
    wait_with_timeout $!
    reply="$(extract_harness_field "$turn_harness" "$retry_out" result)"
    retry_sid="$(extract_harness_field "$turn_harness" "$retry_out" session_id)"
    rm -f "$retry_out"
    [ "$reply" = "null" ] && reply=""
    [ -n "$retry_sid" ] && [ "$on_fallback" = 0 ] && { new_sid="$retry_sid"; set_session "$root_id" "$new_sid"; }
  fi

  reply_target="$root_id"; [ -z "$reply_target" ] && reply_target="$msg_id"

  # Empty output is not a user-facing error. For a direct ask, keep the seen
  # acknowledgement and leave the failure details in the watcher log instead of
  # posting a placeholder. (Follow-along silence is handled below: no ack.)
  if { [ -z "$reply" ] || [ "$reply" = "null" ]; } && [ "$directly" = "1" ] && [ "$watcher_action" != "mute" ]; then
    echo "[$AGENT_NAME worker-$$] empty reply on $msg_id - acknowledged without posting"
    "$BUZZ" reactions add --event "$reply_target" --emoji '👀' >/dev/null 2>&1 || true
    if ! job_live_for_thread "$root_id"; then
      "$BUZZ" reactions remove --event "$reply_target" --emoji '⏳' >/dev/null 2>&1 || true
    fi
    rm -f "$WORKERS/$msg_id.pid" "$WORKERS/root-$root_id.pid"
    return 0
  fi

  # Silent follow-along turn: post nothing, keep following the thread.
  if [ -z "$reply" ] && [ "$watcher_action" != "mute" ]; then
    echo "[$AGENT_NAME worker-$$] stayed silent on $msg_id (not addressed)"
    "$BUZZ" reactions remove --event "$reply_target" --emoji '👀' >/dev/null 2>&1 || true
    rm -f "$WORKERS/$msg_id.pid" "$WORKERS/root-$root_id.pid"
    return 0
  fi

  # Salon send gate (FR-salon-send-gate): slow turns or turns where new thread
  # messages arrived while composing get one Jev check. Fail-open: any problem
  # (no key, error, low confidence) posts unchanged. Direct asks are never
  # dropped (FR-salon-no-ghosting); drop = quiet, with a blackboard record.
  if [ -n "$AGENT_SALON_CHANNELS" ] && is_salon_channel "$channel_id" && [ "$directly" != "1" ]; then
    turn_secs=$(( $(date +%s) - ${turn_t0:-0} ))
    new_since_start=0
    if [ -n "$THREAD_JSON" ] && [ "$THREAD_JSON" != "[]" ]; then
      new_since_start="$(printf '%s' "$THREAD_JSON" | python3 -c '
import sys, json
try:
    t0 = int(sys.argv[1])
    print(sum(1 for m in json.load(sys.stdin) if m.get("created_at", 0) > t0))
except Exception:
    print(0)
' "${turn_t0:-0}" 2>/dev/null)"
    fi
    if [ "$turn_secs" -ge "${SALON_GATE_MIN_SECS:-30}" ] || [ "${new_since_start:-0}" -gt 0 ]; then
      gv="$(python3 "$SALON_ARBITER_SCRIPT" --gate "$(printf '%s' "$reply" | head -c 2000)" "$(printf '%s' "$THREAD_JSON" | head -c 6000)" 2>/dev/null)"
      if [ -n "$gv" ]; then
        echo "[$AGENT_NAME salon] send gate dropped reply for $msg_id: $gv"
        "$BUZZ" messages send --channel "$AGENT_SALON_BLACKBOARD" \
          --content "$SALON_TAP_PREFIX dropped-reply salon=$channel_id root=$root_id trigger=$msg_id draft: $(printf '%s' "$reply" | head -c 400)" \
          >/dev/null 2>&1 || true
        "$BUZZ" reactions remove --event "$reply_target" --emoji '👀' >/dev/null 2>&1 || true
        "$BUZZ" reactions remove --event "$reply_target" --emoji '⏳' >/dev/null 2>&1 || true
        rm -f "$WORKERS/$msg_id.pid" "$WORKERS/root-$root_id.pid"
        return 0
      fi
    fi
  fi
  if [ -z "$reply" ] && [ "$watcher_action" = "mute" ]; then
    echo "[$AGENT_NAME worker-$$] silent bow-out on $msg_id - muting thread $root_id"
    (
      flock 200
      grep -v "^$root_id" "$THREADS" > "$THREADS.ej" 2>/dev/null && mv "$THREADS.ej" "$THREADS" || true
    ) 200>"$THREADS.lock"
    "$BUZZ" reactions remove --event "$reply_target" --emoji '👀' >/dev/null 2>&1 || true
    "$BUZZ" reactions remove --event "$reply_target" --emoji '⏳' >/dev/null 2>&1 || true
    "$BUZZ" reactions add --event "$reply_target" --emoji '👋' >/dev/null 2>&1 || true
    rm -f "$WORKERS/$msg_id.pid" "$WORKERS/root-$root_id.pid"
    return 0
  fi

  # Remove 👀 from thread root before posting final reaction
  "$BUZZ" reactions remove --event "$reply_target" --emoji '👀' >/dev/null 2>&1 || true
  # Keep ⏳ while an agent-job is still live; otherwise clear any wait-directive hourglass.
  if ! job_live_for_thread "$root_id"; then
    "$BUZZ" reactions remove --event "$reply_target" --emoji '⏳' >/dev/null 2>&1 || true
  fi

  # Capture both streams: the CLI reports failures as JSON on stdout, so redirecting
  # into a variable is the only way to learn why a post was rejected. Discarding it
  # made "post failed" unexplainable (2026-09-02).
  local send_out send_rc
  # Relay rejects any @token that does not resolve to a channel member (introduced by
  # the 2026-09-12 relay upgrade). Pass roster pubkeys explicitly so the @Name text in
  # replies (e.g. a builder ping) is presentation-only instead of a hard failure.
  local -a mention_flags=()
  local m_pub m_name
  if [ -f "$AGENT_ROSTER_FILE" ]; then
    while IFS=$'\t' read -r m_pub m_name; do
      [[ "$reply" == *"@$m_name"* ]] && mention_flags+=("--mention" "$m_pub")
    done < <(awk -F'\t' 'NF>=2{print $1"\t"$2}' "$AGENT_ROSTER_FILE")
  fi
  send_out="$("$BUZZ" messages send --channel "$channel_id" --reply-to "$reply_target" --content "$reply" ${mention_flags[@]+"${mention_flags[@]}"} 2>&1)"
  send_rc=$?

  # The CLI refuses the whole message when an @word would not show as a tag, or a
  # --mention is not a channel member. An agent writing ABOUT mentions, or tagging the
  # owner by the wrong name, would lose its entire reply. Fix what the rejection names,
  # drop the --mention flags and resend, until it sends or there is nothing new to fix.
  retry_reply="$reply"; dropped_flags=0; tries=0
  while [ "$send_rc" -ne 0 ] && [ "$tries" -lt "${MENTION_RETRY_MAX:-8}" ] \
      && printf '%s' "$send_out" | grep -q "channel member\|would not show as"; do
    tries=$((tries + 1))
    fixed="$(fix_rejected_mentions "$retry_reply" "$send_out")"
    [ -n "$fixed" ] || fixed="$retry_reply"
    [ "$fixed" = "$retry_reply" ] && [ "$dropped_flags" = 1 ] && break
    retry_reply="$fixed"; dropped_flags=1
    echo "[$AGENT_NAME worker-$$] send rejected on a mention, retrying: $(printf '%s' "$send_out" | tr '\n' ' ' | cut -c1-200)"
    send_out="$("$BUZZ" messages send --channel "$channel_id" --reply-to "$reply_target" --content "$retry_reply" 2>&1)"
    send_rc=$?
  done
  [ "$send_rc" -eq 0 ] && reply="$retry_reply"
  if [ "$send_rc" -eq 0 ]; then
    # (msg_id was already marked seen at worker start, above.) Record our thread role
    # on first engagement: owner if we started it (engaged via the root message),
    # guest if pulled into an existing thread.
    (
      flock 200
      if ! awk -F'\t' -v r="$root_id" '$1==r{f=1} END{exit !f}' "$THREADS" 2>/dev/null; then
        if [ "$msg_id" = "$root_id" ]; then role="owner"; else role="guest"; fi
        printf '%s\t%s\n' "$root_id" "$role" >> "$THREADS"
      fi
    ) 200>"$THREADS.lock"

    # Apply a hidden context lifecycle directive only after the human-visible reply
    # landed. Fresh is deferred to the next turn; compact runs now, while the worktree
    # and session id are still known.
    case "$watcher_action" in
      fresh)
        reset_thread_session "$root_id"
        mark_fresh_next "$root_id"
        echo "[$AGENT_NAME worker-$$] agent requested fresh next session for $root_id"
        ;;
      mute)
        # Answered, then bowed out: stop watching this thread until re-tagged.
        (
          flock 200
          grep -v "^$root_id" "$THREADS" > "$THREADS.ej" 2>/dev/null && mv "$THREADS.ej" "$THREADS" || true
        ) 200>"$THREADS.lock"
        echo "[$AGENT_NAME worker-$$] agent bowed out of thread $root_id (muted until re-tagged)"
        ;;
      compact)
        sid_for_compact="$new_sid"; [ -z "$sid_for_compact" ] && sid_for_compact="$sid"
        if [ -n "$sid_for_compact" ]; then
          [ -z "$watcher_action_instructions" ] && watcher_action_instructions="Preserve exact file paths, failing commands, errors, decisions, and next steps."
          compact_result="$(compact_session_any "$AGENT_HARNESS" "$root_id" "$sid_for_compact" "$harness_model" "$work_dir" "$watcher_action_instructions")"
          compact_status="$(printf '%s' "$compact_result" | awk -F'\t' '{print $1}')"
          compact_message="$(printf '%s' "$compact_result" | cut -f4-)"
          echo "[$AGENT_NAME worker-$$] agent-requested compact $compact_status for $root_id: $compact_message"
        else
          echo "[$AGENT_NAME worker-$$] agent requested compact for $root_id, but no session id is known"
        fi
        ;;
    esac

    # Set final reaction on thread root based on thread state
    # Remove both status reactions first so only the current one remains (idempotent).
    "$BUZZ" reactions remove --event "$reply_target" --emoji '✅' >/dev/null 2>&1 || true
    "$BUZZ" reactions remove --event "$reply_target" --emoji '💬' >/dev/null 2>&1 || true
    if is_thread_resolved "$reply"; then
      # ✅ = thread resolved (PR link, explicit done, etc.)
      "$BUZZ" reactions add --event "$reply_target" --emoji '✅' >/dev/null 2>&1 || true
      cleanup_worktree "$root_id"
      echo "[$AGENT_NAME worker-$$] completed $msg_id (resolved)"
    else
      # 💬 = waiting for your response (agent finished turn, thread still open)
      "$BUZZ" reactions add --event "$reply_target" --emoji '💬' >/dev/null 2>&1 || true
      # ⏳ = the agent declared a [[WATCHER: wait]] or a background agent-job is
      # still running on this thread, so mark it visibly as waiting-on-task.
      if [ "$watcher_action" = "wait" ] || job_live_for_thread "$root_id"; then
        "$BUZZ" reactions add --event "$reply_target" --emoji '⏳' >/dev/null 2>&1 || true
      fi
      echo "[$AGENT_NAME worker-$$] completed $msg_id (waiting${watcher_action:+, action=$watcher_action})"
    fi

    # Arm (or clear) the stall watch based on how this turn ended. A bare mute
    # (silent bow-out) never reaches here, so muted threads are not stall-watched.
    stall_watch_record "$root_id" "$channel_id" "$reply" "${stall_wait_secs:-0}"

    # Cost reaction (cumulative cents) if the harness reported cost this turn.
    # Remove the previous cost reaction before adding the updated one so only the
    # latest cumulative total shows (prev_cost_cents was captured before add_cost).
    if [ -n "$cost_cents" ] && [ "$cost_cents" != "0" ]; then
      if [ -n "$prev_cost_cents" ] && [ "$prev_cost_cents" != "0" ] && [ "$prev_cost_cents" != "$cost_cents" ]; then
        "$BUZZ" reactions remove --event "$reply_target" --emoji ":${prev_cost_cents}c:" >/dev/null 2>&1 || true
      fi
      "$BUZZ" reactions add --event "$reply_target" --emoji ":${cost_cents}c:" >/dev/null 2>&1 || true
    fi
  else
    # A failed post loses the whole turn's answer, so keep it on disk to recover from.
    mkdir -p "$STATE/failed-posts"
    printf '%s' "$reply" > "$STATE/failed-posts/$msg_id.txt"
    echo "[$AGENT_NAME worker-$$] post failed for $msg_id (rc=$send_rc, ${#reply} chars): $(printf '%s' "$send_out" | tr '\n' ' ' | cut -c1-400)"
    echo "[$AGENT_NAME worker-$$] reply saved to $STATE/failed-posts/$msg_id.txt"
    post_failure_notice "$channel_id" "$reply_target" "$send_out" "$STATE/failed-posts/$msg_id.txt" \
      && stall_delete "$root_id"  # already flagged: a stall alert on top would be wrong
  fi

  # Remove worker pid file + release the per-thread lock
  rm -f "$WORKERS/$msg_id.pid"
  rm -f "$WORKERS/root-$root_id.pid"
}

# Background entry point for worker: releases the slot session lock on every return
# path. An EXIT trap would be cleaner, but macOS /bin/bash 3.2 never fires one set
# inside a backgrounded function. _slot_lock is a subshell global set by worker.
spawn_worker() {
  worker "$@"
  [ -n "${_slot_lock:-}" ] && rm -rf "$_slot_lock"
}

# A summon that links a thread (buzz://message?...&thread=<root>, or id=<root> with no
# thread) is about that thread, but it is its own root in the channel it was posted
# in, so the per-root lock never saw it: a link posted in #general while the linked
# thread's turn was live started a second session that raced the first. Prints the
# first linked root (other than $2, the message's own) that has a live worker.
linked_busy_root() {  # $1=message content $2=own root
  local link r
  for link in $(printf '%s' "$1" | grep -oE 'buzz://message\?[^[:space:]<>()]+'); do
    r="$(printf '%s' "$link" | grep -oE '[?&;]thread=[0-9a-f]+' | head -1 | cut -d= -f2)"
    [ -n "$r" ] || r="$(printf '%s' "$link" | grep -oE '[?&;]id=[0-9a-f]+' | head -1 | cut -d= -f2)"
    [ -n "$r" ] && [ "$r" != "$2" ] || continue
    if [ -f "$WORKERS/root-$r.pid" ] && kill -0 "$(cat "$WORKERS/root-$r.pid" 2>/dev/null)" 2>/dev/null; then
      echo "$r"; return 0
    fi
  done
  return 1
}

# Reap finished workers and enforce max concurrency.
# Counts root-*.pid only: each live worker writes TWO pid files (<msg_id>.pid and
# root-<root_id>.pid), so globbing *.pid double-counted and halved MAX_WORKERS.
# root-*.pid is also the one holding the real worker pid - <msg_id>.pid gets $$,
# which bash does not re-evaluate in a backgrounded function, so it holds the
# watcher's own pid and its staleness check can never fire.
active_worker_count() {
  local count=0
  for pidfile in "$WORKERS"/root-*.pid; do
    [ -f "$pidfile" ] || continue
    pid="$(cat "$pidfile" 2>/dev/null)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      count=$((count + 1))
    else
      rm -f "$pidfile"  # stale pidfile
    fi
  done
  echo "$count"
}

# Salon eligibility pass: for the arbiter's own watcher. Unlike FILTER (which only
# emits messages addressed to us), this emits every unseen message in the channel
# with the explicitly-mentioned roster agent (if any), so the arbiter can decide
# who - if anyone - takes the turn.
SALON_FILTER='
import sys, json, base64
seen = set()
try:
    seen = set(open(sys.argv[1]).read().split())
except Exception:
    pass
me_pub = sys.argv[2]
roster = {}
try:
    for line in open(sys.argv[3]):
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 2:
            roster[parts[0]] = parts[1]
except Exception:
    pass
try:
    msgs = json.load(sys.stdin)
except Exception:
    msgs = []
by_id = {m.get("id", ""): m for m in msgs}

def find_root(m, depth=0):
    if depth > 5:
        return (m.get("id", ""), True)
    root_id = None; reply_to = None
    for tag in m.get("tags", []):
        if len(tag) >= 2 and tag[0] == "e":
            marker = tag[3] if len(tag) > 3 else ""
            if marker == "root": root_id = tag[1]
            elif marker == "reply": reply_to = tag[1]
            elif not marker and reply_to is None: reply_to = tag[1]
    if root_id: return (root_id, True)
    if reply_to:
        parent = by_id.get(reply_to)
        if parent:
            pr, _ = find_root(parent, depth + 1); return (pr, True)
        return (reply_to, True)
    return (m.get("id", ""), False)

for m in msgs:
    mid = m.get("id", ""); pub = m.get("pubkey", ""); c = (m.get("content", "") or "")
    if mid in seen or (me_pub and pub == me_pub):
        continue
    ptags = [t[1] for t in m.get("tags", []) if len(t) >= 2 and t[0] == "p"]
    cl = c.lower()
    explicit = ""
    for p in ptags:
        if p in roster:
            explicit = roster[p]; break
    if not explicit:
        for name in roster.values():
            if ("@" + name) in cl:
                explicit = name; break
    root_id, _ = find_root(m)
    # Thread context (spec: route the NEXT SPEAKER with conversation context, so a
    # topic shift mid-thread moves the turn). Labelled by author kind; the arbiter
    # must reason about agent messages, not treat them as noise.
    thread = sorted((x for x in msgs if find_root(x)[0] == root_id),
                    key=lambda x: x.get("created_at", 0))
    def label(x):
        p = x.get("pubkey", "")
        if p == me_pub: return "agent @" + (roster.get(p) or "arbiter")
        if p in roster: return "agent @" + roster[p]
        return "human " + p[:8]
    upto = thread[:[x.get("id") for x in thread].index(mid) + 1] if mid in [x.get("id") for x in thread] else thread
    ctx = "\n".join(label(x) + ": " + (x.get("content", "") or "")[:600] for x in upto[-12:])
    # Consecutive agent turns since the last human message (loop cap input).
    agent_turns = 0
    for x in reversed(upto):
        if x.get("pubkey", "") in roster or x.get("pubkey", "") == me_pub:
            agent_turns += 1
        else:
            break
    kind = "agent" if (pub in roster or pub == me_pub) else "human"
    # "-" not "" for no explicit mention: bash `read` with IFS=$'\t' collapses an
    # empty field, so an empty `explicit` shifts ctx64 into it and every later
    # field left by one. The arbiter then taps a base64 context blob as an agent
    # name. explicit is empty on the large majority of messages, so this misfires
    # constantly. The caller maps "-" back to empty.
    print("\t".join([mid, base64.b64encode(c.encode()).decode(), root_id, explicit or "-",
                     base64.b64encode(ctx.encode()).decode(), str(agent_turns), kind]))
'

# Salon arbiter pass: process one salon channel's messages. The designated
# arbiter's watcher runs this INSTEAD of the normal filter/worker path for salon
# channels; every other salon member's watcher ignores the channel entirely and
# receives turns via tap records on the blackboard channel (one-winner invariant).
salon_arbiter_pass() {  # $1=salon channel id  $2=messages json
  local cid="$1" msgs="$2"
  local id b64 root_id explicit ctx64 agent_turns author_kind ctx
  local content tap_name tap_depth tap_pub tv rootpid
  while IFS=$'\t' read -r id b64 root_id explicit ctx64 agent_turns author_kind; do
    [ -z "$id" ] && continue
    [ "$explicit" = "-" ] && explicit=""
    [ -f "$WORKERS/$id.pid" ] && continue
    (
      flock 200
      grep -qxF "$id" "$SEEN" 2>/dev/null && exit 0 || exit 1
    ) 200>"$SEEN.lock" && continue
    case "$spawned_roots" in *" $root_id "*) continue ;; esac
    rootpid="$WORKERS/root-$root_id.pid"
    if [ -f "$rootpid" ] && kill -0 "$(cat "$rootpid" 2>/dev/null)" 2>/dev/null; then continue; fi
    while [ "$(active_worker_count)" -ge "$MAX_WORKERS" ]; do sleep 1; done

    content="$(printf '%s' "$b64" | base64 -d 2>/dev/null)"
    ctx="$(printf '%s' "$ctx64" | base64 -d 2>/dev/null)"

    # Loop cap (spec): after SALON_AGENT_TURN_CAP consecutive agent turns, only a
    # human message (or an explicit mention) may continue the chain.
    if [ "$author_kind" = "agent" ] && [ -z "$explicit" ] \
       && [ "${agent_turns:-0}" -ge "${SALON_AGENT_TURN_CAP:-3}" ]; then
      echo "[$AGENT_NAME salon] turn cap ($agent_turns agent turns) - waiting for a human in $root_id"
      ( flock 200; echo "$id" >> "$SEEN" ) 200>"$SEEN.lock"
      continue
    fi

    # Fast path: an explicit roster mention needs no arbiter call (design edge rule).
    tap_name=""; tap_depth=""
    if [ -n "$explicit" ]; then
      tap_name="$explicit"
    elif [ -f "$SALON_ARBITER_SCRIPT" ]; then
      tv="$(python3 "$SALON_ARBITER_SCRIPT" "$content" "$AGENT_NAME" "${AGENT_ROSTER_FILE:-}" "$ctx" "$author_kind" 2>/dev/null)"
      if [ -n "$tv" ]; then
        tap_name="$(printf '%s' "$tv" | python3 -c 'import sys,json;print(json.load(sys.stdin)["who"])' 2>/dev/null)"
        tap_depth="$(printf '%s' "$tv" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("depth","thread"))' 2>/dev/null)"
        echo "[$AGENT_NAME salon] tap $id: $tv"
      elif [ "${SALON_LLM_RUNG:-1}" = "1" ]; then
        # Rung 2 (FR-salon-arbiter-ladder): no Jev verdict -> one-shot harness call.
        tv="$(salon_llm_verdict "$content" "$ctx" "$author_kind")"
        if [ -n "$tv" ]; then
          tap_name="$(printf '%s' "$tv" | python3 -c 'import sys,json;print(json.load(sys.stdin)["who"])' 2>/dev/null)"
          tap_depth="$(printf '%s' "$tv" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("depth","thread"))' 2>/dev/null)"
          echo "[$AGENT_NAME salon] llm tap $id: $tv"
        fi
      fi
    fi

    if [ -z "$tap_name" ]; then
      # Silence floor: nobody talks. Mark seen so we do not re-arbitrate every poll.
      (
        flock 200
        echo "$id" >> "$SEEN"
      ) 200>"$SEEN.lock"
      continue
    fi

    if [ "$tap_name" = "$AGENT_NAME" ]; then
      # The arbiter itself was selected: answer directly.
      spawn_worker "$id" "$cid" "$content" "$root_id" 1 1 "$msgs" "$tap_depth" &
      echo $! > "$rootpid"
      spawned_roots="$spawned_roots$root_id "
    else
      # Silent tap: machine-readable record on the blackboard channel. The selected
      # agent's watcher sees the p-tag (its filter passes it) and answers into the
      # salon thread; every other watcher defers (p-tag names a different agent).
      tap_pub="$(awk -F'\t' -v n="$tap_name" '$2==n{print $1; exit}' "${AGENT_ROSTER_FILE:-/dev/null}" 2>/dev/null)"
      "$BUZZ" messages send --channel "$AGENT_SALON_BLACKBOARD" \
        --content "$SALON_TAP_PREFIX @$tap_name salon=$cid root=$root_id trigger=$id depth=$tap_depth" \
        ${tap_pub:+--mention "$tap_pub"} >/dev/null 2>&1 || true
      echo "[$AGENT_NAME salon] tapped $tap_name for $root_id (depth=$tap_depth)"
      (
        flock 200
        echo "$id" >> "$SEEN"
      ) 200>"$SEEN.lock"
    fi
  done < <(printf '%s' "$msgs" | python3 -c "$SALON_FILTER" "$SEEN" "$BOT_PUB" "${AGENT_ROSTER_FILE:-}")
}

# LLM rung (FR-salon-arbiter-ladder rung 2): when Jev is unavailable, one cheap
# harness call decides the same question. Prints a JSON verdict or nothing; the
# caller applies the same gates (social/low-value -> silence).
salon_llm_verdict() {  # $1=message content  $2=thread context  $3=author kind
  local out prompt result names
  names="$(awk -F'\t' 'NF>=2{printf "@"$2" "}' "${AGENT_ROSTER_FILE:-/dev/null}" 2>/dev/null)"
  out="$(mktemp)"
  # Single-quoted heredoc: the JSON template contains double quotes, and inside a
  # double-quoted assignment they terminate the string early (2026-09-19: rung 2
  # crashed on every call with "command not found" instead of producing a verdict).
  prompt="$(cat <<'SALON_LLM_PROMPT'
You are the arbiter for a Buzz channel where AI agents and humans converse. Pick the best NEXT SPEAKER after the latest message, whoever sent it (human or agent), or nobody.
Reply with ONLY a JSON object, no other text:
{"who": "<agent-name-from-roster>" or "nobody", "why": "asked|correcting|expertise|social|nothing_to_me", "depth": "message|thread|session"}
Rules: route by expertise against the roster, using the thread for topic - a topic shift mid-thread moves the turn to a different agent, and the agent already talking has no claim on the next turn. Choose "nobody" for human-to-human conversation, banter, FYIs, status noise, acknowledgements, restatements, or a completed turn. An agent-authored message needs a higher bar than a human one unless it tags an agent or asks a direct question. When unsure, choose "nobody": wrong silence is cheap, wrong interruption is not.

SALON_LLM_PROMPT
) roster: ${names:-none}
latest message author: ${3:-human}
thread so far:
${2:-(none)}
latest message: $1"
  invoke_harness "$AGENT_HARNESS" "$out" "$prompt" "$AGENT_MODEL" "" "$AGENT_REPO" "" >/dev/null 2>&1 &
  wait_with_timeout $!
  result="$(extract_harness_field "$AGENT_HARNESS" "$out" result)"
  rm -f "$out"
  printf '%s' "$result" | python3 -c '
import sys, json, re
try:
    m = re.search(r"\{.*\}", sys.stdin.read(), re.S)
    v = json.loads(m.group(0))
    if v.get("who") and v.get("why") and v.get("depth"):
        print(json.dumps(v))
except Exception:
    pass' 2>/dev/null
}

# --- What to check each pass ---
# AGENT_STREAM=1: hold one relay subscription open (relay-stream.py) and fetch a channel
# only when it has a new message. AGENT_STREAM=0, or a stream that is down: fetch every
# channel every pass. The stream is only ever a way to skip work, so every SWEEP_INTERVAL
# it is replaced and every channel is fetched anyway.
AGENT_STREAM="${AGENT_STREAM:-0}"
RELAY_STREAM_SCRIPT="${RELAY_STREAM_SCRIPT:-$(cd "$(dirname "$0")" && pwd)/relay-stream.py}"
POLL_INTERVAL="${POLL_INTERVAL:-5}"
SWEEP_INTERVAL="${SWEEP_INTERVAL:-300}"
CHORE_INTERVAL="${CHORE_INTERVAL:-15}"   # stall and job checks while the stream is up
stream_pid=""; stream_ok=0; stream_was=0; stream_next=0
sweep=1; last_sweep=0; last_chores=0; last_retry=0
ev_cid=""; ev_id=""
retry=" "   # channels holding a message we left unseen, or whose fetch failed
live=""     # "root:channel" of spawned workers. A finished turn can make older messages
            # answerable (it starts following the thread), so its channel is checked again.

stream_stop() {
  stream_ok=0
  [ -n "$stream_pid" ] || return 0
  kill "$stream_pid" 2>/dev/null; wait "$stream_pid" 2>/dev/null
  stream_pid=""
}

# Replace the stream with one for these channels. Returns once the relay has confirmed the
# subscription, so a fetch made after this cannot miss anything the stream will not report.
stream_start() {  # $@=channel ids
  local line="" fifo="$STATE/stream.fifo"
  stream_stop
  [ "$SECONDS" -ge "$stream_next" ] || return 1
  rm -f "$fifo"; mkfifo "$fifo" || return 1
  exec 8<>"$fifo"   # read-write, so a dead stream never reads as end-of-file
  python3 "$RELAY_STREAM_SCRIPT" "$@" </dev/null >&8 8<&- 9>&- &
  stream_pid=$!
  read -r -t 10 line <&8
  if [ "$line" = ready ]; then stream_ok=1; return 0; fi
  stream_stop; stream_next=$((SECONDS + 30))
  return 1
}

hold() { case "$retry" in *" $1 "*) ;; *) retry="$retry$1 " ;; esac; }  # $1=channel id

# Sets $due to the channels to fetch this pass. No subprocess when nothing is due.
pick_due() {
  local e pid keep="" cids poll=0
  due=""
  if [ "$stream_ok" = 0 ] || [ $((SECONDS - last_retry)) -ge "$POLL_INTERVAL" ]; then
    poll=1; last_retry=$SECONDS
    for e in $live; do
      pid=""; { read -r pid < "$WORKERS/root-${e%%:*}.pid"; } 2>/dev/null
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then keep="$keep $e"; else hold "${e#*:}"; fi
    done
    live="$keep"
  fi
  if [ "$stream_ok" = 0 ] || [ "$sweep" = 1 ] || [ $((SECONDS - last_sweep)) -ge "$SWEEP_INTERVAL" ]; then
    cids="$(list_channel_ids)"
    sweep=0; last_sweep=$SECONDS; retry=" "
    # An empty list is a relay that did not answer: poll until it does.
    if [ "$AGENT_STREAM" != 1 ] || [ -z "$cids" ]; then stream_stop; else stream_start $cids; fi
    if [ "$stream_ok" != "$stream_was" ]; then
      stream_was=$stream_ok
      [ "$stream_ok" = 1 ] && echo "[$AGENT_NAME] stream up, idle until a message arrives" \
        || echo "[$AGENT_NAME] stream down, polling every ${POLL_INTERVAL}s"
    fi
    due="$cids"
    return
  fi
  [ -n "$ev_cid" ] && due="$ev_cid"
  [ "$poll" = 1 ] || return 0
  for e in $retry; do
    case " $due " in *" $e "*) ;; *) due="$due $e" ;; esac
  done
  retry=" "
}

# Sleep until the stream reports something or a poll interval passes.
wait_for_work() {
  local line=""
  ev_cid=""; ev_id=""
  if [ "$stream_ok" = 0 ]; then sleep "$POLL_INTERVAL"; return; fi
  read -r -t "$POLL_INTERVAL" line <&8
  case "$line" in
    "") kill -0 "$stream_pid" 2>/dev/null || stream_ok=0 ;;
    down) stream_ok=0 ;;
    member) sweep=1 ;;
    *) ev_cid="${line%% *}"; ev_id="${line#* }" ;;
  esac
}

# Main loop: find channels with something to check, spawn workers.
# Boot baseline: suppress pre-existing HISTORY older than BOOT_GRACE only, so a mention
# that arrived just before a restart is NOT swallowed (already-answered recent ones
# stay skipped via the persistent seen list).
KNOWN=""
boot_cutoff=$(( $(date +%s) - BOOT_GRACE ))
for cid in $(list_channel_ids); do
  "$BUZZ" messages get --channel "$cid" 2>/dev/null | python3 -c 'import sys, json
cut = int(sys.argv[1])
try:
    for m in json.load(sys.stdin):
        if m.get("created_at", 0) < cut: print(m.get("id", ""))
except: pass' "$boot_cutoff" >> "$SEEN"
  KNOWN="${KNOWN}${cid}
"
done
"$BUZZ" users set-presence --status online >/dev/null 2>&1 || true
publish_owner_tag
write_channel_map
prune_worktrees
last_prune=$SECONDS
link_waits=" "   # summons queued behind a linked thread, logged once each
cap_waits=" "    # summons held by the turn cap, logged once each
echo "[$AGENT_NAME] up. model=$AGENT_MODEL repo=$AGENT_REPO pub=${BOT_PUB:0:12} workers=0/$MAX_WORKERS channels=$(list_channel_ids | tr '\n' ' ')"

while true; do
  spawned_roots=" "   # roots dispatched THIS poll cycle (space-delimited)
  if [ "$stream_ok" = 0 ] || [ $((SECONDS - last_chores)) -ge "$CHORE_INTERVAL" ]; then
    last_chores=$SECONDS
    [ -s "$STALL" ] && stall_check
    for jf in "$JOBS"/*.job; do
      [ -f "$jf" ] && [ -x "$AGENT_JOB" ] && "$AGENT_JOB" --check
      break
    done
  fi

  # Periodic prune, not just at boot: a long-running watcher never re-checked
  # slots whose PR merged after startup, so threads that resolved post-boot held
  # their slots until the next restart. Cheap in the steady state: one gh pr view
  # per tracked worktree, and the orphan sweep only touches rowless dirs.
  if [ $((SECONDS - last_prune)) -ge "$PRUNE_INTERVAL" ]; then
    last_prune=$SECONDS
    prune_worktrees
  fi

  pick_due
  # Wait if at max worker capacity
  while [ -n "$due" ] && [ "$(active_worker_count)" -ge "$MAX_WORKERS" ]; do
    sleep 2
  done

  for cid in $due; do
    case "$KNOWN" in *"$cid"*) : ;; *) KNOWN="${KNOWN}${cid}
"; echo "[$AGENT_NAME] now watching new channel $cid"; write_channel_map ;; esac

    MSGS="$("$BUZZ" messages get --channel "$cid" 2>/dev/null)"
    [ -z "$MSGS" ] && { hold "$cid"; continue; }
    # The stream can run ahead of the fetch: look once more if the new message is not in it.
    [ "$cid" = "$ev_cid" ] && case "$MSGS" in *"$ev_id"*) ;; *) hold "$cid" ;; esac

    mo=0; is_summon_only "$cid" && mo=1   # summon-only (guest) in this channel?

    # Salon channels bypass the normal path entirely: the designated arbiter's
    # watcher decides every turn; everyone else waits for a blackboard tap.
    # Non-salon channels are byte-for-byte the pre-salon path (AC-salon-flagoff).
    if [ -n "$AGENT_SALON_CHANNELS" ] && is_salon_channel "$cid"; then
      # The arbiter leaves messages unseen for several reasons, so it keeps polling.
      [ "$AGENT_NAME" = "$AGENT_SALON_ARBITER" ] && { salon_arbiter_pass "$cid" "$MSGS"; hold "$cid"; }
      continue
    fi

    while IFS=$'\t' read -r id b64 root_id threaded directly agent_turns; do
      [ -z "$id" ] && continue
      # FILTER only prints unseen messages, so whatever happens to this one below, look at
      # the channel again next poll. That covers every reason for leaving it unseen.
      retry_was="$retry"; hold "$cid"

      # Skip if already being worked on
      [ -f "$WORKERS/$id.pid" ] && continue

      # Skip if already seen (thread-safe check)
      (
        flock 200
        grep -qxF "$id" "$SEEN" 2>/dev/null && exit 0 || exit 1
      ) 200>"$SEEN.lock" && continue

      # Loop cap: untagged peer follow-alongs after AGENT_TURN_CAP consecutive agent
      # turns wait for a human. Explicit direct summons always run so builder ->
      # review -> gatekeeper handoffs do not stall. Left unseen so a human releases it.
      if [ "$directly" != "1" ] && [ "${agent_turns:-0}" -gt "${AGENT_TURN_CAP:-$SALON_AGENT_TURN_CAP}" ]; then
        case "$cap_waits" in *" $id "*) ;; *)
          echo "[$AGENT_NAME] turn cap ($agent_turns agent turns) - holding $id until a human posts in $root_id"
          cap_waits="$cap_waits$id " ;; esac
        retry="$retry_was"   # only a new post can release it, and that wakes us by itself
        continue
      fi

      # Serialize per thread: messages in one thread share a single claude session,
      # and concurrent --resume corrupts it (empty replies). Only one worker per root
      # at a time - both within this poll and across polls while one is still running.
      # Live steering lifts this: each message gets a worker, but they all deliver
      # through the thread's single RPC owner (steer/followUp), never a second pi
      # process on the same session.
      # rootpid is set either way: the spawn below records the worker there, and
      # active_worker_count / stall detection read it under steering too.
      rootpid="$WORKERS/root-$root_id.pid"
      if ! steers "$AGENT_HARNESS"; then
        case "$spawned_roots" in *" $root_id "*) continue ;; esac
        if [ -f "$rootpid" ] && kill -0 "$(cat "$rootpid" 2>/dev/null)" 2>/dev/null; then continue; fi
      fi
      # Queue a summon that links a thread with a live turn: left unseen, it is
      # retried each poll and runs once that turn ends. Logged once per message.
      if busy_link="$(linked_busy_root "$(printf '%s' "$b64" | base64 -d 2>/dev/null)" "$root_id")"; then
        case "$link_waits" in *" $id "*) ;; *)
          echo "[$AGENT_NAME] $id links thread $busy_link, which has a live turn - queued behind it"
          link_waits="$link_waits$id " ;; esac
        continue
      fi

      # Wait if at capacity
      while [ "$(active_worker_count)" -ge "$MAX_WORKERS" ]; do
        sleep 1
      done

      content="$(printf '%s' "$b64" | base64 -d 2>/dev/null)"

      # Salon tap record (posted by the arbiter on the blackboard channel): we were
      # selected to take a turn in a salon channel. Parse it, fetch the trigger
      # message, and spawn the worker against the SALON channel/thread.
      if [ -n "$AGENT_SALON_CHANNELS" ] && printf '%s' "$content" | grep -qF "$SALON_TAP_PREFIX @$AGENT_NAME "; then
          salon_cid="$(printf '%s' "$content" | sed -n 's/.* salon=\([^ ]*\) .*/\1/p')"
          salon_root="$(printf '%s' "$content" | sed -n 's/.* root=\([^ ]*\) .*/\1/p')"
          salon_trigger="$(printf '%s' "$content" | sed -n 's/.* trigger=\([^ ]*\) .*/\1/p')"
          salon_depth="$(printf '%s' "$content" | sed -n 's/.* depth=\([^ ]*\).*/\1/p')"
          if [ -n "$salon_cid" ] && [ -n "$salon_trigger" ]; then
            echo "[$AGENT_NAME salon] taking turn in $salon_cid (root $salon_root, depth ${salon_depth:-thread})"
            salon_msgs="$("$BUZZ" messages get --channel "$salon_cid" 2>/dev/null)"
            salon_content="$(get_msg_by_id "$salon_trigger" "$salon_msgs" | python3 -c 'import sys,json;
try: print(json.load(sys.stdin).get("content",""))
except Exception: pass' 2>/dev/null)"
            [ -z "$salon_content" ] && salon_content="$content"
            ( flock 200; echo "$id" >> "$SEEN" ) 200>"$SEEN.lock"
            spawn_worker "$salon_trigger" "$salon_cid" "$salon_content" "$salon_root" 1 1 "$salon_msgs" "$salon_depth" &
            echo $! > "$WORKERS/root-$salon_root.pid"
            live="$live $salon_root:$salon_cid"
            continue
          else
            echo "[$AGENT_NAME salon] malformed tap record $id: $(printf '%s' "$content" | tr '\n' ' ' | cut -c1-120)"
            ( flock 200; echo "$id" >> "$SEEN" ) 200>"$SEEN.lock"
          fi
      fi

      # Opt-in Jev triage: a printed verdict = high-confidence "ignore" -> mark
      # seen and skip. Empty output (flag off, no key, error, low confidence)
      # = fall through to normal behavior. Jev is an accelerant, never a dependency.
      # Never triage a direct summon: owner @mentions and p-tags must always run.
      if [ "$directly" != "1" ] && [ "${AGENT_JEV_TRIAGE:-0}" = "1" ] && [ -f "$JEV_TRIAGE_SCRIPT" ]; then
        tv="$(python3 "$JEV_TRIAGE_SCRIPT" "$content" "$AGENT_NAME" "${AGENT_ROSTER_FILE:-}" 2>/dev/null)"
        if [ -n "$tv" ]; then
          echo "[$AGENT_NAME] jev triage ignored $msg_id: $tv"
          (
            flock 200
            echo "$id" >> "$SEEN"
          ) 200>"$SEEN.lock"
          continue
        fi
      fi

      # Spawn worker in background; record its pid as the per-thread lock
      spawn_worker "$id" "$cid" "$content" "$root_id" "$threaded" "$directly" "$MSGS" &
      echo $! > "$rootpid"
      spawned_roots="$spawned_roots$root_id "
      live="$live $root_id:$cid"

    done < <(printf '%s' "$MSGS" | python3 -c "$FILTER" "$SEEN" "$OWNER" "$AGENT_NAME" "$THREADS" "$AGENT_PEERS_FILE" "$BOT_PUB" "$mo" "$AGENT_ASSIST_FILE" "${AGENT_THREAD_FOLLOW_PEERS:-}" "${AGENT_ROSTER_FILE:-}")
  done

  wait_for_work
done
