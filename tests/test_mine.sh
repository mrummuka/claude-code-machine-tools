#!/usr/bin/env bash
# test_mine.sh: behaviour tests for bin/mine. It plants two orphans (parent pid 1) that carry different
# CLAUDE_CODE_SESSION_ID values, and checks mine lists/kills only the one of "its own" session.
#   tests/test_mine.sh            test bin/mine of this repo ($MINE_BIN overrides)
set -u
BIN=${MINE_BIN:-$(cd "$(dirname "$0")/.." && pwd)/bin/mine}
A=aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa   # "this" session (hex only: mine reads [0-9a-f-]*)
B=bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb   # another session
fail=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fail=1; }
# macOS hides the environment of Apple platform binaries (/bin/sleep, /bin/bash, /usr/bin/perl ...) from `ps -E`,
# so mine cannot attribute those. The test plants an ordinary (non-Apple) process: node, which is also what the
# real leftovers are (browsers, dev servers, adb, node, venv pythons).
NODE=$(command -v node) || { echo "SKIP: node not found (needed to plant a non-Apple process)"; exit 0; }
cleanup() { pkill -f "mine-test-A" 2>/dev/null; pkill -f "mine-test-B" 2>/dev/null; pkill -f "mine-test-K" 2>/dev/null; }
trap cleanup EXIT
plant() { ( env CLAUDE_CODE_SESSION_ID=$1 "$NODE" -e 'setTimeout(function(){},120000)' "$2" >/dev/null 2>&1 & ); }
# double fork: the subshell exits at once, so the process is re-parented to launchd (ppid 1)
plant $A mine-test-A; plant $B mine-test-B; sleep 2
pa=$(pgrep -f "mine-test-A"); pb=$(pgrep -f "mine-test-B")
[ -n "$pa" ] && [ -n "$pb" ] && ok "planted orphans $pa (A) and $pb (B)" || { bad "could not plant orphans"; exit 1; }
[ "$(ps -o ppid= -p "$pa" | tr -d ' ')" = 1 ] && ok "A is an orphan (ppid 1)" || bad "A is not an orphan"

# the default keep pattern: system paths are kept, user software under /usr/local is not
re=$(sed -n "s/^KEEP=\${MINE_KEEP:-'\(.*\)'}\$/\1/p" "$BIN")
[ -n "$re" ] && [[ /usr/bin/perl =~ $re ]] && [[ /System/Library/x =~ $re ]] && [[ /Applications/A.app/x =~ $re ]] && ok "the default pattern keeps system paths and apps" || bad "default pattern misses a system path ($re)"
[[ /usr/local/bin/node =~ $re ]] && bad "the default pattern keeps /usr/local/bin/node" || ok "the default pattern does not keep /usr/local"

out=$(CLAUDE_CODE_SESSION_ID=$A "$BIN" 2>&1)
mine_part=${out%%== other*}
echo "$mine_part" | grep -q "^ *$pa " && ok "lists its own orphan" || bad "own orphan missing"
echo "$mine_part" | grep -q "^ *$pb " && bad "lists another session's orphan as its own" || ok "does not list B as its own"
echo "$out" | grep -q "session bbbbbbbb" && ok "reports B under other sessions" || bad "B not reported under other sessions"

CLAUDE_CODE_SESSION_ID=$A "$BIN" --kill >/dev/null 2>&1
kill -0 "$pa" 2>/dev/null && bad "--kill left A running" || ok "--kill closed A"
kill -0 "$pb" 2>/dev/null && ok "--kill left B alone" || bad "--kill killed another session's process"

# a process matching MINE_KEEP (stands in for a GUI app under /Applications) is listed as kept and survives --kill
plant $A mine-test-K; sleep 2; pk=$(pgrep -f "mine-test-K")
out=$(MINE_KEEP="mine-test-K" CLAUDE_CODE_SESSION_ID=$A "$BIN" --kill 2>&1)
echo "$out" | sed -n '/== kept/,/== other/p' | grep -q "^ *$pk " && ok "a kept process is listed under kept" || bad "kept process not listed under kept"
kill -0 "$pk" 2>/dev/null && ok "--kill left the kept process alone" || bad "--kill killed a kept process"
pkill -f "mine-test-K" 2>/dev/null
( unset CLAUDE_CODE_SESSION_ID; "$BIN" >/dev/null 2>&1 ); [ $? = 2 ] && ok "exits 2 outside a Claude Code shell" || bad "no error without a session id"
[ $fail = 0 ] && echo "all tests passed" || { echo "SOME TESTS FAILED"; exit 1; }
