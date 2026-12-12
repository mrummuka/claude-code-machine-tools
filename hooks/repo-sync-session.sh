#!/bin/bash
# SessionStart hook: bring the main checkout of the session's repo up to date (`repo-sync --repo "$PWD" --quiet`).
# Prints at most 3 lines (what changed, or why a repo was left alone) and NEVER fails the session: it always exits 0,
# whatever goes wrong, and cuts the whole run at 20 seconds (REPO_SYNC_HOOK_LIMIT overrides, for the tests).
# Why: see bin/repo-sync. Test: tests/test_repo_sync.sh
set +e
trap 'exit 0' EXIT
cat >/dev/null 2>&1   # the hook payload on stdin is not needed
here=$(perl -MCwd=abs_path -e 'print abs_path(shift)' "$0" 2>/dev/null)
tool=${here%/*}/../bin/repo-sync
[ -x "$tool" ] || tool=$(command -v repo-sync 2>/dev/null)
[ -n "$tool" ] || exit 0
out=$(REPO_SYNC_FETCH_TIMEOUT=${REPO_SYNC_FETCH_TIMEOUT:-15} perl -e '
    my $t = shift; my $pid = fork; exit 0 unless defined $pid;
    if (!$pid) { setpgrp(0, 0); exec @ARGV or exit 127 }
    $SIG{ALRM} = sub { kill "TERM", -$pid; select(undef, undef, undef, 0.5); kill "KILL", -$pid; waitpid $pid, 0; exit 124 };
    alarm $t; waitpid $pid, 0; kill "KILL", -$pid; exit 0;
  ' "${REPO_SYNC_HOOK_LIMIT:-20}" "$tool" --repo "$PWD" --quiet 2>/dev/null)
[ -n "$out" ] && printf '%s\n' "$out" | sed -n '1,3p'
exit 0
