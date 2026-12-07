#!/bin/bash
# Tests for junk-identity-guard.sh. Run: bash hooks/test_junk_identity_guard.sh (HOOK=path overrides)
set -u
HOOK=${HOOK:-$(cd "$(dirname "$0")" && pwd)/junk-identity-guard.sh}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

# A bare "remote", a clone of it with one pushed commit, then local-only commits made per test.
git init -q --bare "$T/remote.git"
git clone -q "$T/remote.git" "$T/repo" 2>/dev/null
G="git -C $T/repo -c user.name=Real -c user.email=real@example.com -c commit.gpgsign=false"
$G checkout -q -b main
$G commit -q --allow-empty -m base && $G push -q origin main 2>/dev/null
cm() { # cm <message> <author email> [committer email]
  GIT_AUTHOR_EMAIL="$2" GIT_COMMITTER_EMAIL="${3:-$2}" git -C "$T/repo" -c user.name=x -c commit.gpgsign=false commit -q --allow-empty -m "$1"
}
reset() { git -C "$T/repo" checkout -q main && git -C "$T/repo" reset -q --hard origin/main && git -C "$T/repo" branch | grep -v main | xargs -r git -C "$T/repo" branch -qD; }
run() { # run <event> <cwd> <command>
  jq -n --arg e "$1" --arg d "$2" --arg c "$3" '{hook_event_name:$e, tool_name:"Bash", tool_input:{command:$c}, cwd:$d}' | bash "$HOOK" 2>"$T/err"
  echo $? > "$T/rc"; }
rc() { cat "$T/rc"; }

run PreToolUse "$T/repo" "git status"
check "a command that is not a push passes silently" '[ "$(rc)" = 0 ] && [ ! -s "$T/err" ]'
run PreToolUse "$T/repo" "git push origin main"
check "a push with nothing new passes silently" '[ "$(rc)" = 0 ] && [ ! -s "$T/err" ]'
cm real-work real@example.com
run PreToolUse "$T/repo" "git push origin main"
check "a real author passes" '[ "$(rc)" = 0 ]'
reset; cm n 12345+x@users.noreply.github.com; cm d a@b.fi
run PreToolUse "$T/repo" "git push"
check "noreply and dotted-domain emails pass" '[ "$(rc)" = 0 ]'

reset; cm one t@t
run PreToolUse "$T/repo" "git push origin main"
check "a t@t author blocks the push (exit 2)" '[ "$(rc)" = 2 ]'
check "the message names the commit, the email and the cause" 'grep -q "t@t" "$T/err" && grep -q "$(git -C $T/repo rev-parse --short HEAD)" "$T/err" && grep -q "GIT_\*" "$T/err"'
reset; GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_EMAIL=real@example.com git -C "$T/repo" -c user.name=x -c commit.gpgsign=false commit -q --allow-empty -m authoronly
run PreToolUse "$T/repo" "git push origin main"
check "a t@t author alone blocks too" '[ "$(rc)" = 2 ]'
reset; cm two real@example.com t@t
run PreToolUse "$T/repo" "git push origin main"
check "a t@t committer alone blocks too" '[ "$(rc)" = 2 ]'
reset; cm z root@localhost
run PreToolUse "$T/repo" "git push"
check "any dotless domain is junk (root@localhost)" '[ "$(rc)" = 2 ]'
reset; cm k t@t; git -C "$T/repo" push -q origin main 2>/dev/null
run PreToolUse "$T/repo" "git push"
check "a junk commit that is already on the remote is not re-flagged" '[ "$(rc)" = 0 ]'

reset; git -C "$T/repo" checkout -q -b other; cm j t@t; git -C "$T/repo" checkout -q main
run PreToolUse "$T/repo" "git push origin main"
check "junk on an unrelated local branch does not block pushing main" '[ "$(rc)" = 0 ]'
run PreToolUse "$T/repo" "git push origin other"
check "pushing that branch by name is blocked" '[ "$(rc)" = 2 ]'
run PreToolUse "$T/repo" "git push origin other:main"
check "a src:dst refspec is checked on its source" '[ "$(rc)" = 2 ]'
run PreToolUse "$T/repo" "git push --all origin"
check "--all checks every local branch" '[ "$(rc)" = 2 ]'
run PreToolUse "$T" "git -C $T/repo push origin other"
check "git -C <dir> push is understood from another cwd" '[ "$(rc)" = 2 ]'
run PreToolUse "$T" "git -C \"$T/repo\" push origin other"
check "a double-quoted -C directory" '[ "$(rc)" = 2 ]'
run PreToolUse "$T" "cd '$T/repo' && git push origin other"
check "a single-quoted cd directory" '[ "$(rc)" = 2 ]'
run PreToolUse "$T" "cd \"$T/repo\" && git push origin other"
check "a double-quoted cd directory" '[ "$(rc)" = 2 ]'
mkdir -p "$T/with space" && git clone -q "$T/remote.git" "$T/with space/r" 2>/dev/null
git -C "$T/with space/r" checkout -q -b main origin/main 2>/dev/null; git -C "$T/with space/r" -c user.name=x -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m sp
run PreToolUse "$T" "cd \"$T/with space/r\" && git push"
check "a directory with a space (quoted) is followed" '[ "$(rc)" = 2 ]'
run PreToolUse "$T" "git -C \"$T/with space/r\" push"
check "a quoted -C directory with a space" '[ "$(rc)" = 2 ]'
run PreToolUse "$T" "cd ./repo && git push origin other"
check "a relative cd is joined to the hook's cwd" '[ "$(rc)" = 2 ]'
HOME_SAVE=$HOME; ln -s "$T/repo" "$T/homelink"; HOME=$T run PreToolUse "$T" "cd ~/homelink && git push origin other"; HOME=$HOME_SAVE
check "a ~ cd is expanded" '[ "$(rc)" = 2 ]'
run PreToolUse "$T/repo" "git push origin other && cd /tmp"
check "a cd AFTER the push does not move the check" '[ "$(rc)" = 2 ]'
run PreToolUse "$T/repo" "git -C /tmp log -1 && git push origin other"
check "a -C on another git command does not move the check" '[ "$(rc)" = 2 ]'
run PreToolUse "$T/repo" "cd \$NOPE && git push origin other"
check "an unresolvable directory falls back to the hook's cwd, never a silent pass" '[ "$(rc)" = 2 ]'
run PreToolUse "$T/repo" "(git push origin 'other')"
check "a ref in quotes and a subshell is still checked" '[ "$(rc)" = 2 ]'
run PreToolUse "$T/repo" "git pushed origin other"
check "git pushed (not push) is not a push" '[ "$(rc)" = 0 ]'
run PreToolUse "$T/repo" "git push origin 'refs/heads/*:refs/heads/*'"
check "a glob refspec neither errors nor crashes" '[ ! -s "$T/err" ] || [ "$(rc)" = 2 ]'
run PreToolUse "$T" "cd $T/repo && git push origin other"
check "a cd before the push is followed (hook cwd elsewhere)" '[ "$(rc)" = 2 ]'
run PreToolUse "$T" "git push"
check "outside a git repo it passes silently" '[ "$(rc)" = 0 ] && [ ! -s "$T/err" ]'
reset
JUNK_EMAIL_RE='^bot@' ; export JUNK_EMAIL_RE; cm q bot@example.fi
run PreToolUse "$T/repo" "git push"
check "JUNK_EMAIL_RE overrides the pattern" '[ "$(rc)" = 2 ]'; unset JUNK_EMAIL_RE

# PostToolUse: the pre-push hook of the push that just ran committed into the real repo.
reset; cm hookjunk t@t
run PostToolUse "$T/repo" "git push origin main"
check "after a push, junk now on the branch is reported (exit 2)" '[ "$(rc)" = 2 ]'
check "the after-push message says the hook of the push that ran did it, and what to clean" 'grep -q "that just ran" "$T/err" && grep -q "Do not push again" "$T/err" && grep -q "Drop the commits" "$T/err"'
run PreToolUse "$T/repo" "git push origin main"
check "the before-push message is the blocking one, not the after-push one" 'grep -q "^Blocked:" "$T/err" && ! grep -q "that just ran" "$T/err"'
run PostToolUse "$T/repo" "git status"
check "after a non-push command: silent" '[ "$(rc)" = 0 ] && [ ! -s "$T/err" ]'
run PreToolUse "$T/repo" ""
check "an empty command passes" '[ "$(rc)" = 0 ]'
# without jq the hook cannot read the command: it must say so (exit 1), not pass the push silently
echo '{"tool_input":{"command":"git push"},"cwd":"/"}' | PATH=/nonexistent /bin/bash "$HOOK" 2>"$T/err"; echo $? > "$T/rc"
check "without jq the hook exits 1 and says the push was not checked" '[ "$(rc)" = 1 ] && grep -q "jq is not installed" "$T/err"'
exit $fail
