#!/usr/bin/env bash
# test_repo_sync.sh: bin/repo-sync and hooks/repo-sync-session.sh against real git repositories in a temp dir.
# Run directly (not under heavy): bash tests/test_repo_sync.sh   (REPO_SYNC_BIN / REPO_SYNC_HOOK override the paths)
set -u
R=$(cd "$(dirname "$0")/.." && pwd)
BIN=${REPO_SYNC_BIN:-$R/bin/repo-sync}
HOOK=${REPO_SYNC_HOOK:-$R/hooks/repo-sync-session.sh}
# the pre-push hook exports GIT_DIR and friends: nothing of the caller's git environment may reach these repos
for v in $(env | sed -n 's/^\(GIT_[A-Za-z_0-9]*\)=.*/\1/p'); do unset "$v"; done
T=$(cd "$(mktemp -d)" && pwd -P)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
export HOME=$T/home GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null; mkdir -p "$HOME"
fail=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fail=1; [ -z "${REPO_SYNC_TEST_FAILFAST:-}" ] || exit 1; }   # FAILFAST: the mutation loop stops at the first failure
alive() { ps -o stat= -p "$1" 2>/dev/null | grep -qv '^Z'; }   # running (a zombie that is not yet reaped is not)
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
G="-c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c init.defaultBranch=main"
g() { git $G "$@"; }

mkdir -p "$T/gits" "$T/remotes" "$T/up"
# mkrepo NAME: a bare remote with one commit, an upstream clone (up/NAME) that makes new commits, a main checkout gits/NAME
mkrepo() {
  git init -q --bare -b main "$T/remotes/$1.git"
  git clone -q "$T/remotes/$1.git" "$T/up/$1" 2>/dev/null
  echo one > "$T/up/$1/a.txt"; g -C "$T/up/$1" add a.txt; g -C "$T/up/$1" commit -q -m one; g -C "$T/up/$1" push -q origin HEAD:main 2>/dev/null
  git clone -q "$T/remotes/$1.git" "$T/gits/$1" 2>/dev/null
}
# advance NAME FILE CONTENT: a new commit on the remote's main
advance() { mkdir -p "$(dirname "$T/up/$1/$2")"; echo "$3" > "$T/up/$1/$2"; g -C "$T/up/$1" add "$2"; g -C "$T/up/$1" commit -q -m "add $2"; g -C "$T/up/$1" push -q origin HEAD:main 2>/dev/null; }
sync() { perl -e 'alarm shift; exec @ARGV' 90 "$BIN" "$@" 2>&1; }   # sync ARGS: stdout+stderr, a hang fails fast
head_of() { git -C "$1" rev-parse HEAD; }

# --- usage
"$BIN" --bogus >/dev/null 2>&1; [ $? = 2 ] && ok "an unknown option exits 2" || bad "an unknown option does not exit 2"
"$BIN" --repo >/dev/null 2>&1; [ $? = 2 ] && ok "--repo without a path exits 2" || bad "--repo without a path does not exit 2"
"$BIN" --all --repo "$T" >/dev/null 2>&1; [ $? = 2 ] && ok "--all with --repo exits 2" || bad "--all with --repo does not exit 2"

# --- clean and behind: fast-forwarded, contents match origin
mkrepo behind; advance behind b.txt two; advance behind a.txt changed
out=$(sync --repo "$T/gits/behind"); rc=$?
check "behind: reported as updated 2 commits" 'echo "$out" | grep -qx "$T/gits/behind: updated 2 commits"'
check "behind: exit 0" '[ $rc = 0 ]'
check "behind: HEAD is origin/main" '[ "$(head_of $T/gits/behind)" = "$(git -C $T/remotes/behind.git rev-parse main)" ]'
check "behind: file contents match origin" '[ "$(cat $T/gits/behind/a.txt)" = changed ] && [ "$(cat $T/gits/behind/b.txt)" = two ]'
check "behind: the summary line counts it" 'echo "$out" | grep -qx "repo-sync: 1 repos: 1 updated, 0 current, 0 skipped"'
out=$(sync --repo "$T/gits/behind")
check "already current: reported current, idempotent" 'echo "$out" | grep -qx "$T/gits/behind: current"'
out=$(sync --repo "$T/gits/behind" --quiet)
check "--quiet prints nothing for a current repo" '[ -z "$out" ]'

# --- dry run changes nothing (and does not fetch)
advance behind c.txt three
before=$(head_of "$T/gits/behind"); refs_before=$(git -C "$T/gits/behind" for-each-ref)
out=$(sync --repo "$T/gits/behind" --dry-run)
check "--dry-run with an unfetched origin reads the old refs: current" 'echo "$out" | grep -qx "$T/gits/behind: current"'
git -C "$T/gits/behind" fetch -q origin
refs_before=$(git -C "$T/gits/behind" for-each-ref)
out=$(sync --repo "$T/gits/behind" --dry-run)
check "--dry-run says would update" 'echo "$out" | grep -qx "$T/gits/behind: would update 1 commits"'
check "--dry-run changed no ref, no file" '[ "$(head_of $T/gits/behind)" = "$before" ] && [ "$(git -C $T/gits/behind for-each-ref)" = "$refs_before" ] && [ ! -e $T/gits/behind/c.txt ]'
out=$(sync --repo "$T/gits/behind"); check "after the dry run the real run updates" 'echo "$out" | grep -qx "$T/gits/behind: updated 1 commits"'

# --- dirty tracked file
mkrepo dirty; advance dirty b.txt x
echo local-edit > "$T/gits/dirty/a.txt"; before=$(head_of "$T/gits/dirty")
out=$(sync --repo "$T/gits/dirty")
check "dirty: skipped: dirty" 'echo "$out" | grep -q "^$T/gits/dirty: skipped: dirty"'
check "dirty: file and HEAD untouched" '[ "$(cat $T/gits/dirty/a.txt)" = local-edit ] && [ "$(head_of $T/gits/dirty)" = "$before" ]'
check "dirty: the fetch happened (origin/main moved)" '[ "$(git -C $T/gits/dirty rev-parse origin/main)" = "$(git -C $T/remotes/dirty.git rev-parse main)" ]'

# --- staged change
mkrepo staged; advance staged b.txt x
echo staged-edit > "$T/gits/staged/a.txt"; git -C "$T/gits/staged" add a.txt; before=$(head_of "$T/gits/staged")
out=$(sync --repo "$T/gits/staged")
check "staged: skipped: dirty" 'echo "$out" | grep -q "^$T/gits/staged: skipped: dirty"'
check "staged: index and HEAD untouched" '[ -n "$(git -C $T/gits/staged diff --cached --name-only)" ] && [ "$(head_of $T/gits/staged)" = "$before" ]'

# --- ahead
mkrepo ahead; echo mine > "$T/gits/ahead/m.txt"; g -C "$T/gits/ahead" add m.txt; g -C "$T/gits/ahead" commit -q -m mine; before=$(head_of "$T/gits/ahead")
out=$(sync --repo "$T/gits/ahead")
check "ahead (nothing to fetch): skipped: ahead" 'echo "$out" | grep -q "^$T/gits/ahead: skipped: ahead"'
advance ahead b.txt x; out=$(sync --repo "$T/gits/ahead")
check "diverged: skipped: diverged" 'echo "$out" | grep -q "^$T/gits/ahead: skipped: diverged"'
check "diverged: HEAD untouched" '[ "$(head_of $T/gits/ahead)" = "$before" ]'

# --- on another branch
mkrepo branch; advance branch b.txt x; git -C "$T/gits/branch" checkout -q -b feature; before=$(head_of "$T/gits/branch"); mainref=$(git -C "$T/gits/branch" rev-parse main)
out=$(sync --repo "$T/gits/branch")
check "other branch: skipped: off-default-branch" 'echo "$out" | grep -q "^$T/gits/branch: skipped: off-default-branch"'
check "other branch: still on it, local main not moved" '[ "$(git -C $T/gits/branch symbolic-ref --short HEAD)" = feature ] && [ "$(git -C $T/gits/branch rev-parse main)" = "$mainref" ] && [ "$(head_of $T/gits/branch)" = "$before" ]'
git -C "$T/gits/branch" checkout -q --detach; out=$(sync --repo "$T/gits/branch")
check "detached HEAD: skipped: off-default-branch" 'echo "$out" | grep -q "^$T/gits/branch: skipped: off-default-branch"'

# --- untracked file in the way
mkrepo untr; advance untr new.txt upstream-content; advance untr other.txt fine
printf 'my precious notes\n' > "$T/gits/untr/new.txt"; cp "$T/gits/untr/new.txt" "$T/untr-copy"; before=$(head_of "$T/gits/untr")
out=$(sync --repo "$T/gits/untr")
check "untracked blocker: skipped: blocked-by-untracked naming the path" 'echo "$out" | grep -q "^$T/gits/untr: skipped: blocked-by-untracked new.txt"'
check "untracked blocker: file still there, identical bytes" 'cmp -s $T/gits/untr/new.txt $T/untr-copy'
check "untracked blocker: HEAD untouched, nothing else written" '[ "$(head_of $T/gits/untr)" = "$before" ] && [ ! -e $T/gits/untr/other.txt ]'
out=$(sync --repo "$T/gits/untr" --dry-run)
check "untracked blocker is also found by --dry-run" 'echo "$out" | grep -q "skipped: blocked-by-untracked new.txt"'
mkrepo ign; advance ign new.txt upstream; echo new.txt > "$T/gits/ign/.git/info/exclude"; echo mine > "$T/gits/ign/new.txt"
out=$(sync --repo "$T/gits/ign")
check "an ignored file in the way is a blocker too" 'echo "$out" | grep -q "skipped: blocked-by-untracked new.txt" && [ "$(cat $T/gits/ign/new.txt)" = mine ]'

# --- operations in progress
mkrepo merging; advance merging b.txt x
echo side > "$T/gits/merging/s.txt"; git -C "$T/gits/merging" checkout -q -b side; g -C "$T/gits/merging" add s.txt; g -C "$T/gits/merging" commit -q -m side; git -C "$T/gits/merging" checkout -q main
g -C "$T/gits/merging" merge -q --no-ff --no-commit side >/dev/null 2>&1
check "fixture: a merge is in progress" '[ -e $T/gits/merging/.git/MERGE_HEAD ]'
out=$(sync --repo "$T/gits/merging")
check "merge in progress: skipped: op-in-progress" 'echo "$out" | grep -q "^$T/gits/merging: skipped: op-in-progress"'
check "merge in progress: still in progress" '[ -e $T/gits/merging/.git/MERGE_HEAD ]'
mkrepo bisecting; advance bisecting b.txt x; git -C "$T/gits/bisecting" bisect start >/dev/null 2>&1
out=$(sync --repo "$T/gits/bisecting")
check "bisect in progress: skipped: op-in-progress" 'echo "$out" | grep -q "skipped: op-in-progress"'
git -C "$T/gits/bisecting" bisect reset >/dev/null 2>&1

# --- origin problems
git init -q -b main "$T/gits/noorigin"; g -C "$T/gits/noorigin" commit -q --allow-empty -m x
out=$(sync --repo "$T/gits/noorigin"); check "no origin: skipped: no-origin" 'echo "$out" | grep -q "^$T/gits/noorigin: skipped: no-origin"'
mkrepo badurl; git -C "$T/gits/badurl" remote set-url origin "$T/does-not-exist.git"
out=$(sync --repo "$T/gits/badurl"); rc=$?
check "fetch failure: reported as fetch-failed, exit 0" 'echo "$out" | grep -q "^$T/gits/badurl: skipped: fetch-failed" && [ $rc = 0 ]'
check "fetch failure: no git error text or URL echoed" '! echo "$out" | grep -q "does-not-exist"'
# no origin/HEAD: the default falls back to main
mkrepo nohead; advance nohead b.txt x; git -C "$T/gits/nohead" remote set-head origin -d >/dev/null 2>&1
out=$(sync --repo "$T/gits/nohead"); check "no origin/HEAD: falls back to main" 'echo "$out" | grep -q "^$T/gits/nohead: updated 1 commits"'
# default branch master, from origin/HEAD
git init -q --bare -b master "$T/remotes/mstr.git"; git clone -q "$T/remotes/mstr.git" "$T/up/mstr" 2>/dev/null
echo 1 > "$T/up/mstr/a"; g -C "$T/up/mstr" add a; g -C "$T/up/mstr" commit -q -m 1; g -C "$T/up/mstr" push -q origin HEAD:master 2>/dev/null
git clone -q "$T/remotes/mstr.git" "$T/gits/mstr" 2>/dev/null; echo 2 > "$T/up/mstr/b"; g -C "$T/up/mstr" add b; g -C "$T/up/mstr" commit -q -m 2; g -C "$T/up/mstr" push -q origin HEAD:master 2>/dev/null
out=$(sync --repo "$T/gits/mstr"); check "default branch master is followed" 'echo "$out" | grep -q "^$T/gits/mstr: updated 1 commits"'

# --- --repo from inside a linked worktree resolves to the main checkout
mkrepo wt; advance wt b.txt x
mkdir -p "$T/wts"; g -C "$T/gits/wt" worktree add -q "$T/wts/wt-feature" -b feature >/dev/null 2>&1
wtbefore=$(head_of "$T/wts/wt-feature")
out=$(sync --repo "$T/wts/wt-feature/.")
check "worktree: the MAIN checkout is the target and is updated" 'echo "$out" | grep -qx "$T/gits/wt: updated 1 commits" && [ -e $T/gits/wt/b.txt ]'
check "worktree: the linked worktree is untouched" '[ "$(head_of $T/wts/wt-feature)" = "$wtbefore" ] && [ ! -e $T/wts/wt-feature/b.txt ]'
mkdir -p "$T/wts/wt-feature/sub"; advance wt c.txt y
out=$(cd "$T/wts/wt-feature/sub" && "$BIN" 2>&1)
check "default is --repo . (from a subdirectory of a worktree)" 'echo "$out" | grep -qx "$T/gits/wt: updated 1 commits"'

# --- not a repo, bare
mkdir -p "$T/plain"; out=$(sync --repo "$T/plain"); check "not a repo: reported, exit 0" 'echo "$out" | grep -q "skipped: not-a-repo"'
out=$(sync --repo "$T/plain" --quiet); check "not a repo, --quiet: silent" '[ -z "$out" ]'
out=$(sync --repo "$T/remotes/wt.git"); check "a bare repo is skipped" 'echo "$out" | grep -q "skipped: bare"'

# --- hooksPath note
mkdir -p "$T/elsewhere/hooks" "$T/gits/wt/.githooks"
git -C "$T/gits/wt" config core.hooksPath "$T/elsewhere/hooks"
out=$(sync --repo "$T/gits/wt"); check "hooksPath outside the repo: a note" 'echo "$out" | grep -qx "  note: hooksPath points at $T/elsewhere/hooks"'
git -C "$T/gits/wt" config core.hooksPath "$T/gits/wt/.githooks"
out=$(sync --repo "$T/gits/wt"); check "hooksPath into the repo's own .githooks: no note" '! echo "$out" | grep -q note:'
git -C "$T/gits/wt" config core.hooksPath ".githooks"
out=$(sync --repo "$T/gits/wt"); check "a relative hooksPath: no note" '! echo "$out" | grep -q note:'
git -C "$T/gits/wt" config core.hooksPath "$T/elsewhere/hooks"; advance wt d.txt z
out=$(sync --repo "$T/gits/wt" --quiet); check "--quiet shows the note under a repo that changed" 'echo "$out" | grep -q "updated 1 commits" && echo "$out" | grep -q "note: hooksPath"'
out=$(sync --repo "$T/gits/wt" --quiet); check "--quiet hides the note under a current repo" '[ -z "$out" ]'
git -C "$T/gits/wt" config --unset core.hooksPath

# --- --all: 3 repos, a worktrees dir (with a linked worktree), a bare repo, a plain dir, a broken fetch in the middle
A=$T/allroot; mkdir -p "$A/worktrees" "$A/plain"
for n in r1 r2 r3; do mkrepo "$n"; mv "$T/gits/$n" "$A/$n"; done
git clone -q --bare "$T/remotes/r1.git" "$A/barerepo" 2>/dev/null
g -C "$A/r1" worktree add -q "$A/worktrees/r1-feat" -b feat >/dev/null 2>&1
git clone -q "$T/remotes/r1.git" "$A/zz-clone-of-r1" 2>/dev/null; rm -rf "$A/zz-clone-of-r1"
advance r1 n.txt 1; advance r3 n.txt 3
git -C "$A/r2" remote set-url origin "$T/does-not-exist.git"
out=$(REPO_SYNC_ROOT=$A sync --all); rc=$?
check "--all: exit 0" '[ $rc = 0 ]'
check "--all: r1 updated" 'echo "$out" | grep -qx "$A/r1: updated 1 commits"'
check "--all: a failed fetch is reported and the run continues to r3" 'echo "$out" | grep -q "^$A/r2: skipped: fetch-failed" && echo "$out" | grep -qx "$A/r3: updated 1 commits"'
check "--all: worktrees dir, bare repo and plain dir are not listed" '! echo "$out" | grep -qE "worktrees|barerepo|plain|r1-feat"'
check "--all: summary counts 3 repos" 'echo "$out" | grep -qx "repo-sync: 3 repos: 2 updated, 0 current, 1 skipped"'
out=$(REPO_SYNC_ROOT=$A sync --all --quiet)
check "--all --quiet: only the skipped repo and a summary" '[ "$(echo "$out" | wc -l | tr -d " ")" = 2 ] && echo "$out" | grep -q "r2: skipped: fetch-failed" && echo "$out" | grep -q "^repo-sync: 3 repos"'
git -C "$A/r2" remote set-url origin "$T/remotes/r2.git"
out=$(REPO_SYNC_ROOT=$A sync --all --quiet); check "--all --quiet: all current: no output at all" '[ -z "$out" ]'
out=$(REPO_SYNC_ROOT=$A sync --all); check "--all: all current: summary only counts" 'echo "$out" | grep -qx "repo-sync: 3 repos: 0 updated, 3 current, 0 skipped"'

# --- hangs: a remote whose fetch blocks is cut by the limit, and nothing it started survives
mkdir -p "$T/bin"
printf '#!/bin/sh\necho $$ >> "%s/hang.pid"\nexec sleep 600\n' "$T" > "$T/bin/git-remote-hang"; chmod +x "$T/bin/git-remote-hang"
mkrepo hang1; mkrepo hang2; advance hang2 b.txt x
git -C "$T/gits/hang1" remote set-url origin hang://x
HA=$T/hangroot; mkdir -p "$HA"; mv "$T/gits/hang1" "$HA/a-hang1"; mv "$T/gits/hang2" "$HA/b-ok"
start=$SECONDS; out=$(PATH="$T/bin:$PATH" REPO_SYNC_FETCH_TIMEOUT=2 REPO_SYNC_ROOT=$HA sync --all); rc=$?
check "hang: the fetch is cut at its limit and reported as a timeout" 'echo "$out" | grep -q "a-hang1: skipped: fetch-failed (timeout)"'
check "hang: the next repo is still synced" 'echo "$out" | grep -qx "$HA/b-ok: updated 1 commits"'
check "hang: took about the fetch limit, not the sleep" '[ $((SECONDS - start)) -lt 15 ] && [ $rc = 0 ]'
sleep 0.3
sleep 0.7
check "hang: the blocked helper is gone" '[ -s $T/hang.pid ] && ! alive $(tail -1 $T/hang.pid) || { cat $T/hang.pid; ps -o pid,ppid,pgid,stat,etime,command -p $(tail -1 $T/hang.pid); false; }'
advance hang2 c.txt y; rm -f "$T/hang.pid"
start=$SECONDS; out=$(PATH="$T/bin:$PATH" REPO_SYNC_FETCH_TIMEOUT=30 REPO_SYNC_TIMEOUT=3 REPO_SYNC_ROOT=$HA sync --all); rc=$?
check "overall limit: cut at the limit, exit 0, says so" '[ $((SECONDS - start)) -lt 15 ] && [ $rc = 0 ] && echo "$out" | grep -q "stopped early (time limit of 3s)"'
sleep 0.7
check "overall limit: the blocked helper is gone" '[ -s $T/hang.pid ] && ! alive $(tail -1 $T/hang.pid)'

# --- the SessionStart hook (the REAL hook script, with the tool under test)
mkrepo hk; advance hk b.txt x
hook() { # hook DIR [ENV=VAL...]: run the real hook from DIR
  local d=$1; shift; (cd "$d" && env REPO_SYNC_BIN="${HOOK_TOOL:-$BIN}" "$@" perl -e 'alarm shift; exec @ARGV' 90 bash "$HOOK" </dev/null 2>"$T/hook.err"); }
out=$(hook "$T/gits/hk"); rc=$?
check "hook: updates the session's repo and prints one line" '[ $rc = 0 ] && [ "$out" = "$T/gits/hk: updated 1 commits" ] && [ -e $T/gits/hk/b.txt ]'
out=$(hook "$T/gits/hk"); check "hook: silent when current" '[ -z "$out" ]'
out=$(hook "$T/plain"); rc=$?; check "hook: silent and exit 0 outside a repo" '[ $rc = 0 ] && [ -z "$out" ]'
# a failing repo-sync never fails the hook
printf '#!/bin/sh\necho boom >&2\nexit 7\n' > "$T/fake-fail"; chmod +x "$T/fake-fail"
out=$(HOOK_TOOL=$T/fake-fail hook "$T/gits/hk" 2>&1); rc=$?
check "hook: a failing repo-sync gives exit 0 and no noise" '[ $rc = 0 ] && [ -z "$out" ]'
mkdir -p "$T/hookcopy"; cp -R "$R/bin" "$R/hooks" "$T/hookcopy/"; rm "$T/hookcopy/bin/repo-sync"
out=$(cd "$T/gits/hk" && env -u REPO_SYNC_BIN PATH=/usr/bin:/bin bash "$T/hookcopy/hooks/repo-sync-session.sh" </dev/null 2>&1); rc=$?
check "hook: no repo-sync anywhere: exit 0, silent" '[ $rc = 0 ] && [ -z "$out" ]'
# the line cap, on the real hook: six lines the hook lets through
printf '#!/bin/sh\nfor i in 1 2 3 4 5 6; do echo "/x/r$i: updated $i commits"; done\n' > "$T/fake-six"; chmod +x "$T/fake-six"
out=$(HOOK_TOOL=$T/fake-six hook "$T/gits/hk" 2>&1)
check "hook: at most 3 lines (the real hook)" '[ "$(echo "$out" | wc -l | tr -d " ")" = 3 ]'

# --- #50a: the hook prints only what changed or needs a decision; the CLI still prints everything
printf '#!/bin/sh\ncat <<X\n/x/a: skipped: off-default-branch (main is not checked out)\n/x/b: skipped: dirty\n/x/c: skipped: fetch-failed (exit 128)\n/x/d: skipped: no-origin\n/x/e: skipped: no-default-branch\n/x/f: skipped: in-use (node, pid 1)\n/x/g: skipped: ahead (1 commits origin lacks)\n/x/h: skipped: op-in-progress\n/x/i: skipped: out-of-time\n/x/j: skipped: symlink\n/x/k: updated 2 commits\n/x/l: skipped: diverged (1 ahead, 1 behind)\n/x/m: skipped: blocked-by-untracked q (ignored)\n/x/n: skipped: merge-failed\nX\n' > "$T/fake-states"; chmod +x "$T/fake-states"
out=$(HOOK_TOOL=$T/fake-states hook "$T/gits/hk" 2>&1); out2=$(HOOK_TOOL=$T/fake-states hook "$T/gits/hk" 2>&1 | head -50)
check "hook: silent for off-default-branch, dirty, fetch-failed, no-origin, no-default-branch, in-use, ahead, op-in-progress, out-of-time, symlink" '! echo "$out" | grep -qE "skipped: (off-default|dirty|fetch-failed|no-origin|no-default|in-use|ahead|op-in-progress|out-of-time|symlink)"'
check "hook: prints updated, diverged, blocked-by-untracked and merge-failed" 'echo "$out" | grep -q "k: updated" && echo "$out" | grep -q "l: skipped: diverged" && echo "$out" | grep -q "m: skipped: blocked-by-untracked" && [ "$(echo "$out" | wc -l | tr -d " ")" = 3 ]'
mkrepo hkoff; advance hkoff b.txt x; git -C "$T/gits/hkoff" checkout -q -b feat
out=$(hook "$T/gits/hkoff"); check "hook: a main checkout on a feature branch: silent" '[ -z "$out" ]'
out=$(sync --repo "$T/gits/hkoff" --quiet); check "CLI --quiet still prints off-default-branch" 'echo "$out" | grep -q "skipped: off-default-branch"'
mkrepo hkdirty; advance hkdirty b.txt x; echo e > "$T/gits/hkdirty/a.txt"
out=$(hook "$T/gits/hkdirty"); check "hook: a dirty main checkout: silent" '[ -z "$out" ]'
mkrepo hkoff2; git -C "$T/gits/hkoff2" remote set-url origin "$T/nope.git"
out=$(hook "$T/gits/hkoff2"); check "hook: a failed fetch: silent" '[ -z "$out" ]'
mkrepo hkblk; advance hkblk new.txt up; echo mine > "$T/gits/hkblk/new.txt"
out=$(hook "$T/gits/hkblk"); check "hook: a blocking untracked file is shown" 'echo "$out" | grep -q "skipped: blocked-by-untracked new.txt"'
mkrepo hkdiv; echo l > "$T/gits/hkdiv/l.txt"; g -C "$T/gits/hkdiv" add l.txt; g -C "$T/gits/hkdiv" commit -q -m l; advance hkdiv b.txt x
out=$(hook "$T/gits/hkdiv"); check "hook: a diverged main is shown" 'echo "$out" | grep -q "skipped: diverged"'

# --- #45: an ignored file or symlink is never deleted when upstream adds a directory (or file) at its path
blocked() { # blocked NAME EXPECT-REGEX: repo-sync ran on gits/NAME, the line shows blocked-by-untracked matching EXPECT, HEAD unchanged
  out=$(sync --repo "$T/gits/$1"); echo "$out" | grep -qE "^$T/gits/$1: skipped: blocked-by-untracked $2" && [ "$(head_of "$T/gits/$1")" = "$before" ]; }
mkrepo ig1; advance ig1 local/readme x; echo local > "$T/gits/ig1/.git/info/exclude"; printf 'local data\n' > "$T/gits/ig1/local"; cp "$T/gits/ig1/local" "$T/ig1-copy"; before=$(head_of "$T/gits/ig1")
check "#45 an ignored file where upstream adds a directory: blocked, marked ignored" 'blocked ig1 "local \(ignored\)"'
check "#45 ... and the ignored file is still a file with the same bytes" '[ -f $T/gits/ig1/local ] && cmp -s $T/gits/ig1/local $T/ig1-copy'
mkrepo ig2; advance ig2 lnk/new x; echo lnk > "$T/gits/ig2/.git/info/exclude"; mkdir -p "$T/outside2"; echo keep > "$T/outside2/f"; ln -s "$T/outside2" "$T/gits/ig2/lnk"; before=$(head_of "$T/gits/ig2")
check "#45 an ignored symlink where upstream adds a directory: blocked" 'blocked ig2 "lnk \(ignored\)"'
check "#45 ... the symlink and its target survive" '[ -L $T/gits/ig2/lnk ] && [ "$(cat $T/outside2/f)" = keep ] && [ ! -e $T/outside2/new ]'
mkrepo ig3; advance ig3 dl/x x; ln -s /nonexistent/target "$T/gits/ig3/dl"; before=$(head_of "$T/gits/ig3")
check "#45 a dangling (untracked) symlink where upstream adds a directory: blocked" 'blocked ig3 "dl"'
check "#45 ... the dangling symlink survives" '[ -L $T/gits/ig3/dl ] && [ "$(readlink $T/gits/ig3/dl)" = /nonexistent/target ]'
mkrepo ig4; advance ig4 d.txt x; ln -s /nonexistent/target "$T/gits/ig4/d.txt"; before=$(head_of "$T/gits/ig4")
check "#51 a dangling symlink at the added path itself: blocked" 'blocked ig4 "d.txt"'
mkrepo ig5; advance ig5 a/b/c.txt x; mkdir -p "$T/gits/ig5/a"; echo mine > "$T/gits/ig5/a/b"; cp "$T/gits/ig5/a/b" "$T/ig5-copy"; before=$(head_of "$T/gits/ig5")
check "#45 a file where a NESTED directory is needed: blocked, naming that component" 'blocked ig5 "a/b"'
check "#45 ... bytes survive" 'cmp -s $T/gits/ig5/a/b $T/ig5-copy'
mkrepo ig6; echo up > "$T/up/ig6/zz"; g -C "$T/up/ig6" add zz; g -C "$T/up/ig6" commit -q -m zz; g -C "$T/up/ig6" push -q origin HEAD:main 2>/dev/null
g -C "$T/up/ig6" rm -q zz; mkdir "$T/up/ig6/zz"; echo y > "$T/up/ig6/zz/y"; g -C "$T/up/ig6" add zz; g -C "$T/up/ig6" commit -q -m "file to dir"; g -C "$T/up/ig6" push -q origin HEAD:main 2>/dev/null
git -C "$T/gits/ig6" pull -q --ff-only 2>/dev/null; git -C "$T/gits/ig6" reset -q --hard HEAD~1; before=$(head_of "$T/gits/ig6")
out=$(sync --repo "$T/gits/ig6"); check "#45 a TRACKED file that upstream turns into a directory is not a blocker" 'echo "$out" | grep -qx "$T/gits/ig6: updated 1 commits" && [ -f $T/gits/ig6/zz/y ]'
if [ -e "$T/CaseProbe" ] || touch "$T/CaseProbe" && [ -e "$T/caseprobe" ]; then
  mkrepo ig7; advance ig7 Notes x; echo mine > "$T/gits/ig7/notes"; before=$(head_of "$T/gits/ig7")
  check "#45 case collision (case-insensitive file system): blocked, bytes kept" 'blocked ig7 "(Notes|notes)" && [ "$(cat $T/gits/ig7/notes)" = mine ]'
  mkrepo ig8; advance ig8 Dir/x x; echo mine > "$T/gits/ig8/dir"; before=$(head_of "$T/gits/ig8")
  check "#45 case collision on a leading component: blocked" 'blocked ig8 "(Dir|dir)" && [ "$(cat $T/gits/ig8/dir)" = mine ]'
else ok "#45 case collision tests skipped (case-sensitive file system)"; fi

# --- #46: a merge is never signalled; there is either no time for it (skip) or it finishes by itself
mkrepo slow; echo 'f*.bin filter=slow' > "$T/up/slow/.gitattributes"; for i in 1 2 3 4 5 6; do echo "$i" > "$T/up/slow/f$i.bin"; done; echo changed > "$T/up/slow/a.txt"
g -C "$T/up/slow" add -A; g -C "$T/up/slow" commit -q -m big; g -C "$T/up/slow" push -q origin HEAD:main 2>/dev/null
git -C "$T/gits/slow" config filter.slow.smudge "sh -c 'sleep 1; cat'"; git -C "$T/gits/slow" config filter.slow.clean cat
old=$(head_of "$T/gits/slow"); new=$(git -C "$T/remotes/slow.git" rev-parse main)
settle() { # wait until HEAD moves (merge done) or 20 s; then say whether the tree is fully old or fully new
  local i; for i in $(seq 1 40); do [ "$(head_of "$1")" = "$new" ] && break; sleep 0.5; done; sleep 0.5; }
out=$(hook "$T/gits/slow" REPO_SYNC_HOOK_LIMIT=3); rc=$?; settle "$T/gits/slow"
check "#46 with too little time left the merge is not started: the tree is fully OLD" '[ "$(head_of $T/gits/slow)" = "$old" ] && [ -z "$(git -C $T/gits/slow status --porcelain)" ] && [ "$(cat $T/gits/slow/a.txt)" = one ] && [ $rc = 0 ]'
out=$(sync --repo "$T/gits/slow" --dry-run); check "#46 ... the repo is not marked dirty afterwards (--dry-run still sees it as behind)" 'echo "$out" | grep -q "would update 1 commits"'
out=$(hook "$T/gits/slow" REPO_SYNC_HOOK_LIMIT=3 REPO_SYNC_MERGE_MARGIN=0); settle "$T/gits/slow"
check "#46 a merge that outlives the hook limit is not killed: the tree ends fully NEW and clean" '[ "$(head_of $T/gits/slow)" = "$new" ] && [ -z "$(git -C $T/gits/slow status --porcelain)" ] && [ "$(cat $T/gits/slow/a.txt)" = changed ] && [ -f $T/gits/slow/f6.bin ]'
out=$(sync --repo "$T/gits/slow"); check "#46 ... and a later run is simply current" 'echo "$out" | grep -qx "$T/gits/slow: current"'
mkrepo slow2; echo 'f*.bin filter=slow' > "$T/up/slow2/.gitattributes"; echo 1 > "$T/up/slow2/f1.bin"; g -C "$T/up/slow2" add -A; g -C "$T/up/slow2" commit -q -m big; g -C "$T/up/slow2" push -q origin HEAD:main 2>/dev/null
git -C "$T/gits/slow2" config filter.slow.smudge "sh -c 'sleep 1; cat'"; git -C "$T/gits/slow2" config filter.slow.clean cat
out=$(REPO_SYNC_TIMEOUT=5 REPO_SYNC_MERGE_MARGIN=30 sync --repo "$T/gits/slow2")
check "#46 out-of-time is reported by the CLI" 'echo "$out" | grep -q "^$T/gits/slow2: skipped: out-of-time"'

# --- #47: nested limits must not orphan a fetch helper that ignores TERM (10 runs each; the race was about one run in three)
printf '#!/bin/sh\ntrap "" TERM\necho $$ >> "%s/hang.pid"\nwhile :; do sleep 1; done\n' "$T" > "$T/bin/git-remote-hang"; chmod +x "$T/bin/git-remote-hang"
mkrepo orph; git -C "$T/gits/orph" remote set-url origin hang://x
leftovers() { ps -Ao pid=,command= | grep -F "$T/" | grep -vE "grep|ps -Ao" | head -5; }
leaks=0 slow=0; for i in 1 2 3 4 5 6 7 8 9 10; do
  s0=$SECONDS; (cd "$T/gits/orph" && PATH="$T/bin:$PATH" env REPO_SYNC_BIN="$BIN" REPO_SYNC_HOOK_LIMIT=1 perl -e 'alarm shift; exec @ARGV' 60 bash "$HOOK" </dev/null >/dev/null 2>&1)
  [ $((SECONDS - s0)) -le 6 ] || slow=$((slow + 1))
  sleep 0.4; l=$(leftovers); if [ -n "$l" ]; then leaks=$((leaks + 1)); echo "  leftover after hook run $i: $l" | head -3; pkill -KILL -f "$T/" 2>/dev/null; fi
done
check "#47 hook limit, TERM-ignoring fetch helper: no process of the fixture remains (10 runs)" '[ $leaks = 0 ]'
check "#47 ... and each run ended at about REPO_SYNC_HOOK_LIMIT (1 s), not at the fetch limit" '[ $slow = 0 ]'
leaks=0; for i in 1 2 3 4 5 6 7 8 9 10; do
  PATH="$T/bin:$PATH" REPO_SYNC_TIMEOUT=1 perl -e 'alarm shift; exec @ARGV' 60 "$BIN" --repo "$T/gits/orph" >/dev/null 2>&1
  sleep 0.4; l=$(leftovers); if [ -n "$l" ]; then leaks=$((leaks + 1)); echo "  leftover after overall-limit run $i: $l" | head -3; pkill -KILL -f "$T/" 2>/dev/null; fi
done
check "#47 overall limit, TERM-ignoring fetch helper: no process of the fixture remains (10 runs)" '[ $leaks = 0 ]'
leaks=0; for i in 1 2 3; do
  PATH="$T/bin:$PATH" REPO_SYNC_FETCH_TIMEOUT=1 perl -e 'alarm shift; exec @ARGV' 60 "$BIN" --repo "$T/gits/orph" >/dev/null 2>&1
  sleep 0.4; l=$(leftovers); if [ -n "$l" ]; then leaks=$((leaks + 1)); pkill -KILL -f "$T/" 2>/dev/null; fi
done
check "#47 per-fetch limit, TERM-ignoring fetch helper: nothing remains" '[ $leaks = 0 ]'

# --- #48: core.sshCommand and the caller's GIT_SSH_COMMAND are honoured; otherwise ssh is told not to prompt
printf '#!/bin/sh\necho "$@" >> "%s/ssh.log"\nexit 1\n' "$T" > "$T/myssh"; chmod +x "$T/myssh"
mkrepo sshc; git -C "$T/gits/sshc" remote set-url origin ssh://host.invalid/x.git; git -C "$T/gits/sshc" config core.sshCommand "$T/myssh"
rm -f "$T/ssh.log"; git -C "$T/gits/sshc" fetch -q origin 2>/dev/null; cp "$T/ssh.log" "$T/ssh.plain" 2>/dev/null; rm -f "$T/ssh.log"
out=$(sync --repo "$T/gits/sshc")
check "#48 core.sshCommand is called exactly as a plain git fetch calls it" '[ -s $T/ssh.plain ] && cmp -s $T/ssh.log $T/ssh.plain'
check "#48 ... the failure is still reported as fetch-failed" 'echo "$out" | grep -q "skipped: fetch-failed"'
mkrepo sshe; git -C "$T/gits/sshe" remote set-url origin ssh://host.invalid/x.git; rm -f "$T/ssh.log"
GIT_SSH_COMMAND="$T/myssh -o FromEnv" sync --repo "$T/gits/sshe" >/dev/null
check "#48 the caller's GIT_SSH_COMMAND is used as it is" 'grep -q FromEnv $T/ssh.log && ! grep -q BatchMode $T/ssh.log'
printf '#!/bin/sh\necho "$@" >> "%s/ssh.log"\nexit 1\n' "$T" > "$T/bin/ssh"; chmod +x "$T/bin/ssh"
mkrepo sshd; git -C "$T/gits/sshd" remote set-url origin ssh://host.invalid/x.git; rm -f "$T/ssh.log"
PATH="$T/bin:$PATH" sync --repo "$T/gits/sshd" >/dev/null
check "#48 with neither, ssh is run with BatchMode=yes" 'grep -q "BatchMode=yes" $T/ssh.log'
rm "$T/bin/ssh"

# --- #49: --all does not follow symlinks and never syncs a repo twice
S=$T/symroot; mkdir -p "$S"; mkrepo sy1; mv "$T/gits/sy1" "$S/two"; mkrepo sy2; mkdir -p "$T/elsewhere"; mv "$T/gits/sy2" "$T/elsewhere/ext"
advance sy1 n.txt 1; advance sy2 n.txt 2
ln -s "$T/elsewhere/ext" "$S/link"; ln -s "$S/two" "$S/two-again"
out=$(REPO_SYNC_ROOT=$S sync --all)
check "#49 a symlink to a repo outside the root is not synced" '[ ! -e $T/elsewhere/ext/n.txt ] && echo "$out" | grep -q "^$S/link: skipped: symlink"'
check "#49 an alias of a repo under the root does not sync it twice" '[ "$(echo "$out" | grep -c "two: updated")" = 1 ] && echo "$out" | grep -q "^$S/two-again: skipped: symlink" && echo "$out" | grep -qx "repo-sync: 3 repos: 1 updated, 0 current, 2 skipped"'
ln -s "$T/plain" "$S/plainlink"; out=$(REPO_SYNC_ROOT=$S sync --all); check "#49 a symlink to a non-repo is ignored silently" '! echo "$out" | grep -q plainlink'

# --- #50b: a checkout another program is using (cwd inside it) is not touched; a shell alone does not count
mkrepo use1; advance use1 b.txt x
( cd "$T/gits/use1" && exec sleep 300 ) & usepid=$!
sleep 0.3; out=$(sync --repo "$T/gits/use1")
check "#50 a process with its cwd in the checkout: skipped: in-use" 'echo "$out" | grep -q "^$T/gits/use1: skipped: in-use" && [ ! -e $T/gits/use1/b.txt ]'
out=$(sync --repo "$T/gits/use1" --dry-run); check "#50 --dry-run reports in-use too" 'echo "$out" | grep -q "skipped: in-use"'
kill $usepid 2>/dev/null; wait $usepid 2>/dev/null
mkfifo "$T/fifo"; exec 8<>"$T/fifo"
( cd "$T/gits/use1" && exec bash -c 'read -r x' <"$T/fifo" ) & shpid=$!
sleep 0.3; out=$(sync --repo "$T/gits/use1")
check "#50 only an interactive shell there: not in use, the update proceeds" 'echo "$out" | grep -qx "$T/gits/use1: updated 1 commits"'
kill $shpid 2>/dev/null; wait $shpid 2>/dev/null; exec 8>&-
mkrepo use2; advance use2 b.txt x; mkdir -p "$T/gits/use2/nested"; g -C "$T/gits/use2" worktree add -q "$T/gits/use2/nested/wt" -b nb >/dev/null 2>&1
( cd "$T/gits/use2/nested/wt" && exec sleep 300 ) & usepid=$!; sleep 0.3
out=$(sync --repo "$T/gits/use2"); check "#50 a process in a linked worktree nested inside the checkout does not count" 'echo "$out" | grep -qx "$T/gits/use2: updated 1 commits"'
kill $usepid 2>/dev/null; wait $usepid 2>/dev/null
mkrepo use3; advance use3 b.txt x; ( cd "$T/gits/use3" && exec sleep 300 ) & usepid=$!; sleep 0.3
out=$(cd "$T/gits/use3" && "$BIN" --repo . 2>&1); check "#50 the caller's own cwd in the checkout does not count (only others do)" 'echo "$out" | grep -q "skipped: in-use"'
kill $usepid 2>/dev/null; wait $usepid 2>/dev/null
mkrepo use4; advance use4 b.txt x; out=$(cd "$T/gits/use4" && "$BIN" --repo . 2>&1); check "#50 ... but the caller itself in the checkout is fine" 'echo "$out" | grep -qx "$T/gits/use4: updated 1 commits"'

# --- #51: guards that had no test
mkrepo rb; advance rb b.txt x
git -C "$T/gits/rb" checkout -q -b topic; echo topic > "$T/gits/rb/a.txt"; g -C "$T/gits/rb" commit -q -am topic
git -C "$T/gits/rb" checkout -q main; echo onmain > "$T/gits/rb/a.txt"; g -C "$T/gits/rb" commit -q -am onmain
git -C "$T/gits/rb" checkout -q topic; g -C "$T/gits/rb" rebase main >/dev/null 2>&1
check "fixture: a rebase is stopped on a conflict" '[ -d $T/gits/rb/.git/rebase-merge ] || [ -d $T/gits/rb/.git/rebase-apply ]'
out=$(sync --repo "$T/gits/rb"); check "#51 a rebase in progress: skipped: op-in-progress" 'echo "$out" | grep -q "^$T/gits/rb: skipped: op-in-progress"'
g -C "$T/gits/rb" rebase --abort >/dev/null 2>&1
mkrepo cp; advance cp b.txt x; git -C "$T/gits/cp" checkout -q -b topic; echo topic > "$T/gits/cp/a.txt"; g -C "$T/gits/cp" commit -q -am topic
git -C "$T/gits/cp" checkout -q main; echo onmain > "$T/gits/cp/a.txt"; g -C "$T/gits/cp" commit -q -am onmain; g -C "$T/gits/cp" cherry-pick topic >/dev/null 2>&1
check "fixture: a cherry-pick is stopped on a conflict" '[ -e $T/gits/cp/.git/CHERRY_PICK_HEAD ]'
out=$(sync --repo "$T/gits/cp"); check "#51 a cherry-pick in progress: skipped: op-in-progress" 'echo "$out" | grep -q "^$T/gits/cp: skipped: op-in-progress"'
mkrepo rv; advance rv b.txt x; echo two > "$T/gits/rv/a.txt"; g -C "$T/gits/rv" commit -q -am two; echo three > "$T/gits/rv/a.txt"; g -C "$T/gits/rv" commit -q -am three; g -C "$T/gits/rv" revert --no-edit HEAD~1 >/dev/null 2>&1
check "fixture: a revert is stopped on a conflict" '[ -e $T/gits/rv/.git/REVERT_HEAD ]'
out=$(sync --repo "$T/gits/rv"); check "#51 a revert in progress: skipped: op-in-progress" 'echo "$out" | grep -q "^$T/gits/rv: skipped: op-in-progress"'
# the caller's git environment (a pre-push hook exports GIT_DIR) must not redirect git to the wrong repo
mkrepo envA; mkrepo envB; advance envB b.txt x
out=$(GIT_DIR="$T/gits/envA/.git" GIT_WORK_TREE="$T/gits/envA" GIT_INDEX_FILE="$T/gits/envA/.git/index" "$BIN" --repo "$T/gits/envB" 2>&1)
check "#51 with GIT_DIR, GIT_WORK_TREE and GIT_INDEX_FILE exported (as a pre-push hook does), the right repo is synced" 'echo "$out" | grep -qx "$T/gits/envB: updated 1 commits" && [ -e $T/gits/envB/b.txt ] && [ ! -e $T/gits/envA/b.txt ]'
# merge-failed: an assume-unchanged file that upstream changes
mkrepo mf; advance mf a.txt upstream-change; git -C "$T/gits/mf" update-index --assume-unchanged a.txt; echo precious > "$T/gits/mf/a.txt"; before=$(head_of "$T/gits/mf")
out=$(sync --repo "$T/gits/mf"); check "#51 a merge git refuses: skipped: merge-failed, the edit and HEAD untouched" 'echo "$out" | grep -q "^$T/gits/mf: skipped: merge-failed" && [ "$(cat $T/gits/mf/a.txt)" = precious ] && [ "$(head_of $T/gits/mf)" = "$before" ]'
# --no-renames: an added path that is a rename target is still looked at
mkrepo rn; g -C "$T/up/rn" mv a.txt renamed.txt; g -C "$T/up/rn" commit -q -m rename; g -C "$T/up/rn" push -q origin HEAD:main 2>/dev/null
echo mine > "$T/gits/rn/renamed.txt"; before=$(head_of "$T/gits/rn")
check "#51 an untracked file at a rename target: blocked" 'blocked rn "renamed.txt" && [ "$(cat $T/gits/rn/renamed.txt)" = mine ]'
# --dry-run leaves the index alone even when a file has a new timestamp (a plain status would refresh and rewrite it)
mkrepo di; advance di b.txt x; touch -t 202001010000 "$T/gits/di/a.txt"; git -C "$T/gits/di" fetch -q origin
idx=$(shasum "$T/gits/di/.git/index"); out=$(sync --repo "$T/gits/di" --dry-run)
check "#51 --dry-run leaves the index byte for byte as it was" 'echo "$out" | grep -q "would update" && [ "$(shasum $T/gits/di/.git/index)" = "$idx" ]'
# --all: a linked worktree that is an immediate child of the root is not a main checkout
W=$T/wtroot; mkdir -p "$W"; mkrepo wr; mv "$T/gits/wr" "$W/wr"; g -C "$W/wr" worktree add -q "$W/wr-linked" -b linked >/dev/null 2>&1
out=$(REPO_SYNC_ROOT=$W sync --all); check "#51 --all: a linked worktree directly under the root is skipped, not synced as itself" '! echo "$out" | grep -q "wr-linked" && echo "$out" | grep -qx "repo-sync: 1 repos: 0 updated, 1 current, 0 skipped"'

# --all: a linked worktree under the root whose main checkout is OUTSIDE the root must not make that main checkout be synced
mkrepo wx; mkdir -p "$T/outmain"; mv "$T/gits/wx" "$T/outmain/wx"; advance wx n.txt 1; W2=$T/wtroot2; mkdir -p "$W2"
g -C "$T/outmain/wx" worktree add -q "$W2/wx-linked" -b linked2 >/dev/null 2>&1
out=$(REPO_SYNC_ROOT=$W2 sync --all); check "#51 --all: a linked worktree whose main checkout is outside the root: nothing is synced" '[ ! -e $T/outmain/wx/n.txt ] && ! echo "$out" | grep -q "outmain" && echo "$out" | grep -qx "repo-sync: 0 repos: 0 updated, 0 current, 0 skipped"'

# hook: the hooksPath note under a repo line that is shown
mkrepo hknote; advance hknote b.txt x; git -C "$T/gits/hknote" config core.hooksPath "$T/elsewhere/hooks"
out=$(hook "$T/gits/hknote"); check "hook: the hooksPath note is shown under an updated line" 'echo "$out" | grep -q "hknote: updated 1 commits" && echo "$out" | grep -qx "  note: hooksPath points at $T/elsewhere/hooks"'
mkrepo hknote2; git -C "$T/gits/hknote2" config core.hooksPath "$T/elsewhere/hooks"; git -C "$T/gits/hknote2" checkout -q -b feat; advance hknote2 b.txt x
out=$(sync --repo "$T/gits/hknote2" --quiet); out2=$(hook "$T/gits/hknote2"); check "hook: the note is not shown under a silent repo line (CLI shows both)" 'echo "$out" | grep -q "note: hooksPath" && [ -z "$out2" ]'

# --- #8: control characters never reach the output (one line per repo)
mkrepo cc; cname=$(printf 'nl\nfoo\033[31m.txt'); advance cc "$cname" x; printf 'mine\n' > "$T/gits/cc/$cname"
out=$(sync --repo "$T/gits/cc"); check "#8 a newline and an ESC in a file name: one line, no control characters" '[ "$(echo "$out" | wc -l | tr -d " ")" = 2 ] && ! printf "%s" "$out" | LC_ALL=C grep -q "$(printf "\033")" && echo "$out" | grep -q "blocked-by-untracked"'
mkdir -p "$T/cc dir"; out=$(sync --repo "$T/cc dir"); check "#8 a plain path with a space is left as it is" 'echo "$out" | grep -q "^$T/cc dir: skipped: not-a-repo"'

# --- the tool does not leave anything of its own behind
check "no stash, no extra branches created in any synced repo" '[ -z "$(git -C $T/gits/behind stash list)" ] && [ "$(git -C $T/gits/behind branch --format=%\(refname:short\))" = main ]'

[ $fail = 0 ] && echo "all tests passed" || { echo "SOME TESTS FAILED"; exit 1; }
