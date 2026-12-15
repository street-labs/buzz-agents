#!/usr/bin/env bash
# claim-agent.py signing, config write and relay calls, plus the watcher's use of the tag.
# Throwaway keys and a fake local relay only. Run: bash test-claim-agent.sh
set -u
cd "$(dirname "$0")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

python3 - "$T" <<'PY' || fail "claim-agent.py"
import contextlib, hashlib, http.server, importlib.util, io, json, os, sys, threading
T = sys.argv[1]
spec = importlib.util.spec_from_file_location("claim", "claim-agent.py")
c = importlib.util.module_from_spec(spec); sys.dont_write_bytecode = True; spec.loader.exec_module(c)

# Published vectors: NIP-OA (owner secret 1, agent secret 2) and NIP-19.
owner, bot = c.pubkey(1), c.pubkey(2)
assert owner == "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
assert bot == "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"
cond = "kind=1&created_at<1713957000"
assert c.tag_digest(bot, cond).hex() == "08cdecd55af4c28d3801fd69615dcf5cc04fab3bc134b38a840bf157197069a6"
vec = "8b7df2575caf0a108374f8471722b233c53f9ff827a8b0f91861966c3b9dd5cb2e189eae9f49d72187674c2f5bd244145e10ff86c9f257ffe65a1ee5f108b369"
assert c.verify(owner, c.tag_digest(bot, cond), vec)
nsec = "nsec1vl029mgpspedva04g90vltkh6fvh240zqtv9k0t9af8935ke9laqsnlfe5"
assert "%064x" % c.parse_secret(nsec) == "67dea2ed018072d675f5415ecfaed7d2597555e202d85b3d65ea4e58d2d92ffa"
for bad in ("", "0" * 64, "f" * 64, nsec[:-1] + "q", "npub1abc"):
    try: c.parse_secret(bad)
    except ValueError as e: assert not bad or bad not in str(e)
    else: raise AssertionError("accepted bad key")

tag = c.make_tag(1, bot)
assert c.check_tag(tag, bot, owner) is None
flip = tag[:-3] + ("0" if tag[-3] != "0" else "1") + tag[-2:]
for t, b, o in ((flip, bot, owner), (tag, c.pubkey(3), owner), (tag, bot, c.pubkey(3)),
                ("nope", bot, owner), ("[]", bot, owner), (json.dumps(["auth", owner, cond, vec]), bot, owner)):
    assert c.check_tag(t, b, o), "accepted bad tag: " + t

# claim() against a fake relay that stores events and checks the sign-in proof.
store, seen, drop = [], [], []
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        p = json.loads(c.base64.b64decode(self.headers["Authorization"][6:]))
        tags = dict(p["tags"])
        assert p["pubkey"] == owner and c.verify(owner, bytes.fromhex(p["id"]), p["sig"])
        assert tags["payload"] == hashlib.sha256(body).hexdigest() and tags["u"].endswith(self.path)
        seen.append(self.path)
        if self.path == "/events":
            if not drop: store.append(json.loads(body))
            out = {"accepted": True}
        else: out = store
        out = json.dumps(out).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
srv = http.server.HTTPServer(("127.0.0.1", 0), H); threading.Thread(target=srv.serve_forever, daemon=True).start()
open(T + "/bot.key", "w").write("%064x\n" % 2)
env = T + "/a.env"
before = 'AGENT_NAME="demo"\nAGENT_KEY_FILE="%s/bot.key"\nOWNER="%s"\nBUZZ_RELAY_URL="http://127.0.0.1:%d"\n# last\n' % (T, owner, srv.server_port)
open(env, "w").write(before); os.chmod(env, 0o600)
sys.stdin = type("Tty", (), {"isatty": lambda s: True})()
def run(key):
    c.getpass.getpass = lambda *_: key
    out = io.StringIO()
    try:
        with contextlib.redirect_stdout(out): c.main([env])
    except SystemExit as e: return out.getvalue() + str(e), True
    return out.getvalue(), False

out, failed = run("%064x" % 3)
assert failed and "not OWNER" in out and not seen and open(env).read() == before, out
drop.append(1); out, failed = run("%064x" % 1)
assert failed and "does not return it" in out and open(env).read() == before, out
drop.clear(); seen.clear(); out, failed = run("%064x" % 1)
assert not failed and "published" in out and "%064x" % 1 not in out, out
rec = store[0]
assert rec["kind"] == 30177 and rec["tags"] == [["d", bot]] and json.loads(rec["content"])["respond_to"] == "owner-only"
assert c.verify(owner, bytes.fromhex(rec["id"]), rec["sig"])
lines = open(env).read().splitlines()
assert lines[3].startswith("AGENT_AUTH_TAG='[") and lines[-1] == "# last" and len(lines) == 6, lines
assert os.stat(env).st_mode & 0o777 == 0o600
seen.clear(); out, failed = run("%064x" % 1)
assert not failed and "left as it is" in out and "/events" not in seen
assert open(env).read().count("AGENT_AUTH_TAG=") == 1
print(tag, file=open(T + "/tag", "w"))
PY

# Watcher: a good tag reaches the CLI and is published once; a bad or inherited one does not.
mkdir -p "$T/.buzz/agents" "$T/bin"; cp ./*.sh ./*.py "$T/.buzz/agents/"
OWNER_PUB=79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798
BOT=c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5
cat > "$T/bin/buzz" <<EOF
#!/usr/bin/env bash
echo "tag=\${BUZZ_AUTH_TAG:-none} \$*" >> "$T/calls"
case "\$*" in
  "users get --name"*) [ -f "$T/claimed" ] && echo '[{"pubkey":"$BOT","verification":"verified"}]' || echo '[]' ;;
  "users get"*) echo '[{"pubkey":"$BOT","display_name":"Demo Bot"}]' ;;
  "users set-profile"*) touch "$T/claimed"; echo '{}' ;;
  *) echo '[]' ;;
esac
EOF
printf '#!/bin/sh\necho %s\n' "$BOT" > "$T/bin/nak"; chmod +x "$T/bin/buzz" "$T/bin/nak"
start() {  # $1=AGENT_AUTH_TAG line; runs the watcher until it is up
  printf 'PATH="%s/bin:$PATH"\nAGENT_NAME=demo\nAGENT_KEY_FILE=%s/bot.key\nAGENT_REPO=%s\nOWNER=%s\nAGENT_MODEL=smoke\n%s\n' "$T" "$T" "$T" "$OWNER_PUB" "$1" > "$T/w.env"
  : > "$T/calls"
  HOME="$T" BUZZ_AUTH_TAG=inherited bash "$T/.buzz/agents/agent-watcher.sh" "$T/w.env" > "$T/out" 2>&1 & pid=$!
  for _ in $(seq 60); do grep -q '\] up\.' "$T/out" && break; sleep 0.25; done
  kill "$pid" 2>/dev/null; pkill -P "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  grep -q '\] up\.' "$T/out" || { cat "$T/out"; fail "watcher did not start"; }
  ! grep -q 'tag=inherited' "$T/calls" || fail "used another agent's tag"
}
TAG="$(cat "$T/tag")"
start "AGENT_AUTH_TAG='$TAG'"
grep -qF "tag=$TAG users set-profile --name Demo Bot" "$T/calls" || { cat "$T/calls"; fail "tag not published"; }
start "AGENT_AUTH_TAG='$TAG'"
grep -q 'set-profile' "$T/calls" && fail "republished a profile that already has the tag"
rm -f "$T/claimed"
start "AGENT_AUTH_TAG='[\"auth\",\"$OWNER_PUB\",\"\",\"00\"]'"
grep -q 'running unclaimed' "$T/out" || fail "bad tag not reported"
grep -v '^tag=none' "$T/calls" | grep -q . && fail "bad tag reached the CLI"
start ""
grep -q 'set-profile' "$T/calls" && fail "unclaimed agent touched its profile"
echo ok
