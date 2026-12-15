#!/usr/bin/env bash
# test_worktree_new.sh: bin/worktree-new against real git repositories in a temp dir.
# Run directly (light, one process at a time): bash tests/test_worktree_new.sh   (WORKTREE_NEW_BIN overrides the tool)
set -u
R=$(cd "$(dirname "$0")/.." && pwd)
BIN=${WORKTREE_NEW_BIN:-$R/bin/worktree-new}
# the pre-push hook exports GIT_DIR and friends: nothing of the caller's git environment may reach these repos
for v in $(env | sed -n 's/^\(GIT_[A-Za-z_0-9]*\)=.*/\1/p'); do unset "$v"; done
T=$(cd "$(mktemp -d)" && pwd -P)
trap 'chmod -R u+rwx "$T" 2>/dev/null; kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
export HOME=$T/home GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null WORKTREE_GITS=$T/gits; mkdir -p "$HOME"
fail=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fail=1; [ -z "${WORKTREE_NEW_TEST_FAILFAST:-}" ] || exit 1; }   # FAILFAST: the mutation loop stops at the first failure
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
alive() { ps -o stat= -p "$1" 2>/dev/null | grep -qv '^Z'; }
G="-c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c init.defaultBranch=main"
g() { git $G "$@"; }
run() { perl -e 'alarm shift; exec @ARGV' 60 "$BIN" "$@" 2>&1; }   # a hang fails fast (exit 142)
# snap DIR [all]: one checksum of every name, file content and link target under DIR (the .git directory only with "all")
snap() { (cd "$1" && find . $([ "${2:-}" = all ] || echo '-path ./.git -prune -o') -print | LC_ALL=C sort | while IFS= read -r f; do
  if [ -L "$f" ]; then echo "L $f $(readlink "$f")"; elif [ -f "$f" ]; then echo "F $f $(cksum < "$f")"; else echo "D $f"; fi; done) | cksum; }

mkdir -p "$T/gits" "$T/remotes" "$T/up" "$T/wt"
# mkrepo NAME [BRANCH [GITIGNORE]]: a bare remote with one commit on BRANCH (default main) and a main checkout gits/NAME that
# holds a .venv, a node_modules and a .env (untracked: the things the tool may or may not link)
mkrepo() {
  local b=${2:-main}
  git init -q --bare -b "$b" "$T/remotes/$1.git"
  git clone -q "$T/remotes/$1.git" "$T/up/$1" 2>/dev/null; g -C "$T/up/$1" checkout -q -b "$b"
  echo one > "$T/up/$1/a.txt"; echo flask==1 > "$T/up/$1/requirements.txt"
  echo '{"name":"x"}' > "$T/up/$1/package.json"; echo '{"lock":1}' > "$T/up/$1/package-lock.json"
  [ -z "${3:-}" ] || printf '%s\n' "$3" > "$T/up/$1/.gitignore"
  g -C "$T/up/$1" add -A; g -C "$T/up/$1" commit -q -m one; g -C "$T/up/$1" push -q origin "HEAD:$b" 2>/dev/null
  git clone -q "$T/remotes/$1.git" "$T/gits/$1" 2>/dev/null
  mkdir -p "$T/gits/$1/.venv/bin" "$T/gits/$1/node_modules/m"; echo fakepy > "$T/gits/$1/.venv/bin/python"; echo js > "$T/gits/$1/node_modules/m/index.js"
  echo SECRET=1 > "$T/gits/$1/.env"
}
# advance NAME FILE CONTENT [BRANCH]: a new commit on the remote's branch
advance() { echo "$3" > "$T/up/$1/$2"; g -C "$T/up/$1" add "$2"; g -C "$T/up/$1" commit -q -m "add $2"; g -C "$T/up/$1" push -q origin "HEAD:${4:-main}" 2>/dev/null; }
# mkwt REPO NAME: a linked worktree made by git itself (no tool), as a harness would
mkwt() { g -C "$T/gits/$1" worktree add -q -b "$2" "$T/wt/$2" origin/main 2>/dev/null || g -C "$T/gits/$1" worktree add -q -b "$2" "$T/wt/$2" HEAD; }

# --- usage
"$BIN" >/dev/null 2>&1; [ $? = 2 ] && ok "no argument exits 2" || bad "no argument does not exit 2"
"$BIN" --bogus >/dev/null 2>&1; [ $? = 2 ] && ok "an unknown option exits 2" || bad "an unknown option does not exit 2"
"$BIN" onlyrepo >/dev/null 2>&1; [ $? = 2 ] && ok "one argument exits 2" || bad "one argument does not exit 2"
"$BIN" a b c d >/dev/null 2>&1; [ $? = 2 ] && ok "four arguments exit 2" || bad "four arguments do not exit 2"
"$BIN" --link a b >/dev/null 2>&1; [ $? = 2 ] && ok "--link with two directories exits 2" || bad "--link with two directories does not exit 2"

# --- --link: the dependency directories of the main checkout, when the manifests are the same
mkrepo r1; mkwt r1 w1
before=$(snap "$T/gits/r1" all)
out=$(run --link "$T/wt/w1"); rc=$?
check "link: exit 0" '[ $rc = 0 ]'
check ".venv is a link to the main checkout's .venv" '[ "$(readlink $T/wt/w1/.venv)" = "$T/gits/r1/.venv" ] && [ "$(cat $T/wt/w1/.venv/bin/python)" = fakepy ]'
check "node_modules is a link to the main checkout's" '[ "$(readlink $T/wt/w1/node_modules)" = "$T/gits/r1/node_modules" ]'
check "one decision line per directory, each says linked (and a note: the repo does not ignore a link)" '[ "$(echo "$out" | grep -c "^linked: ")" = 2 ] && echo "$out" | grep -q "^linked: .venv" && echo "$out" | grep -q "^linked: node_modules" && [ "$(echo "$out" | wc -l | tr -d " ")" = 4 ]'
check ".env is not linked" '[ ! -e $T/wt/w1/.env ] && [ ! -L $T/wt/w1/.env ]'
check "the main checkout, .git included, is byte-unchanged" '[ "$(snap $T/gits/r1 all)" = "$before" ]'
out=$(run --link "$T/wt/w1"); rc=$?
check "a second run keeps both and exits 0" '[ $rc = 0 ] && echo "$out" | grep -q "^kept: .venv" && echo "$out" | grep -q "^kept: node_modules" && ! echo "$out" | grep -q "^linked"'
check "the second run left the links as they were" '[ "$(readlink $T/wt/w1/.venv)" = "$T/gits/r1/.venv" ]'
out=$(cd "$T/wt/w1" && run --link); check "no directory: the current one" 'echo "$out" | grep -q "^kept: .venv"'
mkdir -p "$T/wt/w1/sub/dir"; out=$(cd "$T/wt/w1/sub/dir" && run --link); check "a subdirectory of the worktree: its work tree is the target" 'echo "$out" | grep -q "^kept: .venv" && [ ! -e $T/wt/w1/sub/dir/.venv ]'
out=$(cd "$T/wt/w1" && GIT_DIR=/nonexistent GIT_WORK_TREE=/nonexistent run --link); rc=$?
check "a caller's GIT_DIR / GIT_WORK_TREE does not redirect it" '[ $rc = 0 ] && echo "$out" | grep -q "^kept: .venv"'

# --- differing manifests: not linked, one line naming the file and the command to build its own
mkwt r1 w2; echo "flask==2" > "$T/wt/w2/requirements.txt"
out=$(run --link "$T/wt/w2"); rc=$?
check "differing requirements.txt: .venv not linked, the line names the file" '[ ! -e $T/wt/w2/.venv ] && [ ! -L $T/wt/w2/.venv ] && echo "$out" | grep -qE "^not linked: .venv: .*requirements.txt.*python3 -m venv .venv"'
check "a differing .venv manifest does not hold node_modules back; exit 0" '[ "$(readlink $T/wt/w2/node_modules)" = "$T/gits/r1/node_modules" ] && [ $rc = 0 ]'
check "it is one line for the .venv decision" '[ "$(echo "$out" | grep -c "\.venv")" = 1 ]'
mkwt r1 w3; echo '{"lock":2}' > "$T/wt/w3/package-lock.json"
out=$(run --link "$T/wt/w3")
check "differing package-lock.json: node_modules not linked, names the file and npm ci" '[ ! -e $T/wt/w3/node_modules ] && echo "$out" | grep -qE "^not linked: node_modules: .*package-lock.json.*npm ci" && [ -L $T/wt/w3/.venv ]'
mkwt r1 w4; echo '{"name":"y"}' > "$T/wt/w4/package.json"
out=$(run --link "$T/wt/w4"); check "differing package.json: node_modules not linked" '[ ! -e $T/wt/w4/node_modules ] && echo "$out" | grep -q "package.json differs"'
mkwt r1 w5; echo flask==3 > "$T/wt/w5/requirements-dev.txt"
out=$(run --link "$T/wt/w5"); check "a requirements*.txt only the worktree has counts as differing" '[ ! -e $T/wt/w5/.venv ] && echo "$out" | grep -q "requirements-dev.txt differs"'
mkwt r1 w6; echo flask==3 > "$T/gits/r1/requirements-main.txt"
out=$(run --link "$T/wt/w6"); check "a requirements*.txt only the main checkout has counts as differing" '[ ! -e $T/wt/w6/.venv ] && echo "$out" | grep -q "requirements-main.txt differs"'
rm "$T/gits/r1/requirements-main.txt"
mkwt r1 w7; echo 'lock' > "$T/wt/w7/uv.lock"
out=$(run --link "$T/wt/w7"); check "a uv.lock the main checkout lacks: differing, the command is uv sync" '[ ! -e $T/wt/w7/.venv ] && echo "$out" | grep -qE "uv.lock differs.*uv sync"'
mkwt r1 w8; echo '[project]' > "$T/wt/w8/pyproject.toml"
out=$(run --link "$T/wt/w8"); check "a pyproject.toml the main checkout lacks: differing" '[ ! -e $T/wt/w8/.venv ] && echo "$out" | grep -q "pyproject.toml differs"'
mkwt r1 w9; echo 'lock: 1' > "$T/wt/w9/pnpm-lock.yaml"
out=$(run --link "$T/wt/w9"); check "a pnpm-lock.yaml the main checkout lacks: differing, the command is pnpm" '[ ! -e $T/wt/w9/node_modules ] && echo "$out" | grep -qE "pnpm-lock.yaml differs.*pnpm install"'
mkwt r1 w10; echo 'lock: 1' > "$T/wt/w10/yarn.lock"
out=$(run --link "$T/wt/w10"); check "a yarn.lock the main checkout lacks: differing, the command is yarn" '[ ! -e $T/wt/w10/node_modules ] && echo "$out" | grep -qE "yarn.lock differs.*yarn install"'
# an uncommitted edit counts: the files on disk are compared, not the commits
mkwt r1 w11; echo "# edited, not committed" >> "$T/gits/r1/requirements.txt"
out=$(run --link "$T/wt/w11"); check "the main checkout's uncommitted edit makes the manifests differ" '[ ! -e $T/wt/w11/.venv ] && echo "$out" | grep -q "requirements.txt differs"'
git -C "$T/gits/r1" checkout -q -- requirements.txt
mkwt r1 w12; echo "# edited, not committed" >> "$T/wt/w12/package.json"
out=$(run --link "$T/wt/w12"); check "the worktree's uncommitted edit makes the manifests differ" '[ ! -e $T/wt/w12/node_modules ] && echo "$out" | grep -q "package.json differs"'
# both sides carrying the same extra manifest is still the same
echo "x" > "$T/gits/r1/uv.lock"; mkwt r1 w13; echo "x" > "$T/wt/w13/uv.lock"
out=$(run --link "$T/wt/w13"); check "the same extra manifest on both sides: linked" '[ -L $T/wt/w13/.venv ]'
rm "$T/gits/r1/uv.lock"

# --- never overwrite; a dangling or odd existing path is kept too
mkwt r1 k1; mkdir "$T/wt/k1/.venv"; echo mine > "$T/wt/k1/.venv/own"; ln -s /nonexistent/nm "$T/wt/k1/node_modules"
out=$(run --link "$T/wt/k1"); rc=$?
check "an existing .venv is kept, with its content, and nothing is linked into it" '[ $rc = 0 ] && echo "$out" | grep -q "^kept: .venv" && [ "$(ls -A $T/wt/k1/.venv)" = own ] && [ ! -L $T/wt/k1/.venv ]'
check "a dangling node_modules link is kept, not replaced" 'echo "$out" | grep -q "^kept: node_modules" && [ "$(readlink $T/wt/k1/node_modules)" = /nonexistent/nm ]'
mkwt r1 k2; echo "i am a file" > "$T/wt/k2/node_modules"
out=$(run --link "$T/wt/k2"); check "a file named node_modules is kept" 'echo "$out" | grep -q "^kept: node_modules" && [ "$(cat $T/wt/k2/node_modules)" = "i am a file" ]'

# --- the main checkout has nothing to offer
mkrepo r2; rm -rf "$T/gits/r2/.venv" "$T/gits/r2/node_modules"; ln -s /nonexistent/v "$T/gits/r2/node_modules"; mkwt r2 m1
before=$(snap "$T/gits/r2" all)
out=$(run --link "$T/wt/m1"); rc=$?
check "no .venv in main: not linked, says so, exit 0, nothing created" '[ $rc = 0 ] && echo "$out" | grep -q "^not linked: .venv: none in the main checkout" && [ ! -e $T/wt/m1/.venv ] && [ ! -L $T/wt/m1/.venv ]'
check "a dangling node_modules link in main counts as none" 'echo "$out" | grep -q "^not linked: node_modules: none in the main checkout" && [ ! -L $T/wt/m1/node_modules ]'
check "the main checkout is byte-unchanged" '[ "$(snap $T/gits/r2 all)" = "$before" ]'

# --- a link that cannot be made is an error (exit 1)
mkrepo r3; mkwt r3 e1; chmod 555 "$T/wt/e1"
out=$(run --link "$T/wt/e1"); rc=$?
chmod 755 "$T/wt/e1"
check "an unwritable worktree: exit 1, not linked, says which" '[ $rc = 1 ] && echo "$out" | grep -q "^not linked: .venv: .*cannot" && [ ! -L $T/wt/e1/.venv ]'
out=$(run --link "$T/wt/e1"); rc=$?
check "after the cause is gone, the same run links and exits 0" '[ $rc = 0 ] && [ -L $T/wt/e1/.venv ]'

# --- not a worktree
out=$(run --link "$T/gits/r3"); rc=$?
check "the main checkout itself: nothing linked into it, exit 0, says so" '[ $rc = 0 ] && echo "$out" | grep -q "main checkout" && [ -d $T/gits/r3/.venv ] && [ ! -L $T/gits/r3/.venv ]'
mkdir "$T/plain"; out=$(run --link "$T/plain"); rc=$?
check "a directory outside any repository: exit 1" '[ $rc = 1 ] && echo "$out" | grep -q "not inside a git work tree"'
out=$(run --link "$T/nonexistent"); rc=$?
check "a missing directory: exit 1" '[ $rc = 1 ]'
git init -q --bare -b main "$T/bare.git"; g -C "$T/up/r3" push -q "$T/bare.git" HEAD:refs/heads/main 2>/dev/null; g -C "$T/bare.git" worktree add -q "$T/wt/bw" main 2>/dev/null
out=$(run --link "$T/wt/bw"); rc=$?
check "a worktree of a bare repository (no main checkout): exit 1, says so" '[ $rc = 1 ] && echo "$out" | grep -q "main checkout"'

# --- the link is not ignored by a slash pattern: one note
mkrepo r4 main '.venv/
node_modules/'; mkwt r4 n1
out=$(run --link "$T/wt/n1"); check "a '.venv/' pattern does not match a link: a note, once for each link" '[ "$(echo "$out" | grep -c "^note: ")" = 2 ] && echo "$out" | grep -q "^note: .venv"'
mkrepo r5 main '.venv
node_modules'; mkwt r5 n2
out=$(run --link "$T/wt/n2"); check "a '.venv' pattern ignores the link: no note" '! echo "$out" | grep -q "^note:" && [ -L $T/wt/n2/.venv ]'

# --- mode 1: create the worktree, then link
mkrepo p1; mkrepo p2
before=$(snap "$T/gits/p1")
advance p1 b.txt two
out=$(run p1 feat); rc=$?
W=$T/gits/worktrees/p1/feat
check "new: exit 0" '[ $rc = 0 ] && echo "$out" | grep -q "created"'
check "new: the worktree is at worktrees/<repo>/<name>" '[ -f $W/a.txt ] && [ "$(git -C $W rev-parse --show-toplevel)" = "$W" ]'
check "new: a NEW branch <name>, from origin's main fetched just now" '[ "$(git -C $W branch --show-current)" = feat ] && [ "$(git -C $W rev-parse HEAD)" = "$(git -C $T/remotes/p1.git rev-parse main)" ] && [ -f $W/b.txt ]'
check "new: the branch tracks nothing (a plain push cannot go to main)" '! git -C $W rev-parse --abbrev-ref @{u} >/dev/null 2>&1'
check "new: the dependency directories are linked" '[ -L $W/.venv ] && [ -L $W/node_modules ] && echo "$out" | grep -q "^linked: .venv"'
check "new: .env is not linked" '[ ! -e $W/.env ]'
check "new: the main checkout's files, untracked ones included, are unchanged" '[ "$(snap $T/gits/p1)" = "$before" ]'
check "new: git lists the worktree" 'git -C $T/gits/p1 worktree list | grep -q "$W "'
# the rule line of the layout
# default branch other than main: origin/HEAD decides
mkrepo p3 trunk; advance p3 t.txt t trunk
out=$(run p3 feat); rc=$?
check "new: the default ref is origin's default branch (trunk), not a fixed name" '[ $rc = 0 ] && [ "$(git -C $T/gits/worktrees/p3/feat rev-parse HEAD)" = "$(git -C $T/remotes/p3.git rev-parse trunk)" ] && [ -f $T/gits/worktrees/p3/feat/t.txt ]'
# no origin/HEAD at all: origin/main is the fallback
# (a fetch sets origin/HEAD again unless the remote's own HEAD points nowhere)
mkrepo p4; git -C "$T/remotes/p4.git" symbolic-ref HEAD refs/heads/nowhere; git -C "$T/gits/p4" remote set-head origin -d >/dev/null 2>&1
out=$(run p4 feat); rc=$?
check "new: no origin/HEAD: falls back to origin/main" '[ $rc = 0 ] && [ "$(git -C $T/gits/worktrees/p4/feat rev-parse HEAD)" = "$(git -C $T/remotes/p4.git rev-parse main)" ]'
# an explicit ref: a tag, a commit, a remote branch
git -C "$T/up/p1" tag -a v1 -m v1 HEAD~1 2>/dev/null; g -C "$T/up/p1" push -q origin v1 2>/dev/null
out=$(run p1 fromtag v1); rc=$?
check "new: an explicit ref (a tag) is the base" '[ $rc = 0 ] && [ "$(git -C $T/gits/worktrees/p1/fromtag rev-parse HEAD)" = "$(git -C $T/remotes/p1.git rev-parse v1^{commit})" ] && [ ! -e $T/gits/worktrees/p1/fromtag/b.txt ]'
sha=$(git -C "$T/gits/p1" rev-parse origin/main~1)
out=$(run p1 fromsha "$sha"); check "new: an explicit commit is the base" '[ "$(git -C $T/gits/worktrees/p1/fromsha rev-parse HEAD)" = "$sha" ]'
# the repo as a path, and as a linked worktree of it
out=$(run "$T/gits/p1" viapath); rc=$?
check "new: <repo> as a path to the main checkout uses the repo's name for the layout" '[ $rc = 0 ] && [ -d $T/gits/worktrees/p1/viapath/.git -o -f $T/gits/worktrees/p1/viapath/.git ]'
mkdir -p "$T/elsewhere"; git clone -q "$T/remotes/p2.git" "$T/elsewhere/p2c" 2>/dev/null
out=$(run "$T/elsewhere/p2c" x1); rc=$?
check "new: a checkout outside WORKTREE_GITS by path: worktree under WORKTREE_GITS/worktrees/<its name>" '[ $rc = 0 ] && [ -f $T/gits/worktrees/p2c/x1/a.txt ]'
out=$(run "$W" fromwt); rc=$?
check "new: <repo> as a path inside a linked worktree resolves to the main checkout" '[ $rc = 0 ] && [ -f $T/gits/worktrees/p1/fromwt/a.txt ]'

# --- mode 1 refuses, and changes nothing
mkrepo q1
refs=$(git -C "$T/gits/q1" for-each-ref | cksum); before=$(snap "$T/gits/q1")
check_untouched() { [ "$(snap $T/gits/q1)" = "$before" ] && [ ! -e "$T/gits/worktrees/q1/$1" ] && ! git -C "$T/gits/q1" show-ref --verify -q "refs/heads/$1"; }
g -C "$T/gits/q1" branch taken
tip=$(git -C "$T/gits/q1" rev-parse taken)
out=$(run q1 taken); rc=$?
check "an existing branch: exit 1, names the branch, no worktree, the branch unchanged" '[ $rc = 1 ] && echo "$out" | grep -q "^worktree-new: branch taken exists" && [ ! -e $T/gits/worktrees/q1/taken ] && [ "$(git -C $T/gits/q1 rev-parse taken)" = "$tip" ]'
mkdir -p "$T/gits/worktrees/q1/emptydir"
out=$(run q1 emptydir); rc=$?
check "an existing EMPTY directory is not reused: exit 1, no branch" '[ $rc = 1 ] && echo "$out" | grep -q "^worktree-new: .*emptydir exists" && ! git -C $T/gits/q1 show-ref --verify -q refs/heads/emptydir && [ -z "$(ls -A $T/gits/worktrees/q1/emptydir)" ]'
mkdir -p "$T/gits/worktrees/q1/full"; echo keep > "$T/gits/worktrees/q1/full/f"
out=$(run q1 full); rc=$?
check "an existing directory with files: exit 1, files untouched, no branch" '[ $rc = 1 ] && [ "$(cat $T/gits/worktrees/q1/full/f)" = keep ] && ! git -C $T/gits/q1 show-ref --verify -q refs/heads/full'
ln -s /nonexistent "$T/gits/worktrees/q1/dang"
out=$(run q1 dang); rc=$?
check "a dangling link at the path: exit 1, link kept, no branch" '[ $rc = 1 ] && [ "$(readlink $T/gits/worktrees/q1/dang)" = /nonexistent ] && ! git -C $T/gits/q1 show-ref --verify -q refs/heads/dang'
out=$(run q1 badref no-such-ref); rc=$?
check "an unknown ref: exit 1, says so, nothing created" '[ $rc = 1 ] && echo "$out" | grep -q "no-such-ref" && check_untouched badref'
out=$(run q1 optref -x); rc=$?
check "a ref that looks like an option: refused, nothing created" '[ $rc != 0 ] && check_untouched optref'
out=$(run nosuchrepo foo); rc=$?
check "an unknown repo: exit 1, says so" '[ $rc = 1 ] && echo "$out" | grep -q "nosuchrepo" && [ ! -e $T/gits/worktrees/nosuchrepo ]'
for n in 'a/b' '-x' '..' '.hid' 'sp ace' 'a..b' 'x.lock' '~t'; do
  out=$(run q1 "$n"); rc=$?
  check "the name '$n' is refused with exit 2, nothing created" '[ $rc = 2 ] && [ "$(git -C $T/gits/q1 worktree list | wc -l | tr -d " ")" = 1 ] && [ "$(snap $T/gits/q1)" = "$before" ]'
done
out=$(run q1 ""); rc=$?; check "an empty name is refused with exit 2" '[ $rc = 2 ]'
# a failed fetch is a failure, not a stale base
mkrepo q2; git -C "$T/gits/q2" remote set-url origin "$T/remotes/does-not-exist.git"
out=$(run q2 stale); rc=$?
check "a failed fetch: exit 1, says so, nothing created" '[ $rc = 1 ] && echo "$out" | grep -q "fetch of origin failed" && [ ! -e $T/gits/worktrees/q2/stale ] && ! git -C $T/gits/q2 show-ref --verify -q refs/heads/stale'
mkrepo q3; git -C "$T/gits/q3" remote remove origin
out=$(run q3 nor); rc=$?
check "no origin remote: exit 1, says so, nothing created" '[ $rc = 1 ] && echo "$out" | grep -q "origin" && [ ! -e $T/gits/worktrees/q3/nor ]'
# a dirty main checkout is no obstacle and stays as it was
mkrepo q4; echo dirty >> "$T/gits/q4/a.txt"; echo new > "$T/gits/q4/untracked.txt"; before4=$(snap "$T/gits/q4")
out=$(run q4 d1); rc=$?
check "a dirty main checkout: the worktree is made from origin, the dirt stays in main" '[ $rc = 0 ] && [ "$(cat $T/gits/worktrees/q4/d1/a.txt)" = one ] && [ "$(snap $T/gits/q4)" = "$before4" ]'
# a different branch checked out in main is no obstacle either
mkrepo q5; g -C "$T/gits/q5" checkout -q -b other
out=$(run q5 d2); rc=$?
check "main checkout on another branch: still from origin's default branch" '[ $rc = 0 ] && [ "$(git -C $T/gits/worktrees/q5/d2 rev-parse HEAD)" = "$(git -C $T/remotes/q5.git rev-parse main)" ] && [ "$(git -C $T/gits/q5 branch --show-current)" = other ]'

# --- a hostile or spacey environment
SP="$T/with space"; mkdir -p "$SP"; mkrepo sp1; mv "$T/gits/sp1" "$SP/sp1"
out=$(WORKTREE_GITS="$SP" run sp1 s1); rc=$?
check "WORKTREE_GITS with a space: made and linked" '[ $rc = 0 ] && [ "$(readlink "$SP/worktrees/sp1/s1/.venv")" = "$SP/sp1/.venv" ]'
mkrepo env1
out=$(GIT_DIR=/nonexistent GIT_WORK_TREE=/nonexistent GIT_INDEX_FILE=/nonexistent run env1 e1); rc=$?
check "a caller's GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE do not redirect mode 1" '[ $rc = 0 ] && [ "$(git -C $T/gits/worktrees/env1/e1 rev-parse --show-toplevel)" = "$T/gits/worktrees/env1/e1" ]'
mkrepo env2
out=$(HOME="$T/other-home" run env2 h1); rc=$?
check "HOME is not where it looks for the repo when WORKTREE_GITS is set" '[ $rc = 0 ]'
mkrepo env3; mkdir -p "$T/hh/gits"; mv "$T/gits/env3" "$T/hh/gits/env3"
out=$(unset WORKTREE_GITS; HOME="$T/hh"; export HOME; run env3 h2); rc=$?
check "without WORKTREE_GITS: \$HOME/gits is the default" '[ $rc = 0 ] && [ -f "$T/hh/gits/worktrees/env3/h2/a.txt" ]'

# --- the fetch has a hard limit, and what it started does not outlive the command
# the helper tells us it is up through a FIFO we hold open read-write: a blocking read with a limit, no polling
mkdir -p "$T/bin"; mkfifo "$T/hang.fifo"; exec 3<>"$T/hang.fifo"
printf '#!/bin/sh\ntrap "" TERM\necho $$ >> "%s/hang.pid"\necho up > "%s/hang.fifo"\nexec sleep 600\n' "$T" "$T" > "$T/bin/git-remote-hang"; chmod +x "$T/bin/git-remote-hang"
mkrepo hang1; git -C "$T/gits/hang1" remote set-url origin hang://x
rm -f "$T/hang.pid"; t0=$SECONDS
out=$(PATH="$T/bin:$PATH" WORKTREE_NEW_FETCH_TIMEOUT=4 run hang1 hh); rc=$?; elapsed=$((SECONDS - t0))
check "hang: the helper started (a fixture failure, not a pass)" '[ -s $T/hang.pid ]'
check "hang: cut at the limit: exit 1, says timeout, nothing created" '[ $rc = 1 ] && echo "$out" | grep -q "fetch of origin failed (timeout after" && [ ! -e $T/gits/worktrees/hang1/hh ] && [ $elapsed -lt 40 ]'
check "hang: the blocked helper is gone" '[ -s $T/hang.pid ] && ! alive $(tail -1 $T/hang.pid)'
# the signal path: a TERM to the tool while the fetch hangs takes the fetch with it
read -t 5 -u 3 _ || bad "hang: the first helper never signalled"   # take the first run's signal out of the FIFO
rm -f "$T/hang.pid"
PATH="$T/bin:$PATH" WORKTREE_NEW_FETCH_TIMEOUT=60 perl -e 'alarm shift; exec @ARGV' 30 "$BIN" hang1 hh3 >"$T/term.out" 2>&1 & tpid=$!
if read -t 30 -u 3 _; then ok "term: the fetch helper started"; else bad "term: the fetch helper never started (a fixture failure, not a pass)"; fi
kill -TERM $tpid; wait $tpid; trc=$?
check "term: the tool ended on the TERM, not at its limit" '[ $trc = 143 ] || [ $trc = 15 ]'
check "term: the fetch helper is gone and nothing was created" '[ -s $T/hang.pid ] && ! alive "$(tail -1 $T/hang.pid)" && [ ! -e $T/gits/worktrees/hang1/hh3 ]'
exec 3<&-

[ $fail = 0 ] && echo "all tests passed" || { echo "SOME TESTS FAILED"; exit 1; }
