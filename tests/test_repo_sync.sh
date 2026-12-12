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
trap 'rm -rf "$T"' EXIT
export HOME=$T/home GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null; mkdir -p "$HOME"
fail=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fail=1; }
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
advance() { echo "$3" > "$T/up/$1/$2"; g -C "$T/up/$1" add "$2"; g -C "$T/up/$1" commit -q -m "add $2"; g -C "$T/up/$1" push -q origin HEAD:main 2>/dev/null; }
sync() { "$BIN" "$@" 2>&1; }          # sync ARGS: stdout+stderr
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
check "hang: the blocked helper is gone" '[ -s $T/hang.pid ] && ! kill -0 $(tail -1 $T/hang.pid) 2>/dev/null'
advance hang2 c.txt y; rm -f "$T/hang.pid"
start=$SECONDS; out=$(PATH="$T/bin:$PATH" REPO_SYNC_FETCH_TIMEOUT=30 REPO_SYNC_TIMEOUT=3 REPO_SYNC_ROOT=$HA sync --all); rc=$?
check "overall limit: cut at the limit, exit 0, says so" '[ $((SECONDS - start)) -lt 15 ] && [ $rc = 0 ] && echo "$out" | grep -q "stopped early (time limit of 3s)"'
sleep 0.3
check "overall limit: the blocked helper is gone" '[ -s $T/hang.pid ] && ! kill -0 $(tail -1 $T/hang.pid) 2>/dev/null'

# --- the SessionStart hook
mkrepo hk; advance hk b.txt x
out=$(cd "$T/gits/hk" && bash "$HOOK" </dev/null 2>"$T/hook.err"); rc=$?
check "hook: updates the session's repo and prints one line" '[ $rc = 0 ] && [ "$out" = "$T/gits/hk: updated 1 commits" ] && [ -e $T/gits/hk/b.txt ]'
out=$(cd "$T/gits/hk" && bash "$HOOK" </dev/null); check "hook: silent when current" '[ -z "$out" ]'
out=$(cd "$T/plain" && bash "$HOOK" </dev/null); rc=$?; check "hook: silent and exit 0 outside a repo" '[ $rc = 0 ] && [ -z "$out" ]'
out=$(cd "$T/gits/hk" && REPO_SYNC_BIN=x bash "$HOOK" </dev/null); check "hook: stdin payload is ignored" '[ $? = 0 ]'
# repo-sync failing (here: not executable) never fails the hook
cp -R "$R/bin" "$R/hooks" "$T/hookcopy" 2>/dev/null || { mkdir -p "$T/hookcopy"; cp -R "$R/bin" "$R/hooks" "$T/hookcopy/"; }
printf '#!/bin/sh\necho boom >&2\nexit 7\n' > "$T/hookcopy/bin/repo-sync"; chmod +x "$T/hookcopy/bin/repo-sync"
out=$(cd "$T/gits/hk" && bash "$T/hookcopy/hooks/repo-sync-session.sh" </dev/null 2>&1); rc=$?
check "hook: a failing repo-sync gives exit 0 and no noise" '[ $rc = 0 ] && [ -z "$out" ]'
rm "$T/hookcopy/bin/repo-sync"
out=$(cd "$T/gits/hk" && PATH=/usr/bin:/bin bash "$T/hookcopy/hooks/repo-sync-session.sh" </dev/null 2>&1); rc=$?
check "hook: no repo-sync anywhere: exit 0" '[ $rc = 0 ]'
printf '#!/bin/sh\nfor i in 1 2 3 4 5 6; do echo line $i; done\n' > "$T/hookcopy/bin/repo-sync"; chmod +x "$T/hookcopy/bin/repo-sync"
out=$(cd "$T/gits/hk" && bash "$T/hookcopy/hooks/repo-sync-session.sh" </dev/null 2>&1)
check "hook: at most 3 lines" '[ "$(echo "$out" | wc -l | tr -d " ")" = 3 ]'
printf '#!/bin/sh\necho $$ > "%s/hookhang.pid"\nexec sleep 600\n' "$T" > "$T/hookcopy/bin/repo-sync"
start=$SECONDS; out=$(cd "$T/gits/hk" && REPO_SYNC_HOOK_LIMIT=2 bash "$T/hookcopy/hooks/repo-sync-session.sh" </dev/null 2>&1); rc=$?
check "hook: a hanging repo-sync is cut at the hook's limit, exit 0" '[ $rc = 0 ] && [ $((SECONDS - start)) -lt 15 ]'
sleep 0.3; check "hook: the hung process is gone" '! kill -0 $(cat $T/hookhang.pid) 2>/dev/null'

# --- the tool does not leave anything of its own behind
check "no stash, no extra branches created in any synced repo" '[ -z "$(git -C $T/gits/behind stash list)" ] && [ "$(git -C $T/gits/behind branch --format=%\(refname:short\))" = main ]'

[ $fail = 0 ] && echo "all tests passed" || { echo "SOME TESTS FAILED"; exit 1; }
