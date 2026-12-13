#!/bin/bash
# SessionStart hook: bring the main checkout of the session's repo up to date (`repo-sync --repo "$PWD" --quiet`).
# Prints at most 3 lines, and only what changed or needs a decision: `updated`, `diverged`, `blocked-by-untracked`,
# `merge-failed`. The states that are deliberate or long-lived (a main checkout on a feature branch, a dirty one,
# offline, no origin) are silent here, because a line that appears at every session start is soon ignored; the CLI
# prints them all. NEVER fails the session: it always exits 0, whatever goes wrong. The 20-second limit
# (REPO_SYNC_HOOK_LIMIT overrides it) is repo-sync's own overall limit, which also reaps everything it started; the
# fetch gets what is left after the merge margin (9 s by default), so a fetch that finishes always leaves the merge time.
# REPO_SYNC_BIN names another repo-sync (the tests do). Test: tests/test_repo_sync.sh
set +e
cat >/dev/null 2>&1   # the hook payload on stdin is not needed
here=$(perl -MCwd=abs_path -e 'print abs_path(shift)' "$0" 2>/dev/null)
tool=${REPO_SYNC_BIN:-${here%/*}/../bin/repo-sync}
[ -x "$tool" ] || tool=$(command -v repo-sync 2>/dev/null)
[ -n "$tool" ] || exit 0
lim=${REPO_SYNC_HOOK_LIMIT:-20}; case $lim in ''|*[!0-9]*) lim=20 ;; *) { [ ${#lim} -le 9 ] && [ $((10#$lim)) -ge 1 ]; } || lim=20 ;; esac   # a positive integer, else 20: never "no limit"
# the fetch must leave the merge its margin inside the hook's limit: fetch = limit - margin - 1, at least 3 s
mar=${REPO_SYNC_MERGE_MARGIN:-10}; case $mar in ''|*[!0-9]*) mar=10 ;; *) [ ${#mar} -le 9 ] || mar=10 ;; esac
fet=$((10#$lim - 10#$mar - 1)); [ $fet -ge 3 ] || fet=3
out=$(REPO_SYNC_TIMEOUT=$lim REPO_SYNC_FETCH_TIMEOUT=$fet \
      "$tool" --repo "$PWD" --quiet </dev/null 2>/dev/null)
# keep a repo line only for these results, and the note lines under a kept repo line
printf '%s\n' "$out" | awk '
  /^  note:/ { if (keep) print; next }
  /: updated [0-9]+ commits$/ || /: skipped: (diverged|blocked-by-untracked|merge-failed)/ { keep = 1; print; next }
  { keep = 0 }' | sed -n '1,3p'
exit 0
