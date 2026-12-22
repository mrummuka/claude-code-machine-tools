#!/usr/bin/env bash
# test_gate_pass.sh: bin/gate-pass (run, check, push) in throwaway repositories with their own HOME and settings.
set -u
R=$(cd "$(dirname "$0")/.." && pwd); P="$R/bin/gate-pass"
T=$(cd "$(mktemp -d)" && pwd -P); trap 'chmod -R u+rw "$T"; rm -rf "$T"' EXIT
for v in $(env | sed -n 's/^\(GIT_[A-Z0-9_]*\)=.*/\1/p'); do unset "$v"; done
unset GATE_PASS_RUNNING
export HOME=$T GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1 GATE_SETTINGS="$T/settings.json" GATE_GUARD="$T/guard"
printf '[user]\n\tname = a\n\temail = a@example.org\n[init]\n\tdefaultBranch = main\n[protocol "file"]\n\tallow = always\n' >"$GIT_CONFIG_GLOBAL"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 (got '$2', want it to contain '$3')" ;; esac; }

# gate "BODY": what the committed line runs from now on (kept outside the repository, so it is no part of the tree)
gate() { printf 'echo ran >>"%s/ran"\n%s\n' "$T" "$1" >"$T/gate.sh"; rm -f "$T/ran"; }
ran() { [ -e "$T/ran" ] && echo yes || echo no; }
# repo NAME: a clone of a bare origin with a committed .gate-at-merge, on branch main, as the current directory
repo() {
  git init -q --bare "$T/origin/$1.git"
  git clone -q "$T/origin/$1.git" "$T/$1" 2>/dev/null; cd "$T/$1" || exit 1
  printf '# the gate\nexec sh %s/gate.sh\n' "$T" >.gate-at-merge; echo one >f; printf 'ignored\n' >.gitignore
  git add -A; git commit -qm one; git push -q origin main; git remote set-head origin main
  gate 'exit 0'
}
tree() { git rev-parse "${1:-HEAD}^{tree}"; }
record() { echo "$(git rev-parse --git-common-dir)/gate-pass/$(tree)"; }
recorded() { [ -e "$(record)" ] && echo yes || echo no; }
# mkrecord AGE: a record of HEAD's tree, AGE seconds old
mkrecord() { mkdir -p "$(dirname "$(record)")"; printf 'time: %s\n' $(($(date +%s) - $1)) >"$(record)"; }
forget() { rm -rf "$(git rev-parse --git-common-dir)/gate-pass"; }
run() { out=$("$P" run 2>&1); rc=$?; }
reset() { git reset -q --hard; git clean -qfdx; forget; gate 'exit 0'; }

# --- run: a pass, and what it takes ----------------------------------------------------------------------------------
repo a
"$P" check; check "no pass yet: check exits 1" $? 1
run; check "run: exit 0" "$rc" 0; check "run: the gate ran" "$(ran)" yes; check "run: the tree is recorded" "$(recorded)" yes
has "record: the commit" "$(cat "$(record)")" "commit: $(git rev-parse HEAD)"
has "record: the command" "$(cat "$(record)")" "command: exec sh $T/gate.sh"
has "record: the seconds" "$(cat "$(record)")" "seconds: "
"$P" check; check "check: exit 0 with a pass" $? 0
"$P" check HEAD; check "check <commit>: exit 0" $? 0
"$P" check nonsense 2>/dev/null; check "check: an unknown commit exits 2" $? 2
"$P" check --bogus 2>/dev/null; check "check: an option as the commit exits 2" $? 2
(cd "$T" && "$P" check 2>/dev/null); check "check: outside a repository exits 2" $? 2
"$P" nonsense 2>/dev/null; check "an unknown subcommand exits 2" $? 2
gate 'exit 0'; run; check "run on a passed tree: exit 0" "$rc" 0; check "run on a passed tree: the gate is not run again" "$(ran)" no
has "run on a passed tree says so" "$out" "pass already"

# --- run refuses a tree that is not HEAD -------------------------------------------------------------------------------
refused() { run; check "$1: run refuses" "$rc" 1; has "$1: the path is named" "$out" "$2"; check "$1: the gate did not run" "$(ran)" no; check "$1: nothing recorded" "$(recorded)" no; }
reset; echo two >f; git add f; refused "a staged change" f
reset; echo two >f; refused "a changed file" f
reset; echo x >newfile; refused "an untracked file" newfile
reset; git update-index --assume-unchanged f; echo two >f; refused "an assume-unchanged file" f
git update-index --no-assume-unchanged f
reset; git update-index --skip-worktree f; echo two >f; refused "a skip-worktree file" f
git update-index --no-skip-worktree f
reset; git config status.showUntrackedFiles no; echo x >newfile; refused "showUntrackedFiles=no and a new file" newfile
git config --unset status.showUntrackedFiles
reset; echo x >ignored; run; check "an ignored file is allowed" "$rc" 0
reset; git init -q "$T/subsrc"; (cd "$T/subsrc" && echo s >s && git add s && git commit -qm s)
git submodule -q add "$T/subsrc" sub; git config -f .gitmodules submodule.sub.ignore all; git add -A; git commit -qm sub
echo dirt >sub/s; refused "a dirty submodule, ignore=all in .gitmodules" sub
git reset -q --hard HEAD~1 2>/dev/null; rm -rf sub .git/modules

# --- the command is the committed one ---------------------------------------------------------------------------------
reset; echo '.gate-at-merge filter=swap' >.git/info/attributes; git config filter.swap.clean "sed 's|^false\$|exec sh $T/gate.sh|'"
printf '# the gate\nfalse\n' >.gate-at-merge; git add .gate-at-merge    # the same blob: only the disk differs
[ -z "$(git status --porcelain)" ] || bad "setup: the filtered file should look clean"
run; check "the command is read from HEAD, not from disk" "$rc" 0
git config --unset filter.swap.clean; rm .git/info/attributes; git checkout -q -- .gate-at-merge 2>/dev/null; reset
printf '# c\n\nexec sh %s/gate.sh\n# d\ndeploys: live\n' "$T" >.gate-at-merge; git commit -qam comments; run; check "comments, blanks and deploys: lines are not the command" "$rc" 0
printf 'exec sh %s/gate.sh\nfalse\n' "$T" >.gate-at-merge; git commit -qam two; forget; run; check "a second command line: exit 2" "$rc" 2; check "a second command line: nothing recorded" "$(recorded)" no
printf '# only\n' >.gate-at-merge; git commit -qam none; run; check "no command line: exit 2" "$rc" 2
git rm -q .gate-at-merge; git commit -qm gone; run; check "no .gate-at-merge in HEAD: exit 2" "$rc" 2
git reset -q --hard origin/main

# --- the run itself -----------------------------------------------------------------------------------------------------
reset; gate 'git commit -q --allow-empty -m moved'; run; check "HEAD moved during the run: non-zero" "$rc" 1; check "HEAD moved: nothing recorded" "$(recorded)" no; has "HEAD moved: says so" "$out" "HEAD moved"
git reset -q --hard origin/main
reset; gate 'echo changed >f'; run; check "a file changed during the run: non-zero" "$rc" 1; check "a file changed: nothing recorded" "$(recorded)" no; has "a file changed: named" "$out" "M f"
reset; gate 'exit 3'; run; check "a failed gate: its exit code passes through" "$rc" 3; check "a failed gate: nothing recorded" "$(recorded)" no
reset; gate 'kill -TERM $$'; run; check "a gate that was killed: 128+signal" "$rc" 143; check "a gate that was killed: nothing recorded" "$(recorded)" no
# gate-pass itself is told to stop: the signal reaches the gate, and even a gate that then exits 0 records nothing
reset; rm -f "$T/got"; gate "trap 'echo got >$T/got; exit 0' TERM; kill -TERM \$PPID; for i in \$(seq 100); do sleep 0.1; done"
run; check "gate-pass killed: the gate got the signal" "$(cat "$T/got" 2>/dev/null)" got; check "gate-pass killed: 128+signal" "$rc" 143; check "gate-pass killed: nothing recorded" "$(recorded)" no
# the signal goes to the gate's whole process group: a child of the gate that is still running gets it too
# The child is perl: it has its handler before it sends the signal, and waits for it, for at most 10 s.
for s in TERM:TERM INT:INT HUP:HUP ALRM:ALRM QUIT:TERM; do
  sent=${s%:*} got=${s#*:}; reset; rm -f "$T/grand"
  printf '%s\n' "\$SIG{$got} = sub { open my \$h, '>', '$T/grand'; print \$h 'got'; close \$h; exit 0 }; kill '$sent', \$ENV{GP}; select undef, undef, undef, 0.05 for 1 .. 200;" >"$T/grand.pl"
  gate "trap 'exit 0' $got; GP=\$PPID perl $T/grand.pl"
  run; check "SIG$sent to gate-pass: a child of the gate gets SIG$got" "$(cat "$T/grand" 2>/dev/null)" got; check "SIG$sent: nothing recorded" "$(recorded)" no
done
# a gate line that runs gate-pass run again: refused, not repeated without end (the marker file stops the test's own recursion)
reset; rm -f "$T/deep" "$T/inner"; gate "[ -e $T/deep ] && exit 9; : >$T/deep; \"$P\" run >$T/inner 2>&1; echo \$? >>$T/inner"
run; check "run inside run: refused" "$(tail -1 "$T/inner")" 1; has "run inside run: says why" "$(cat "$T/inner")" "inside"
# both clones run gate.sh, which does nothing the second time through (in b2)
repo b2; cd "$T/a" || exit 1; reset; gate "[ \"\$PWD\" = $T/b2 ] && exit 0; cd $T/b2 && \"$P\" run"
run; check "a run of another clone inside a gate is allowed" "$rc" 0

# a record that another run of the same tree wrote meanwhile
other="mkdir -p .git/gate-pass; echo \"time: \$(date +%s)\" >.git/gate-pass/$(tree)"
reset; gate "$other; exit 75"; run; check "exit 75: passes through" "$rc" 75; check "exit 75: the record stays" "$(recorded)" yes
reset; gate "$other; exit 1"; run; check "a failure: exit 1" "$rc" 1; check "a failure removes an earlier pass of the tree" "$(recorded)" no
reset; gate '[ -z "$(cat)" ]'; out=$(echo hello | "$P" run 2>&1); check "stdin of the gate is /dev/null" $? 0
reset; mkdir -p d/e; gate 'test -f .gate-at-merge'; out=$(cd d/e && "$P" run 2>&1); check "run from a subdirectory: the gate runs at the top" $? 0; check "run from a subdirectory: recorded" "$(recorded)" yes
(cd d/e && "$P" check); check "check from a subdirectory" $? 0

# --- which records count -------------------------------------------------------------------------------------------------
reset; mkrecord $((6 * 86400)); "$P" check; check "a 6 day old pass counts" $? 0
mkrecord $((8 * 86400)); "$P" check; check "an 8 day old pass does not count" $? 1
mkrecord -3600; "$P" check; check "a pass dated in the future does not count" $? 1
: >"$(record)"; "$P" check; check "an empty record does not count" $? 1
mkrecord 0; chmod 000 "$(record)"; "$P" check; check "an unreadable record does not count" $? 1; chmod 600 "$(record)"
mkrecord $((8 * 86400)); run; check "an old pass: the gate runs again" "$(ran)" yes

# --- shared by the clone, and by tree --------------------------------------------------------------------------------------
reset; run; git worktree add -q -b other "$T/wt" 2>/dev/null; (cd "$T/wt" && "$P" check); check "a pass from worktree A is seen from B" $? 0
git commit -q --amend -m "another message"; "$P" check; check "an amended message with the same tree still passes" $? 0
git reset -q --hard origin/main

# --- a caller's git environment -----------------------------------------------------------------------------------------
repo b; cd "$T/a" || exit 1; reset
out=$(GIT_DIR="$T/b/.git" GIT_INDEX_FILE="$T/b/.git/index" GIT_WORK_TREE="$T/b" GIT_COMMON_DIR="$T/b/.git" "$P" run 2>&1); check "GIT_DIR of another repository: exit 0" $? 0
check "GIT_DIR of another repository: recorded here" "$(recorded)" yes
[ ! -e "$T/b/.git/gate-pass" ] && ok "GIT_DIR of another repository: no record there" || bad "a record in the other repository"

# --- push --------------------------------------------------------------------------------------------------------------
repo p
Z=0000000000000000000000000000000000000000
git switch -q -c feature; echo two >f; git commit -qam two; F=$(git rev-parse HEAD); M=$(git rev-parse main)
git tag -a -m t v1; TAG=$(git rev-parse v1)
printf '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"~/.claude/hooks/merge-gate-guard","timeout":30}]}]}}' >"$T/settings.ok"
cp "$T/settings.ok" "$GATE_SETTINGS"; printf '#!/bin/sh\n' >"$GATE_GUARD"; chmod +x "$GATE_GUARD"
line() { echo "$1 $2 $3 $Z"; }
FL=$(line refs/heads/feature "$F" refs/heads/feature)
DEL=$(line "(delete)" "$Z" refs/heads/old)
# verdict NAME WANT LINE... : gate-pass push answers one line that starts with "WANT:", exit 0
verdict() {
  local name=$1 want=$2; shift 2
  out=$(printf '%s\n' "$@" | "$P" push ${REMOTE-origin} 2>&1); rc=$?
  check "push, $name: $want" "${out%%:*}/$rc/$(printf '%s\n' "$out" | grep -c .)" "$want/0/1"
}
verdict "a branch, guard live" quick "$FL"
has "quick says what to do before the merge" "$out" "gate-pass run"
verdict "deletes only" skip "$DEL" "$(line "(delete)" "$Z" refs/heads/main)"
check "deletes only: the reason" "$out" "skip: deletes only"
verdict "a delete and a branch" quick "$DEL" "$FL"
verdict "the default branch" full "$(line refs/heads/main "$M" refs/heads/main)"
verdict "feature:main" full "$(line refs/heads/feature "$F" refs/heads/main)"
verdict "a tag" full "$(line refs/tags/v1 "$TAG" refs/tags/v1)"
verdict "a branch and a tag" full "$FL" "$(line refs/tags/v1 "$TAG" refs/tags/v1)"
verdict "a branch and the default branch" full "$FL" "$(line refs/heads/main "$M" refs/heads/main)"
verdict "a blank line" full
out=$("$P" push origin </dev/null); check "push, empty stdin: full" "${out%%:*}" full
verdict "a line that cannot be read" full "$FL" "garbage"
REMOTE=fork verdict "another remote" full "$FL"
REMOTE= verdict "no remote named: origin" quick "$FL"
REMOTE=https://user:hunter2@example.org/o/p.git verdict "a URL with a credential as the remote" full "$FL"
case "$out" in *hunter2*|*example.org*) bad "the remote is printed: $out" ;; *) ok "the remote is not printed" ;; esac
verdict "feature:master, which is no branch here" full "$(line refs/heads/feature "$F" refs/heads/master)"
git update-ref refs/remotes/origin/trunk origin/main; git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk
verdict "the default branch by another name" full "$(line refs/heads/feature "$F" refs/heads/trunk)"
verdict "main beside another default" full "$(line refs/heads/feature "$F" refs/heads/main)"
git remote set-head origin main
# the matcher of the settings entry must cover Bash
for m in '' '*' 'Bash' 'Edit|Bash' '.*'; do
  sed "s/\"Bash\"/\"$m\"/" "$T/settings.ok" >"$GATE_SETTINGS"; verdict "matcher '$m'" quick "$FL"
done
sed 's/"matcher":"Bash",//' "$T/settings.ok" >"$GATE_SETTINGS"; verdict "no matcher" quick "$FL"
for m in 'Edit|Write' 'BashOutput' 'Bas' '('; do
  sed "s/\"Bash\"/\"$m\"/" "$T/settings.ok" >"$GATE_SETTINGS"; verdict "matcher '$m'" full "$FL"
done
cp "$T/settings.ok" "$GATE_SETTINGS"
(cd "$T" && printf '%s\n' "$FL" | "$P" push origin) >"$T/o" 2>&1; check "push outside a repository: full, exit 0" "$? $(cut -c1-5 "$T/o")" "0 full:"
git remote set-head origin -d; verdict "origin/HEAD unset" full "$FL"; git remote set-head origin main
# the guard must be live
rm "$GATE_SETTINGS"; verdict "no settings file" full "$FL"; has "the reason is the guard" "$out" guard
echo '{broken' >"$GATE_SETTINGS"; verdict "settings that are not JSON" full "$FL"
echo '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"other-guard"}]}]}}' >"$GATE_SETTINGS"; verdict "guard not wired" full "$FL"
sed 's/PreToolUse/PostToolUse/' "$T/settings.ok" >"$GATE_SETTINGS"; verdict "guard wired after the call only" full "$FL"
sed 's/^{/{"disableAllHooks":true,/' "$T/settings.ok" >"$GATE_SETTINGS"; verdict "all hooks disabled" full "$FL"
cp "$T/settings.ok" "$GATE_SETTINGS"
chmod -x "$GATE_GUARD"; verdict "guard not executable" full "$FL"
rm "$GATE_GUARD"; ln -s "$T/nowhere" "$GATE_GUARD"; verdict "guard link to nothing" full "$FL"
rm "$GATE_GUARD"; printf '#!/bin/sh\n' >"$GATE_GUARD"; chmod +x "$GATE_GUARD"
mkdir -p "$T/.claude/hooks"; cp "$T/settings.ok" "$T/.claude/settings.json"; cp "$GATE_GUARD" "$T/.claude/hooks/merge-gate-guard"
out=$(printf '%s\n' "$FL" | env -u GATE_SETTINGS -u GATE_GUARD "$P" push origin); check "push: the default paths under HOME" "${out%%:*}" quick
# deploys:
git switch -q main; printf 'deploys: feature\n' >>.gate-at-merge; git commit -qam deploys; git push -q origin main; git switch -q feature
verdict "a branch named by deploys: on the default branch" full "$FL"
verdict "another branch beside it" quick "$(line refs/heads/feature "$F" refs/heads/elsewhere)"
printf 'deploys: elsewhere\n' >>.gate-at-merge; git commit -qam deploys2
verdict "a branch named by deploys: in the pushed commit" full "$(line refs/heads/feature "$(git rev-parse HEAD)" refs/heads/elsewhere)"
echo false >>.gate-at-merge; git commit -qam broken
verdict "a .gate-at-merge that cannot be read" full "$(line refs/heads/feature "$(git rev-parse HEAD)" refs/heads/x)"
# deploys: takes branch names only
git switch -q main
for d in 'release/*' 'refs/heads/live' 'v?' 'x[1]'; do
  printf 'exec sh %s/gate.sh\ndeploys: %s\n' "$T" "$d" >.gate-at-merge; git commit -qam "deploys $d"; git push -q -f origin main
  verdict "deploys: $d is an error" full "$(line refs/heads/feature "$F" refs/heads/release/1)"
done
git reset -q --hard "$M"; git push -q -f origin main; git switch -q feature
# opted in: on the default branch only, as the guard sees it without a commit
git rm -q .gate-at-merge; git commit -qm gone; G=$(git rev-parse HEAD)
verdict "the file deleted in the commit, still on the default branch" quick "$(line refs/heads/feature "$G" refs/heads/x)"
git push -q -f origin feature:main
verdict "not opted in at all" full "$(line refs/heads/feature "$G" refs/heads/x)"
verdict "only one of two commits has the file" full "$FL" "$(line refs/heads/g "$G" refs/heads/g)"
verdict "the file in the pushed commit only" full "$(line refs/heads/feature "$F" refs/heads/x)"
git push -q -f origin "$M:main"
# passes
git switch -q -c passed "$M"; echo three >f; git commit -qam three; P1=$(git rev-parse HEAD); gate 'exit 0'; run; check "setup: a pass to push" "$rc" 0
git tag -a -m t2 v2
verdict "the default branch, every commit passed" skip "$(line refs/heads/passed "$P1" refs/heads/main)"
verdict "an annotated tag of a passed commit, and a delete" skip "$(line refs/tags/v2 "$(git rev-parse v2)" refs/tags/v2)" "$DEL"
verdict "one passed and one not, to the default branch" full "$(line refs/heads/passed "$P1" refs/heads/main)" "$(line refs/heads/feature "$F" refs/heads/feature2)"

# --- the README's pre-push hook, on real pushes ----------------------------------------------------------------------
repo h
mkdir .githooks
{ echo '#!/bin/sh'
  echo "log() { echo \"\$1\" >>$T/hooklog; }"
  echo 'log called; run_history_checks() { log history; }; run_quick_checks() { log quick; }; run_full_gate() { log full; }'
  awk '/^A hook treats/ { f = 1 } f && /^```sh$/ { g = 1; next } g && /^```$/ { exit } g' "$R/README.md"
} >.githooks/pre-push; chmod +x .githooks/pre-push
git config core.hooksPath .githooks; git add -A; git commit -qm hook; PATH="$R/bin:$PATH" git push -q origin main 2>/dev/null
logged() { tr '\n' ' ' <"$T/hooklog"; rm -f "$T/hooklog"; }
check "README hook: a push of the default branch runs the full gate" "$(logged)" "called history full "
PATH="$R/bin:$PATH" git push -q origin main 2>/dev/null; check "README hook: a push with nothing to send runs nothing" "$(logged)" "called "
gate 'exec sh .githooks/pre-push'; out=$(PATH="$R/bin:$PATH" "$P" run 2>&1); check "README hook as the gate line: passes" $? 0
check "README hook as the gate line: the full gate runs" "$(logged)" "called history full "

echo "$pass passed, $fail failed"; [ $fail = 0 ]
