#!/usr/bin/env bash
# test_install.sh: install.sh in a throwaway HOME: links everything, is idempotent, backs up a differing file,
# and --check tells the truth.
set -u
R=$(cd "$(dirname "$0")/.." && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; export HOME=$T
fail=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fail=1; }
"$R/install.sh" --check >/dev/null 2>&1 && bad "--check passes on an empty HOME" || ok "--check fails on an empty HOME"
"$R/install.sh" --bogus >/dev/null 2>&1; [ $? = 2 ] && ok "an unknown option exits 2" || bad "an unknown option does not exit 2"
[ ! -e "$T/.local/bin/heavy" ] && ok "an unknown option installs nothing" || bad "an unknown option installed something"
mkdir -p "$T/.local/bin"; echo "old different heavy" > "$T/.local/bin/heavy"
(cd "$T" && "$R/install.sh" >/dev/null 2>&1); [ $? = 0 ] && ok "install runs from another directory" || bad "install failed"
for f in heavy mine awake; do
  [ "$(readlink "$T/.local/bin/$f")" = "$R/bin/$f" ] && ok "$f linked" || bad "$f not linked"
done
[ "$(readlink "$T/.claude/hooks/junk-identity-guard.sh")" = "$R/hooks/junk-identity-guard.sh" ] && ok "hook linked" || bad "hook not linked"
for f in implementer.md reviewer.md; do
  [ "$(readlink "$T/.claude/agents/$f")" = "$R/agents/$f" ] && ok "agent $f linked" || bad "agent $f not linked"
done
ls "$T/.local/bin/" | grep -q '^heavy.bak-' && ok "a differing file was backed up, not overwritten" || bad "no backup of the differing file"
"$R/install.sh" --check >/dev/null 2>&1 && ok "--check passes after install" || bad "--check fails after install"
out=$("$R/install.sh" 2>&1); echo "$out" | grep -q "linked " && bad "second install changed something" || ok "second install is a no-op"
rm "$T/.local/bin/mine"; "$R/install.sh" --check >/dev/null 2>&1 && bad "--check passes without the mine link" || ok "--check notices a missing link"
[ ! -e "$T/.local/bin/mine" ] && ok "--check does not repair" || bad "--check changed something"
"$R/install.sh" >/dev/null 2>&1; [ "$(readlink "$T/.local/bin/mine")" = "$R/bin/mine" ] && ok "install restores the link" || bad "install did not restore the link"
rm "$T/.local/bin/awake"; ln -s /nonexistent "$T/.local/bin/awake"
"$R/install.sh" --check >/dev/null 2>&1 && bad "--check passes on a link to elsewhere" || ok "--check reports a link to elsewhere"
mkdir "$T/.local/bin/heavy.d"; rm "$T/.local/bin/heavy"; ln -s "$T/.local/bin/heavy.d" "$T/.local/bin/heavy"
"$R/install.sh" >/dev/null 2>&1 && bad "install exits 0 on a link to a directory" || ok "a link to a directory is reported, not replaced"
[ -z "$(ls -A "$T/.local/bin/heavy.d")" ] && ok "nothing was moved into the directory" || bad "a link was moved into the directory"
[ $fail = 0 ] && echo "all tests passed" || { echo "SOME TESTS FAILED"; exit 1; }
