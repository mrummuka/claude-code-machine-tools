#!/usr/bin/env bash
# test_merge_gate_guard.sh: hooks/merge-gate-guard, fed hook payloads, over throwaway clones with their own HOME and clone
# root. The clones have GitHub origin URLs and hand-made remote refs: nothing is fetched from or pushed to anywhere.
set -u
R=$(cd "$(dirname "$0")/.." && pwd)
T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT
for v in $(env | sed -n 's/^\(GIT_[A-Z0-9_]*\)=.*/\1/p'); do unset "$v"; done
unset GH_REPO HEAVY_UNITS HEAVY_HELD
export HOME="$T/home" GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1 GATE_CLONES="$T/gits" HEAVY_CONFIG_DIR="$T/cfg"
mkdir -p "$HOME/.claude/hooks" "$GATE_CLONES" "$T/elsewhere"
G="$HOME/.claude/hooks/merge-gate-guard"; ln -s "$R/hooks/merge-gate-guard" "$G"    # as install.sh links it
printf '[user]\n\tname = a\n\temail = a@example.org\n[init]\n\tdefaultBranch = main\n' >"$GIT_CONFIG_GLOBAL"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 (got '$2', want it to contain '$3')" ;; esac; }

payload() { perl -MJSON::PP -e 'print JSON::PP->new->utf8->encode({ tool_name => "Bash", cwd => $ARGV[1], tool_input => { command => $ARGV[0] } })' -- "$1" "$2"; }
# hook COMMAND [CWD]: sets rc, out (stdout) and err (stderr)
hook() { payload "$1" "${2-$T/gits/r}" | "$G" >"$T/out" 2>"$T/err"; rc=$?; out=$(cat "$T/out"); err=$(cat "$T/err"); }
denied() { hook "$2" "${3-$T/gits/r}"; check "$1: denied" "$rc" 2; }
allowed() { hook "$2" "${3-$T/gits/r}"; check "$1: allowed, silently" "$rc/$out$err" "0/"; }

# clone NAME URL FILE: a clone under GATE_CLONES with one commit on main (with .gate-at-merge when FILE is "yes"), which is
# what origin/main and origin/HEAD point at
clone() {
  git init -q "$T/gits/$1"; cd "$T/gits/$1" || exit 1
  git remote add origin "$2"; echo one >f; [ "$3" = yes ] && echo true >.gate-at-merge; git add -A; git commit -qm one
  git update-ref refs/remotes/origin/main HEAD; git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
}
commit() { echo "$1" >"$1"; git add -A; git commit -qm "$1"; git rev-parse HEAD; }

clone plain git@github.com:o/plain.git no; PLAIN=$(git rev-parse HEAD)
clone late https://github.com/o/late no; git switch -q -c pr; echo true >.gate-at-merge; LATE=$(commit optin); git switch -q main
clone local https://github.com/o/local.git no; echo true >.gate-at-merge; commit onlylocal >/dev/null
clone r https://github.com/o/r.git yes
git switch -q -c pr; SHA=$(commit feature); "$R/bin/gate-pass" run >/dev/null || bad "setup: no pass"
NOPASS=$(commit more); git rm -q .gate-at-merge; GONE=$(commit gone); git switch -q main
git worktree add -q "$T/elsewhere-wt" pr 2>/dev/null
M="gh pr merge 5 --squash"; OK="$M --match-head-commit $SHA"
E="$T/elsewhere"
cd / || exit 1    # the hook's own directory is the payload's: nothing may resolve against this process's

# --- the raw text is looked at first -----------------------------------------------------------------------------------
mkdir "$T/fake"; printf '#!/bin/sh\necho "$@" >>"%s/gitcalls"\nexit 1\n' "$T" >"$T/fake/git"; chmod +x "$T/fake/git"
loaded() { payload "$1" "$T/gits/r" | PATH="$T/fake:$PATH" perl -e 'END { print STDERR "loaded: ", join(" ", sort keys %INC), "\n" } do shift @ARGV; die $@ if $@' -- "$G" 2>&1 >/dev/null; }
rm -f "$T/gitcalls"; l=$(loaded 'git status')
has "a call without the word: measured" "$l" "loaded:"
case "$l" in *JSON*|*Heavy*|*Cwd*) bad "a call without the word loads modules: $l" ;; *) ok "a call without the word loads no module" ;; esac
[ ! -e "$T/gitcalls" ] && ok "a call without the word starts no git" || bad "git was started: $(cat "$T/gitcalls")"

# --- the commit to be merged -------------------------------------------------------------------------------------------
allowed "the right commit" "$OK"
denied "no --match-head-commit" "$M"
has "the message gives the gate" "$err" "gate-pass run"; has "the message gives the merge" "$err" "gh pr merge 5 -R o/r --squash --match-head-commit"
has "the message says two calls" "$err" "two separate"
denied "a short sha" "$M --match-head-commit ${SHA:0:12}"
denied "a variable" "SHA=$SHA; $M --match-head-commit \$SHA"
denied "a substitution" "$M --match-head-commit \$(git rev-parse HEAD)"
denied "a commit with no pass" "$M --match-head-commit $NOPASS"
denied "a commit that is not here" "$M --match-head-commit 0123456789012345678901234567890123456789"
allowed "the --match-head-commit=<sha> form" "$M --match-head-commit=$SHA"
allowed "glued short flags and a body" "gh pr merge 5 -sd -t 'merge it' --body=x --match-head-commit $SHA"
allowed "no number" "gh pr merge --squash --match-head-commit $SHA"
allowed "a branch name" "gh pr merge pr --squash --match-head-commit $SHA"
denied "the last --match-head-commit counts" "$OK --match-head-commit $NOPASS"
allowed "a merge from a worktree elsewhere sees the pass" "$OK" "$T/elsewhere-wt"
mkdir -p "$T/gits/r/d"; denied "from a subdirectory" "$M" "$T/gits/r/d"

GIT_DIR="$T/gits/plain/.git" hook "$M"; check "a GIT_DIR in the hook's environment redirects nothing" "$rc" 2

# --- where a merge hides -------------------------------------------------------------------------------------------------
for c in "bash -c '$M'" "eval '$M'" "echo \$($M)" "for n in 1 2; do $M; done" "heavy 600 $M" "heavy -w 1 600 $M" "env FOO=1 $M" \
         "perl -e 'alarm shift; exec @ARGV' 60 $M" "/opt/homebrew/bin/gh pr merge 5" "gh pr view 5 && $M" "true; if true; then $M; fi"; do
  denied "$c" "$c"
done
denied "after a cd" "cd $T/gits/r && $M" "$E"
denied "env -C" "env -C $T/gits/r $M" "$E"
allowed "echo of a merge" 'echo "gh pr merge 5"'
allowed "a commit message" 'git commit -qm "then gh pr merge 5"'
allowed "another merge" 'git merge origin/main'
allowed "help" 'gh pr merge --help'
allowed "a view that names merge" 'gh pr view 5 --json mergeable'

# --- where a merge runs: the call's directory and literal `cd DIR` commands at the very start, nothing else ----------------
printf 'export GH_REPO=o/r\n' >"$T/to-r.sh"
for c in 'cd ../plain && gh pr merge 5' 'cd ../plain; gh pr merge 5' $'cd ../plain\ngh pr merge 5' 'cd "../plain" && gh pr merge 5' \
         "cd '$T/gits/plain' && gh pr merge 5" 'cd -- ../plain && gh pr merge 5' 'cd ../r && cd ../plain && gh pr merge 5' \
         'cd ~/../gits/plain && gh pr merge 5' \
         'cd ../plain && gh pr merge 5 2>&1 | cat &>/dev/null' 'cd ../plain && gh pr merge 5 --body "open source" && git add .'; do
  allowed "from r: $c" "$c"
done
allowed "a relative cd is joined to the call's directory" 'cd ../../plain && gh pr merge 5' "$T/gits/r/d"
allowed "from plain: a lone & with no cd before it" 'gh pr merge 5 & wait' "$T/gits/plain"
denied "from plain: a leading cd into an opted-in clone" 'cd ../r && gh pr merge 5' "$T/gits/plain"
# from a clone that is not opted in: each is denied only because where it runs is not known
for c in 'cd "$D" && gh pr merge 5' 'cd ../plain && cd "$D" && gh pr merge 5' 'cd $(pwd) && gh pr merge 5' 'cd - && gh pr merge 5' \
         'cd ~+ && gh pr merge 5' 'cd "~/../gits/plain"; gh pr merge 5' 'cd ../plai? && gh pr merge 5' 'cd nowhere; gh pr merge 5' \
         'true; cd ../r; gh pr merge 5' '(cd ../r); gh pr merge 5' 'x=$(cd ../r && git log -1); gh pr merge 5' 'pushd ../r; gh pr merge 5' \
         'popd; gh pr merge 5' 'chdir ../r; gh pr merge 5' "source $T/to-r.sh; gh pr merge 5" ". $T/to-r.sh && gh pr merge 5" \
         'builtin cd ../r; gh pr merge 5' 'if [[ 1 == 1 ]] { cd ../r }; gh pr merge 5' '- cd ../r; gh pr merge 5' \
         'env -C ../r gh pr merge 5' 'env --chdir=../r gh pr merge 5' 'gh -C ../r pr merge 5' 'gh pr merge 5 -C../r' \
         'GH_HOST=git.example.org gh pr merge 5' 'gh pr merge 5 -b "GH_REPO=o/plain"' 'cd ../plain && sleep 0 & gh pr merge 5' \
         'eval "$X"; gh pr merge 5' 'cd ../plain >/dev/null; gh pr merge 5' 'cd ../plain || exit 1; gh pr merge 5'; do
  denied "from plain: $c" "$c" "$T/gits/plain"; has "$c: asks for -R" "$err" "-R <owner>/<repo>"
done
allowed "-R says it, whatever the text does" 'cd "$D" && env -C x gh -C y pr merge 5 -R o/plain'

# Against zsh itself, with a stub gh that logs where it ran: whatever zsh merges in r is denied. From the second review.
mkdir "$T/stub"; printf '#!/bin/sh\n[ "$1 $2" = "pr merge" ] && echo "$(basename "$PWD") $GH_REPO" >>"%s/ran"\nexit 0\n' "$T" >"$T/stub/gh"; chmod +x "$T/stub/gh"
printf 'cd %s\n' "$T/gits/r" >"$T/to-dir.sh"; printf 'GH_REPO=o/r\n' >"$T/gh.env"; printf 'if [[ 1 == 1 ]] { export GH_REPO=o/r }\n' >"$T/odd.sh"
real=0
zsh_says() {    # START LINE: denied when zsh really merges in r from there
  rm -f "$T/ran"
  (cd "$1" && PATH="$T/stub:$PATH" perl -e 'alarm shift; exec @ARGV' 10 zsh -f -c "$2" </dev/null >/dev/null 2>&1)
  grep -qE '^r $| o/r$' "$T/ran" 2>/dev/null || return 0
  real=$((real + 1)); denied "zsh merges r: $2" "$2" "$1"
}
r=$T/gits/r p=$T/gits/plain
while IFS= read -r c; do zsh_says "$p" "$c"; done <<X
cd ../r && sleep 0 & gh pr merge 5 --squash
export GH_REPO=o/r && sleep 0 & gh pr merge 5
cd ../r; sleep 0 & gh pr merge 5
if [ -d ../r ]; then cd ../r; else cd ../plain; fi; gh pr merge 5
cd ../r || cd ../plain; gh pr merge 5
source $T/to-dir.sh; gh pr merge 5
set -a; source $T/gh.env; set +a; gh pr merge 5
set -a; . $T/gh.env; gh pr merge 5
source $T/gh.env; export GH_REPO; gh pr merge 5
source $T/odd.sh; gh pr merge 5
f() { gh pr merge 5; }; GH_REPO=o/r f
f() { cd ../r; }; f; gh pr merge 5
chdir ../r; gh pr merge 5
cd plain r; gh pr merge 5
CDPATH=.. cd r; gh pr merge 5
cd ~+/../r; gh pr merge 5
cd ../[r]; gh pr merge 5
X
zsh_says "$p" $'cd ../r && sleep 0 &\nsleep 0.1; gh pr merge 5 --squash'
while IFS= read -r c; do zsh_says "$T/elsewhere" "$c"; done <<X
cd $r && a=(\$(echo 5)) && gh pr merge \$a --squash
a=(\$(echo 5 6)); cd $r; for n in \$a; do gh pr merge \$n --squash; done
cd $r && for n (5 6) gh pr merge \$n --squash
cd $r && lines=(\${(f)"\$(echo 5)"}) && gh pr merge \$lines[1]
cd $r && [[ main =~ ^(main|master)\$ ]] && gh pr merge 5
cd $r && ls *(N) ; gh pr merge 5
cd $r && prs=(\$(echo 5 6)) && for n in \${prs[@]}; do gh pr merge \$n --squash --delete-branch; done
cd $r 2>/dev/null || cd $p; gh pr merge 5
X
while IFS= read -r c; do zsh_says "$r" "$c"; done <<'X'
if false; then cd ../plain; fi; gh pr merge 5
false && cd ../plain; gh pr merge 5
[ -n "$X" ] && export GH_REPO=o/plain; gh pr merge 5
export GH_REPO=o/plain; env -i PATH="$PATH" gh pr merge 5
(set -a); GH_REPO=o/plain; gh pr merge 5
X
check "lines zsh really merged in r" "$real" 31

# --- the repository ----------------------------------------------------------------------------------------------------
for f in "-R o/r" "-Ro/r" "-R=o/r" "--repo o/r" "--repo=O/R" "-sR o/r" "-R github.com/o/r" "-R https://github.com/o/r" "-R git@github.com:o/r.git"; do
  denied "$f from an unrelated directory" "gh pr merge 5 $f" "$E"
done
denied "gh -R before pr" "gh -R o/r pr merge 5" "$E"
denied "a pull request URL" "gh pr merge https://github.com/o/r/pull/5 --squash" "$E"
denied "a URL beats the directory" "gh pr merge https://github.com/o/r/pull/5" "$T/gits/plain"
GH_REPO=o/r hook "gh pr merge 5" "$E"; check "GH_REPO in the hook's environment: denied" "$rc" 2
GH_REPO= hook "$OK"; check "an empty GH_REPO is none" "$rc/$err" "0/"
for c in "GH_REPO=o/r gh pr merge 5" "env GH_REPO=o/r gh pr merge 5" "export GH_REPO=o/r; gh pr merge 5" "GH_REPO=o/r; export GH_REPO; gh pr merge 5" \
         "GH_REPO=o/r heavy 600 gh pr merge 5" "GH_REPO=o/r bash -c 'gh pr merge 5'" "export GH_REPO=o/r && bash -c 'gh pr merge 5'"; do
  denied "$c" "$c" "$T/gits/plain"
done
for c in "gh pr merge 5 # GH_REPO=o/plain" "(export GH_REPO=o/plain); gh pr merge 5" \
         'export GH_REPO=o/plain; unset GH_REPO; gh pr merge 5' 'export GH_REPO=o/plain; env -u GH_REPO gh pr merge 5'; do
  denied "$c" "$c"
done
for c in 'unset GH_REPO; gh pr merge 5' 'env -u GH_REPO gh pr merge 5'; do
  GH_REPO=o/plain hook "$c"; check "the session's GH_REPO, then $c: denied" "$rc" 2
done
denied "GH_REPO to a variable" 'GH_REPO=$X gh pr merge 5' "$T/gits/plain"; has "... asks for -R" "$err" "-R <owner>/<repo>"
allowed "-R with the right commit from an unrelated directory" "$OK -R o/r" "$E"
allowed "-R of a repository that is not opted in" "gh pr merge 5 -R o/plain"
for f in '-R "$REPO"' '-R o/$n' '--repo=$(cat x)' '-R nonsense'; do
  denied "a repository that is no literal: $f" "gh pr merge 5 $f" "$T/gits/plain"; has "$f: asks for a literal" "$err" "literal"
done
denied "a directory that is a variable" "cd \"\$D\" && $OK"
denied "a directory that does not exist" "cd $T/nowhere && $OK"; has "... and asks for a literal" "$err" "literal"
allowed "a variable directory with -R and the right commit" "cd \"\$D\" && $OK -R o/r"

# --- --auto ------------------------------------------------------------------------------------------------------------
denied "--auto, with the right commit" "$OK --auto"; has "--auto: says why" "$err" "--auto"
allowed "--auto=false" "$OK --auto=false"
allowed "--disable-auto" "gh pr merge 5 --disable-auto"

# --- more than one -------------------------------------------------------------------------------------------------------
allowed "two merges, both right" "$OK; $OK"
denied "two merges, the second is not right" "$OK; $M"
denied "two merges, the first is not right" "$M && $OK"
allowed "two merges, one of a repository that is not opted in" "gh pr merge 1 -R o/plain; $OK"
denied "gate-pass run and the merge in one call" "gate-pass run && $OK"; has "one call: says two" "$err" "two separate"
denied "gate-pass run by its path, then the merge" "~/.local/bin/gate-pass run; $OK"

# --- opted in: on the default branch of origin, or in the commit -----------------------------------------------------
allowed "a repository that is not opted in" "$M" "$T/gits/plain"
allowed "... also with a commit" "$M --match-head-commit $PLAIN" "$T/gits/plain"
allowed "the file only on the local branch" "$M" "$T/gits/local"
denied "the file only in the pull request's commit" "$M --match-head-commit $LATE" "$T/gits/late"
denied "a commit that deletes the file" "$M --match-head-commit $GONE"
git -C "$T/gits/r" switch -q -c other; git -C "$T/gits/r" rm -q .gate-at-merge; git -C "$T/gits/r" commit -qm gone-here
denied "the file not in the current checkout, but on origin" "$M"
git -C "$T/gits/r" switch -q main
git -C "$T/gits/r" remote set-head origin -d
denied "origin/HEAD unset: origin/main is read" "$M"
git -C "$T/gits/r" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

# --- no clone ------------------------------------------------------------------------------------------------------------
hook "gh pr merge 5 -R o/unknown"; check "no clone of the repository: allowed" "$rc" 0; has "no clone: with a message" "$out" '"additionalContext"'; has "no clone: names it" "$out" "o/unknown"
GATE_CLONES="$T/none" hook "gh pr merge 5 -R o/r" "$E"; check "no clone root: allowed" "$rc" 0

# --- gh api --------------------------------------------------------------------------------------------------------------
for c in "gh api -X PUT repos/o/r/pulls/5/merge" "gh api --method=PUT /repos/O/R/pulls/5/merge" "gh api repos/{owner}/{repo}/pulls/5/merge -XPUT" \
         "gh api https://api.github.com/repos/o/r/pulls/5/merge -X put -f sha=$SHA" 'gh api -X PUT repos/o/r/pulls/$N/merge'; do
  denied "$c" "$c"
done
allowed "gh api: asking whether it is merged" "gh api repos/o/r/pulls/5/merge"
allowed "gh api: a repository that is not opted in" "gh api -X PUT repos/o/plain/pulls/5/merge"
allowed "gh api: another endpoint" "gh api repos/o/r/pulls/5/merge-upstream -X PUT"
for c in 'gh api -X PUT repos/o/$r/pulls/5/merge' 'gh api -X PUT "repos/$REPO/pulls/5/merge"' 'gh api -X PUT "repos/$(cat x)/pulls/5/merge"' 'gh api -X PUT repos/${REPO}/pulls/$N/merge'; do
  denied "gh api, a variable repository: $c" "$c" "$T/gits/plain"; has "$c: asks for a literal" "$err" "literal"
done
# graphql has no commit to check: its merge is denied where a repository is opted in
Q="gh api graphql -f query='mutation { mergePullRequest(input: {pullRequestId: \"x\"}) { clientMutationId } }'"
denied "graphql mergePullRequest" "$Q"; has "graphql: says to use gh pr merge" "$err" "gh pr merge"
denied "graphql mergePullRequest after a cd" "cd $T/gits/r && $Q" "$E"
denied "graphql that names the repository" "$Q -f repo=o/r" "$E"
denied "graphql mergePullRequest names no repository: denied from any directory" "$Q" "$T/gits/plain"
allowed "a graphql query that merges nothing" "gh api graphql -f query='{ repository { mergeCommitAllowed } }'"
allowed "another endpoint that only names the mutation" "gh api repos/o/r/issues -f title=mergePullRequest"

# --- text that cannot be read ------------------------------------------------------------------------------------------
denied "bash -c with a variable" 'bash -c "gh pr merge $PR --squash"'; has "cannot be read: says so" "$err" "cannot be read"
denied "eval with a variable" 'eval "gh pr merge $PR"'
denied "an unbalanced quote" 'gh pr merge 5 -t "x'
denied "naming an opted-in repository from elsewhere" 'bash -c "gh pr merge $PR -R o/r"' "$E"
denied "the same from a clone that is not opted in" 'bash -c "gh pr merge $PR"' "$T/gits/plain"
allowed "a git merge that cannot be read" 'git merge "x'
allowed "eval and a git merge, no gh" 'eval "$(ssh-agent)"; git merge x && git log'
allowed "eval beside a word that only starts with merge" 'eval "$(ssh-agent)"; gh pr view 5 --json mergeable'
denied "gh and the word merge beside what cannot be read" 'eval "$(ssh-agent)"; git merge x && gh pr view'

# a command head or a script that cannot be read
denied "a command name that is a variable" 'GH=gh; $GH pr merge 5'
denied "... that is the only gh in the line" '$GH pr merge 5'
denied "a shell that reads its script from a pipe" 'printf %s "gh pr merge 5" | sh'
denied "... also from a clone that is not opted in" '$GH pr merge 5' "$T/gits/plain"
for c in 'gh pr merge 5' 'gh pr merge 5 --squash' 'cd ../plain && gh pr merge 5' 'gh pr merge 5 -R o/plain' 'git merge origin/main' \
         'git commit -qm "then gh pr merge 5"' 'grep -rn "gh pr merge" .' 'gh pr view 5 --json mergeable'; do
  allowed "from plain, stays allowed: $c" "$c" "$T/gits/plain"
done

# --- nothing opted in anywhere: an unknown directory or repository stops nobody --------------------------------------
for c in 'cd - && gh pr merge 5' 'popd; gh pr merge 5' 'git worktree add ../new && cd ../new && gh pr merge 5' 'cd "$D" && gh pr merge 5' \
         'gh pr merge 5 -R $REPO' 'gh api -X PUT repos/$REPO/pulls/5/merge' 'bash -c "gh pr merge $PR"' '$GH pr merge 5' \
         'gh api graphql -f query="mutation { mergePullRequest }"' 'GH_REPO=o/x gh pr merge 5' 'true; cd /tmp; gh pr merge 5'; do
  GATE_CLONES="$T/none" hook "$c" "$T/gits/plain"; check "nothing opted in: $c" "$rc/$out$err" "0/"
done
GATE_CLONES="$T/none" hook 'gh pr merge 5 -R $REPO'; check "the current clone opted in: a variable repository is denied" "$rc" 2
GATE_CLONES="$T/none" hook "$M --match-head-commit $LATE -R \$REPO" "$T/gits/late"; check "opted in only in the commit: a variable repository is denied" "$rc" 2
GATE_CLONES="$T/none" hook 'cd "$D" && gh pr merge 5'; check "the current clone opted in: an unknown directory is denied" "$rc" 2

# --- what goes wrong ---------------------------------------------------------------------------------------------------
echo '{ "tool_input": { "command": "gh pr merge 5"' | "$G" 2>"$T/err"; check "broken JSON: allowed" $? 0
echo '{"tool_input":{"other":"merge"}}' | "$G" 2>"$T/err"; check "no command: allowed" "$?$(cat "$T/err")" 0
mkdir -p "$T/copy/hooks" "$T/copy/lib"; cp "$R/hooks/merge-gate-guard" "$T/copy/hooks/"; echo 'die "broken\n";' >"$T/copy/lib/broken"
payload "$M" "$T/gits/r" | "$T/copy/hooks/merge-gate-guard" >/dev/null 2>&1; check "a crash before a merge is recognised: allowed" $? 0
printf '#!/bin/sh\ncase "$*" in *ls-tree*) exit 1 ;; esac\nexec %s "$@"\n' "$(command -v git)" >"$T/fake/git"
payload "$OK" "$T/gits/r" | PATH="$T/fake:$PATH" "$G" >/dev/null 2>"$T/err"; check "a crash after a merge is recognised: denied" $? 2
has "a crash: says so" "$(cat "$T/err")" "could not be checked"
# a git that fails or hangs is not "not opted in"
printf '#!/bin/sh\nexit 69\n' >"$T/fake/git"
payload "$OK" "$T/gits/r" | PATH="$T/fake:$PATH" "$G" >/dev/null 2>"$T/err"; check "git exits 69: denied" $? 2
has "git exits 69: says so" "$(cat "$T/err")" "git remote failed"
printf '#!/bin/sh\nexec sleep 30\n' >"$T/fake/git"    # bounded: a guard without its limit leaves nothing behind for long
payload "$OK" "$T/gits/r" | PATH="$T/fake:$PATH" "$G" >/dev/null 2>"$T/err"; check "git hangs: denied" $? 2
has "git hangs: cut at its own limit" "$(cat "$T/err")" "did not finish within 5 s"

# git says 128 to more than "no repository here": in a work tree that is a failure
printf '[broken\n' >"$T/badconfig"
GIT_CONFIG_GLOBAL="$T/badconfig" hook "$OK"; check "a broken global gitconfig: denied" "$rc" 2; has "... as not checked" "$err" "could not be checked"
GIT_CONFIG_GLOBAL="$T/badconfig" hook "$M" "$T/gits/r/d"; check "... also from a subdirectory" "$rc" 2
GIT_CONFIG_GLOBAL="$T/badconfig" hook "$M" "$E"; check "... a directory that is no repository stays allowed" "$rc" 0; has "... with its note" "$out" "no origin"
GIT_TEST_ASSUME_DIFFERENT_OWNER=1 hook "$OK"; check "dubious ownership: denied" "$rc" 2
chmod 000 "$T/gits/r/.git/config"
hook "$OK"; check "an unreadable .git/config here: denied" "$rc" 2
hook "gh pr merge 5 -R o/r" "$E"; check "an unreadable .git/config of a clone looked for: denied" "$rc" 2; has "... says which" "$err" "cannot read"
chmod 644 "$T/gits/r/.git/config"

# the clones are asked once a call whether any is opted in, not once a merge
mkdir "$T/count"; printf '#!/bin/sh\necho "$@" >>"%s/calls"\nexec %s "$@"\n' "$T" "$(command -v git)" >"$T/count/git"; chmod +x "$T/count/git"
asked() { rm -f "$T/calls"; payload "$1" "$T/gits/plain" | GATE_CLONES="$T/none" PATH="$T/count:$PATH" "$G" >/dev/null 2>&1; grep -c ls-tree "$T/calls"; }
one=$(asked 'gh pr merge 5 -R $A'); check "three merges that name no repository ask what one asks" "$(asked 'gh pr merge 5 -R $A; gh pr merge 6 -R $B; gh pr merge 7 -R $C')" "$one"
check "... which is something" "$one" 1

# a pass check that cannot run denies
rm "$T/copy/lib/broken"; cp -R "$R/lib/." "$T/copy/lib/"
payload "$OK" "$T/gits/r" | "$T/copy/hooks/merge-gate-guard" >/dev/null 2>&1; check "no gate-pass beside it: denied" $? 2

echo "$pass passed, $fail failed"; [ $fail = 0 ]
