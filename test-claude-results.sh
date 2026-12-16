#!/usr/bin/env bash
# When a background command ends after the final answer, Claude runs another turn. The
# answer must post, not just that last turn. Run: bash test-claude-results.sh
set -u
cd "$(dirname "$0")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
# Stands in for claude: the events of such a run, in whichever format is asked for.
cat > "$T/bin/claude" <<'FAKE'
#!/usr/bin/env bash
last='{"type":"result","subtype":"success","result":"That was just the test finishing.","session_id":"s1","origin":{"kind":"task-notification"}}'
case "$*" in
  *"--output-format stream-json --verbose"*)
    echo '{"type":"system","subtype":"init","session_id":"s1"}'
    echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"narration"}]}}'
    echo '{"type":"result","subtype":"success","result":"THE ANSWER\n\n[[WATCHER: wait ~20m tests]]","session_id":"s1"}' ;;
esac
echo "$last"
FAKE
chmod +x "$T/bin/claude"; PATH="$T/bin:$PATH"
. ./harness-adapters.sh
fail=0
invoke_harness claude "$T/out" hi m "" "$T" sys
got="$(extract_harness_field claude "$T/out" result)"
[ "$got" = "THE ANSWER

That was just the test finishing." ] || { echo "FAIL: posted: $got"; fail=1; }
[ "$(extract_harness_field claude "$T/out" session_id)" = s1 ] || { echo "FAIL: no session id"; fail=1; }
# One result, the usual case, posts unchanged, directive included.
echo '{"type":"result","result":"hi\n[[WATCHER: wait ~5m x]]","session_id":"s2"}' > "$T/out"
[ "$(extract_harness_field claude "$T/out" result)" = "hi
[[WATCHER: wait ~5m x]]" ] || { echo "FAIL: single result changed"; fail=1; }
[ "$fail" = 0 ] && echo ok
exit "$fail"
