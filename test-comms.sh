#!/usr/bin/env bash
# Offline tests for comms-restyle.py (the comms layer's gate + restyle core).
# All endpoints are local mock servers; no network, no real keys.
set -u
cd "$(dirname "$0")"

fail() { echo "FAIL: $1"; exit 1; }

# Mock gate (SystemOne) + OpenAI-compatible endpoint. Behavior is driven by
# markers in the client's "state"/draft text.
python3 - <<'PY' &
import json, http.server, time

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/systemone":
            state = body.get("state", "")
            if "[[DELAY]]" in state:
                time.sleep(2)
            if "[[MALFORMED]]" in state:
                self.send_response(200); self.end_headers(); self.wfile.write(b"not json"); return
            choice, conf = "substantive", 0.95
            if "[[TRIVIAL]]" in state:
                choice, conf = "trivial", 0.95
            elif "[[LOWCONF]]" in state:
                conf = 0.3
            data = json.dumps({"answers": {"trivial": {"choice": choice, "confidence": conf}}}).encode()
        elif self.path == "/chat/completions":
            text = "Polished: " + json.dumps(body["messages"])
            data = json.dumps({"choices": [{"message": {"content": text}}]}).encode()
        else:
            self.send_response(404); self.end_headers(); return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(data)

http.server.HTTPServer(("127.0.0.1", 18971), H).serve_forever()
PY
MOCK_PID=$!
trap 'kill $MOCK_PID 2>/dev/null' EXIT
for i in $(seq 1 50); do (exec 3<>/dev/tcp/127.0.0.1/18971) 2>/dev/null && exec 3>&- && break; sleep 0.1; done

run() {  # run <mode> <draft> [thread] [extra env...]
  local mode="$1" draft="$2" thread="${3:-}"; shift 3
  env "COMMS_MODE=$mode" \
      "TYPESAFE_API_URL=http://127.0.0.1:18971/systemone" \
      "COMMS_API_KEY=test-key" \
      "COMMS_RESTYLE_URL=http://127.0.0.1:18971/chat/completions" \
      "COMMS_RESTYLE_MODEL=test-model" \
      "$@" python3 comms-restyle.py "$draft" - 2>/dev/null <<<"$thread"
}

expect_restyled() {  # json should-not-be-empty label
  local v; v="$(printf '%s' "$1" | python3 -c 'import sys,json; print(json.load(sys.stdin)["restyled"] or "")')"
  if [ "$2" = "yes" ]; then [ -n "$v" ] || fail "$3: expected restyle, got: $1"
  else [ -z "$v" ] || fail "$3: expected fail-open raw, got: $v"; fi
}

# 1. Off / bad mode -> fail-open, no calls.
out="$(run bogus "draft" "")"
expect_restyled "$out" no "bad mode"

# 2. Local success: substantive gate -> restyled.
out="$(run local "Found the bug in foo.py, pushing a fix." "")"
expect_restyled "$out" yes "local success"
printf '%s' "$out" | grep -q '"model": "test-model"' || fail "local success should report restyle model"
printf '%s' "$out" | grep -q '"reason": "ok"' || fail "local success reason"

# 3. Trivial ack at high confidence -> skip (post raw, not silence).
out="$(run local "[[TRIVIAL]] on it" "")"
printf '%s' "$out" | grep -q '"skip": true' || fail "trivial ack should skip: $out"
expect_restyled "$out" no "trivial ack"

# 4. Low gate confidence -> fail open.
out="$(run local "[[LOWCONF]] draft" "")"
expect_restyled "$out" no "low confidence"

# 5. Malformed gate output -> fail open.
out="$(run local "[[MALFORMED]] draft" "")"
expect_restyled "$out" no "malformed gate"

# 6. Restyle endpoint down -> fail open.
out="$(env COMMS_MODE=local TYPESAFE_API_URL=http://127.0.0.1:18971/systemone \
  COMMS_API_KEY=test-key COMMS_RESTYLE_URL=http://127.0.0.1:1/chat/completions \
  COMMS_RESTYLE_MODEL=m python3 comms-restyle.py "draft" "" 2>/dev/null)"
expect_restyled "$out" no "restyle down"

# 7. Gate timeout -> fail open (fast).
t0=$(date +%s)
out="$(run local "[[DELAY]] draft" "" COMMS_TIMEOUT=0.3)"
expect_restyled "$out" no "gate timeout"
[ $(( $(date +%s) - t0 )) -le 5 ] || fail "timeout should fire quickly"

# 8. Hosted mode: hosted gate calls an OpenAI-compatible endpoint whose reply is
# not a strict gate verdict -> fail-open (documented contract).
out="$(env COMMS_MODE=hosted COMMS_GATE_URL=http://127.0.0.1:18971/chat/completions \
  COMMS_GATE_MODEL=gate-model COMMS_API_KEY=test-key \
  COMMS_RESTYLE_URL=http://127.0.0.1:18971/chat/completions \
  COMMS_RESTYLE_MODEL=restyle-model python3 comms-restyle.py "draft" "" 2>/dev/null)"
expect_restyled "$out" no "hosted gate malformed is fail-open"

# 9. Thread context is bounded: huge thread -> restyler user content stays small.
thread="$(python3 -c 'import json; print(json.dumps([{"author_name":"u","content":"x"*100000}] * 30))')"
out="$(run local "draft" "$thread")"
expect_restyled "$out" yes "bounded thread still restyles"
sz="$(printf '%s' "$out" | python3 -c 'import sys,json; print(len(json.load(sys.stdin)["restyled"]))')"
[ "$sz" -lt 6000 ] || fail "thread context not bounded (restyler saw $sz chars)"

# 10. Empty draft -> skip, no calls.
out="$(run local "   " "")"
printf '%s' "$out" | grep -q '"skip": true' || fail "empty draft should skip"

echo "comms-restyle: all tests passed"
