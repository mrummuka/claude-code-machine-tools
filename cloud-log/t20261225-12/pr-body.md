# docs: check against the code, add architecture diagram

Docs only: living documents corrected against the code, plus an Archify architecture diagram under `docs/diagrams/`. No code, test, configuration, dependency, hook or data change.

## Corrected claims

Line numbers are those on the default branch at `5da4a25`.

| Document line | What it said | What is true | Evidence |
|---|---|---|---|
| `README.md:4` | "the hook also needs `jq`" | There are three hooks now; the `jq` need belongs to `hooks/junk-identity-guard.sh`. | `hooks/junk-identity-guard.sh:16` |
| `README.md:8` | gate is "load / memory / swap" | The gate also holds on thermal pressure and battery. | `lib/Heavy/Gate.pm:12-14` |
| `README.md` tool table | no row for `bin/heavy-guard` | It is a tool of its own, linked by the installer, opt-in. | `install.sh:37`, `bin/heavy-guard:5-9` |
| `README.md:19` | `heavy` reads `sysctl`, `vm_stat`, `top`, `lsof` | It also reads `notifyutil` and `pmset`. | `lib/Heavy/Probe.pm:44` |
| `README.md:102` | only processes whose start time is unchanged are signalled | The job's process group is signalled as a group; the start-time check applies to processes that left the group, and to stopping them, not to continuing them. | `lib/Heavy/Job.pm:251-255` |
| `README.md:322` | "3 working days"; no guard error in 3 days | Any 3 different days; the same item also requires guard latency within budget. | `lib/Heavy/GuardReport.pm:129`, `:145` |
| `README.md:362` | doctor checks "the seven links `install.sh` makes" | `install.sh` makes more links than seven; doctor checks seven of them. | `lib/Heavy/Doctor.pm:164-169`, `install.sh:37-41` |
| `REVIEW.md:48` | `bin/heavy:281-283` | The `sysctl` sub is at `bin/heavy:291-293`. | `bin/heavy:291` |
| `tests/probe/fixtures/README.md:4` | the tests read no real command | The unit tests do not; `tests/test_probe.sh` reads the live machine once. | `tests/test_probe.sh:507-513` |

Also: `README.md` now links the diagram in one line, and `.gitignore` keeps Archify receipts out (including `*.delivery.json`, which holds local absolute paths and is not committed to a public repository).

## Diagram

`docs/diagrams/architecture.json` (source) and `docs/diagrams/architecture.html` (rendered; open it in a browser). Sources are pinned to commit `5da4a25`. `docs/` is not published: the repository has no Pages site and no deploy configuration.

Finalize result: `archify finalize architecture … --quality showcase` exited 0, status `pass`: validate, deliver, check and browser-check all passed, no diagnostics. Visual review was not requested from the tool; it recommends a look at one route crossing (`heavy` → job over `heavy` → log) and one three-bend route (`heavy` → log), both left as they are after one layout pass.

## Tests

There is no push gate (no `core.hooksPath`, no pre-push hook, no `scripts/cloud-gate-setup.sh`), so the README test loop stood in for it, run on Linux: `for t in tests/test_*.sh hooks/test_junk_identity_guard.sh; do bash "$t"; done` (the 16 scripts run in parallel, 600 s timeout each). The tools are macOS only, so it fails on the unmodified branch.

| Script | Unmodified `5da4a25` (ok / FAIL) | With this change |
|---|---|---|
| `test_install.sh` | 41 / 0 | same |
| `test_plugin.sh` | 47 / 0 | same |
| `test_repo_sync.sh` | 225 / 0 | same |
| `test_junk_identity_guard.sh` | 37 PASS / 0 | same |
| `test_awake.sh` | 13 / 1 | same |
| `test_doctor.sh` | 122 / 9 | same |
| `test_gate_pass.sh` | 156 / 1 | same |
| `test_guard.sh` | 470 / 5 | same |
| `test_merge_gate_guard.sh` | 254 / 3 | same |
| `test_mine.sh` | 8 / 4 | same |
| `test_probe.sh` | 172 / 10 | same |
| `test_worktree_new.sh` | 124 / 2 | same |
| `test_log.sh` | 134 / 28 | 133 / 29 |
| `test_classifier.sh` | 44 / 5, timed out | same |
| `test_heavy.sh` | 21 / 23, timed out | same |
| `test_job.sh` | 63 / 87, timed out | same |

The one difference is the check "rotation under 12 concurrent writers x 100 records" in `test_log.sh` (torn lines). It is timing dependent: run again on the unmodified commit, `test_log.sh` failed the same check (133 / 29). Nothing that script reads was changed. **Run the tests on a Mac before merging.**

## UNVERIFIED

- UNVERIFIED: timings and measurements quoted in the documents (hook and probe milliseconds, CPU share, test durations).
- UNVERIFIED: statements about Claude Code product behaviour (version-specific behaviour, `claude plugin details` output, the points the README itself lists as not verified).
- UNVERIFIED: macOS-only behaviour (what `ps -E` hides, Activity Monitor equivalence, anything that needs a Mac).

## QUESTION

- QUESTION: `docs/design/heavy-v2.md` still says "Status: proposal, not implemented" although phases of it are built. Design documents were treated as dated specs and left unchanged; should the header change?
- QUESTION: `docs/design/guard-hook.md:73` says "3 different working days"; the code counts any 3 different days. Is that intended?

## DEFECT (not fixed here)

- DEFECT: `lib/Heavy/Doctor.pm:164-169` `check_install` checks 7 of the 12 links `install.sh` makes. A missing `repo-sync`, `worktree-new`, `gate-pass`, `repo-sync-session.sh` or `merge-gate-guard` link is not reported.
- DEFECT: `bin/heavy:1036` every `heavy` run prints `Name "Config::Config" used only once: possible typo` on stderr (seen with Linux Perl; not checked on macOS).

Open pull requests touching the same documents when this was written: none.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
