#!/usr/bin/env bash
# A reply the CLI refuses over its mentions still posts, with each bad tag fixed. The fake
# CLI refuses in the real one's words. Run: bash test-mention-retry.sh
set -u
cd "$(dirname "$0")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fns="$(sed -n '/^fix_rejected_mentions() {/,/^}/p; /^post_failure_notice() {/,/^}/p' agent-watcher.sh)"
eval "$fns"
# The send + retry block: from the first send up to the success branch.
python3 -c '
import re
s = open("agent-watcher.sh").read()
print(re.search(r"^  send_out=\"\$\(\"\$BUZZ\" messages send --channel.*?(?=^  if \[ \"\$send_rc\" -eq 0 \]; then)", s, re.S | re.M).group(0))' > "$T/block.sh"
# The failure branch: from that if's else to the end of it.
python3 -c '
import re
s = open("agent-watcher.sh").read()
print(re.search(r"^  else\n(    # A failed post loses.*?)^  fi\n", s, re.S | re.M).group(1))' > "$T/failed.sh"
cat > "$T/buzz" <<'FAKE'
#!/usr/bin/env python3
import re, sys
a = sys.argv[1:]
body = a[a.index("--content") + 1]
if "--mention" in a:
    print('{"error":"user_error","message":"mentioned pubkeys are not channel members; add them"}'); sys.exit(1)
text = re.sub(r"```.*?```|`[^`]*`", "", body, flags=re.S)
fixes = []
for tok in dict.fromkeys(re.findall(r"(?<!\w)@[​]*\w+", text)):
    if tok == "@Sam": continue
    if tok.lower() == "@sam": fixes.append("'%s' would not show as a tag; write @Sam" % tok)
    else: fixes.append("mention '%s' does not match a current channel member; write the person's @username, or nostr:npub… for anyone else" % tok)
if fixes:
    print('{"error":"user_error","message":"mention text would not show as tags: %s","retryable":false}' % "; ".join(fixes)); sys.exit(1)
open(sys.argv[0] + ".sent", "w").write(body)
FAKE
chmod +x "$T/buzz"
BUZZ="$T/buzz"; AGENT_NAME=test; channel_id=c; reply_target=r; OWNER=ffff
OWNER_NAME=Sam; OWNER_ALIASES="samdev sam-gh"
fail=0
check() { # name, reply, want sent
  rm -f "$T/buzz.sent"; reply="$2"
  . "$T/block.sh" > "$T/log"
  sent="$(cat "$T/buzz.sent" 2>/dev/null)"
  [ "$send_rc" -eq 0 ] && [ "$sent" = "$3" ] && [ "$reply" = "$sent" ] && return
  echo "FAIL: $1 (rc=$send_rc)"; echo "  want: $3"; echo "  sent: $sent"; tail -2 "$T/log"; fail=1
}
mention_flags=()
check "owner in lowercase"    '**@sam** ready. @sam, see sam@sam.dev' '**@Sam** ready. @Sam, see sam@sam.dev'
check "owner by login"        'review for @samdev' 'review for @Sam'
check "code is left alone"    'run `x @ghost` for @ghost' 'run `x @ghost` for `@ghost`'
check "several at once"       '@sam ask @reviewer about @MainActor' '@Sam ask `@reviewer` about `@MainActor`'
mention_flags=(--mention abc)
check "non-member p-tag too"  'ask @reviewer. cc @reviewer' 'ask `@reviewer`. cc `@reviewer`'

# A rejection with nothing new to fix must stop, not spin, and the thread must hear of it.
cat > "$T/buzz" <<'FAKE'
#!/usr/bin/env bash
case "$*" in *"Reply not posted"*) printf '%s\n' "$*" >> "$0.notice"; exit 0;; esac
echo '{"message":"mention '"'"'@ghost'"'"' does not match a current channel member"}'; exit 1
FAKE
stall_delete() { echo "$1" > "$T/unstalled"; }
STATE="$T"; msg_id=m1; root_id=root1
reply='hi'; mention_flags=()
. "$T/block.sh" > "$T/log"
[ "$send_rc" -ne 0 ] && [ "$(grep -c retrying "$T/log")" -le 1 ] || { echo "FAIL: unfixable rejection should give up after one retry"; cat "$T/log"; fail=1; }
. "$T/failed.sh" > "$T/log"
[ "$(cat "$T/failed-posts/m1.txt")" = hi ] || { echo "FAIL: reply not saved"; fail=1; }
grep -q -- "--mention ffff .*Reply not posted.*failed-posts/m1.txt" "$T/buzz.notice" 2>/dev/null || { echo "FAIL: no failure notice in the thread"; fail=1; }
grep -q '@' "$T/buzz.notice" 2>/dev/null && { echo "FAIL: notice carries an @ that could be refused too"; fail=1; }
[ "$(cat "$T/unstalled" 2>/dev/null)" = root1 ] || { echo "FAIL: stall watch still armed"; fail=1; }
[ "$fail" = 0 ] && echo ok
exit "$fail"
