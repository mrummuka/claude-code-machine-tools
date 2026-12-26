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
for f in heavy mine awake heavy-guard repo-sync worktree-new worktree-prune gate-pass; do
  [ "$(readlink "$T/.local/bin/$f")" = "$R/bin/$f" ] && ok "$f linked" || bad "$f not linked"
done
[ "$(readlink "$T/.claude/hooks/junk-identity-guard.sh")" = "$R/hooks/junk-identity-guard.sh" ] && ok "hook linked" || bad "hook not linked"
[ "$(readlink "$T/.claude/hooks/repo-sync-session.sh")" = "$R/hooks/repo-sync-session.sh" ] && ok "repo-sync hook linked" || bad "repo-sync hook not linked"
[ "$(readlink "$T/.claude/hooks/merge-gate-guard")" = "$R/hooks/merge-gate-guard" ] && ok "merge guard linked" || bad "merge guard not linked"
for f in implementer.md reviewer.md; do
  [ "$(readlink "$T/.claude/agents/$f")" = "$R/agents/$f" ] && ok "agent $f linked" || bad "agent $f not linked"
done
ls "$T/.local/bin/" | grep -q '^heavy.bak-' && ok "a differing file was backed up, not overwritten" || bad "no backup of the differing file"
"$R/install.sh" --check >/dev/null 2>&1 && ok "--check passes after install" || bad "--check fails after install"
out=$("$R/install.sh" 2>&1); echo "$out" | grep -q "linked " && bad "second install changed something" || ok "second install is a no-op"
rm "$T/.claude/hooks/repo-sync-session.sh"; "$R/install.sh" --check >/dev/null 2>&1 && bad "--check passes without the repo-sync hook link" || ok "--check notices a missing repo-sync hook link"
"$R/install.sh" >/dev/null 2>&1
rm "$T/.claude/hooks/merge-gate-guard"; "$R/install.sh" --check >/dev/null 2>&1 && bad "--check passes without the merge guard link" || ok "--check notices a missing merge guard link"
"$R/install.sh" >/dev/null 2>&1
rm "$T/.local/bin/gate-pass"; "$R/install.sh" --check >/dev/null 2>&1 && bad "--check passes without the gate-pass link" || ok "--check notices a missing gate-pass link"
"$R/install.sh" >/dev/null 2>&1
rm "$T/.local/bin/worktree-new"; "$R/install.sh" --check >/dev/null 2>&1 && bad "--check passes without the worktree-new link" || ok "--check notices a missing worktree-new link"
"$R/install.sh" >/dev/null 2>&1
rm "$T/.local/bin/mine"; "$R/install.sh" --check >/dev/null 2>&1 && bad "--check passes without the mine link" || ok "--check notices a missing link"
[ ! -e "$T/.local/bin/mine" ] && ok "--check does not repair" || bad "--check changed something"
"$R/install.sh" >/dev/null 2>&1; [ "$(readlink "$T/.local/bin/mine")" = "$R/bin/mine" ] && ok "install restores the link" || bad "install did not restore the link"
rm "$T/.local/bin/awake"; ln -s /nonexistent "$T/.local/bin/awake"
"$R/install.sh" --check >/dev/null 2>&1 && bad "--check passes on a link to elsewhere" || ok "--check reports a link to elsewhere"
mkdir "$T/.local/bin/heavy.d"; rm "$T/.local/bin/heavy"; ln -s "$T/.local/bin/heavy.d" "$T/.local/bin/heavy"
"$R/install.sh" >/dev/null 2>&1 && bad "install exits 0 on a link to a directory" || ok "a link to a directory is reported, not replaced"
[ -z "$(ls -A "$T/.local/bin/heavy.d")" ] && ok "nothing was moved into the directory" || bad "a link was moved into the directory"
# the plugin is opt-in: install.sh neither installs it nor touches any Claude settings, and prints the three commands as a hint
H3="$T/home3"; mkdir -p "$H3"
out=$(HOME=$H3 "$R/install.sh" 2>&1)
echo "$out" | grep -q 'claude plugin marketplace add' && echo "$out" | grep -q 'claude plugin install heavy-guard@machine-tools' && ok "install prints the plugin commands as a hint" || bad "no plugin hint in: $out"
[ -z "$(find "$H3/.claude" -type f -not -type l 2>/dev/null)" ] && [ ! -e "$H3/.claude.json" ] && ok "install writes no Claude settings and installs no plugin" || bad "install wrote into .claude"
grep -nE '^claude |^[^ #]*[;&|(] *claude |[$]\(claude' "$R/install.sh" >/dev/null && bad "install.sh runs claude" || ok "install.sh only prints the plugin commands"
# a HOME with spaces
H2="$T/home with space"; mkdir -p "$H2"
(HOME=$H2 "$R/install.sh" >/dev/null 2>&1) && [ "$(readlink "$H2/.local/bin/heavy-guard")" = "$R/bin/heavy-guard" ] && ok "a HOME with spaces: heavy-guard linked" || bad "a HOME with spaces failed"
HOME=$H2 "$R/install.sh" --check >/dev/null 2>&1 && ok "a HOME with spaces: --check passes" || bad "a HOME with spaces: --check fails"
rm "$H2/.local/bin/heavy-guard"; HOME=$H2 "$R/install.sh" --check >/dev/null 2>&1 && bad "--check passes without the heavy-guard link" || ok "--check notices a missing heavy-guard link"
ln -s /nonexistent "$H2/.local/bin/heavy-guard"; HOME=$H2 "$R/install.sh" --check >/dev/null 2>&1 && bad "--check passes on a heavy-guard link to elsewhere" || ok "--check reports a heavy-guard link to elsewhere"
printf '#!/bin/sh\nold guard\n' >"$H2/x"; rm "$H2/.local/bin/heavy-guard"; cp "$H2/x" "$H2/.local/bin/heavy-guard"; HOME=$H2 "$R/install.sh" >/dev/null 2>&1; ls "$H2/.local/bin" | grep -q '^heavy-guard.bak-' && ok "a differing heavy-guard file is backed up" || bad "a differing heavy-guard file was not backed up"
# a checkout reached through a symlink, and a HOME that is a symlink: the same links, checked by the file they lead to
H4="$T/real-home4"; mkdir -p "$H4"; ln -s "$H4" "$T/link-home4"; ln -s "$R" "$T/checkout-link"
(HOME=$T/link-home4 "$T/checkout-link/install.sh" >/dev/null 2>&1) && HOME=$T/link-home4 "$R/install.sh" --check >/dev/null 2>&1 && ok "installed through a symlinked checkout path and a symlinked HOME: --check from the real path passes" || bad "symlinked checkout: --check fails"
[ "$(readlink "$H4/.local/bin/heavy")" = "$(cd "$R" && pwd -P)/bin/heavy" ] && ok "the links hold the real path of the checkout" || bad "the links do not hold the real path"
rm "$H4/.local/bin/mine"; ln -s "$T/checkout-link/bin/mine" "$H4/.local/bin/mine"
HOME=$T/link-home4 "$R/install.sh" --check >/dev/null 2>&1 && ok "a link written through the symlinked path is the same link" || bad "a link through the symlinked path is reported as differing"
out=$(HOME=$T/link-home4 "$R/install.sh" 2>&1); echo "$out" | grep -q "linked " && bad "install rewrote a link to the same file" || ok "install leaves a link to the same file alone"
[ $fail = 0 ] && echo "all tests passed" || { echo "SOME TESTS FAILED"; exit 1; }
