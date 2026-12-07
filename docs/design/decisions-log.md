# heavy v2: the decisions log

Part of the [heavy v2 design](heavy-v2.md). Feature 8: an append-only local record of every
decision `heavy` and `heavy-guard` make, for auditing, tuning the classifier, and finding out
why a job waited.

## 1. Files and format

Two files, both JSON Lines (one JSON object per line, UTF-8, `\n`-terminated):

| File | Written by | Contents | Volume (estimate) |
|---|---|---|---|
| `decisions.jsonl` | `heavy`, `heavy-guard` (matching path), gates | decisions and job lifecycle | tens to a few hundred records a day |
| `calls.jsonl` | `heavy-guard` on every shell call (start) and its async post hook (end) | one start and one end record per shell call | about 2 records per call; a busy day of 2,000 calls is about 0.5 MB |

Location: `${XDG_STATE_HOME:-~/.local/state}/heavy/`, override `HEAVY_STATE_DIR`. Directory mode
0700, files 0600, created with `umask 077`. Rejected: inside `~/.cache` (cache cleaners delete it;
it is the only history there is). Rejected: one file for both (the calls log is ten times larger
and has a different retention need; mixing them makes every report scan both).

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
| `v` | `1` | schema version |
| `sess` | `claude:3f2a...` | session key (heavy-v2.md 4.4); `none` if unknown |
| `pid` | `81386` | the writing process |
| `job` | `1765130000-81386` | job id: start epoch and the wrapper's pid; present on job events and on guard records that led to a job (`--explain` joins on it) |
| `cwd` | `~/src/app` | working directory with the home directory shown as `~` |

Event-specific fields are flat (no nesting deeper than one object) and named consistently:
`cmd` (redacted command, section 5), `head` (normalised tool and subcommand, e.g. `mvn test`),
`verdict`, `width`, `mem`, `limit`, `why` (gate reason text), `rc`, `wall`, `cpu_user`,
`cpu_sys`, `peak_rss`, `waited`, `units`, `agent`, `tool_use_id`, `mode`, `dur_ms` (the guard's
own run time).

A record is at most 4 KiB; `cmd` is cut to 512 bytes first, then other text fields, so the limit
always holds (section 4).

## 3. Events

| Event | When | Key fields |
|---|---|---|
| `guard.pass` | a matching call passed (verdict quick, heavy-wrapped, service-wrapped, unknown) | `verdict`, `head`, `cmd`, `dur_ms` |
| `guard.deny` | the guard denied | `verdict`, `head`, `cmd`, `suggestion`, `dur_ms` |
| `guard.would_deny` | observe mode | as deny |
| `guard.rewrite`, `guard.rewrite_denied` | rewrite-simple mode | `cmd`, `suggestion` |
| `guard.error` | the guard failed open | `stage`, `error` (first line) |
| `gate.launch` | subagent launch decided | `decision` (allow, hold-allow, deny), `held_s`, `why`, `agent_type` |
| `gate.busy`, `gate.calm` | machine state transitions (once per transition, machine-wide) | `why` |
| `probe.error`, `probe.mismatch` | a probe failed or disagreed (deduplicated hourly) | `source`, `error` |
| `job.queued` | a job took a ticket | `width`, `mem`, `limit`, `cmd`, `head`, `rank` |
| `job.wait` | first wait, then every 60 s of waiting, and on a change of reason | `why`, `waited` |
| `job.start` | units taken | `waited`, `units`, `mem` |
| `job.end` | the job ended | `rc`, `wall`, `cpu_user`, `cpu_sys`, `peak_rss`, `signal` |
| `job.timeout` | the limit fired | `limit` |
| `job.giveup` | exit 75 | `waited`, `why` |
| `job.quick`, `quick.misuse` | `--quick` run, and one that was not quick | `wall`, `cpu` |
| `held.nested`, `held.forged`, `held.degraded`, `held.legacy` | nested call outcomes | `outer` (pid), `reason` |
| `res.exceeded`, `res.killed` | memory over reservation | `mem`, `peak_rss` |
| `urgent.set`, `urgent.off` | `--urgent` | `until` |
| `container.detached`, `container.stopped` | see containers.md | `ids`, `project` |
| `trust.add`, `trust.invalid` | repo rules trusted, or a trusted file changed | `path`, `sha` |
| `report.summary` | weekly totals written by the first report run of a week | counts per event, false-negative share |

`calls.jsonl` has two events: `call.start` (`tool_use_id`, `sess`, `pre` = prefilter matched or
not, `head` = first word only), written on the guard's fast path, and `call.end` (`tool_use_id`,
`dur` in seconds, `rc` when the agent's payload carries it), written by the asynchronous post
hook. The post hook finds the start record by scanning the last 1 MiB of the file backwards (it
runs off the critical path, so this costs the agent nothing). Only for calls that ran longer than
30 s does `call.end` also carry the redacted `cmd` and the normalised `head`, taken from the
post payload's tool input: that is what the false-negative review needs, without storing the
text of every short command.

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
  do not parse and count them (`--log` prints "N damaged lines skipped").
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
  above that is months of decisions and several weeks of calls.
- Readers read `.3`, `.2`, `.1` and the current file in that order.

Retention by age is not implemented: size is the resource that matters, and a long history of
decisions is useful for trends.

## 5. Redaction: what is stored of a command

Command lines can carry secrets (`curl -H "Authorization: Bearer ..."`, `PGPASSWORD=... psql`,
`https://user:token@host`). The log is local, mode 0600, but it is still a file that a backup or
a support bundle could copy. Stored:

- `head`: the normalised tool and first subcommand only (`mvn test`, `npm run check`), always.
- `cmd`: the command text after these replacements, cut to 512 bytes:
  1. assignments whose name matches `/(TOKEN|SECRET|PASS|PASSWORD|PWD|KEY|AUTH|COOKIE|CREDENTIAL|SESSION)/i`:
     value replaced with `<redacted>` (`GITHUB_TOKEN=<redacted>`);
  2. options whose name matches the same pattern (`--token X`, `--password=X`, `-p X` after `mysql`
     and `psql`): value replaced;
  3. HTTP headers in `-H`/`--header` arguments of `curl`, `wget`, `http`: value after the colon
     replaced;
  4. user information in URLs (`scheme://user:pass@`): replaced with `<redacted>@`;
  5. any run of 32 or more characters from the base64 or hex alphabets: replaced with
     `<redacted:N>` where N is its length (this also hides long hashes and some paths; accepted);
  6. newlines and control characters escaped (`\n`).
- `cmd_sha`: the first 16 hex digits of SHA-256 of the unredacted command, so repeats can be
  grouped without storing them twice. Only on records that already load `Digest::SHA`; never on
  the guard's fast path.
- `HEAVY_LOG_ARGS=head` stores only `head` (open decision 7).

The redaction function has its own table-driven test (section 7) and is the same code that
`--status` uses to show ticket and unit holders, which fixes the multi-line and secret exposure
of today's `--status` in one place.

## 6. Queries

All read-only, streaming over the files, under 2 s for the full cap on the design machine
(estimate: `JSON::PP` decodes roughly 20 to 50 MB/min of small records; to be measured in
phase 1, with a fast pre-check that skips lines whose `"ev"` substring does not match before
decoding).

| Command | Output |
|---|---|
| `heavy --log [-n N] [--since 2h] [--ev deny,quick.misuse] [--mine \| --session KEY] [--json]` | recent records, one line each, human-readable unless `--json` |
| `heavy --explain JOB` | the story of one job: queued, each wait reason with durations, start, end, peak memory, CPU, and the guard decision that led to it |
| `heavy --report denies [--since 7d]` | denied commands grouped by `head`, with how many were retried wrapped and how long the retries ran (short ones are false-positive candidates) |
| `heavy --report bypass` | `--quick` runs and misuse per session; forged or legacy `HEAVY_HELD`; guard errors |
| `heavy --report unknown` | the most frequent unknown heads, with call counts and total duration |
| `heavy --report fn [--corpus]` | false-negative candidates and the false-negative share (classifier.md section 9); with `--corpus`, candidate corpus rows |
| `heavy --report gates` | how long the machine was busy and why, per day; gate trips by reason |
| `heavy --report mem` | peak memory per `head` (median, p90, max) against reservations |
| `heavy --report guard` | guard run-time distribution per path, guard errors |

`--status` gains two lines at the top when there is something to say: probe failures and guard
errors in the last 24 hours, and the silent-guard warning (a session ran `heavy` jobs in the last
hour but has no guard record at all: its hooks are off or not wired).

## 7. Testing

- **Schema test**: every event in section 3 emitted once by its real code path (with stubs)
  produces a line that parses and has the common fields.
- **Concurrency test**: 20 processes each append 200 records of varied sizes up to 4 KiB to the
  same file; afterwards every line parses and the count is 4,000. Runs in about a second, needs no
  heavy unit.
- **Rotation test**: with `HEAVY_LOG_MAX=4096`, concurrent writers across several rotations lose
  no records (count over all generations equals the count written, minus those in a dropped `.3`,
  which the test accounts for).
- **Crash test**: a torn last line (written by the test) is skipped by readers with the damaged
  count reported.
- **Redaction test**: a table of inputs and expected outputs, including every rule above, URL
  forms, quoted values, `=` and space-separated options, Unicode, and strings just under and over
  32 characters.
- **Permission test**: files and directory are created 0600/0700 under a permissive `umask`.
- **Report tests**: fixture logs with known content yield known report output (golden files).

Mutation expectations: a writer that uses `print` on a buffered handle (records can split) fails
the concurrency test; a missing `O_APPEND` fails it too; a redaction rule removed fails its row;
rotation without the lock loses records under the rotation test.
