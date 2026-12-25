# REVIEW.md: what this repo's reviewers must look for

Read from the default branch, never from the branch under review. Each class bit at least twice; numbers are this
repo's issues; line numbers may drift, so grep the name. Findings are tagged Important / Nit / Pre-existing; only
Important blocks the merge. A change that edits its own gate (hooks, test runner, these rules) or loosens a test must
say so in the PR body: check that it does.

## 1. A child outlives its parent (orphan, hang, unbounded run)
Issues: #47 #53 #59 #64 #68 (repo-sync), #24 #27 (heavy sweep), #35 (probe with no limit), #56 (signal path untested).
- Trigger: a new `fork`, `exec`, backticks, `system`, `git`/`ssh`/`ps`/`sysctl` call, `setpgrp`, a signal handler,
  alarm or grace period; one timeout nested in another.
- Check: every spawned command has its own hard limit; a TERM that arrives between fork and handler install
  (`bin/repo-sync:78-110`), a TERM-ignoring grandchild, and the outer limit firing first all leave nothing running with
  parent 1. A guard that lives in the group it guards dies with it. Run the case, then `mine`.

## 2. A kill or limit reaches the wrong target, or lands mid-write
Issues: #19 #20 (heavy sweep and throttle), #46 (limit kills a merge mid-checkout), #55 (recycled pgid in the
registry), #62 (`mine --kill` reaches a sibling agent's processes), #3 (the opposite: a keep pattern spared leftovers).
- Trigger: `kill`, `signal_tree` (`lib/Heavy/Job.pm:250`), a keep or protect pattern (`bin/heavy:239-251`,
  `bin/mine:17`), a pid or pgid read from a file, an overall limit around a step that writes.
- Check: is the pid still ours (start time, parent), could a shared daemon or another session's process match, can the
  limit fire inside a write that must finish or never start (`out-of-time` margin before the merge, `bin/repo-sync`).

## 3. Data loss in a work tree (repo-sync)
Issues: #45 #46 #54 #58 #63 #67 (and #65 nit).
- Trigger: any change to the blocker walk (`blocking_paths`, `bin/repo-sync:198-248`), the merge call, the sparse
  checkout handling, or the dirty / in-use / op-in-progress skips.
- Check: with an untracked or ignored file, a symlink, or a file where upstream needs a directory (and the reverse):
  nothing is deleted, overwritten or half-updated, and the run says why. Names are literal, never globs. Git's own
  refusal is not assumed: prove it in a real temp repo, sparse (cone and no-cone) included.

## 4. Vacuous or flaky tests; surviving mutants
Issues: #51 #56 #57 #60 #66 (repo-sync), #41 (heavy sweep), #39 #40 (environment- or machine-dependent).
- Trigger: a new or changed test, a `sleep`, a fixed time limit, `head -1` or `awk` picking a process, a check that
  passes when the thing under test never started, a test that reads the live machine or `$TMPDIR` layout.
- Check: mutate the product code and see the test fail for the right reason; a helper that never started is a failure,
  not a pass (`tests/test_repo_sync.sh`: `until_file` waits for the pid file, and `real_done` fails a run whose helper never
  started); pick targets by parent chain, not by name; no assertion on elapsed time beyond a hang guard; no dependence on
  `/private` paths, the locale or the host's real probes.

## 5. A gate fails open or closed on input it did not expect
Issues: #1 (decimal-comma locale), #2 (width above units), #5 (jq missing, every push passes), #10 (failed probe turns a
gate off), #36 (unknown pressure level holds every job), #55 (`REPO_SYNC_FETCH_TIMEOUT=0` means no limit), #38
(non-numeric `HEAVY_MAX_LOAD`), #28 (rotated or unreadable log).
- Trigger: parsing the output of `sysctl`, `ps`, `vm_stat`, `git`; reading a number from the environment; `// default`
  or `or return 1` on a failed read; a new required tool.
- Check: set the value empty, zero, negative, non-numeric, huge; make the probe fail, hang or print another locale
  (`bin/heavy:291-293`, `lib/Heavy/Probe.pm:161`, `num()` at `bin/repo-sync:63`). A missing dependency or failed probe
  is said once, loudly, and never reads as "all clear" or "hold forever".

## 6. Environment crosses a boundary
Issues: #11 (forged `HEAVY_HELD`), #33 (`HEAVY_GUARD_MODE`, `HEAVY_LIB` honoured in production), #48 (a default
`GIT_SSH_COMMAND` overrides `core.sshCommand`), #55 and #59 (bookkeeping variables leak into git hooks and filters),
#51 (`GIT_DIR` from a pre-push hook).
- Trigger: `export`, `%ENV`, a new `HEAVY_*` / `REPO_SYNC_*` / `GIT_*` variable, a test seam read in production.
- Check: does a caller's variable change what runs (git environment, test hooks, a believed mark that anyone can
  set)? Does ours reach a child that is not ours (hooks, filters, ssh, the job)? Test seams are gated by a test flag.

## 7. State files, registries and logs read or written blindly
Issues: #8 (world-readable state), #12 (newline in a stored command), #28 (rate window by size),
#38 (stamp in the future), #55 (registry trusted, file leaked).
- Trigger: a file in `HEAVY_DIR` or `$TMPDIR`, a registry, lease or log; opening a path another process can write.
- Check: modes 0700/0600; every line read is validated (type, range, owner, still live); a missing, truncated, rotated
  or forged file degrades safely; the file is removed on every exit path.

## 8. Command text and names reach a log, a file or a terminal
Issues: #8 #12 #21 (control characters, raw commands in errors), #26 (credentials survive redaction), #55 #59 (C1 and
bidi controls in `san()`, `bin/repo-sync:156`).
- Trigger: a command line, path or file name printed, stored or logged; a new redaction or escaping rule.
- Check: the tool's one escaping function (heavy: `one_line`, `lib/Heavy/Fs.pm:19`; repo-sync: `san()`) is used on every path including error messages; add the
  new form to the leak corpus; a secret in an argument never reaches a log, `--status` or a report.

## 9. Time and clock dependence
Issues: #28, #37 (a load hovering at the limit logs a pair per flip), #38
(`lib/Heavy/Gate.pm:63` drops a hold on a small forward skew).
- Trigger: `sleep`, `alarm`, a stamp compared with now, a window, rate limit or hysteresis.
- Check: skew both ways, a value hovering at the threshold, a window measured in bytes not time; tests inject the
  clock (`HEAVY_TEST_NOW`) instead of waiting.

## 10. A comment, README or header states a guarantee the code does not keep
Issues: #6, #45, #53, #58, #2.
- Trigger: a new or edited guarantee ("never deletes", "nothing outlives", "git refuses", a default or an example).
- Check: grep the code for it and run the claim in a temp directory; README examples must run on a small machine.

## 11. A skip or failure nobody sees (silent staleness)
Issues: #50 (noise hid the lines that mattered), #52 (a skip kept checkouts stale forever, silently), #46 (the hook said nothing and every later run said dirty).
- Trigger: a new `skipped:` reason, a quiet or silent output path, a limit that ends a run early.
- Check: every skip has a way to be noticed once it has lasted (a line somewhere a person reads), and a long-lived skip is not the same text as a transient one.

## Watch list (one bite each; not yet classes)
- #4 `install.sh` link onto a directory (`install.sh:26`); #15 a personal address in a public commit; #31 a flag the
  classifier counts but the tool does not forward; #42 a hook subagent shells may not reach; #32 log-report cost; #29 lost flag names in log shapes.
