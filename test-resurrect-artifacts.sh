#!/usr/bin/env bash
# A resurrected thread gets back the .artifacts/ its slot's recycle stashed under
# ~/.buzz/artifacts/<branch>/. Run: bash test-resurrect-artifacts.sh
set -u
cd "$(dirname "$0")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
eval "$(python3 -c '
import re
s = open("agent-watcher.sh").read()
for f in ("stash_artifacts", "restore_artifacts"):
    print(re.search(r"^" + f + r"\(\) \{.*?^\}\n", s, re.S | re.M).group(0))')"
HOME="$T/home"; fail=0
mkdir -p "$T/old/.artifacts" "$T/new/.artifacts"
echo 'echo build' > "$T/old/.artifacts/build.sh"
echo mine > "$T/new/.artifacts/keep.txt"
stash_artifacts "$T/old" "ios/LS/SR-1/x"   # what recycle does to the slot
[ ! -e "$T/old/.artifacts" ] || { echo "FAIL: stash left .artifacts behind"; fail=1; }
restore_artifacts "$T/new" "ios/LS/SR-1/x"
[ -f "$T/new/.artifacts/build.sh" ] || { echo "FAIL: build.sh not restored on resurrect"; fail=1; }
[ "$(cat "$T/new/.artifacts/keep.txt" 2>/dev/null)" = mine ] || { echo "FAIL: restore clobbered an existing file"; fail=1; }
restore_artifacts "$T/none" "never/stashed" && [ ! -e "$T/none" ] || { echo "FAIL: restore with no stash should be a no-op"; fail=1; }
# create_worktree must call it on the resurrect path.
grep -q 'restore_artifacts "$wt_path" "$branch"' agent-watcher.sh || { echo "FAIL: create_worktree does not restore artifacts"; fail=1; }
[ "$fail" = 0 ] && echo ok
exit "$fail"
