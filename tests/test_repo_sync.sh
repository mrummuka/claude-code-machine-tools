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
leftovers() { ps -Ao pid=,command= | grep -F "$T/" | grep -F "${1:-$T/}" | grep -vE "grep|ps -Ao" | head -5; }   # leftovers [TEXT]: this run's processes (with TEXT in the command line)
gone() { local i; for i in $(seq 1 100); do [ -z "$(leftovers "$@")" ] && return 0; sleep 0.1; done; return 1; }   # what was KILLed needs a moment to be reaped; what was not is still there after 10 s
until_file() { local i; for i in $(seq 1 400); do [ -s "$1" ] && return 0; sleep 0.1; done; return 1; }   # a helper wrote its pid into FILE (40 s at most: never ready is a failure)
# above PID: the processes above PID, nearest first, as "pid name". The tool's own are found by this parent chain, never by their command lines.
above() { ps -Ao pid=,ppid=,comm= | awk -v p="$1" '{ q = $1; up[q] = $2; n = $3; sub(/.*\//, "", n); name[q] = n } END { while ((p = up[p]) > 1) print p, name[p] }'; }
# tool_pid WHICH HELPER: the process of the run HELPER (a fetch helper) belongs to: the fetch's own limit (fetchlimit), the subshell around
# it (sub), the inner bash (inner), the outermost limit (outer). Nothing when the chain is not perl, bash, bash, perl.
tool_pid() {
  above "$2" | awk -v w="$1" '!n && $2 !~ /^perl/ { next } { pid[++n] = $1; name[n] = $2 }
    END { if (name[1] ~ /^perl/ && name[2] == "bash" && name[3] == "bash" && name[4] ~ /^perl/) print pid[w == "fetchlimit" ? 1 : w == "sub" ? 2 : w == "inner" ? 3 : 4] }'; }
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

# --- hangs: a remote whose fetch blocks is cut by the limit, and nothing it started survives (#57: the helper must have started)
# A limit that is reached for real is slow, so the three runs that do it (the fetch's limit, the overall limit, the overall limit after a
# TERM) go in the background here, each with its own repo and pid file, and are looked at further down (real_done). Every other case lets
# the limit "fire" by sending its process the ALRM that alarm() would send, once the helper is known to run. Which limit ended a run is told
# by what it reports: the other limit is set so that it would come next and report something else.
mkdir -p "$T/bin" "$T/tmp" "$T/tmp1"
# Alarms.pm notes every alarm a perl sets in $ALARMS, with the command that perl goes on to limit: a limit that fires at another
# value than the one asked for is seen in what was set, without timing it.
mkdir -p "$T/alarms"
cat >"$T/alarms/Alarms.pm" <<'PM'
package Alarms;
BEGIN { *CORE::GLOBAL::alarm = sub { if (open my $h, '>>', $ENV{ALARMS}) { my $c = "@ARGV"; $c =~ s/\s+/ /g; print $h "$_[0] $c\n"; close $h } CORE::alarm($_[0]) } }
1;
PM
# alarms FILE: the values of repo-sync's own limits in FILE, the overall ones (around "bash repo-sync") and the fetches'
alarms() { awk '$2 == "bash" { o[$1] = 1; next } / fetch --quiet origin$/ { f[$1] = 1 } END { s = "overall"; for (v in o) s = s " " v; s = s ", fetch"; for (v in f) s = s " " v; print s }' "$1"; }
printf '#!/bin/sh\necho $$ >> "${HANGPID:-%s/hang.pid}"\nexec sleep 600\n' "$T" > "$T/bin/git-remote-hang"; chmod +x "$T/bin/git-remote-hang"
# the stubborn one ignores the signals. Its URL (hang2://NAME) is in its command line, so the leftovers of one run can be told from another's.
printf '#!/bin/sh\ntrap "" TERM INT HUP\necho $$ >> "${HANGPID:-%s/hang.pid}"\nwhile :; do sleep 1; done\n' "$T" > "$T/bin/git-remote-hang2"; chmod +x "$T/bin/git-remote-hang2"
mkrepo hang1; mkrepo hang2; advance hang2 b.txt x; mkrepo hang3; mkrepo hang4
git -C "$T/gits/hang1" remote set-url origin hang://hang1; git -C "$T/gits/hang3" remote set-url origin hang2://hang3; git -C "$T/gits/hang4" remote set-url origin hang2://hang4
HA=$T/hangroot; mkdir -p "$HA"; mv "$T/gits/hang1" "$HA/a-hang1"; mv "$T/gits/hang2" "$HA/b-ok"
( export ALARMS="$T/real1.alarms" PERL5OPT="-I$T/alarms -MAlarms"; PATH="$T/bin:$PATH" HANGPID=$T/real1.pid REPO_SYNC_FETCH_TIMEOUT=6 REPO_SYNC_TIMEOUT=30 REPO_SYNC_ROOT=$HA sync --all > "$T/real1.out" 2>&1; echo $? > "$T/real1.rc" ) & real1=$!
( export ALARMS="$T/real2.alarms" PERL5OPT="-I$T/alarms -MAlarms"; PATH="$T/bin:$PATH" HANGPID=$T/real2.pid REPO_SYNC_FETCH_TIMEOUT=30 REPO_SYNC_TIMEOUT=8 sync --repo "$T/gits/hang3" > "$T/real2.out" 2>&1; echo $? > "$T/real2.rc" ) & real2=$!
( # TERM to repo-sync's own process only (not its group): it defers to the limit, which tears everything down at its alarm
  export ALARMS="$T/real3.alarms" PERL5OPT="-I$T/alarms -MAlarms"
  perl -e 'setpgrp(0, 0); $SIG{INT} = $SIG{QUIT} = "DEFAULT"; exec @ARGV' env HANGPID="$T/real3.pid" TMPDIR="$T/tmp1" PATH="$T/bin:$PATH" REPO_SYNC_TIMEOUT=8 "$BIN" --repo "$T/gits/hang4" >/dev/null 2>&1 & p=$!
  if until_file "$T/real3.pid"; then kill -TERM "$p"; wait $p 2>/dev/null; else kill -KILL -- "-$p" 2>/dev/null; fi ) & real3=$!
real_done() {
  wait $real1 $real2 $real3
  local n; for n in 1 2 3; do [ -s "$T/real$n.pid" ] || bad "hang: fetch helper $n never started (a fixture failure, not a pass)"; done
  out=$(cat "$T/real1.out")
  check "hang: the fetch is cut at its limit (6 s, not the overall 30 s) and reported as a timeout" 'echo "$out" | grep -q "a-hang1: skipped: fetch-failed (timeout)" && ! echo "$out" | grep -q "stopped early"'
  check "hang: the next repo is still synced" 'echo "$out" | grep -qx "$HA/b-ok: updated 1 commits"'
  check "hang: the run ended by itself, exit 0" '[ "$(cat $T/real1.rc)" = 0 ]'
  check "hang: the blocked helper is gone" '[ -s $T/real1.pid ] && gone hang://hang1'
  check "overall limit: cut at the limit (8 s, not the fetch's 30 s), exit 0, says so" '[ "$(cat $T/real2.rc)" = 0 ] && grep -q "stopped early (time limit of 8s)" $T/real2.out'
  check "overall limit: the blocked helper, which ignores TERM, is gone" '[ -s $T/real2.pid ] && gone hang2://hang3'
  check "#55 a TERM to repo-sync's own process only: it waits for the limit's teardown, nothing of the fixture remains" '[ -s $T/real3.pid ] && gone hang2://hang4 && gone $T/gits/hang4'
  check "#55 ... and the registry file is removed" '[ -z "$(ls $T/tmp1)" ]'
  check "the limits fire at the values asked for: 30 s overall and 6 s a fetch" '[ "$(alarms $T/real1.alarms)" = "overall 30, fetch 6" ]'
  check "... 8 s overall and 30 s the fetch" '[ "$(alarms $T/real2.alarms)" = "overall 8, fetch 30" ]'
  check "... 8 s overall and the default 30 s a fetch" '[ "$(alarms $T/real3.alarms)" = "overall 8, fetch 30" ]'
}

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
printf '#!/bin/sh\ncat <<X\n/x/a: skipped: off-default-branch (main is not checked out)\n/x/b: skipped: dirty\n/x/c: skipped: fetch-failed (exit 128)\n/x/d: skipped: no-origin\n/x/e: skipped: no-default-branch\n/x/f: skipped: in-use (node, pid 1)\n/x/g: skipped: ahead (1 commits origin lacks)\n/x/h: skipped: op-in-progress\n/x/i: skipped: out-of-time\n/x/j: skipped: symlink\n/x/o: skipped: default-branch-in-other-worktree\n/x/n: skipped: merge-failed (work tree may be half-updated: see git status)\n/x/l: skipped: diverged (1 ahead, 1 behind)\n/x/k: updated 2 commits\n/x/m: skipped: blocked-by-untracked q (ignored)\nX\n' > "$T/fake-states"; chmod +x "$T/fake-states"
out=$(HOOK_TOOL=$T/fake-states hook "$T/gits/hk" 2>&1); out2=$(HOOK_TOOL=$T/fake-states hook "$T/gits/hk" 2>&1 | head -50)
check "hook: silent for off-default-branch, dirty, fetch-failed, no-origin, no-default-branch, in-use, ahead, op-in-progress, out-of-time, symlink, default-branch-in-other-worktree" '! echo "$out" | grep -qE "skipped: (off-default|dirty|fetch-failed|no-origin|no-default|in-use|ahead|op-in-progress|out-of-time|symlink|default-branch-in-other-worktree)"'
check "hook: merge-failed, diverged and updated are shown even when they come after the silent states (3 lines)" 'echo "$out" | grep -q "n: skipped: merge-failed" && echo "$out" | grep -q "l: skipped: diverged" && echo "$out" | grep -q "k: updated" && [ "$(echo "$out" | wc -l | tr -d " ")" = 3 ]'
printf '#!/bin/sh\necho "/x/t: updated $REPO_SYNC_TIMEOUT commits"\n' > "$T/fake-lim"; chmod +x "$T/fake-lim"
for v in abc 0 00 -3 "" 1.5 99999999999; do out=$(HOOK_TOOL=$T/fake-lim hook "$T/gits/hk" REPO_SYNC_HOOK_LIMIT="$v"); check "#55 hook limit '$v' (not a positive integer): the default 20 s" '[ "$out" = "/x/t: updated 20 commits" ]'; done
out=$(HOOK_TOOL=$T/fake-lim hook "$T/gits/hk" REPO_SYNC_HOOK_LIMIT=7); check "#55 hook limit 7 is passed on" '[ "$out" = "/x/t: updated 7 commits" ]'
printf '#!/bin/sh\necho "/x/t: updated $REPO_SYNC_FETCH_TIMEOUT commits"\n' > "$T/fake-fet"; chmod +x "$T/fake-fet"
out=$(HOOK_TOOL=$T/fake-fet hook "$T/gits/hk"); check "#59 hook budget: with the 20 s limit the fetch gets 20 - 10 (merge margin) - 1 = 9 s" '[ "$out" = "/x/t: updated 9 commits" ]'
out=$(HOOK_TOOL=$T/fake-fet hook "$T/gits/hk" REPO_SYNC_HOOK_LIMIT=30); check "#59 hook budget: a 30 s limit gives the fetch 19 s" '[ "$out" = "/x/t: updated 19 commits" ]'
out=$(HOOK_TOOL=$T/fake-fet hook "$T/gits/hk" REPO_SYNC_HOOK_LIMIT=7); check "#59 hook budget: never less than 3 s" '[ "$out" = "/x/t: updated 3 commits" ]'
out=$(HOOK_TOOL=$T/fake-fet hook "$T/gits/hk" REPO_SYNC_MERGE_MARGIN=0); check "#59 hook budget: a merge margin of 0 gives the fetch 19 s" '[ "$out" = "/x/t: updated 19 commits" ]'
out=$(HOOK_TOOL=$T/fake-fet hook "$T/gits/hk" REPO_SYNC_MERGE_MARGIN=abc); check "#59 hook budget: an invalid merge margin means the default 10" '[ "$out" = "/x/t: updated 9 commits" ]'
out=$(HOOK_TOOL=$T/fake-fet hook "$T/gits/hk" REPO_SYNC_FETCH_TIMEOUT=60); check "#59 hook budget: the caller's fetch limit cannot outgrow the hook's budget" '[ "$out" = "/x/t: updated 9 commits" ]'
# a fetch that hangs is cut by its own share of the hook's budget (fetch-failed (timeout)), not by the hook's overall limit, and
# nothing of it is left; the hook stays silent. Hook limit 10, margin 6: the fetch gets 3 s, so 7 s separate the two limits.
realgit=$(command -v git); mkdir -p "$T/shimd"
printf '#!/bin/sh\n: > "%s/hung.mark"\nwhile :; do sleep 1; done\n' "$T" > "$T/shimd/hung"; chmod +x "$T/shimd/hung"
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = fetch ] && exec sh "%s/shimd/hung"; done\nexec "%s" "$@"\n' "$T" "$realgit" > "$T/shimd/git"; chmod +x "$T/shimd/git"
printf '#!/bin/sh\n"%s" "$@" > "%s/hook.raw"; cat "%s/hook.raw"\n' "$BIN" "$T" "$T" > "$T/teebin"; chmod +x "$T/teebin"
mkrepo hkslow; advance hkslow b.txt x; rm -f "$T/hung.mark" "$T/hook.raw"
out=$(HOOK_TOOL=$T/teebin hook "$T/gits/hkslow" PATH="$T/shimd:$PATH" REPO_SYNC_HOOK_LIMIT=10 REPO_SYNC_MERGE_MARGIN=6)
check "#59 hook: a hung fetch is cut by the fetch's share (fetch-failed (timeout), not the overall limit), silent, nothing left" '[ -e $T/hung.mark ] && grep -qx "$T/gits/hkslow: skipped: fetch-failed (timeout)" $T/hook.raw && [ -z "$out" ] && gone $T/gits/hkslow && gone $T/shimd/hung'
out=$(hook "$T/gits/hkslow" REPO_SYNC_HOOK_LIMIT=10 REPO_SYNC_MERGE_MARGIN=6)
check "#59 hook: with the same budget a fetch that finishes leaves the merge its margin: updated" 'echo "$out" | grep -qx "$T/gits/hkslow: updated 1 commits"'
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
# The slow merge is one whose smudge filter says that it runs (smudge.pid) and then waits for smudge.go.
SLOW="sh -c 'echo \$\$ > $T/smudge.pid; until [ -e $T/smudge.go ]; do sleep 0.1; done; cat'"
hold_merge() { rm -f "$T/smudge.pid" "$T/smudge.go"; }
wait_head() { local i; for i in $(seq 1 400); do [ "$(head_of "$T/gits/$1")" = "$(git -C "$T/remotes/$1.git" rev-parse main)" ] && return 0; sleep 0.1; done; return 1; }
mkrepo slow; echo 'f*.bin filter=slow' > "$T/up/slow/.gitattributes"; for i in 1 2; do echo "$i" > "$T/up/slow/f$i.bin"; done; echo changed > "$T/up/slow/a.txt"
g -C "$T/up/slow" add -A; g -C "$T/up/slow" commit -q -m big; g -C "$T/up/slow" push -q origin HEAD:main 2>/dev/null
git -C "$T/gits/slow" config filter.slow.smudge "$SLOW"; git -C "$T/gits/slow" config filter.slow.clean cat
old=$(head_of "$T/gits/slow"); new=$(git -C "$T/remotes/slow.git" rev-parse main)
hold_merge; out=$(hook "$T/gits/slow" REPO_SYNC_HOOK_LIMIT=9); rc=$?
# a merge that was started cannot have ended (it waits for smudge.go): it would still run now
check "#46 with too little time left the merge is not started: no process of it, the tree is fully OLD" '[ -z "$(leftovers $T/gits/slow)" ] && [ ! -e $T/smudge.pid ] && [ "$(head_of $T/gits/slow)" = "$old" ] && [ -z "$(git -C $T/gits/slow status --porcelain)" ] && [ "$(cat $T/gits/slow/a.txt)" = one ] && [ $rc = 0 ]'
out=$(sync --repo "$T/gits/slow" --dry-run); check "#46 ... the repo is not marked dirty afterwards (--dry-run still sees it as behind)" 'echo "$out" | grep -q "would update 1 commits"'
hook "$T/gits/slow" REPO_SYNC_HOOK_LIMIT=60 REPO_SYNC_MERGE_MARGIN=0 > /dev/null & p=$!
until_file "$T/smudge.pid" || bad "#46 the merge never started (fixture failure)"
kill -ALRM "$(above "$(cat "$T/smudge.pid")" | awk '$2 ~ /^perl/ { print $1; exit }')"; wait $p; mid=$(head_of "$T/gits/slow")   # the hook's limit fires; the hook is gone, the merge still held
touch "$T/smudge.go"; wait_head slow; gone "$T/gits/slow"
check "#46 a merge that outlives the hook limit is not killed: the tree ends fully NEW and clean" '[ "$mid" = "$old" ] && [ "$(head_of $T/gits/slow)" = "$new" ] && [ -z "$(git -C $T/gits/slow status --porcelain)" ] && [ "$(cat $T/gits/slow/a.txt)" = changed ] && [ -f $T/gits/slow/f2.bin ]'
out=$(sync --repo "$T/gits/slow"); check "#46 ... and a later run is simply current" 'echo "$out" | grep -qx "$T/gits/slow: current"'
real_done
mkrepo slow2; echo 'f*.bin filter=slow' > "$T/up/slow2/.gitattributes"; echo 1 > "$T/up/slow2/f1.bin"; g -C "$T/up/slow2" add -A; g -C "$T/up/slow2" commit -q -m big; g -C "$T/up/slow2" push -q origin HEAD:main 2>/dev/null
git -C "$T/gits/slow2" config filter.slow.smudge "sh -c 'sleep 1; cat'"; git -C "$T/gits/slow2" config filter.slow.clean cat
out=$(REPO_SYNC_TIMEOUT=5 REPO_SYNC_MERGE_MARGIN=30 sync --repo "$T/gits/slow2")
check "#46 out-of-time is reported by the CLI" 'echo "$out" | grep -q "^$T/gits/slow2: skipped: out-of-time"'

# --- #47 / #56 / #57: nested limits and signals must not orphan a fetch helper that ignores TERM (the helper must have started)
mkrepo orph; git -C "$T/gits/orph" remote set-url origin hang2://x
printf '#!/bin/sh\n"%s" "$@" 2>> "%s/iter.err"\n' "$BIN" "$T" > "$T/errbin"; chmod +x "$T/errbin"   # the hook drops what the tool says on stderr
clear_tmp() { rm -f "${T:?}"/tmp/*; }
runhook() { (cd "$T/gits/orph" && PATH="$T/bin:$PATH" exec env TMPDIR="$T/tmp" REPO_SYNC_BIN="$T/errbin" REPO_SYNC_HOOK_LIMIT=80 REPO_SYNC_MERGE_MARGIN=0 perl -e 'alarm shift; exec @ARGV' 90 bash "$HOOK" </dev/null); }
runlimit() { PATH="$T/bin:$PATH" TMPDIR="$T/tmp" REPO_SYNC_TIMEOUT=80 REPO_SYNC_FETCH_TIMEOUT=60 perl -e 'alarm shift; exec @ARGV' 90 "$T/errbin" --repo "$T/gits/orph"; }
# what a run left behind: a process of the fixture (counted, then removed), a registry file
count_left() { # count_left WHAT
  local l; if ! gone; then l=$(leftovers); leaks=$((leaks + 1)); echo "  leftover after $1: $l" | head -3; pkill -KILL -f "$T/" 2>/dev/null; fi
  [ -z "$(ls "$T/tmp" 2>/dev/null)" ] || { regleft=$((regleft + 1)); clear_tmp; }
}
# fetching: the helper runs and the fetch's group is in the registry. Between the two (one `ps`) a KILL to the fetch's limit leaves the
# fetch to nobody, so a signal sent on the helper's word alone would hit that window now and then.
fetching() {
  local g i; until_file "$T/hang.pid" || return 1
  g=$(ps -o pgid= -p "$(tail -1 "$T/hang.pid")" | tr -d ' ')
  for i in $(seq 1 400); do grep -q "^G $g " "$T"/tmp/repo-sync-pg.* 2>/dev/null && return 0; sleep 0.1; done; return 1
}
orph_iter() { # orph_iter CMD...: run it, let its overall limit fire once the helper runs; a helper that never started is counted, not passed
  local p
  rm -f "$T/hang.pid" "$T/iter.err"; "$@" >/dev/null 2>&1 & p=$!
  if fetching; then kill -ALRM "$(tool_pid outer "$(tail -1 "$T/hang.pid")")"; else notstarted=$((notstarted + 1)); fi
  wait $p; grep -q "stopped early (time limit of 80s)" "$T/iter.err" || notearly=$((notearly + 1))
  count_left "$1"
}
leaks=0 notearly=0 notstarted=0 regleft=0
for i in 1 2 3 4 5 6 7 8 9 10; do orph_iter runhook; done
check "#47 hook limit, TERM-ignoring fetch helper: nothing of the fixture remains (10 runs)" '[ $leaks = 0 ]'
check "#57 ... the helper started in every run (a run without it is a fixture failure)" '[ $notstarted = 0 ]'
check "#47 ... and each run was ended by the hook's limit, not by the fetch's" '[ $notearly = 0 ]'
leaks=0 notearly=0 notstarted=0
for i in 1 2 3 4 5 6 7 8 9 10; do orph_iter runlimit; done
check "#47 overall limit, TERM-ignoring fetch helper: nothing of the fixture remains (10 runs)" '[ $leaks = 0 ]'
check "#57 ... the helper started in every run, and the overall limit ended it" '[ $notstarted = 0 ] && [ $notearly = 0 ]'
check "#55 no registry file is left in TMPDIR after a limit fired" '[ $regleft = 0 ]'
leaks=0 notstarted=0 regleft=0
sigiter() { # sigiter SIGNAL: INT/TERM/HUP to the whole process group of a repo-sync that is fetching through a helper that ignores them
  local sig=$1 p
  rm -f "$T/hang.pid"
  perl -e 'setpgrp(0, 0); $SIG{INT} = $SIG{QUIT} = "DEFAULT"; exec @ARGV' env TMPDIR="$T/tmp" PATH="$T/bin:$PATH" "$BIN" --repo "$T/gits/orph" >/dev/null 2>&1 & p=$!
  if ! fetching; then notstarted=$((notstarted + 1)); kill -KILL -- "-$p" 2>/dev/null; wait $p 2>/dev/null; return; fi
  kill -"$sig" -- "-$p"; wait $p 2>/dev/null; count_left "$sig"
}
for sig in INT TERM HUP INT TERM; do sigiter $sig; done
check "#56 a signal to repo-sync's process group during a fetch: no process of the fixture remains (5 runs: INT TERM HUP INT TERM)" '[ $leaks = 0 ]'
check "#57 ... the helper started in every run" '[ $notstarted = 0 ]'
check "#55 ... and the registry file is removed after a signal" '[ $regleft = 0 ]'
# stale registry files (ours, older than a day) are swept; a recent one is left alone
touch -t 200001010000 "$T/tmp/repo-sync-pg.stale"; echo 1 > "$T/tmp/repo-sync-pg.fresh"
TMPDIR="$T/tmp" sync --repo "$T/plain" >/dev/null
check "#55 a registry file older than a day is swept, a recent one is not" '[ ! -e $T/tmp/repo-sync-pg.stale ] && [ -e $T/tmp/repo-sync-pg.fresh ]'
clear_tmp
# registry safety (#60): the helper writes its registry lines and then a marker; the run is torn down by a TERM to its group only after the marker exists, and a helper that never started is a loud failure
evilrun() { # evilrun: repo-sync on the evil repo, own process group; returns 1 if the helper never wrote its marker (40 s)
  local p i
  rm -f "$T/evil.mark"
  perl -e 'setpgrp(0, 0); $SIG{INT} = $SIG{QUIT} = "DEFAULT"; exec @ARGV' env PATH="$T/bin:$PATH" TMPDIR="$T/tmp" REPO_SYNC_TIMEOUT=60 "$BIN" --repo "$T/gits/evil" >/dev/null 2>&1 & p=$!
  for i in $(seq 1 160); do [ -e "$T/evil.mark" ] && break; sleep 0.25; done
  if [ ! -e "$T/evil.mark" ]; then kill -KILL -- "-$p" 2>/dev/null; wait $p 2>/dev/null; pkill -KILL -f "$T/bin/git-remote-evil" 2>/dev/null; return 1; fi
  kill -TERM -- "-$p"; wait $p 2>/dev/null; sleep 0.5; pkill -KILL -f "$T/bin/git-remote-evil" 2>/dev/null; return 0
}
mkrepo evil; git -C "$T/gits/evil" remote set-url origin evil://x
victim_ready() { local i; for i in $(seq 1 80); do [ "$(ps -o pgid= -p "$victim" 2>/dev/null | tr -d ' ')" = "$victim" ] && return 0; sleep 0.25; done; bad "#60 the victim never led its own group (fixture failure)"; }
# a registry entry whose group is not one we started (the leader is alive, started at another time) is never killed
printf '#!/bin/sh\nr=$(ls -t "%s"/tmp/repo-sync-pg.* | head -1)\nv=$(cat "%s/victim.pgid")\necho "$v" >> "$r"; echo "G $v Fri Jan  1 00:00:00 2010" >> "$r"\n: > "%s/evil.mark"\ntrap "" TERM\nwhile :; do sleep 1; done\n' "$T" "$T" "$T" > "$T/bin/git-remote-evil"; chmod +x "$T/bin/git-remote-evil"
perl -e 'setpgrp(0, 0); exec "sleep", "300"' & victim=$!; echo $victim > "$T/victim.pgid"; victim_ready
if evilrun; then check "#55 the registry never makes the run kill a group it did not start" 'alive $victim'; else bad "#60 the evil helper never started (a fixture failure, not a pass)"; fi
kill -KILL -- "-$victim" 2>/dev/null; wait $victim 2>/dev/null
clear_tmp
# a tombstoned entry (the group ended normally) is never killed, even if its leader's start time still matches
printf '#!/bin/sh\nr=$(ls -t "%s"/tmp/repo-sync-pg.* | head -1)\nv=$(cat "%s/victim.pgid"); ls=$(ps -o lstart= -p "$v" | sed "s/^ *//;s/ *$//")\necho "G $v $ls" >> "$r"; echo "D $v" >> "$r"\n: > "%s/evil.mark"\ntrap "" TERM\nwhile :; do sleep 1; done\n' "$T" "$T" "$T" > "$T/bin/git-remote-evil"
perl -e 'setpgrp(0, 0); exec "sleep", "300"' & victim=$!; echo $victim > "$T/victim.pgid"; victim_ready
if evilrun; then check "#55 a tombstoned registry entry is never killed" 'alive $victim'; else bad "#60 the evil helper never started (a fixture failure, not a pass)"; fi
kill -KILL -- "-$victim" 2>/dev/null; wait $victim 2>/dev/null
clear_tmp
# control: a registered group that IS ours (matching start time, no tombstone) is killed by the same teardown
printf '#!/bin/sh\nr=$(ls -t "%s"/tmp/repo-sync-pg.* | head -1)\nv=$(cat "%s/victim.pgid"); ls=$(ps -o lstart= -p "$v" | sed "s/^ *//;s/ *$//")\necho "G $v $ls" >> "$r"\n: > "%s/evil.mark"\ntrap "" TERM\nwhile :; do sleep 1; done\n' "$T" "$T" "$T" > "$T/bin/git-remote-evil"
perl -e 'setpgrp(0, 0); exec "sleep", "300"' & victim=$!; echo $victim > "$T/victim.pgid"; victim_ready
if evilrun; then check "#55 control: a registered group with a matching start time and no tombstone IS killed at teardown" '! alive $victim'; else bad "#60 the evil helper never started (a fixture failure, not a pass)"; fi
kill -KILL -- "-$victim" 2>/dev/null; wait $victim 2>/dev/null
clear_tmp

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
check "#49 an alias of a repo under the root does not sync it twice" '[ "$(echo "$out" | grep -c "two: updated")" = 1 ] && echo "$out" | grep -q "^$S/two-again: skipped: symlink" && echo "$out" | grep -qx "repo-sync: 1 repos: 1 updated, 0 current, 0 skipped"'
ln -s "$T/plain" "$S/plainlink"; out=$(REPO_SYNC_ROOT=$S sync --all); check "#49 a symlink to a non-repo is ignored silently" '! echo "$out" | grep -q plainlink'

# --- #52: no in-use skip: a program working in a checkout (a child of the caller, an orphan) never holds an update back
mkrepo use1; advance use1 b.txt x; ( cd "$T/gits/use1" && exec sleep 300 ) & usepid=$!
sleep 0.3; out=$(sync --repo "$T/gits/use1")
check "#52 a process (not a shell) with its cwd in the checkout does not block the update" 'echo "$out" | grep -qx "$T/gits/use1: updated 1 commits"'
kill $usepid 2>/dev/null; wait $usepid 2>/dev/null
mkrepo use2; advance use2 b.txt x; orphan=$(cd "$T/gits/use2" && (sleep 300 >/dev/null 2>&1 & echo $!)); sleep 0.3
out=$(sync --repo "$T/gits/use2")
check "#52 an orphan (parent 1) with its cwd in the checkout does not block the update either" 'echo "$out" | grep -qx "$T/gits/use2: updated 1 commits"'
kill $orphan 2>/dev/null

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

# --- #53: a merge is never signalled (no guard process at all), and the numeric settings are validated
make_slow() { # make_slow NAME SMUDGE COUNT: a repo behind by a commit whose checkout runs the smudge filter SMUDGE COUNT times
  mkrepo "$1"; echo 'f*.bin filter=slow' > "$T/up/$1/.gitattributes"; local i; for i in $(seq 1 "$3"); do echo "$i" > "$T/up/$1/f$i.bin"; done
  echo changed > "$T/up/$1/a.txt"; g -C "$T/up/$1" add -A; g -C "$T/up/$1" commit -q -m big; g -C "$T/up/$1" push -q origin HEAD:main 2>/dev/null
  git -C "$T/gits/$1" config filter.slow.smudge "$2"; git -C "$T/gits/$1" config filter.slow.clean cat
}
tree_new() { # tree_new NAME: HEAD is origin, the tree is clean, nothing is locked, a.txt is the new one
  [ "$(head_of "$T/gits/$1")" = "$(git -C "$T/remotes/$1.git" rev-parse main)" ] && [ -z "$(git -C "$T/gits/$1" status --porcelain)" ] && [ ! -e "$T/gits/$1/.git/index.lock" ] && [ "$(cat "$T/gits/$1/a.txt")" = changed ]; }
make_slow hg "sh -c 'sleep 1; cat'" 3   # about 3 s
out=$(REPO_SYNC_MERGE_HANG=1 REPO_SYNC_MERGE_MARGIN=0 sync --repo "$T/gits/hg")
check "#53 there is no hang guard: a merge that takes longer than the old guard finishes and is reported updated" 'echo "$out" | grep -qx "$T/gits/hg: updated 1 commits" && tree_new hg'
for sig in INT TERM HUP; do
  make_slow "sg$sig" "$SLOW" 2; hold_merge; before=$(head_of "$T/gits/sg$sig")
  perl -e 'setpgrp(0, 0); $SIG{INT} = $SIG{QUIT} = "DEFAULT"; exec @ARGV' env REPO_SYNC_MERGE_MARGIN=0 "$BIN" --repo "$T/gits/sg$sig" >/dev/null 2>&1 & p=$!
  until_file "$T/smudge.pid" || bad "#53 the merge never started (fixture failure)"
  kill -$sig -- "-$p"; wait $p 2>/dev/null; mid=$(head_of "$T/gits/sg$sig"); touch "$T/smudge.go"; wait_head "sg$sig"; gone
  check "#53 $sig to repo-sync's group in the middle of the merge: the tree ends fully new, clean, unlocked" '[ "$mid" = "$before" ] && tree_new sg$sig'
  check "#53 ... and nothing of the fixture is left running" '[ -z "$(leftovers)" ]'
done
make_slow oot cat 2
out=$(REPO_SYNC_TIMEOUT=5 REPO_SYNC_MERGE_MARGIN=abc sync --repo "$T/gits/oot")
check "#53 an invalid REPO_SYNC_MERGE_MARGIN means the default 10 s: no time for the merge, skipped: out-of-time" 'echo "$out" | grep -q "^$T/gits/oot: skipped: out-of-time"'
limits() { REPO_SYNC_DEBUG=1 "$@" --dry-run 2>&1 | sed -n 's/^repo-sync: limits //p'; }
for v in abc 0 -3 "" 1.5 99999999999; do
  check "#55 REPO_SYNC_TIMEOUT='$v' and FETCH_TIMEOUT='$v' are not positive integers: the defaults (60, 30)" '[ "$(REPO_SYNC_TIMEOUT="$v" REPO_SYNC_FETCH_TIMEOUT="$v" limits "$BIN" --repo "$T/plain")" = "total=60 fetch=30 margin=10" ]'
done
check "#55 the defaults for --all are 120 s overall" '[ "$(REPO_SYNC_ROOT=$T/nothing-here limits "$BIN" --all)" = "total=120 fetch=30 margin=10" ]'
check "#55 valid values are used, a margin of 0 is allowed, leading zeros are decimal" '[ "$(REPO_SYNC_TIMEOUT=010 REPO_SYNC_FETCH_TIMEOUT=5 REPO_SYNC_MERGE_MARGIN=0 limits "$BIN" --repo "$T/plain")" = "total=10 fetch=5 margin=0" ]'
for v in abc -5 1.5; do check "#53 REPO_SYNC_MERGE_MARGIN='$v': the default 10" '[ "$(REPO_SYNC_MERGE_MARGIN="$v" limits "$BIN" --repo "$T/plain")" = "total=60 fetch=30 margin=10" ]'; done
# merge-failed says whether the work tree may be half-updated
mkrepo mfb; echo 'f*.bin filter=bad' > "$T/up/mfb/.gitattributes"; for i in 1 2 3; do echo $i > "$T/up/mfb/f$i.bin"; done; echo changed > "$T/up/mfb/a.txt"; g -C "$T/up/mfb" add -A; g -C "$T/up/mfb" commit -q -m bad; g -C "$T/up/mfb" push -q origin HEAD:main 2>/dev/null
git -C "$T/gits/mfb" config filter.bad.smudge "sh -c 'exit 1'"; git -C "$T/gits/mfb" config filter.bad.required true
out=$(sync --repo "$T/gits/mfb")
check "#53 a merge that fails after it started writing (a failing required filter) says the work tree may be half-updated" 'echo "$out" | grep -q "^$T/gits/mfb: skipped: merge-failed (work tree may be half-updated: see git status)$" && [ -n "$(git -C $T/gits/mfb status --porcelain --untracked-files=no)" ]'
check "#53 a refusal before any change (assume-unchanged file) is plain merge-failed" '! sync --repo "$T/gits/mf" | grep -q half-updated'
echo scratch > "$T/gits/mf/scratch.txt"; out=$(sync --repo "$T/gits/mf"); rm -f "$T/gits/mf/scratch.txt"
check "#59 ... also with an unrelated untracked file present before and after (the before/after compare includes untracked files on both sides)" 'echo "$out" | grep -qx "$T/gits/mf: skipped: merge-failed"'

# --- #54: tracked dir -> file, names are literal, sparse checkout, --no-overwrite-ignore
mkrepo df; mkdir -p "$T/up/df/build"; echo x > "$T/up/df/build/x.txt"; g -C "$T/up/df" add -A; g -C "$T/up/df" commit -q -m dir; g -C "$T/up/df" push -q origin HEAD:main 2>/dev/null; git -C "$T/gits/df" pull -q --ff-only 2>/dev/null
g -C "$T/up/df" rm -q -r build; echo file > "$T/up/df/build"; g -C "$T/up/df" add -A; g -C "$T/up/df" commit -q -m "dir to file"; g -C "$T/up/df" push -q origin HEAD:main 2>/dev/null
out=$(sync --repo "$T/gits/df"); check "#54 a tracked directory that upstream turns into a file is not a blocker" 'echo "$out" | grep -qx "$T/gits/df: updated 1 commits" && [ -f $T/gits/df/build ]'
mkrepo df2; mkdir -p "$T/up/df2/build"; echo x > "$T/up/df2/build/x.txt"; g -C "$T/up/df2" add -A; g -C "$T/up/df2" commit -q -m dir; g -C "$T/up/df2" push -q origin HEAD:main 2>/dev/null; git -C "$T/gits/df2" pull -q --ff-only 2>/dev/null
g -C "$T/up/df2" rm -q -r build; echo file > "$T/up/df2/build"; g -C "$T/up/df2" add -A; g -C "$T/up/df2" commit -q -m "dir to file"; g -C "$T/up/df2" push -q origin HEAD:main 2>/dev/null
echo precious > "$T/gits/df2/build/local.log"; before=$(head_of "$T/gits/df2")
out=$(sync --repo "$T/gits/df2"); check "#54 ... but an untracked file inside that directory is" 'echo "$out" | grep -q "^$T/gits/df2: skipped: blocked-by-untracked build" && [ "$(cat $T/gits/df2/build/local.log)" = precious ]'
mkrepo df3; mkdir -p "$T/up/df3/build"; echo x > "$T/up/df3/build/x.txt"; g -C "$T/up/df3" add -A; g -C "$T/up/df3" commit -q -m dir; g -C "$T/up/df3" push -q origin HEAD:main 2>/dev/null; git -C "$T/gits/df3" pull -q --ff-only 2>/dev/null
g -C "$T/up/df3" rm -q -r build; echo file > "$T/up/df3/build"; g -C "$T/up/df3" add -A; g -C "$T/up/df3" commit -q -m "dir to file"; g -C "$T/up/df3" push -q origin HEAD:main 2>/dev/null
echo '*.log' > "$T/gits/df3/.git/info/exclude"; echo precious > "$T/gits/df3/build/ign.log"
out=$(sync --repo "$T/gits/df3"); check "#54 ... and so is an ignored file inside that directory (reported, not left to git's refusal)" 'echo "$out" | grep -q "^$T/gits/df3: skipped: blocked-by-untracked build" && [ "$(cat $T/gits/df3/build/ign.log)" = precious ]'
mkrepo dd; mkdir -p "$T/up/dd/d"; echo 1 > "$T/up/dd/d/x"; echo 2 > "$T/up/dd/d/y"; g -C "$T/up/dd" add -A; g -C "$T/up/dd" commit -q -m two; g -C "$T/up/dd" push -q origin HEAD:main 2>/dev/null; echo mine > "$T/gits/dd/d"
out=$(sync --repo "$T/gits/dd"); check "#54 two added files below one blocking file: the blocker is named once" 'echo "$out" | grep -qx "$T/gits/dd: skipped: blocked-by-untracked d"'
# names are literal: an ignored file named a* (a tracked abc beside it), a[1], :(top)dir
mkrepo lit; echo t > "$T/up/lit/abc"; echo t > "$T/up/lit/a1"; g -C "$T/up/lit" add -A; g -C "$T/up/lit" commit -q -m t; g -C "$T/up/lit" push -q origin HEAD:main 2>/dev/null; git -C "$T/gits/lit" pull -q --ff-only 2>/dev/null
mkdir -p "$T/up/lit/a*" "$T/up/lit/a[1]" "$T/up/lit/:(top)dir"; echo y > "$T/up/lit/a*/x"; echo y > "$T/up/lit/a[1]/x"; echo y > "$T/up/lit/:(top)dir/x"
g -C "$T/up/lit" add -A; g -C "$T/up/lit" commit -q -m names; g -C "$T/up/lit" push -q origin HEAD:main 2>/dev/null
printf '%s\n' '/a\*' '/a\[1\]' '/\:(top)dir' > "$T/gits/lit/.git/info/exclude"; echo keep1 > "$T/gits/lit/a*"; echo keep2 > "$T/gits/lit/a[1]"; echo keep3 > "$T/gits/lit/:(top)dir"; before=$(head_of "$T/gits/lit")
out=$(sync --repo "$T/gits/lit")
check "#54 ignored files named a*, a[1] and :(top)dir are reported as blockers (names are not patterns)" 'echo "$out" | grep -qF "a* (ignored)" && echo "$out" | grep -qF "a[1] (ignored)" && echo "$out" | grep -qF ":(top)dir (ignored)"'
check "#54 ... and their bytes survive" '[ "$(cat "$T/gits/lit/a*")" = keep1 ] && [ "$(cat "$T/gits/lit/a[1]")" = keep2 ] && [ "$(cat "$T/gits/lit/:(top)dir")" = keep3 ] && [ "$(head_of $T/gits/lit)" = "$before" ]'
# sparse checkout: every blocker counts, outside the cone too (#63), and an ignored file inside it is a blocker as well
mkrepo sp; mkdir -p "$T/up/sp/src" "$T/up/sp/doc"; echo 1 > "$T/up/sp/src/s.txt"; echo 1 > "$T/up/sp/doc/d.txt"; g -C "$T/up/sp" add -A; g -C "$T/up/sp" commit -q -m two; g -C "$T/up/sp" push -q origin HEAD:main 2>/dev/null; git -C "$T/gits/sp" pull -q --ff-only 2>/dev/null
git -C "$T/gits/sp" sparse-checkout init --no-cone >/dev/null 2>&1; git -C "$T/gits/sp" sparse-checkout set '/a.txt' '/src/' >/dev/null 2>&1
check "fixture: the checkout is sparse" '[ "$(git -C $T/gits/sp config --type=bool core.sparseCheckout)" = true ]'
mkdir -p "$T/up/sp/other"; echo n > "$T/up/sp/other/n.txt"; g -C "$T/up/sp" add -A; g -C "$T/up/sp" commit -q -m other; g -C "$T/up/sp" push -q origin HEAD:main 2>/dev/null
echo mine > "$T/gits/sp/other"; out=$(sync --repo "$T/gits/sp")
check "#54/#63 an untracked file at an added path OUTSIDE the sparse cone is a blocker too (conservative on purpose), and is kept" 'echo "$out" | grep -qx "$T/gits/sp: skipped: blocked-by-untracked other" && [ "$(cat $T/gits/sp/other)" = mine ]'
rm -f "$T/gits/sp/other"
mkdir -p "$T/up/sp/src/sub"; echo n > "$T/up/sp/src/sub/n.txt"; g -C "$T/up/sp" add -A; g -C "$T/up/sp" commit -q -m inside; g -C "$T/up/sp" push -q origin HEAD:main 2>/dev/null
echo '/src/sub' >> "$T/gits/sp/.git/info/exclude"; echo mine > "$T/gits/sp/src/sub"; before=$(head_of "$T/gits/sp")
out=$(sync --repo "$T/gits/sp")
check "#54 sparse: git does not honour --no-overwrite-ignore there, so an ignored file where upstream adds a directory is a blocker" 'echo "$out" | grep -q "^$T/gits/sp: skipped: blocked-by-untracked src/sub (ignored)" && [ "$(cat $T/gits/sp/src/sub)" = mine ] && [ "$(head_of $T/gits/sp)" = "$before" ]'
# --no-overwrite-ignore is load-bearing: a git shim creates the ignored file in the instant between the blocker check and the merge
realgit=$(command -v git); mkdir -p "$T/shim"
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = merge ] && echo mine > "%s/gits/nov/local"; done\nexec "%s" "$@"\n' "$T" "$realgit" > "$T/shim/git"; chmod +x "$T/shim/git"
mkrepo nov; advance nov local/readme x; echo local > "$T/gits/nov/.git/info/exclude"
out=$(PATH="$T/shim:$PATH" sync --repo "$T/gits/nov")
check "#54 --no-overwrite-ignore: an ignored file that appears after the blocker check is refused by git, not deleted" 'echo "$out" | grep -q "^$T/gits/nov: skipped: merge-failed" && [ "$(cat $T/gits/nov/local)" = mine ]'

# --- #55: environment, control characters, symlink counts
printf '#!/bin/sh\nenv | grep "^REPO_SYNC_" | cut -d= -f1 | sort > "%s/env.helper"\nexit 1\n' "$T" > "$T/bin/git-remote-envdump"; chmod +x "$T/bin/git-remote-envdump"
mkrepo ev; git -C "$T/gits/ev" remote set-url origin envdump://x; rm -f "$T/env.helper"
PATH="$T/bin:$PATH" REPO_SYNC_TIMEOUT=30 sync --repo "$T/gits/ev" >/dev/null
check "#55 the fetch helper sees none of REPO_SYNC_INNER, REPO_SYNC_PGFILE, REPO_SYNC_DEADLINE" '[ -e $T/env.helper ] && ! grep -qE "^REPO_SYNC_(INNER|PGFILE|DEADLINE)$" $T/env.helper'
mkrepo ev2; advance ev2 b.txt x; mkdir -p "$T/gits/ev2/.git/hooks"; printf '#!/bin/sh\nenv | grep "^REPO_SYNC_" | cut -d= -f1 | sort > "%s/env.hook"\n' "$T" > "$T/gits/ev2/.git/hooks/post-merge"; chmod +x "$T/gits/ev2/.git/hooks/post-merge"
rm -f "$T/env.hook"; sync --repo "$T/gits/ev2" >/dev/null
check "#55 a post-merge hook sees none of REPO_SYNC_INNER, REPO_SYNC_PGFILE, REPO_SYNC_DEADLINE" '[ -e $T/env.hook ] && ! grep -qE "^REPO_SYNC_(INNER|PGFILE|DEADLINE)$" $T/env.hook'
mkrepo c1; c1name=$(printf 'c1\302\233[31mx.txt'); advance c1 "$c1name" x; printf 'mine\n' > "$T/gits/c1/$c1name"
out=$(sync --repo "$T/gits/c1"); check "#55 a C1 control (U+009B, the 8-bit CSI) in a file name does not reach the output" '! printf "%s" "$out" | LC_ALL=C grep -q "$(printf "\302\233")" && echo "$out" | grep -q "blocked-by-untracked"'
Y=$T/sumroot; mkdir -p "$Y"; mkrepo sm1; mv "$T/gits/sm1" "$Y/real"; for n in 1 2 3 4; do ln -s "$Y/real" "$Y/link$n"; done
out=$(REPO_SYNC_ROOT=$Y sync --all); check "#55 --all counts only real repos, not symlinks" 'echo "$out" | grep -qx "repo-sync: 1 repos: 0 updated, 1 current, 0 skipped"'
# --all --quiet: a note is not printed under a current repo that follows a printed one (printed is reset per repo)
Q=$T/quietroot; mkdir -p "$Q"; mkrepo q1; advance q1 b.txt x; mkrepo q2; mv "$T/gits/q1" "$Q/a-q1"; mv "$T/gits/q2" "$Q/b-q2"; git -C "$Q/b-q2" config core.hooksPath "$T/elsewhere/hooks"
out=$(REPO_SYNC_ROOT=$Q sync --all --quiet); check "#56 --all --quiet: the note under a current repo is not printed because the repo before it printed" 'echo "$out" | grep -q "a-q1: updated" && ! echo "$out" | grep -q "note:"'

# --- #8: control characters never reach the output (one line per repo)
mkrepo cc; cname=$(printf 'nl\nfoo\033[31m.txt'); advance cc "$cname" x; printf 'mine\n' > "$T/gits/cc/$cname"
out=$(sync --repo "$T/gits/cc"); check "#8 a newline and an ESC in a file name: one line, no control characters" '[ "$(echo "$out" | wc -l | tr -d " ")" = 2 ] && ! printf "%s" "$out" | LC_ALL=C grep -q "$(printf "\033")" && echo "$out" | grep -q "blocked-by-untracked"'
mkdir -p "$T/cc dir"; out=$(sync --repo "$T/cc dir"); check "#8 a plain path with a space is left as it is" 'echo "$out" | grep -q "^$T/cc dir: skipped: not-a-repo"'


# --- round 4 (#58-#60)
# #58 sparse checkout: an untracked file inside the cone is a blocker (git overwrites or deletes it there)
mksparse() { # mksparse NAME cone|nocone: upstream in/a and out/a; the checkout is sparse with only in/ (and a.txt, no-cone)
  mkrepo "$1"; mkdir -p "$T/up/$1/in" "$T/up/$1/out"; echo 1 > "$T/up/$1/in/a"; echo 1 > "$T/up/$1/out/a"
  g -C "$T/up/$1" add -A; g -C "$T/up/$1" commit -q -m two; g -C "$T/up/$1" push -q origin HEAD:main 2>/dev/null; git -C "$T/gits/$1" pull -q --ff-only 2>/dev/null
  if [ "$2" = cone ]; then git -C "$T/gits/$1" sparse-checkout set in >/dev/null 2>&1
  else git -C "$T/gits/$1" sparse-checkout init --no-cone >/dev/null 2>&1; git -C "$T/gits/$1" sparse-checkout set '/in/' '/a.txt' >/dev/null 2>&1; fi
}
mksparse spc1 cone; advance spc1 in/new theirs; echo mine > "$T/gits/spc1/in/new"; before=$(head_of "$T/gits/spc1")
out=$(sync --repo "$T/gits/spc1"); check "#58 cone: an untracked file in the cone where upstream adds a file is a blocker, content intact" 'echo "$out" | grep -qx "$T/gits/spc1: skipped: blocked-by-untracked in/new" && [ "$(cat $T/gits/spc1/in/new)" = mine ] && [ "$(head_of $T/gits/spc1)" = "$before" ]'
mksparse spc2 cone; advance spc2 in/sub/x theirs; echo mine > "$T/gits/spc2/in/sub"; before=$(head_of "$T/gits/spc2")
out=$(sync --repo "$T/gits/spc2"); check "#58 cone: an untracked file in the cone where upstream adds a directory is a blocker, file intact" 'echo "$out" | grep -qx "$T/gits/spc2: skipped: blocked-by-untracked in/sub" && [ -f $T/gits/spc2/in/sub ] && [ "$(cat $T/gits/spc2/in/sub)" = mine ] && [ "$(head_of $T/gits/spc2)" = "$before" ]'
mksparse spc3 cone; advance spc3 in/d theirs; mkdir -p "$T/gits/spc3/in/d"; echo mine > "$T/gits/spc3/in/d/f"; before=$(head_of "$T/gits/spc3")
out=$(sync --repo "$T/gits/spc3"); check "#58 cone: an untracked directory in the cone where upstream adds a file is a blocker, directory intact" 'echo "$out" | grep -qx "$T/gits/spc3: skipped: blocked-by-untracked in/d" && [ "$(cat $T/gits/spc3/in/d/f)" = mine ] && [ "$(head_of $T/gits/spc3)" = "$before" ]'
mksparse spn1 nocone; advance spn1 in/new theirs; echo mine > "$T/gits/spn1/in/new"; before=$(head_of "$T/gits/spn1")
out=$(sync --repo "$T/gits/spn1"); check "#58 no-cone: an untracked file in the cone where upstream adds a file is a blocker, content intact" 'echo "$out" | grep -qx "$T/gits/spn1: skipped: blocked-by-untracked in/new" && [ "$(cat $T/gits/spn1/in/new)" = mine ] && [ "$(head_of $T/gits/spn1)" = "$before" ]'
mksparse spc4 cone; advance spc4 out/new theirs; mkdir -p "$T/gits/spc4/out"; echo mine > "$T/gits/spc4/out/new"
before=$(head_of "$T/gits/spc4")
out=$(sync --repo "$T/gits/spc4"); check "#58/#63 cone: an untracked file OUTSIDE the cone at an added path is a blocker too (conservative on purpose), bytes kept" 'echo "$out" | grep -qx "$T/gits/spc4: skipped: blocked-by-untracked out/new" && [ "$(cat $T/gits/spc4/out/new)" = mine ] && [ "$(head_of $T/gits/spc4)" = "$before" ]'
mksparse spc5 cone; advance spc5 in/ok theirs; out=$(sync --repo "$T/gits/spc5"); check "#58 cone: a clean update with an added file in the cone still works" 'echo "$out" | grep -qx "$T/gits/spc5: updated 1 commits" && [ "$(cat $T/gits/spc5/in/ok)" = theirs ]'

# #63 no-cone sparse checkout: git's decision about a leading component depends on the path added below it, so the
# check-rules answer for the component itself proves nothing; in a sparse checkout every blocker counts, even outside the cone
mknc() { # mknc NAME PATTERN...: a no-cone sparse checkout holding a.txt and nothing else upstream has
  mkrepo "$1"; local n=$1; shift
  git -C "$T/gits/$n" sparse-checkout init --no-cone >/dev/null 2>&1; git -C "$T/gits/$n" sparse-checkout set "$@" >/dev/null 2>&1
}
mknc spn2 '/a.txt' '/in/sub/'; advance spn2 in/sub/x theirs; mkdir -p "$T/gits/spn2/in"; echo mine > "$T/gits/spn2/in/sub"; before=$(head_of "$T/gits/spn2")
out=$(sync --repo "$T/gits/spn2"); check "#63 no-cone /in/sub/: an untracked file where upstream adds a directory is a blocker, bytes kept" 'echo "$out" | grep -qx "$T/gits/spn2: skipped: blocked-by-untracked in/sub" && [ -f $T/gits/spn2/in/sub ] && [ "$(cat $T/gits/spn2/in/sub)" = mine ] && [ "$(head_of $T/gits/spn2)" = "$before" ]'
mknc spn3 '*.txt'; advance spn3 docs/b.txt theirs; echo mine > "$T/gits/spn3/docs"; before=$(head_of "$T/gits/spn3")
out=$(sync --repo "$T/gits/spn3"); check "#63 no-cone *.txt: an untracked file docs where upstream adds docs/b.txt is a blocker, bytes kept" 'echo "$out" | grep -qx "$T/gits/spn3: skipped: blocked-by-untracked docs" && [ -f $T/gits/spn3/docs ] && [ "$(cat $T/gits/spn3/docs)" = mine ] && [ "$(head_of $T/gits/spn3)" = "$before" ]'

# #59.2 a fetch must not outlive the run when the inner bash or the fetch subshell is killed alone. The inner bash gets KILL: it defers the
# other signals until its foreground subshell ends, so they would test the fetch's own limit and nothing else.
alone() { # alone WHICH SIG: WHICH is sub (the fetch subshell) or inner (the inner bash); 0 if nothing of the fixture remains after the run ended
  local p victim2
  rm -f "$T/hang.pid"
  perl -e 'setpgrp(0, 0); $SIG{INT} = $SIG{QUIT} = "DEFAULT"; exec @ARGV' env TMPDIR="$T/tmp" PATH="$T/bin:$PATH" REPO_SYNC_TIMEOUT=60 REPO_SYNC_FETCH_TIMEOUT=30 "$BIN" --repo "$T/gits/orph" >/dev/null 2>&1 & p=$!
  if ! fetching; then bad "#59 the fetch helper never started (a fixture failure, not a pass)"; kill -KILL -- "-$p" 2>/dev/null; wait $p 2>/dev/null; return 1; fi
  victim2=$(tool_pid "$1" "$(tail -1 "$T/hang.pid")")
  [ -n "$victim2" ] || { bad "#59 fixture: no $1 process found"; kill -KILL -- "-$p" 2>/dev/null; wait $p 2>/dev/null; return 1; }
  kill -"$2" "$victim2" 2>/dev/null; wait $p 2>/dev/null
  gone; local r=$?; pkill -KILL -f "$T/bin/git-remote-hang" 2>/dev/null; clear_tmp; return $r
}
for w in "sub TERM" "sub HUP" "inner KILL"; do
  check "#59 one process of the run killed alone ($w): the fetch and its helper are torn down when the run ends" 'alone $w'
done
clear_tmp

# #64 the outer limit fires while the fetch's own limit is still starting (between its fork and its handlers): the TERM must
# wait for the handlers, not kill the limit and orphan the fetch (own group, not yet registered). A `ps` shim stands in the
# gap: for the fetch's pid it reports back only once it has itself been sent TERM (the group TERM of the outer limit), so
# the TERM provably arrives inside the window; no sleep orders anything, and its own 20 s limit is a FAIL, never a pass.
mkdir -p "$T/pshim"
cat > "$T/pshim/ps" <<'PSSHIM'
#!/usr/bin/perl
use strict; use warnings; use POSIX qw(sigprocmask sigsuspend SIG_BLOCK SIG_UNBLOCK SIGTERM SIGALRM);
my @a = @ARGV; my $m = $ENV{PSMARK}; my ($pid) = map { $a[$_ + 1] } grep { $a[$_] eq "-p" } 0 .. $#a;
my $cmd = defined $pid ? `/bin/ps -o command= -p $pid 2>/dev/null` : "";
if ($cmd =~ / fetch / && !-e "$m.waited") {
  my $got = 0;
  sigprocmask(SIG_BLOCK, POSIX::SigSet->new(SIGTERM));   # first, whatever mask the caller handed down
  $SIG{TERM} = sub { $got = 1 };
  $SIG{ALRM} = sub { open(my $f, ">", "$m.timeout"); close $f; exit 1 };
  sigprocmask(SIG_UNBLOCK, POSIX::SigSet->new(SIGALRM)); alarm 20;
  open(my $f, ">", "$m.waited"); close $f;
  sigsuspend(POSIX::SigSet->new) until $got;
  open($f, ">", "$m.term"); close $f;
  alarm 0;
}
exec "/bin/ps", @a;
PSSHIM
chmod +x "$T/pshim/ps"
rm -f "$T/hang.pid" "$T/ps.mark".*
perl -e 'alarm shift; exec @ARGV' 60 env PATH="$T/pshim:$T/bin:$PATH" TMPDIR="$T/tmp" PSMARK="$T/ps.mark" REPO_SYNC_TIMEOUT=2 REPO_SYNC_FETCH_TIMEOUT=30 "$BIN" --repo "$T/gits/orph" >/dev/null 2>&1; rc=$?
check "#64 fixture: the run ended by itself, the fetch started, the ps shim held the fetch limit's start-up and was sent the outer TERM there" '[ $rc = 0 ] && [ -s $T/hang.pid ] && [ -e $T/ps.mark.waited ] && [ -e $T/ps.mark.term ] && [ ! -e $T/ps.mark.timeout ]'
gone; l=$(leftovers); check "#64 a TERM during the fetch limit's start-up leaves no fetch and no TERM-ignoring helper behind" '[ -z "$l" ] || { echo "$l" | sed "s/^/  leftover: /"; false; }'
[ -z "$l" ] || { pkill -KILL -f "$T/gits/orph" 2>/dev/null; pkill -KILL -f "$T/bin/git-remote-hang" 2>/dev/null; }
clear_tmp

# #59.3 the internal variables reach no git call at all (a core.fsmonitor hook runs inside git status)
mkrepo fsm; advance fsm b.txt x; printf '#!/bin/sh\necho called >> "%s/env.fsm"\nenv | grep "^REPO_SYNC_" | cut -d= -f1 | sort -u >> "%s/env.fsm"\n' "$T" "$T" > "$T/fsm.sh"; chmod +x "$T/fsm.sh"
git -C "$T/gits/fsm" config core.fsmonitor "$T/fsm.sh"; rm -f "$T/env.fsm"; sync --repo "$T/gits/fsm" >/dev/null
check "#59 a core.fsmonitor hook (run by git status) sees none of REPO_SYNC_INNER, REPO_SYNC_PGFILE, REPO_SYNC_DEADLINE" '[ -s $T/env.fsm ] && grep -q called $T/env.fsm && ! grep -qE "^REPO_SYNC_(INNER|PGFILE|DEADLINE)$" $T/env.fsm'

# #59.3 one wrapper for every git call: a logging git first on PATH sees the wrapper's options on every call repo-sync makes
# (main_of, the read-only calls, the fetch, the blocker walk, check-ignore, the merge)
mkdir -p "$T/shimlog"; printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$GITLOG"\nexec "%s" "$@"\n' "$realgit" > "$T/shimlog/git"; chmod +x "$T/shimlog/git"
WR=$T/wraproot; mkdir -p "$WR"; mkrepo wr1; advance wr1 b.txt x; mv "$T/gits/wr1" "$WR/"
mksparse wr2 cone; advance wr2 in/new theirs; echo mine > "$T/gits/wr2/in/new"; mv "$T/gits/wr2" "$WR/"
rm -f "$T/git.log"; out=$(PATH="$T/shimlog:$PATH" GITLOG=$T/git.log REPO_SYNC_ROOT=$WR sync --all)
wrapper='--literal-pathspecs -c gc.auto=0 -c maintenance.auto=false -c merge.autoStash=false '
logsaw() { local w; for w in "$@"; do grep -qF -- "$w" "$T/git.log" || return 1; done; }
check "#59 fixture: the logging git saw the fetch, the merge, check-ignore and worktree list" 'echo "$out" | grep -q "wr1: updated 1 commits" && echo "$out" | grep -q "wr2: skipped: blocked-by-untracked in/new" && logsaw " fetch " " merge " " check-ignore " " worktree list"'
allwrapped() { [ -s "$T/git.log" ] && ! awk -v w="$wrapper" 'index($0, w) != 1' "$T/git.log" | grep -q .; }
check "#59 every git call repo-sync makes goes through the one wrapper (its options first)" 'allwrapped || { awk -v w="$wrapper" "index(\$0, w) != 1" $T/git.log | head -3 | sed "s/^/  unwrapped: /"; false; }'

# #59.9 the blocker walk asks git a constant number of questions: the same git calls for 6 added paths as for 2000. Sparse
# (cone in/), each added in/eN is an untracked directory holding a file (named), and in/t, a tracked file, becomes a directory.
mkcount() { # mkcount NAME N
  mksparse "$1" cone; echo 1 > "$T/up/$1/in/t"; g -C "$T/up/$1" add -A; g -C "$T/up/$1" commit -q -m t; g -C "$T/up/$1" push -q origin HEAD:main 2>/dev/null; git -C "$T/gits/$1" pull -q --ff-only 2>/dev/null
  g -C "$T/up/$1" rm -q in/t; mkdir -p "$T/up/$1/in/t"
  ( cd "$T/up/$1/in" && seq 1 "$2" | sed 's|^|t/f|' | xargs touch && seq 1 "$2" | sed 's|^|e|' | xargs touch )
  g -C "$T/up/$1" add -A; g -C "$T/up/$1" commit -q -m many; g -C "$T/up/$1" push -q origin HEAD:main 2>/dev/null
  ( cd "$T/gits/$1/in" && for i in $(seq 1 "$2"); do mkdir "e$i" && echo mine > "e$i/keep"; done )
}
gitcalls() { rm -f "$T/git.log"; PATH="$T/shimlog:$PATH" GITLOG=$T/git.log sync --repo "$T/gits/$1" > "$T/$1.out"; wc -l < "$T/git.log" | tr -d ' '; }
mkcount cnt6 6; mkcount cnt2k 2000   # 6: at least the 5 blockers the line names (each named one gets a check-ignore call)
n6=$(gitcalls cnt6); n2k=$(gitcalls cnt2k)
check "#59 fixture: both are blocked by the untracked directories (+1 / +1995 more), bytes kept" 'grep -qx "$T/gits/cnt6: skipped: blocked-by-untracked in/e1 in/e2 in/e3 in/e4 in/e5 (+1 more)" $T/cnt6.out && grep -q "^$T/gits/cnt2k: skipped: blocked-by-untracked in/e1 .* (+1995 more)$" $T/cnt2k.out && [ "$(cat $T/gits/cnt2k/in/e2000/keep)" = mine ]'
check "#59 the blocker walk makes as many git calls for 2000 added paths as for 6 ($n6 / $n2k)" '[ -n "$n6" ] && [ "$n6" = "$n2k" ]'
check "#59 ... at most one ls-files call, and no sparse-checkout question" '[ "$(grep -c " ls-files" $T/git.log)" -le 1 ] && ! grep -q " check-rules" $T/git.log'

# #59.4 / #60 the limit function itself, from the tool's own text: the tombstone on every path, and the registry never signals group 0 or 1
limfn() { sed -n '/^limit() {/,/^}/p' "$BIN"; }
limrun() { # limrun REG ARGS...: run limit (REG [-a] SECONDS CMD...) from the tool's own text in a fresh bash
  bash -c "$(limfn)"$'\n''limit "$@"' _ "$@"
}
: > "$T/reg.alrm"; limrun "$T/reg.alrm" 1 sleep 5; rc=$?; gp=$(sed -n 's/^G \([0-9][0-9]*\) .*/\1/p' "$T/reg.alrm" | head -1)
check "#59 the limit that fires its alarm exits 124 and registers its group" '[ $rc = 124 ] && [ -n "$gp" ]'
check "#59 ... and writes the D tombstone on that path too" 'grep -qx "D $gp" $T/reg.alrm'
: > "$T/reg.norm"; limrun "$T/reg.norm" 5 true; gp=$(sed -n 's/^G \([0-9][0-9]*\) .*/\1/p' "$T/reg.norm" | head -1)
check "#59 a normal exit writes the tombstone" '[ -n "$gp" ] && grep -qx "D $gp" $T/reg.norm'
# #64 the signals the limit blocks around its fork are not blocked in the command it runs (a TERM to it must still kill it)
: > "$T/reg.mask"; o=$(limrun "$T/reg.mask" 5 sh -c 'kill -TERM $$; echo survived'); rc=$?
check "#64 the limited command starts with TERM unblocked: it dies of its own TERM, exit 143" '[ $rc = 143 ] && [ -z "$o" ]'
mkdir -p "$T/stub"
cat > "$T/stub/KillStub.pm" <<'STUB'
package KillStub;
# logs every kill and drops (and logs as BAD) any signal to group or process 0 or 1: nothing here can reach the real machine
BEGIN { *CORE::GLOBAL::kill = sub {
  my ($sig, @p) = @_; my @ok;
  open my $l, ">>", $ENV{KILL_LOG}; 
  for (@p) { if (abs($_) <= 1) { print $l "BAD $sig $_\n" } else { print $l "CALL $sig $_\n"; push @ok, $_ } }
  close $l; return @ok ? CORE::kill($sig, @ok) : 0 } }
1;
STUB
init_ls=$(ps -o lstart= -p 1 | sed 's/^ *//;s/ *$//'); rm -f "$T/kill.log"
printf 'G 1 %s\nG 0 x\nG -1 y\n' "$init_ls" > "$T/reg.bad"
PERL5OPT="-I$T/stub -MKillStub" KILL_LOG="$T/kill.log" limrun "$T/reg.bad" -a 1 sleep 5; rc=$?
check "#60 the registry guard: a registered group 1, 0 or -1 is never signalled (kill stubbed; the stub was active)" '[ $rc = 124 ] && grep -q "^CALL KILL" $T/kill.log && ! grep -q "^BAD" $T/kill.log'

# names are literal in the batched walk too: a clean tracked directory d* that upstream turns into a file, next to an untracked file dx
mkrepo df4; mkdir -p "$T/up/df4/d*"; echo x > "$T/up/df4/d*/x.txt"; g -C "$T/up/df4" add -A; g -C "$T/up/df4" commit -q -m dir; g -C "$T/up/df4" push -q origin HEAD:main 2>/dev/null; git -C "$T/gits/df4" pull -q --ff-only 2>/dev/null
g -C "$T/up/df4" rm -q -r 'd*'; echo file > "$T/up/df4/d*"; g -C "$T/up/df4" add -A; g -C "$T/up/df4" commit -q -m "dir to file"; g -C "$T/up/df4" push -q origin HEAD:main 2>/dev/null
echo mine > "$T/gits/df4/dx"
out=$(sync --repo "$T/gits/df4"); check "#59 a directory named d* with no untracked file in it is no blocker because of an untracked dx beside it (names are literal)" 'echo "$out" | grep -qx "$T/gits/df4: updated 1 commits"'
# the tombstone on the signal path
: > "$T/reg.sig"; bash -c "$(limfn)"$'\n''limit "$@"' _ "$T/reg.sig" 60 sleep 60 & lp=$!
for i in $(seq 1 80); do grep -q '^G ' "$T/reg.sig" && break; sleep 0.25; done   # the limit has registered its group
lpid=$(pgrep -P $lp | head -1); kill -TERM "$lpid" 2>/dev/null; wait $lp 2>/dev/null
gp=$(sed -n 's/^G \([0-9][0-9]*\) .*/\1/p' "$T/reg.sig" | head -1)
check "#59 a limit that is torn down by a TERM also writes the tombstone (and its group is gone)" '[ -n "$gp" ] && grep -qx "D $gp" $T/reg.sig && ! kill -0 -- "-$gp" 2>/dev/null'
# #59.5 bidi controls are replaced too
mkrepo bd; for n in 1 2 3 4; do case $n in 1) nm=$(printf 'e\342\200\256x.txt');; 2) nm=$(printf 'i\342\201\246y.txt');; 3) nm=$(printf 'm\342\200\216z.txt');; 4) nm=$(printf 'a\330\234w.txt');; esac; advance bd "$nm" x; printf 'mine\n' > "$T/gits/bd/$nm"; done
out=$(sync --repo "$T/gits/bd")
check "#59 bidi controls (U+202E, U+2066, U+200E, U+061C) in file names do not reach the output" 'echo "$out" | grep -q "blocked-by-untracked" && ! printf "%s" "$out" | LC_ALL=C grep -q -e "$(printf "\342\200\256")" -e "$(printf "\342\201\246")" -e "$(printf "\342\200\216")" -e "$(printf "\330\234")"'

# #59.6 a merge that failed after writing only NEW files is half-updated too (a repo that starts using Git LFS where git-lfs is missing)
mkrepo mfc; echo 'f*.bin filter=bad' > "$T/up/mfc/.gitattributes"; for i in 1 2 3; do echo $i > "$T/up/mfc/f$i.bin"; done; g -C "$T/up/mfc" add -A; g -C "$T/up/mfc" commit -q -m lfs; g -C "$T/up/mfc" push -q origin HEAD:main 2>/dev/null
git -C "$T/gits/mfc" config filter.bad.smudge "sh -c 'exit 1'"; git -C "$T/gits/mfc" config filter.bad.required true
out=$(sync --repo "$T/gits/mfc")
check "#59 fixture: the failed merge wrote the new .gitattributes and moved nothing tracked" '[ -e $T/gits/mfc/.gitattributes ] && [ -z "$(git -C $T/gits/mfc status --porcelain --untracked-files=no)" ]'
check "#59 ... and it is labelled half-updated" 'echo "$out" | grep -q "^$T/gits/mfc: skipped: merge-failed (work tree may be half-updated: see git status)$"'

# #59.8 the default branch is also checked out in a linked worktree: moving the ref would leave that worktree showing the update reversed as staged
mkrepo owt; advance owt b.txt x; git -C "$T/gits/owt" worktree add -q -f "$T/owt-wt" main >/dev/null 2>&1; before=$(head_of "$T/gits/owt")
out=$(sync --repo "$T/gits/owt"); check "#59 default branch checked out in a linked worktree: skipped: default-branch-in-other-worktree, nothing moved" 'echo "$out" | grep -q "^$T/gits/owt: skipped: default-branch-in-other-worktree" && [ "$(head_of $T/gits/owt)" = "$before" ] && [ -z "$(git -C $T/owt-wt status --porcelain)" ]'
out=$(sync --repo "$T/gits/owt" --quiet); out2=$(hook "$T/gits/owt"); check "#59 ... printed by the CLI (--quiet too), silent in the real hook" 'echo "$out" | grep -q "^$T/gits/owt: skipped: default-branch-in-other-worktree" && [ -z "$out2" ] && [ "$(head_of $T/gits/owt)" = "$before" ]'
mkrepo owt2; advance owt2 b.txt x; git -C "$T/gits/owt2" worktree add -q "$T/owt2-wt" -b other >/dev/null 2>&1
out=$(sync --repo "$T/gits/owt2"); check "#59 a linked worktree on another branch does not hold the update back" 'echo "$out" | grep -qx "$T/gits/owt2: updated 1 commits"'

# #59.9 the blocker walk makes a constant number of git calls, not one per added path
mkrepo big; echo 1 > "$T/up/big/big.txt"; g -C "$T/up/big" add -A; g -C "$T/up/big" commit -q -m base; g -C "$T/up/big" push -q origin HEAD:main 2>/dev/null; git -C "$T/gits/big" pull -q --ff-only 2>/dev/null
g -C "$T/up/big" rm -q big.txt; mkdir -p "$T/up/big/big.txt"; seq 1 2000 | sed 's|^|f|' | ( cd "$T/up/big/big.txt" && xargs touch )
g -C "$T/up/big" add -A; g -C "$T/up/big" commit -q -m file-to-dir; g -C "$T/up/big" push -q origin HEAD:main 2>/dev/null
out=$(sync --repo "$T/gits/big")
check "#59 2000 added files below a tracked file that became a directory: no blocker" 'echo "$out" | grep -qx "$T/gits/big: updated 1 commits"'
mkrepo big2; echo 1 > "$T/up/big2/stub"; g -C "$T/up/big2" add -A; g -C "$T/up/big2" commit -q -m base; g -C "$T/up/big2" push -q origin HEAD:main 2>/dev/null; git -C "$T/gits/big2" pull -q --ff-only 2>/dev/null
mkdir -p "$T/up/big2/blk"; seq 1 2000 | sed 's|^|f|' | ( cd "$T/up/big2/blk" && xargs touch ); g -C "$T/up/big2" add -A; g -C "$T/up/big2" commit -q -m many; g -C "$T/up/big2" push -q origin HEAD:main 2>/dev/null
echo mine > "$T/gits/big2/blk"
out=$(sync --repo "$T/gits/big2")
check "#59 2000 added files below one untracked file: it is named once" 'echo "$out" | grep -qx "$T/gits/big2: skipped: blocked-by-untracked blk" && [ "$(cat $T/gits/big2/blk)" = mine ]'

# --- the tool does not leave anything of its own behind
check "no stash, no extra branches created in any synced repo" '[ -z "$(git -C $T/gits/behind stash list)" ] && [ "$(git -C $T/gits/behind branch --format=%\(refname:short\))" = main ]'

[ $fail = 0 ] && echo "all tests passed" || { echo "SOME TESTS FAILED"; exit 1; }
