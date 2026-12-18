#!/usr/bin/env bash
# The real main loop against a fake relay: an idle watcher fetches nothing, a message wakes
# it, and everything it leaves unseen on purpose is still picked up with no new message.
# Run: bash test-idle-stream.sh
set -u
cd "$(dirname "$0")"
command -v flock >/dev/null || { echo "SKIP: needs flock"; exit 0; }
ROOT=$(mktemp -d); PIDS=""
trap 'kill $PIDS 2>/dev/null; pkill -f "$ROOT" 2>/dev/null; rm -rf "$ROOT"' EXIT

# One sandbox: fake buzz (serves $T/ch/<id>.json, logs calls), fake stream (prints what is
# appended to $T/events), and a worker that marks seen, runs until $T/go-<msg> exists, then
# follows the thread, in the same order the real one does.
start() {  # $1=name $2...=extra env lines
  T="$ROOT/$1"; shift; export T
  mkdir -p "$T/.buzz/agents" "$T/.local/bin" "$T/ch"; cp ./*.sh ./*.py "$T/.buzz/agents/"
  : > "$T/events"; : > "$T/calls"; echo k > "$T/key"; echo peer > "$T/.buzz/agents/peers.txt"
  printf 'peer\tpeer\nme\tbot\n' > "$T/.buzz/agents/roster.tsv"
  echo '[]' > "$T/ch/c1.json"; echo '[]' > "$T/ch/c2.json"
  cat > "$T/.local/bin/buzz" <<'B'
#!/bin/bash
echo "$1 $2 ${4:-}" >> "$T/calls"
case "$1 $2" in
  "channels list") s=; printf '['; for f in "$T"/ch/*.json; do b=${f##*/}; printf '%s{"channel_id":"%s","name":"x"}' "$s" "${b%.json}"; s=,; done; echo ']' ;;
  "messages get") [ -e "$T/fail" ] || cat "$T/ch/$4.json" ;;
esac
B
  printf '#!/bin/bash\necho me\n' > "$T/.local/bin/nak"
  printf '#!/bin/bash\necho check >> "$T/calls"\n' > "$T/job"
  chmod +x "$T/.local/bin/"* "$T/job"
  cat > "$T/stream.py" <<'B'
import os, sys, time
T = os.environ["T"]; open(T + "/subs", "a").write(" ".join(sys.argv[1:]) + "\n")
f = open(T + "/events"); f.seek(0, 2)
if os.path.exists(T + "/nostream"): print("down", flush=True); sys.exit(1)
print("ready", flush=True)
while True:
    l = f.readline()
    if not l: time.sleep(.05); continue
    if l == "die\n": os._exit(1)
    sys.stdout.write(l); sys.stdout.flush()
B
  cat > "$T/worker" <<'B'
worker() {
  echo $$ > "$WORKERS/$1.pid"; echo "$1" >> "$SEEN"; echo "turn $1" >> "$T/calls"
  while [ ! -e "$T/go-$1" ] && [ ! -e "$T/go" ]; do sleep .1; done
  echo "$4 owner" >> "$THREADS"; rm -f "$WORKERS/$1.pid" "$WORKERS/root-$4.pid"
}
B
  awk -v w="$T/worker" '/^# Main loop: find channels/{while((getline l < w)>0) print l} {print}' agent-watcher.sh > "$T/.buzz/agents/agent-watcher.sh"
  { printf 'AGENT_NAME=bot\nAGENT_KEY_FILE=%s/key\nAGENT_REPO=%s\nOWNER=own\nAGENT_MODEL=m\nAGENT_JOB=%s/job\n' "$T" "$T" "$T"
    printf 'AGENT_STREAM=1\nRELAY_STREAM_SCRIPT=%s/stream.py\nPOLL_INTERVAL=1\nCHORE_INTERVAL=2\nSWEEP_INTERVAL=600\n' "$T"
    printf '%s\n' "$@"; } > "$T/e.env"
  HOME="$T" bash "$T/.buzz/agents/agent-watcher.sh" "$T/e.env" > "$T/out" 2>&1 & PIDS="$PIDS $!"
}
post() {  # $1=channel $2=id $3=author $4=content $5=root ("" for none); no stream event
  python3 - "$T/ch/$1.json" "$@" <<'P'
import sys, json, os, time
f, ch, i, pub, text, root = sys.argv[1:]
m = json.load(open(f)); m.append({"id": i, "pubkey": pub, "content": text, "created_at": int(time.time()) + len(m),
  "tags": [["h", ch]] + ([["e", root, "", "root"]] if root else [])})
json.dump(m, open(f + ".t", "w")); os.rename(f + ".t", f)
P
}
event() { echo "$1 $2" >> "$T/events"; }
until_() { local i; for i in $(seq "${N:-100}"); do eval "$1" && return 0; sleep .1; done; return 1; }
has() { grep -q "$1" "$T/calls"; }
ok() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; tail -5 "$T/out" | sed 's/^/    /'; touch "$ROOT/failed"; fi; }
up() { until_ 'grep -q "stream up" "$T/out"'; until_ 'has "messages get c2"'; }
quiet() { sleep 1.5; : > "$T/calls"; }   # let the startup sweep finish, then count from zero

t_main() {
  start main; up; quiet; sleep 3.5
  ok "idle: no subprocess calls at all" '[ ! -s "$T/calls" ]'
  post c1 a1 own "@bot hi" ""; event c1 a1
  ok "a message starts a turn" 'until_ "has \"turn a1\""'
  ok "only its channel is fetched" '! has "messages get c2"'
  post c1 m2 own "@bot more" a1; event c1 m2
  post c1 m3 own "and an untagged one" a1; event c1 m3
  post c2 m4 own "@bot see buzz://message?channel=c1&thread=a1" ""; event c2 m4
  sleep 2
  ok "busy thread and busy linked thread: held" '! has "turn m2" && ! has "turn m4"'
  touch "$T/go-a1"
  ok "held message runs when the turn ends, no new event" 'until_ "has \"turn m2\""'
  touch "$T/go"
  ok "message linking a busy thread runs after it" 'until_ "has \"turn m4\""'
  ok "untagged follow-up sent during the first turn runs" 'until_ "has \"turn m3\""'
  post c2 f1 own "@bot first turn" ""; rm -f "$T/go"; event c2 f1; until_ 'has "turn f1"'
  post c2 f2 own "untagged, thread not followed yet" f1; event c2 f2; sleep 2; touch "$T/go"
  ok "untagged follow-up alone is picked up after the turn" 'until_ "has \"turn f2\""'
  touch "$T/fail"; post c1 m5 own "@bot fetch fails" ""; event c1 m5; sleep 2; rm "$T/fail"
  ok "failed fetch is retried" 'until_ "has \"turn m5\""'
  sleep 2.5   # let the recheck after that turn pass, or it hides a missing retry here
  event c1 m6; sleep .4; post c1 m6 own "@bot late" ""
  ok "event that beats the fetch is retried" 'until_ "has \"turn m6\""'
  echo '[]' > "$T/ch/c3.json"; post c3 n1 own "@bot new channel" ""; echo member >> "$T/events"
  ok "new channel is picked up" 'until_ "has \"turn n1\""'
  ok "and subscribed to" 'tail -1 "$T/subs" | grep -q c3'
}
t_cap() {
  start cap 'SALON_AGENT_TURN_CAP=0'; up; quiet
  post c1 p1 peer "@bot hello" ""; event c1 p1; until_ 'grep -q "turn cap" "$T/out"'; sleep 1.5; : > "$T/calls"; sleep 2.5
  ok "turn cap: held without polling" '[ ! -s "$T/calls" ]'
  touch "$T/go"; post c1 p2 own "go on" p1; event c1 p2
  ok "turn cap: a human post releases it" 'until_ "has \"turn p1\""'
}
t_full() {
  start full 'MAX_WORKERS=1'; up; quiet
  post c1 w1 own "@bot a" ""; event c1 w1; until_ 'has "turn w1"'; post c2 w2 own "@bot b" ""; event c2 w2; sleep 2
  ok "workers full: second message waits" '! has "turn w2"'
  touch "$T/go-w1"; ok "workers full: runs once a worker is free" 'until_ "has \"turn w2\""'
}
t_down() {
  start down; up; quiet; touch "$T/nostream"; echo die >> "$T/events"; until_ 'grep -q "stream down" "$T/out"'
  post c1 d1 own "@bot no event for this" ""
  ok "stream dead: polling finds the message" 'until_ "has \"turn d1\""'
  rm "$T/nostream"; N=450
  ok "stream comes back by itself" 'until_ "[ \$(grep -c \"stream up\" \"$T/out\") -ge 2 ]"'
}
t_deaf() {
  start deaf 'SWEEP_INTERVAL=6'; up; quiet; post c1 s1 own "@bot stream never said" ""
  ok "deaf stream: the sweep finds the message" 'until_ "has \"turn s1\""'
}
t_chores() {
  start chores; up; quiet; mkdir -p "$T/.buzz/agents/bot/jobs"; touch "$T/.buzz/agents/bot/jobs/1.job"
  ok "job check runs while a job exists" 'until_ "has check"'
  printf 'r9\tc1\t1\t0\taGk=\n' > "$T/.buzz/agents/bot/stall.tsv"
  ok "an overdue thread is resumed" 'until_ "has \"turn stall-resume-r9\""'
}
t_off() {
  start off 'AGENT_STREAM=0'; until_ 'has "messages get c2"'; post c1 o1 own "@bot polled" ""
  ok "flag off: polls as before" 'until_ "has \"turn o1\"" && [ ! -e "$T/subs" ]'
}
W=""; for t in ${*:-main cap full down deaf chores off}; do t_$t & W="$W $!"; done; wait $W
grep -lE 'unbound variable|syntax error|command not found' "$ROOT"/*/out && touch "$ROOT/failed"
[ ! -e "$ROOT/failed" ] && echo "all ok"
