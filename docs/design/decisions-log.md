# heavy v2: the decisions log

Part of the [heavy v2 design](heavy-v2.md). Feature 8: an append-only local record of every
decision `heavy` and `heavy-guard` make, for auditing, tuning the classifier, and finding out
why a job waited. It records the **shape** of commands, never their arguments (section 5).

## 1. Files and format

Two files, both JSON Lines (one JSON object per line, UTF-8, `\n`-terminated):

| File | Written by | Contents | Volume (estimate) |
|---|---|---|---|
| `decisions.jsonl` | `heavy`, `heavy-guard` (matching path and launches), gates | decisions and job lifecycle | tens to a few hundred records a day |
| `calls.jsonl` | `heavy-guard` on every shell call (start) and its async post hook (end) | one start and one end record per shell call | about 2 records per call; a busy day of 2,000 calls is about 0.4 MB |

Location: `${XDG_STATE_HOME:-~/.local/state}/heavy/`, override `HEAVY_STATE_DIR`. Directory mode
0700, files 0600, created with `umask 077`. The same directory holds `key`, the hashing key
(section 5). Rejected: inside `~/.cache` (cache cleaners delete it; it is the only history there
is). Rejected: one file for both (the calls log is ten times larger and has a different retention
need; mixing them makes every report scan both).

JSON Lines because each record is self-contained, appends need no index, a torn last line from a
crash damages one record only, and the reports can stream it with `JSON::PP` while a person can
still read it with `tail` or `jq`. Rejected: SQLite (not dependency-free from Perl; concurrent
writers need locking). Rejected: a plain text format (reports would have to parse prose).

## 2. Record schema

Common fields in every record:

| Field | Example | Meaning |
|---|---|---|
| `t` | `1765130000.123` | epoch seconds (milliseconds where `Time::HiRes` is already loaded; whole seconds on the guard's fast path) |
| `ev` | `job.start` | event name (section 3) |
| `v` | `2` | schema version (2 = shape records) |
| `sess` | `claude:3f2a...` | session key (heavy-v2.md 4.4); `none` if unknown |
| `pid` | `81386` | the writing process |
| `job` | `81386.1765130000` | job id as `heavy` already makes it: the wrapper's pid and the start epoch, the same string as `HEAVY_JOB` and the lease's name; present on job events and on guard records that led to a job (`heavy explain` joins on it) |
| `cwd` | `~/src/app` | working directory with the home directory shown as `~` |

Command fields (section 5), on every record that concerns a command:

| Field | Example | Meaning |
|---|---|---|
| `prog` | `mvn` | program basename after normalisation (classifier.md section 3) |
| `sub` | `test` | subcommand or verb, only when it passes the verb filter (section 5) |
| `flags` | `["-T","-pl"]` | option names without values, in order, deduplicated, at most 16 |
| `argc` | `1` | number of other arguments |
| `shape` | `mvn test -T -pl <1>` | the four above as one string, for grouping and display |
| `ncmd` | `3` | simple commands on the line; the shape fields describe the one that set the verdict |
| `class` | `heavy` | classifier verdict |
| `rule` | `b:mvn-lifecycle` | id of the rule that decided: `b:` built-in name, `u:<line>` user rules, `r:<line>` repo rules, `x:<resolver>` |
| `h` | `9f04c1e2a7b35d10` | keyed hash of the normalised full command (section 5) |
| `cmd` | | only in `redacted` mode (section 5) |

Other event-specific fields are flat (no nesting deeper than one array) and named consistently:
`width`, `mem`, `limit`, `why` (gate reason text), `rc`, `wall`, `cpu` (the job tree's CPU
seconds, from the sampler), `peak_rss`, `cores_avg` (`cpu / wall`), `cores_p90` (p90 of the
samples, each throttled sample counted as its unthrottled estimate `cores / duty`, as the
throttle itself computes it), `throttled_s`, `leftovers` (processes the end sweep stopped),
`measured` (false under `HEAVY_ENFORCE=off` or when the job ended before its first sample),
`enforce` (the `HEAVY_ENFORCE` value), `duty`, `waited`, `passed`, `units`, `agent`, `tool_use_id`, `mode`,
`dur_ms` (the guard's own run time), `overrides` (names of `HEAVY_*` variables the caller set,
never their values), and the power fields `power` (`ac`, `battery`, `charging`), `battery_pct`,
`low_power`.

A record is at most 4 KiB; `flags` is cut first, then other text fields, so the limit always holds
(section 4).

## 3. Events

| Event | When | Key fields |
|---|---|---|
| `guard.pass` | a matching call passed (verdict quick, heavy-wrapped, install-wrapped, service-wrapped, unknown) | command fields, `dur_ms` |
| `guard.would_deny` | observe mode: the call passed, and enforce mode would have denied it | command fields, `suggestion_shape`, `dur_ms` |
| `guard.deny` | enforce mode denied | as `would_deny` |
| `guard.rewrite`, `guard.rewrite_denied` | rewrite-simple mode | command fields |
| `guard.mode` | `heavy guard enforce|observe|off` | `mode`, `prev` |
| `guard.error` | the guard failed open | `stage`, `error` (first line, with any command text removed) |
| `launch` | a subagent launch (logged, never held or denied) | `agent_type`, `nested` (launched from a subagent), machine state: `load`, `mem_used`, `pressure`, `swapout_rate`, `thermal`, power fields, `units_used`, `waiting`, `busy` (would the gate call it busy), `busy_why` |
| `gate.launch` | phase 5 only, if the gate is built | `decision` (allow, hold-allow, deny), `held_s`, `why`, `agent_type` |
| `gate.busy`, `gate.calm` | machine state transitions (once per transition, machine-wide) | `why` |
| `probe.error`, `probe.mismatch` | a probe failed or disagreed (deduplicated hourly) | `source`, `error` |
| `job.queued` | a job took a ticket | command fields, `width`, `mem`, `limit`, `rank`, `overrides` |
| `job.wait` | first wait, then every 60 s of waiting, and on a change of reason | `why`, `waited`, power fields |
| `job.start` | units taken | `waited`, `passed` (how many times other jobs went ahead of it), `units`, `mem`, `enforce`, power fields |
| `job.overrun` | the sampler's overrun report (today one stderr line per episode) | `cores`, `width`, `action` (`throttle`, `warn`, `kill`, `warn-nohelper`) |
| `job.throttle` | throttling starts or ends (today: "no longer throttled" on stderr) | `state` (`on`, `off`), `duty`, `cores` (unthrottled estimate) |
| `job.end` | the job ended | `rc`, `wall`, `cpu`, `cores_avg`, `cores_p90`, `throttled_s`, `leftovers`, `measured`, `peak_rss`, `class`, `rule`, `signal`; `rc` 76 with `why` `width` or `memory` |
| `job.timeout` | the limit fired | `limit`, `throttled_s` (stopped time counts against the limit, heavy-v2.md F4) |
| `job.giveup` | exit 75 | `waited`, `passed`, `why` |
| `job.quick`, `quick.misuse` | `--quick` run, and one that was not quick | `wall`, `cpu`, `cores_avg` |
| `held.nested` | a nested call charged its lease | `lease`, `pool` (the lease's width), `width`, `waited` |
| `held.forged`, `held.legacy` | a nested call refused (queued normally) or run under the legacy rule (heavy-v2.md 5.3) | `outer` (pid), `reason` |
| `held.giveup` | a nested call gave up waiting for its lease's units (exit 75) | `lease`, `pool`, `waited` |
| `res.exceeded`, `res.killed` | memory over reservation (`res.killed` ends with exit 76) | `mem`, `peak_rss` |
| `urgent.set`, `urgent.off` | `--urgent` | `until` |
| `container.detached`, `container.stopped` | see containers.md | `ids`, `project` |
| `trust.add`, `trust.invalid` | repo rules trusted, or a trusted file changed | `path` (with `~`), `sha` (of the rules file, not a command) |
| `report.summary` | weekly totals written by the first report run of a week | counts per event, false-negative share |

`calls.jsonl` has two events:

- `call.start` (`tool_use_id`, `sess`, `pre` = prefilter matched or not, `prog` = basename of the
  first word only), written on the guard's fast path. It is also the guard's **heartbeat**: a
  session whose shell calls leave no `call.start` has no working guard (packaging.md section 6).
- `call.end` (`tool_use_id`, `dur` in seconds, `rc` when the agent's payload carries it), written
  by the asynchronous post hook. The post hook finds the start record by scanning the last 1 MiB
  of the file backwards (it runs off the critical path, so this costs the agent nothing). Only for
  calls that ran longer than 30 s does `call.end` also carry the command fields (shape, class,
  rule, hash), computed from the post payload's tool input: that is what the false-negative review
  needs. Short calls leave only a duration.

## 4. Writing safely with many writers

- Each writer opens with `O_WRONLY|O_APPEND|O_CREAT`, writes one record with a single `syswrite`,
  and closes. No lock is held across a job or across a write: a job's records are separate
  appends at different times.
- With `O_APPEND`, the kernel sets the offset to the end for each write, so records from different
  processes do not overwrite each other. That a single `write` of up to 4 KiB to a local regular
  file is not interleaved with another is how APFS behaves in practice, not a POSIX guarantee
  (POSIX promises atomicity only for pipes up to `PIPE_BUF`). The 4 KiB cap keeps records within
  one page, and the concurrency test below checks it on the real filesystem.
- A record cut short by a crash or a full disk leaves one invalid line. Readers skip lines that
  do not parse and count them (`heavy log` prints "N damaged lines skipped").
- A failed write prints one line to stderr per process and never changes the job's outcome.

### Rotation and size cap

- On open, a writer that finds the file above `HEAVY_LOG_MAX` (default 8 MiB for decisions, 16 MiB
  for calls) tries a non-blocking exclusive `flock` on `rotate.lock`. If it gets it, it re-checks
  the size, renames `.2` to `.3`, `.1` to `.2`, the file to `.1`, removes `.3` if present
  before that, and releases the lock. If it does not get it, someone else is rotating; it writes
  and moves on.
- Writers that opened the old file before the rename finish their one append into what is now
  `.1`: correct, since the record belongs to that period.
- Total cap: 4 generations, so at most 32 MiB of decisions and 64 MiB of calls. At the estimates
  above that is months of decisions and several weeks of calls; `heavy suggest-memory` needs only
  `job.end` records, which are small and few, so its 30-day window fits easily.
- Readers read `.3`, `.2`, `.1` and the current file in that order.

Retention by age is not implemented: size is the resource that matters, and a long history of
decisions is useful for trends.

## 5. What is stored of a command: the shape

Decision (heavy-v2.md, decision 7): by default the log stores the command's **shape** and a keyed
hash, never its text. Command lines carry secrets (`curl -H "Authorization: Bearer ..."`,
`PGPASSWORD=... psql`, `https://user:token@host`), and also paths, branch names, hosts and search
terms that are private without being secrets. The log is local and 0600, but it is a file that a
backup, a support bundle or a pasted report can copy. Pattern-based redaction removes the secrets
it recognises and keeps everything else; shapes keep only what the reports need.

### The shape

Taken from the simple command that set the verdict, after normalisation (wrappers such as `env`,
`time`, `nice` and `cd x &&` removed, runners re-dispatched; classifier.md section 3):

- `prog`: the program's basename. A local script is stored by basename only (`build-all.sh`, not
  `./tools/ci/build-all.sh`).
- `sub`: the first positional argument, only for programs whose first positional is a verb
  (`git`, `docker`, `podman`, `kubectl`, `npm`/`pnpm`/`yarn` and their `run X`, `cargo`, `go`,
  `mvn` goals and phases, `gradle` tasks, `make` targets, `uv`, `pip`, `bundle`, `brew`), and only
  when it passes the verb filter: 1 to 40 characters from `[A-Za-z0-9:_.-]`, not a run of 16 or
  more hex or base64 characters, and not matching the secret-name pattern below. Otherwise `sub` is
  absent and the argument is counted in `argc`. For `npm run X` the stored `sub` is `run X`: script
  names are what tells `npm run check` from `npm run lint`.
- `flags`: the names of options (`--maxWorkers`, `-T`, `-n`), without values. `--name=value`
  keeps `--name`; a Java-style `-Dkey=value` keeps `-D` only; combined short flags (`-xvf`) are kept
  as one name. Names must match `^--?[A-Za-z0-9][A-Za-z0-9-]{0,30}$`; anything else is counted as
  an argument.
- `argc`: the number of remaining arguments, including option values that were dropped.
- `shape`: `prog [sub] flags... <N>`, e.g. `npx vitest run --maxWorkers <0>` or
  `pytest -x <2>`.

Secret-name pattern, used by the verb filter and by `redacted` mode:
`/(TOKEN|SECRET|PASS|PASSWORD|PWD|KEY|AUTH|COOKIE|CREDENTIAL|SESSION)/i`.

### The keyed hash

`h` is the first 16 hex digits of HMAC-SHA256 (`Digest::SHA::hmac_sha256_hex`, core Perl) of the
normalised full command, under a 32-byte random key in `$HEAVY_STATE_DIR/key` (0600, created on
first use from `/dev/urandom`). It lets reports count repeats of one command and tell apart two
commands with the same shape, without storing either.

Keyed rather than a plain SHA-256: many commands are short and guessable, and a plain hash of
`psql -p hunter2` can be confirmed by anyone who guesses the command and has a copy of the log.
With the key, guessing needs the key file too, which never leaves the machine with the log
(reports print hashes, never the key). Deleting the key starts new groups; nothing else breaks.

Cost: `Digest::SHA` loads in about 5 ms (measured); it is loaded only on the guard's matching path,
in `heavy` itself, and in the post hook for long calls, never on the guard's fast path.

### Lookup by command, despite the hash

The person still knows their commands. `heavy log --cmd '<command>'` and
`heavy explain --cmd '<command>'` normalise the given text the same way, compute its keyed hash,
and select the records with that `h`. So "why did my `mvn verify -pl core` wait so long
yesterday?" stays answerable, without the log holding the text.

### Opt-in `redacted` mode

`log_commands = redacted` in `guard.conf` (or `HEAVY_LOG=redacted`) adds `cmd`: the command text
after these replacements, cut to 512 bytes:

1. assignments whose name matches the secret-name pattern: value replaced with `<redacted>`
   (`GITHUB_TOKEN=<redacted>`);
2. options whose name matches the same pattern (`--token X`, `--password=X`, `-p X` after `mysql`
   and `psql`): value replaced;
3. HTTP headers in `-H`/`--header` arguments of `curl`, `wget`, `http`: value after the colon
   replaced;
4. user information in URLs (`scheme://user:pass@`): replaced with `<redacted>@`;
5. any run of 32 or more characters from the base64 or hex alphabets: replaced with
   `<redacted:N>` where N is its length (this also hides long hashes and some paths; accepted);
6. newlines and control characters escaped (`\n`).

It is meant for a few days of debugging the classifier, then switched off; `heavy doctor` reminds
when it has been on for more than 7 days. Switching it on or off logs `log.mode`.

There is **no full mode**. Unredacted text would make the log one more place where tokens collect;
the agent's own transcript already holds full commands for the rare case that needs them.

The same redaction function is what `--status` uses to show the commands of running and queued
jobs (live state, not the log), which fixes today's multi-line and secret exposure in `--status`
in one place.

### What shape-only loses, and what still works

| Need | Shape only | How |
|---|---|---|
| Grouping, counts, durations per kind of command | works | `shape`, `class`, `rule` |
| Distinct commands within a shape | works | `h` |
| `heavy explain JOB` | works, shows the shape | the story of waits and resources does not need the text; `--cmd` finds a job by its command |
| `heavy guard report` by rule and session | works | `rule`, `sess` |
| False-positive review (`--fp`) | works | short would-denied calls, grouped by shape and rule, with a proposed rule line built from the shape |
| False-negative review | works with a manual step | candidates are shapes; corpus rows come out as templates to fill in (classifier.md section 9) |
| Replaying a logged command through `heavy classify` | lost | use `redacted` mode for a few days, or the agent's transcript |
| Seeing which argument made a run expensive (`pytest a.py` versus `pytest tests/`) | lost | a "mixed" flag on shapes whose duration spread is wide (classifier.md section 9) |

## 6. Queries

All read-only, streaming over the files, under 2 s for the full cap on the design machine
(estimate: `JSON::PP` decodes roughly 20 to 50 MB/min of small records; to be measured in
phase 1, with a fast pre-check that skips lines whose `"ev"` substring does not match before
decoding).

| Command | Output |
|---|---|
| `heavy log [-n N] [--since 2h] [--ev would_deny,quick.misuse] [--mine \| --session KEY] [--cmd TEXT] [--json]` | recent records, one line each, human-readable unless `--json` |
| `heavy explain JOB \| --cmd TEXT` | the story of one job: queued, each wait reason with durations, power state, start, overruns and throttled time (and whether that is why it timed out), leftovers stopped, end, peak memory, CPU, measured against declared cores, and the guard decision that led to it |
| `heavy guard report [--since 7d] [--by rule\|session\|class\|shape] [--fp]` | would-denies or denies, false-positive review, readiness for enforce (guard-hook.md section 2) |
| `heavy report bypass` | `--quick` runs and misuse per session; forged and legacy nested calls; jobs with `HEAVY_*` overrides; guard errors |
| `heavy report unknown` | the most frequent unknown shapes, with call counts and total duration |
| `heavy report fn [--corpus]` | false-negative candidates and the false-negative share (classifier.md section 9); with `--corpus`, template corpus rows |
| `heavy report gates` | how long the machine was busy and why, per day; gate trips by reason; time on battery |
| `heavy report launches` | launches made while busy and while calm, what followed in 10 minutes, and the gate-building criterion (guard-hook.md section 6) |
| `heavy report mem` | peak memory per class and rule (median, p90, max) against reservations |
| `heavy suggest-memory` | proposed per-class reservations with the "enough data" rule (machine-probes.md section 6) |
| `heavy report width` | per class and rule: declared `-w` (median), `cores_avg` and `cores_p90` (median over jobs), share of jobs that overran, throttled time; the classifier's width hint beside them |
| `heavy suggest-width [--since 30d] [--class CLASS] [--json]` | the sibling of `suggest-memory`, with the same "enough data" rule: proposed width = the p90 over jobs of `cores_p90`, rounded up, capped at the unit count; the runner flag that matches it (`--maxWorkers=N`, `-n N`, `-T N`, `-j N`); a rule line to paste (`heavy -w 3 npm run test`); "classifier hint off" when the built-in hint differs by a unit or more (a corpus and rule candidate, classifier.md section 9). Never writes a rules file |
| `heavy report guard` | guard run-time distribution per path, guard errors |

`--status` already shows, under each job, `measured X cores of N declared` (with
`; over its width, throttled to D%` when throttled) and, when the load is above the limit, the jobs
over their width (8a19dbb). v2 adds memory to that line (`measured 1.9 cores of 3 declared, 2.3 GB,
peak 3.1 GB`, and `of 4.0 GB reserved` with `-m`), one line per job for nested jobs on its lease
(`nested: 2 of 3 lease units in use`), and command text escaped by the function below. It gains
lines at the top when there is something to say: probe failures and guard errors in the last 24
hours, the power state when not on AC, and "guard silent for session ..." (a session ran `heavy`
jobs in the last hour but has no `call.start` record: its hooks are off or the plugin is not
enabled there). `heavy doctor` runs the fuller check (packaging.md section 6).

## 7. Testing

- **Schema test**: every event in section 3 emitted once by its real code path (with stubs)
  produces a line that parses and has the common fields; no record of any event contains a
  `cmd` field unless `redacted` mode is on.
- **Shape test**: a table of commands and expected `prog`, `sub`, `flags`, `argc`, `shape`,
  including secrets in every position (`--token=abc`, `-H 'Authorization: ...'`, `PGPASSWORD=x`,
  `https://u:p@host`, a 40-character hex verb, `npm run deploy-with-SECRET`), each asserting that
  no argument value (of 4 or more characters) appears as a substring anywhere in the record.
- **Hash test**: the same normalised command gives the same `h`; a different key gives a different
  one; `--cmd` lookup finds the records; the key file is created 0600.
- **Concurrency test**: 20 processes each append 200 records of varied sizes up to 4 KiB to the
  same file; afterwards every line parses and the count is 4,000. Runs in about a second, needs no
  heavy unit.
- **Rotation test**: with `HEAVY_LOG_MAX=4096`, concurrent writers across several rotations lose
  no records (count over all generations equals the count written, minus those in a dropped `.3`,
  which the test accounts for).
- **Crash test**: a torn last line (written by the test) is skipped by readers with the damaged
  count reported.
- **Redaction test** (redacted mode and `--status`): a table of inputs and expected outputs,
  including every rule above, URL forms, quoted values, `=` and space-separated options, Unicode,
  and strings just under and over 32 characters.
- **Permission test**: files and directory are created 0600/0700 under a permissive `umask`.
- **Report tests**: fixture logs with known content yield known report output (golden files).

Mutation expectations: a writer that uses `print` on a buffered handle (records can split) fails
the concurrency test; a missing `O_APPEND` fails it too; a shape extractor that keeps option values
fails the "no argument value" assertion; an unkeyed hash fails the key test; a redaction rule
removed fails its row; rotation without the lock loses records under the rotation test.
