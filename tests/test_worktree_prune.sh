#!/usr/bin/env bash
# test_worktree_prune.sh: bin/worktree-prune against real git repositories in a temp dir, with a fake `gh` on PATH.
# Run directly (light, one process at a time): bash tests/test_worktree_prune.sh   (WORKTREE_PRUNE_BIN overrides the tool)
set -u
R=$(cd "$(dirname "$0")/.." && pwd)
BIN=${WORKTREE_PRUNE_BIN:-$R/bin/worktree-prune}
for v in $(env | sed -n 's/^\(GIT_[A-Za-z_0-9]*\)=.*/\1/p'); do unset "$v"; done
T=$(cd "$(mktemp -d)" && pwd -P)
trap 'kill $(jobs -p) 2>/dev/null; chmod -R u+rwx "$T"; rm -rf "$T"' EXIT
export HOME=$T/home GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=$T/home/gitconfig WORKTREE_GITS=$T/gits PATH=$T/bin:$PATH
mkdir -p "$HOME" "$T/gits" "$T/bin" "$T/pr"
git config --global user.name t; git config --global user.email t@example.com; git config --global init.defaultBranch main; git config --global protocol.file.allow always
fail=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fail=1; [ -z "${WORKTREE_PRUNE_TEST_FAILFAST:-}" ] || exit 1; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; echo "$out" | sed 's/^/       /'; fi; }
run() { out=$(perl -e 'alarm shift; exec @ARGV' 60 "$BIN" "$@" 2>&1); rc=$?; }   # a hang fails (exit 142)
NOW=$(date +%s); ago() { echo $((NOW - $1 * 3600)); }; iso() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ; }

# the fake gh: prints $T/pr/<owner>_<repo>.json; fails when that is missing; records each call
cat > "$T/bin/gh" <<'G'
#!/bin/bash
d=$(cd "$(dirname "$0")/../pr" && pwd); echo "$*" >> "$d/calls"
while [ $# -gt 0 ]; do [ "$1" = -R ] && r=$2; shift; done
[ ! -s "$d/hang" ] || sleep "$(cat "$d/hang")"
[ ! -e "$d/hang" ] || [ -s "$d/hang" ] || { echo $$ > "$d/hang.pid"; exec sleep 300; }
cat "$d/${r//\//_}.json"
G
chmod +x "$T/bin/gh"

# mkrepo NAME: a main checkout whose origin reads as github.com/o/NAME and that ignores *.dat, out/, node_modules/, target/, .env
mkrepo() {
  git init -q "$T/gits/$1"; printf '%s\n' '*.dat' out/ node_modules/ target/ .env > "$T/gits/$1/.gitignore"; echo one > "$T/gits/$1/a.txt"
  git -C "$T/gits/$1" add -A; git -C "$T/gits/$1" commit -q -m one; git -C "$T/gits/$1" remote add origin "https://github.com/o/$1.git"; : > "$T/pr/$1.list"; prs "$1"
}
prs() { (echo '['; paste -sd, "$T/pr/$1.list"; echo ']') > "$T/pr/o_$1.json"; }
# mkwt REPO NAME [HOURS]: a worktree on branch NAME with one commit of its own, HEAD last moved HOURS ago (default 48)
mkwt() {
  local w=$T/wt/$1/$2 when; when=$(ago "${3:-48}")
  GIT_COMMITTER_DATE="$when +0000" git -C "$T/gits/$1" worktree add -q -b "$2" "$w" 2>/dev/null
  echo "$2" > "$w/$2.txt"; git -C "$w" add -A; GIT_COMMITTER_DATE="$when +0000" git -C "$w" commit -q -m "$2"
}
# merged REPO NAME [HOURS [SHA]]: GitHub says branch NAME was merged HOURS ago (default 48) with this head
merged() { echo "{\"headRefName\":\"$2\",\"headRefOid\":\"${4:-$(git -C "$T/wt/$1/$2" rev-parse HEAD)}\",\"mergedAt\":\"$(iso "$(ago "${3:-48}")")\"}" >> "$T/pr/$1.list"; prs "$1"; }
gone() { [ ! -e "$T/wt/$1" ] && ! git -C "$T/gits/${1%%/*}" worktree list | grep -q "/wt/$1 "; }
there() { [ -f "$T/wt/$1/a.txt" ] && [ -f "$T/wt/$1/${1##*/}.txt" ]; }
says() { echo "$out" | grep -qE -- "$1"; }

# --- usage
for a in "--bogus" "--repo" "--budget" "--budget 0" "--budget x" "--all --repo ."; do run $a; check "usage error: $a" '[ $rc = 2 ]'; done
mkdir "$T/plain"; run --repo "$T/plain"; check "not a repository: exit 1" '[ $rc = 1 ]'

# --- what is removed, and everything that keeps a worktree
mkrepo r
for n in done openpr moved newmerge otherhead dirty untracked data envsame envdiff configured linked built locked used busyhead; do
  if [ $n = busyhead ]; then mkwt r $n 2; else mkwt r $n; fi
done
for n in done dirty untracked data envsame envdiff configured linked built locked used busyhead; do merged r $n; done
merged r newmerge 2; merged r otherhead 48 0123456789012345678901234567890123456789
merged r moved; W=$T/wt/r; echo more > $W/moved/more.txt; git -C $W/moved add -A; GIT_COMMITTER_DATE="$(ago 47) +0000" git -C $W/moved commit -q -m more
echo x >> $W/dirty/a.txt; echo x > $W/untracked/new.txt; echo x > $W/data/x.dat
echo K=1 > "$T/gits/r/.env"; echo K=1 > $W/envsame/.env; echo K=2 > $W/envdiff/.env
git -C "$T/gits/r" config --add worktreePrune.rebuildable out/; mkdir $W/configured/out; echo x > $W/configured/out/f
mkdir -p "$T/gits/r/node_modules/m"; echo keep > "$T/gits/r/node_modules/m/i.js"; ln -s "$T/gits/r/node_modules" $W/linked/node_modules
mkdir -p $W/built/sub/target; echo x > $W/built/sub/target/o
git -C "$T/gits/r" worktree lock --reason keep $W/locked
git -C "$T/gits/r" worktree add -q --detach $W/tool
mkdir -p $W/used/target/deep   # a process deep inside counts as much as one at the top
(cd $W/used/target/deep && exec sleep 300) & u=$!; until [ "$(lsof -a -d cwd -p $u -Fn 2>/dev/null | sed -n 's/^n//p')" = $W/used/target/deep ]; do kill -0 $u || { bad "the helper did not start"; break; }; done
before=$(git -C "$T/gits/r" for-each-ref; git -C "$T/gits/r" status --porcelain --ignored; git -C "$T/gits/r" worktree list)
run --repo "$T/gits/r" --dry-run; dry=$out
check "dry run changes nothing" '[ $rc = 0 ] && [ "$before" = "$(git -C "$T/gits/r" for-each-ref; git -C "$T/gits/r" status --porcelain --ignored; git -C "$T/gits/r" worktree list)" ] && [ -L $W/linked/node_modules ]'
refs=$(git -C "$T/gits/r" for-each-ref); run --repo "$W/done"
check "the real run removes what the dry run named" '[ "$(echo "$dry" | sed -n "s/^would remove: //p")" = "$(echo "$out" | sed -n "s/^removed: //p")" ] && [ "$(echo "$out" | grep -c "^removed: ")" = 5 ]'
for n in done envsame configured linked built; do check "removed: $n" "gone r/$n"; done
check "a linked node_modules: the main checkout's files stay" '[ "$(cat "$T/gits/r/node_modules/m/i.js")" = keep ]'
check "no branch was deleted" '[ "$refs" = "$(git -C "$T/gits/r" for-each-ref)" ]'
while read -r n why; do check "kept: $n ($why)" "there r/$n && says '^(kept|look): $W/$n: .*$why'"; done <<L
openpr no merged pull request
moved no merged pull request
otherhead no merged pull request
newmerge less than 24 hours
busyhead moved in the last 24 hours
dirty uncommitted: a.txt
untracked uncommitted: new.txt
data holds x.dat
envdiff holds .env
locked locked
used in use
L
check "a detached worktree is kept" '[ -f $W/tool/a.txt ] && says "^kept: $W/tool: detached"'
check "the ignored file itself is still there" '[ "$(cat $W/data/x.dat)" = x ]'
kill $u; wait $u 2>/dev/null
run --repo "$T/gits/r" --quiet; check "--quiet: one line, with the count to look at" '[ "$(echo "$out" | wc -l | tr -d " ")" = 1 ] && says "removed 1 merged \(used\); 4 to look at"'

# --- idle and unreadable
mkrepo i; mkwt i old 400; mkwt i mid 200; mkwt i lost; touch "$T/gits/i/.git/worktrees/old/logs/HEAD"; rm -rf "$T/wt/i/lost"
run --repo "$T/gits/i"
check "an unmerged worktree idle for 14 days is listed, not removed" 'there i/old && says "^look: .*/old: .*idle for 16 days"'
check "one idle for 8 days is not listed" 'there i/mid && says "^kept: .*/mid: "'
check "a worktree whose directory is gone is reported, its record stays" 'says "^look: .*/lost: its directory is gone" && [ -d "$T/gits/i/.git/worktrees/lost" ]'

# --- a submodule: plain git refuses, and its own work counts
git init -q "$T/lib"; echo l > "$T/lib/l.txt"; git -C "$T/lib" add -A; git -C "$T/lib" commit -q -m l
mkrepo s; git -C "$T/gits/s" submodule add -q "$T/lib" lib 2>/dev/null; git -C "$T/gits/s" commit -q -m sub
for n in clean subdirty substash subcommit; do mkwt s $n; git -C "$T/wt/s/$n" submodule update -q --init 2>/dev/null; merged s $n; done
echo x > "$T/wt/s/subdirty/lib/new"
echo x >> "$T/wt/s/substash/lib/l.txt"; git -C "$T/wt/s/substash/lib" stash -q
git -C "$T/wt/s/subcommit/lib" checkout -q -b mine; echo x > "$T/wt/s/subcommit/lib/n"; git -C "$T/wt/s/subcommit/lib" add -A; git -C "$T/wt/s/subcommit/lib" commit -q -m mine; git -C "$T/wt/s/subcommit/lib" checkout -q --detach origin/main
git -C "$T/gits/s" worktree remove "$T/wt/s/clean" 2>/dev/null; check "git alone refuses a worktree with a submodule" 'there s/clean'
run --repo "$T/gits/s"
check "removed: a clean submodule" 'gone s/clean'
check "kept: a change in the submodule" 'there s/subdirty && says "/subdirty: merged, but (uncommitted: lib|submodule lib has changes)"'
check "kept: a stash in the submodule" 'there s/substash && says "/substash: merged, but submodule lib has a commit or stash on no remote"'
check "kept: a commit in the submodule that is on no remote" 'there s/subcommit && says "/subcommit: merged, but submodule lib has a commit or stash on no remote"'

# --- the first review's cases: each one lost something before it had a check
mkrepo v; V=$T/wt/v; mkdir -p "$T/gits/v/build"; echo r > "$T/gits/v/build/run.sh"; git -C "$T/gits/v" add -f build/run.sh; git -C "$T/gits/v" commit -q -m build
for n in inbuild readonly noread skipbit assume linkback detachedwork amended plain; do mkwt v $n; done
echo K=1 > $V/inbuild/build/.env
mkdir -p $V/readonly/node_modules/ro; echo x > $V/readonly/node_modules/ro/f; chmod 555 $V/readonly/node_modules/ro
mkdir $V/noread/secret; echo x > $V/noread/secret/f; chmod 000 $V/noread/secret
git -C $V/skipbit update-index --skip-worktree a.txt; echo mine >> $V/skipbit/a.txt
git -C $V/assume update-index --assume-unchanged a.txt; echo mine >> $V/assume/a.txt
echo K=1 > $V/linkback/.env; ln -s $V/linkback/.env "$T/gits/v/.env"
d=$(ago 40)
git -C $V/detachedwork checkout -q --detach; echo w > $V/detachedwork/w; git -C $V/detachedwork add w; GIT_COMMITTER_DATE="$d +0000" git -C $V/detachedwork commit -q -m w; GIT_COMMITTER_DATE="$d +0000" git -C $V/detachedwork checkout -q detachedwork
GIT_COMMITTER_DATE="$d +0000" git -C $V/amended commit -q --amend -m again
for n in inbuild readonly noread skipbit assume linkback detachedwork amended plain; do merged v $n; done
run --repo "$T/gits/v"
check "kept: an ignored .env under a tracked build/" 'there v/inbuild && says "/inbuild: merged, but holds build/.env"'
check "kept whole: a read-only directory" 'there v/readonly && says "/readonly: merged, but it has a read-only directory" && git -C "$T/gits/v" worktree list | grep -q /readonly'
check "kept: a directory git cannot read" 'there v/noread && says "/noread: merged, but git status gave a warning"'
check "kept: an edit behind --skip-worktree" 'there v/skipbit && says "/skipbit: merged, but a change git is told to ignore"'
check "kept: an edit behind --assume-unchanged" 'there v/assume && says "/assume: merged, but a change git is told to ignore"'
check "kept: a file the main checkout only links to" 'there v/linkback && [ "$(cat "$T/gits/v/.env")" = K=1 ]'
check "kept: a commit made on a detached HEAD" 'there v/detachedwork && says "/detachedwork: merged, but a commit it was on is on no branch any more"'
check "removed: an amended branch, and a plain one" 'gone v/amended && gone v/plain'
chmod -R u+rwx $V

# submodules: ignored files, a commit only the reflog knows, a deinitialised one, a nested one, a repository nobody declared
git init -q "$T/inner"; echo i > "$T/inner/i.txt"; git -C "$T/inner" add -A; git -C "$T/inner" commit -q -m i
git init -q "$T/outer"; echo '*.db' > "$T/outer/.gitignore"; git -C "$T/outer" add -A; git -C "$T/outer" submodule add -q "$T/inner" inner 2>/dev/null; git -C "$T/outer" commit -q -m o
mkrepo n; git -C "$T/gits/n" submodule add -q "$T/outer" lib 2>/dev/null; git -C "$T/gits/n" commit -q -m sub; N=$T/wt/n
for n in nclean ndb nreflog ndeinit ninner nembedded; do mkwt n $n; git -C $N/$n submodule update -q --init --recursive 2>/dev/null; done
echo x > $N/ndb/lib/x.db
c() { echo "$2" > "$1/z"; git -C "$1" add z; git -C "$1" commit -q -m z; }
h=$(git -C $N/nreflog/lib rev-parse HEAD); c $N/nreflog/lib 1; git -C $N/nreflog/lib checkout -q "$h"
h=$(git -C $N/ndeinit/lib rev-parse HEAD); git -C $N/ndeinit/lib checkout -q -b mine; c $N/ndeinit/lib 1; git -C $N/ndeinit/lib checkout -q "$h"; git -C $N/ndeinit submodule deinit -q -f lib
echo x >> $N/ninner/lib/inner/i.txt; git -C $N/ninner/lib/inner stash -q
git init -q $N/nembedded/own; c $N/nembedded/own 1; git -C $N/nembedded add own 2>/dev/null; GIT_COMMITTER_DATE="$(ago 47) +0000" git -C $N/nembedded commit -q -m own
for n in nclean ndb nreflog ndeinit ninner nembedded; do merged n $n; done
run --repo "$T/gits/n"
check "removed: clean submodules, nested" 'gone n/nclean'
check "kept: an ignored file in a submodule" 'there n/ndb && says "/ndb: merged, but submodule lib: holds x.db"'
check "kept: a submodule commit only its reflog knows" 'there n/nreflog && says "/nreflog: merged, but submodule lib has a commit or stash"'
check "kept: a commit in a deinitialised submodule" 'there n/ndeinit && says "/ndeinit: merged, but submodule lib has a commit or stash"'
check "kept: a stash in a nested submodule" 'there n/ninner && says "/ninner: merged, but submodule lib/modules/inner has a commit or stash"'
check "kept: a repository committed as a bare link" 'there n/nembedded && says "/nembedded: merged, but a repository of its own at own"'

# files in a submodule directory that is not checked out: git says nothing about them
mkwt n nunpop; mkdir -p $N/nunpop/lib; echo precious > $N/nunpop/lib/notes.txt; merged n nunpop; mkwt n nbare; merged n nbare; run --repo "$T/gits/n"
check "kept: files in a submodule that is not checked out" 'there n/nunpop && says "/nunpop: merged, but files in lib, a submodule that is not checked out"'
check "removed: a submodule that was never checked out" 'gone n/nbare'

# finished worktrees of an ordinary kind must go: caches that ignore themselves, rebased and squashed branches
mkrepo g; W=$T/wt/g; for n in pyt husky venv rebase2 squash stopped; do mkwt g $n; done
selfig() { mkdir -p "$1/sub"; echo '*' > "$1/.gitignore"; echo x > "$1/sub/f"; echo x > "$1/h"; }
selfig $W/pyt/.pytest_cache; selfig $W/husky/.husky/_; selfig $W/venv/.venv
old() { GIT_COMMITTER_DATE="$(ago 47) +0000" GIT_EDITOR=true GIT_SEQUENCE_EDITOR="${ED:-true}" git -C "$@" >/dev/null 2>&1; }
for n in rebase2 squash stopped; do for i in 1 2 3; do echo $i > $W/$n/f$i; git -C $W/$n add -A; old $W/$n commit -m "$n $i"; done; done
for i in 1 2; do echo $i > "$T/gits/g/m$i"; git -C "$T/gits/g" add -A; git -C "$T/gits/g" commit -q -m "main $i"; old $W/rebase2 rebase main; done
ED="sed -i '' -e '2,\$s/^pick/squash/'" old $W/squash rebase -i HEAD~3
ED="sed -i '' -e '1s/^pick/edit/'" old $W/stopped rebase -i HEAD~3; echo byhand > $W/stopped/byhand; git -C $W/stopped add -A; old $W/stopped commit -m byhand; old $W/stopped reset --hard HEAD~1; old $W/stopped rebase --continue
[ "$(git -C $W/squash rev-list --count main~2..squash)" = 2 ] && [ "$(git -C $W/stopped symbolic-ref --short HEAD)" = stopped ] && ok "the rebases ran" || bad "the rebases did not run"
for n in pyt husky venv rebase2 squash stopped; do merged g $n; done
run --repo "$T/gits/g"
for n in pyt husky venv rebase2 squash; do check "removed: $n" "gone g/$n"; done
check "kept: a commit made by hand while a rebase stopped" 'there g/stopped && says "/stopped: merged, but a commit it was on is on no branch"'

# in use, however the path is written, and asked again for each worktree
mkrepo u; mkwt u u1; mkwt u u2; merged u u1; merged u u2; U=$T/wt/u
real=$(command -v lsof); printf '#!/bin/bash\necho x >> %s/lsofs\n%s "$@" | sed "s#/wt/u/#/WT/u/#"\n' "$T" "$real" > "$T/bin/lsof"; chmod +x "$T/bin/lsof"
(cd $U/u1 && exec sleep 300) & u=$!; until [ "$("$real" -a -d cwd -p $u -Fn 2>/dev/null | sed -n 's/^n//p')" = $U/u1 ]; do kill -0 $u || { bad "the helper did not start"; break; }; done
run --repo "$T/gits/u"; rm "$T/bin/lsof"; kill $u; wait $u 2>/dev/null
if [ -d "$T/WT" ]; then check "in use: another spelling of the same path" 'there u/u1 && says "/u1: in use"'; fi
check "lsof is asked again for each worktree" '[ "$(wc -l < "$T/lsofs" | tr -d " ")" = 2 ] && gone u/u2'
mkwt u "$(printf 'caf\303\251')"; merged u "$(printf 'caf\303\251')"; W2="$U/$(printf 'caf\303\251')"
(cd "$W2" && exec sleep 300) & u=$!; until "$real" -a -d cwd -p $u -Fn 2>/dev/null | grep -q /wt/u/caf; do kill -0 $u || break; done
export LC_ALL=C; run --repo "$T/gits/u"; unset LC_ALL; kill $u; wait $u 2>/dev/null
check "in use: a name that is not ASCII, in the C locale" '[ -d "$W2" ] && says ": in use"'

# a tool that stopped working says so
mkwt u u3; merged u u3; mv "$T/pr/o_u.json" "$T/pr/saved"; run --repo "$T/gits/u" --quiet; mv "$T/pr/saved" "$T/pr/o_u.json"
check "--quiet says that GitHub could not be asked" 'says "GitHub could not be asked"'
echo 12 > "$T/pr/hang"; run --repo "$T/gits/u" --quiet --budget 5; rm "$T/pr/hang"   # this gh does answer, after the budget
check "--budget cuts a slow command short" '[ $rc = 0 ] && there u/u3 && says "GitHub could not be asked"'

# --- questions without an answer keep everything
mkrepo q; mkwt q a; merged q a; mv "$T/pr/o_q.json" "$T/pr/saved"
run --repo "$T/gits/q"; check "gh fails: kept" 'there q/a && says "GitHub could not be asked"'
echo 'not json' > "$T/pr/o_q.json"; run --repo "$T/gits/q"; check "gh prints no JSON: kept" 'there q/a && says "GitHub could not be asked"'
mv "$T/pr/saved" "$T/pr/o_q.json"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/lsof"; chmod +x "$T/bin/lsof"; run --repo "$T/gits/q"; check "lsof says nothing: kept" 'there q/a && says "cannot tell whether it is in use"'; rm "$T/bin/lsof"
git -C "$T/gits/q" remote set-url origin /somewhere/else; run --repo "$T/gits/q"; check "origin is not GitHub: kept" 'there q/a && says "GitHub could not be asked"'
git -C "$T/gits/q" remote set-url origin git@github.com:o/q.git

# --- a TERM while gh hangs leaves nothing running
: > "$T/pr/hang"; rm -f "$T/pr/hang.pid"; "$BIN" --repo "$T/gits/q" >/dev/null 2>&1 & p=$!
until [ -s "$T/pr/hang.pid" ]; do kill -0 $p 2>/dev/null || { bad "the tool ended before gh ran"; break; }; done
h=$(cat "$T/pr/hang.pid"); kill -TERM $p; wait $p; c=$?; rm "$T/pr/hang"; out=
check "TERM ends the tool and its gh" '[ $c = 143 ] && ! ps -p "$h" -o command= | grep -q "sleep 300"'
(cd "$T/wt/q/a" && GIT_DIR=$T/gits/r/.git GH_REPO=x/y "$BIN" --repo "$T/gits/q" --dry-run) > "$T/o" 2>&1; out=$(cat "$T/o")
check "the caller's GIT_DIR and GH_REPO are ignored, and the caller's own directory counts as in use" 'says "/q/a: in use" && tail -1 "$T/pr/calls" | grep -q -- "-R o/q "'

# --- --all, and names that carry control characters
mkrepo z; mkwt z b; merged z b; run --all --quiet
check "--all reaches every repo; scp-like origin works" 'gone q/a && gone z/b && [ $rc = 0 ]'
mkrepo c; mkwt c x; git -C "$T/gits/c" worktree move "$T/wt/c/x" "$T/wt/c/$(printf 'e\033[31m')"; run --repo "$T/gits/c"
check "no control character is printed" '! echo "$out" | LC_ALL=C grep -q "$(printf "\033")" && says "e\?\[31m"'

[ $fail = 0 ] && echo "ALL PASS" || echo "SOME FAILED"; exit $fail
