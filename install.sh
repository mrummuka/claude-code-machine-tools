#!/usr/bin/env bash
# install.sh: link this repo's tools into the places the shell and Claude Code look for them.
#   ./install.sh            install (idempotent): symlink each item below. An existing DIFFERENT regular file is
#                           copied to <name>.bak-<date> first, never overwritten silently
#   ./install.sh --check    report only: ok / missing / differs per item, exit 1 if anything is not ok
# Targets: $HOME/.local/bin (heavy, mine, awake, heavy-guard, repo-sync, worktree-new, worktree-prune, gate-pass), $HOME/.claude/hooks (the hooks) and $HOME/.claude/agents (the subagents).
# HOME can be overridden (the tests do). The links point into this checkout, so keep it on a stable branch and
# develop in a git worktree: switching branches here would change the live tools.
# Not touched: ~/.claude/settings.json. The hooks are wired by hand: see the README.
set -u
REPO=$(cd "$(dirname "$0")" && pwd -P)    # the real path: what `heavy doctor` compares against
mode=install
case "${1:-}" in
  "") ;;
  --check) mode=check ;;
  *) echo "usage: install.sh [--check]" >&2; exit 2 ;;
esac
bad=0
# the same file whatever the path to it (a checkout reached through a symlink, a HOME that is a symlink): the rule `heavy doctor` holds too
same_file() { perl -MCwd=abs_path -e 'my ($a, $b) = map { abs_path($_) } @ARGV; exit(defined $a && defined $b && $a eq $b ? 0 : 1)' "$1" "$2"; }
link() {  # link <source in repo> <target>
  src="$REPO/$1"; dst="$2"
  mkdir -p "$(dirname "$dst")"
  if [ -L "$dst" ] && { [ "$(readlink "$dst")" = "$src" ] || same_file "$dst" "$src"; }; then echo "ok        $dst"; return; fi
  # a directory (or a link to one) is somebody's: mv would move our link INTO it, and report success
  if [ -d "$dst" ]; then echo "differs   $dst (is a directory: left alone)"; bad=1; return; fi
  if [ "$mode" = check ]; then
    if [ -e "$dst" ] || [ -L "$dst" ]; then echo "differs   $dst"; else echo "missing   $dst"; fi; bad=1; return
  fi
  # a differing regular file is kept as <name>.bak-<date>; the swap itself is one atomic rename, so a hook or a job
  # that starts right now never finds the tool missing
  if [ -f "$dst" ] && [ ! -L "$dst" ] && ! cmp -s "$src" "$dst"; then
    cp -p "$dst" "$dst.bak-$(date +%Y%m%d)" && echo "backup    $dst.bak-$(date +%Y%m%d)"
  fi
  tmp="$dst.new.$$"; ln -s "$src" "$tmp" && mv -f "$tmp" "$dst" && echo "linked    $dst -> $src"
}
for f in heavy mine awake heavy-guard repo-sync worktree-new worktree-prune gate-pass; do link "bin/$f" "$HOME/.local/bin/$f"; done
link hooks/junk-identity-guard.sh "$HOME/.claude/hooks/junk-identity-guard.sh"
link hooks/repo-sync-session.sh "$HOME/.claude/hooks/repo-sync-session.sh"
link hooks/merge-gate-guard "$HOME/.claude/hooks/merge-gate-guard"
for f in implementer.md reviewer.md; do link "agents/$f" "$HOME/.claude/agents/$f"; done
if [ "$mode" = check ]; then
  [ $bad = 0 ] && echo "all linked" || echo "NOT all linked: run ./install.sh"
  exit $bad
fi
[ $bad = 0 ] && echo "done. ~/.claude/settings.json (the hook wiring) is not touched: see the README." || echo "done, but some targets were left alone (see \"differs\" above)"
# the guard plugin is opt-in: nothing here installs it or edits a Claude settings file; the person runs these
cat <<EOT
optional, the guard as a Claude Code plugin (observe mode: it only records; see the README), run by you:
  claude plugin marketplace add "$REPO"
  claude plugin install heavy-guard@machine-tools
  heavy doctor
EOT
exit $bad
