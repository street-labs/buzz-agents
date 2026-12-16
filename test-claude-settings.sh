#!/usr/bin/env bash
# AGENT_CLAUDE_SETTINGS reaches `claude --settings` intact on both launch paths, and
# is absent when unset. Uses a fake claude; spends no model turns.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
printf '#!/bin/sh\nprintf "%%s\\n" "$@"\n' > "$tmp/claude"; chmod +x "$tmp/claude"
export PATH="$tmp:$PATH"
. "$here/harness-adapters.sh"
json='{"enabledPlugins":{"a b@c":false}}'
fail=0
ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2'"; fail=1; fi; }
after() { grep -A1 -x -- --settings | tail -1; }

steer_cmd() { python3 -c '
import sys; sys.path.insert(0, sys.argv[1])
from pi_rpc_owner import ClaudeOwner
o = ClaudeOwner.__new__(ClaudeOwner); o.model = o.system_prompt = o.session_id = ""
print("\n".join(o.command()))' "$here"; }

export AGENT_CLAUDE_SETTINGS="$json"
invoke_claude "$tmp/out" hi m "" "$tmp" sys;    ok "one-shot" "$(after < "$tmp/out")" "$json"
invoke_claude "$tmp/out" hi m sid1 "$tmp" sys;  ok "one-shot resume" "$(after < "$tmp/out")" "$json"
ok "live steering" "$(steer_cmd | after)" "$json"
unset AGENT_CLAUDE_SETTINGS
invoke_claude "$tmp/out" hi m "" "$tmp" sys;    ok "unset one-shot" "$(grep -c -x -- --settings "$tmp/out")" 0
ok "unset steering" "$(steer_cmd | grep -c -x -- --settings)" 0
exit $fail
