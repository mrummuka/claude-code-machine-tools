# claude-code-machine-tools

Small tools for running several [Claude Code](https://claude.com/claude-code) sessions on one Mac without them
stepping on each other. Plain Perl and bash using only what macOS ships (`hooks/junk-identity-guard.sh` also needs `jq`, `tests/test_mine.sh` needs `node`), each tool with a test script.

Architecture diagram: [`docs/diagrams/architecture.html`](docs/diagrams/architecture.html) shows how a session reaches the
queue, the guard and the git-safety tools, and where `heavy` keeps its state (open the HTML file in a browser).

| Tool | What it does |
|---|---|
| [`bin/heavy`](bin/heavy) | A job queue for the machine. Runs a heavy job (test suite, build, E2E, mutation sweep) only when there is room: units of capacity shared by every session, one line in arrival order (a job that fits may pass one that does not, at most 3 times), a load / memory / swap / thermal / battery gate, `nice 10`, and a hard time limit. `heavy --status` shows who holds the machine and who waits; `heavy --urgent` puts one session's jobs ahead for a while. |
| [`bin/heavy-guard`](bin/heavy-guard) | An opt-in Claude Code hook that records a heavy command run without `heavy` (observe mode) or denies it (enforce mode): see [The guard hook](#the-guard-hook). |
| [`bin/mine`](bin/mine) | Finds, and closes, the leftover processes **this** Claude Code session started (browsers, emulators, dev servers), using the `CLAUDE_CODE_SESSION_ID` every child process inherits. Never touches another session's processes, GUI apps or system processes. |
| [`bin/awake`](bin/awake) | "Caffeine for infinity": keeps the Mac awake with an indefinite [Amphetamine](https://apps.apple.com/app/amphetamine/id937984704) session, verified, with a `caffeinate` fallback. |
| [`hooks/junk-identity-guard.sh`](hooks/junk-identity-guard.sh) | A Claude Code `PreToolUse` / `PostToolUse` hook that blocks a `git push` carrying commits by a throwaway identity such as `t@t` (usually made by a test that ran git inside a pre-push hook, where `GIT_DIR` points at the real repository). |
| [`bin/repo-sync`](bin/repo-sync) | Keeps every repo's **main checkout** current: fetches `origin` and fast-forwards the default branch, and only when that is provably safe (clean tracked files, nothing ahead, no merge or rebase running, no untracked file in the way). Otherwise it changes nothing and says why. Needed because a repo's `core.hooksPath` can point into its main checkout, so every push from every worktree runs whatever hooks that stale checkout holds. |
| [`bin/worktree-new`](bin/worktree-new) | Makes a git worktree that is ready to use: `worktree-new <repo> <name> [ref]` fetches `origin` and creates `~/gits/worktrees/<repo>/<name>` on a new branch, then links the main checkout's `.venv` and `node_modules` into it (only when the dependency manifests are identical; never `.env`). `worktree-new --link` does the linking alone, for a worktree somebody else made. |
| [`bin/worktree-prune`](bin/worktree-prune) | Removes the worktrees whose pull request is merged, a day after the merge, and only when nothing can be lost with them: no change, no git-ignored file it does not know to be rebuildable, not locked, not in use. Lists the unmerged ones that have been idle for 14 days. |
| [`bin/gate-pass`](bin/gate-pass) | Runs a repository's full gate once and remembers which tree passed, so a push to a branch can stay quick: `gate-pass run` before the merge, `gate-pass push` tells a pre-push hook what it still has to run. |
| [`hooks/merge-gate-guard`](hooks/merge-gate-guard) | A Claude Code `PreToolUse` hook that denies a `gh pr merge` of an opted-in repository whose head has no such pass. |
| [`hooks/repo-sync-session.sh`](hooks/repo-sync-session.sh) | A Claude Code `SessionStart` hook that runs `repo-sync --repo "$PWD" --quiet` (20 s limit, at most 3 lines of output, never fails the session). |
| [`agents/implementer.md`](agents/implementer.md), [`agents/reviewer.md`](agents/reviewer.md) | Two subagent definitions that use the tools above: a cost-conscious implementer and an independent reviewer. They are opinionated; edit them to taste. |

**macOS only.** `heavy` reads `sysctl`, `vm_stat`, `notifyutil`, `pmset`, `top` and `lsof`; `mine` reads other processes' environments with
`ps -E`; `awake` drives Amphetamine and `caffeinate`.

## heavy

```
heavy [-w N] <seconds> <command> [args...]
heavy --status
heavy --urgent [TIME|off]
```

`-w N` is how many cores the job keeps busy; the machine has `HEAVY_UNITS` units (default: one per performance core, so 4
on an M-series Mac with four, or half the cores where the machine does not report them; more units only buy
contention). Without `-w` a job takes half the units; a width above the unit count takes all of them. Typical widths:

- `-w 1`: one process (a plain pytest run, a script, one mutant)
- `-w 3`: `vitest --maxWorkers=3`, `pytest -n 3`, `make -j3`, a Playwright run with its browser and dev server
- `-w 4`: `node --test --test-concurrency=4`

```
heavy -w 3 600 npx vitest run --maxWorkers=3
heavy -w 1 120 python -m pytest tests/test_one_module.py
```

Exit 142 means the time limit fired (a hang to fix, never a pass); exit 75 means the machine stayed busy for
`HEAVY_MAX_WAIT` seconds (default 900, plus the time limits of the jobs that passed it in line); exit 76 means the job overran its width under `HEAVY_ENFORCE=kill`. Settings:
`HEAVY_UNITS`, `HEAVY_DEFAULT_WIDTH`, `HEAVY_MAX_LOAD`, `HEAVY_MAX_MEM`, `HEAVY_MAX_WAIT`, `HEAVY_MAX_HOPS`, `HEAVY_HOP_LIMIT`, `HEAVY_GRACE`, `HEAVY_DIR`, the
ones for the gates below, and the ones for the measuring; the header of [`bin/heavy`](bin/heavy) documents each and the design (flock-based, so a
killed job never leaves a stale unit).

A pre-push hook that runs a test suite is a heavy job too: `heavy -w 3 600 git push`.

### The gates

A job waits while the machine is busy. Each gate has a default and an environment override; `heavy --status` shows the
probe values and which gate holds.

| Gate | Holds when | Setting |
|---|---|---|
| load | 1-minute load above 46% of the cores | `HEAVY_MAX_LOAD` |
| memory | memory in use above 85% (counted as Activity Monitor does) | `HEAVY_MAX_MEM` |
| memory pressure | the kernel says "warn" or worse | |
| swap | swap-outs at 50 a second or more (calm again below a fifth of that) | `HEAVY_MAX_SWAPOUT` |
| thermal | thermal pressure at level 2 ("heavy") or more; released after 120 s below it | `HEAVY_MAX_THERMAL`, `HEAVY_THERMAL_CALM` |
| battery | on battery or in low power mode: the usable units are halved; below 20% on battery no job starts until AC returns | `HEAVY_ON_BATTERY` (`ignore`, `halve` (default), `wait`), `HEAVY_MIN_BATTERY` |

A job that asks for more than the usable units takes them all, as `-w` above the machine's units does; `heavy --status` says
so on its line in the queue. Running jobs are never stopped by a gate. `HEAVY_ON_BATTERY=wait` holds every job while on battery.
A job capped this way is held closer to what it got (see [the measured width](#the-width-is-measured-not-trusted)).

One snapshot of the machine is read per poll (`lib/Heavy/Probe.pm`) and kept in `HEAVY_DIR/probe` for `HEAVY_PROBE_TTL`
seconds (5; the power state 60), so a start while a snapshot is young runs no probe. The swap-out rate is the difference of the
swap-out counter between this snapshot and the last, so there is no sampling sleep; only a start with no snapshot from the last two
minutes reads the counter a second time, `HEAVY_SWAP_SAMPLE` seconds (default 0.5) after the first. A probe command that hangs
is cut off after `HEAVY_PROBE_TIMEOUT` seconds (2). A probe that fails (a `sysctl` key missing, `vm_stat` in a form nobody
expected, no battery line) is reported once per run on stderr, and `heavy --status` names it. Only its own gate is off for that
run; if the load, memory pressure and memory probes all fail, heavy cannot say the machine has room, so the job waits and gives
up with exit 75, saying why. The decisions log gets a `gate.busy` record when a gate starts to hold and a `gate.calm` when it
lets go (once per change of the machine, not per job), and a `probe.error` record, at most one per source an hour.

Each job writes its life to the decisions log (`docs/design/decisions-log.md` section 3): `job.queued` (the command's shape, class and
rule, never its text; the width, the limit, the names of the `HEAVY_*` variables set), `job.wait` (the first wait, each change of the
reason, and every minute of it; a job that finds a place at once writes none), `job.start`, `job.overrun` and `job.throttle` when the
sampler holds it to its width, `job.timeout` when its limit fires, and `job.end` (exit status, wall time, CPU seconds, average and p90
cores, seconds throttled, leftovers stopped, and `measured: false` when the job ended before the first sample, ran with
`HEAVY_ENFORCE=off` or the sampler could not read the process table, which also writes a `probe.error` with source `sampler`). A job
that gives up writes `job.giveup`. A call from inside a job writes `held.nested`, `held.forged` (a `HEAVY_HELD` mark that is not
believed: it queues like any job) or `held.legacy`. On a job that starts at once the classifier's work is done beside the running job,
so the start is not delayed (about 0.6 ms measured); the three records add about 10 ms to a `heavy 5 true`. A log that cannot be
written costs one stderr line and changes nothing else.

The state in `HEAVY_DIR` (default `~/.cache/heavy-slots`) holds each job's command line, which can carry a token, so it
is private: directories 0700, files 0600, and what an older version left world-readable is tightened at the first
run (`~/.cache` itself is created 0700 if it does not exist). A control character in a command (a newline in a `sh -c` script) is stored and shown escaped, as `\n`.

### The width is measured, not trusted

While a job runs, `heavy` samples the CPU of its whole process tree (every `HEAVY_SAMPLE` seconds, default 3) and compares
it with `-w`. A tree that stays above `HEAVY_OVERRUN_FACTOR` (1.5) times its width for `HEAVY_OVERRUN_WINDOW` seconds (10)
is reported once on stderr, and then `HEAVY_ENFORCE` decides:

| `HEAVY_ENFORCE` | What happens to an overrunning job |
|---|---|
| `throttle` (default) | the tree is stopped and continued in short cycles (`SIGSTOP`/`SIGCONT`, `HEAVY_THROTTLE_PERIOD` seconds each, macOS has no cgroups) so that it runs the share of time that fits its width; it is let go once it fits. If `heavy` dies with the tree stopped, a helper continues it; a job whose helper cannot be forked is not throttled, only warned about. A process that left the job's group is stopped only while its start time is still the one the sampler saw. |
| `warn` | only the stderr line |
| `kill` | the job is ended, exit 76 |
| `off` | no measuring |

A job that the battery or low power mode gave fewer units than it asked for gets half that headroom: it is over above
1 + (`HEAVY_OVERRUN_FACTOR` - 1) / 2 times what it got (1.25 by default, and not under 1.1 unless the factor itself is), so a 3-worker job on 2 units cannot
keep three cores. `HEAVY_ENFORCE` applies as for any overrun: under `kill` such a job is ended.
Every job sees the units it got in `HEAVY_WIDTH`. A runner that sizes itself by it normally stays within the limit (the whole
tree is counted, so a busy parent on top of the workers can still put it over):
`vitest run --maxWorkers=${HEAVY_WIDTH:-3}`. `heavy` does not set runners' own variables: `VITEST_MAX_WORKERS` overrides
a suite's serial mode, so a number from outside could break it.

A job within its width prints nothing. `heavy --status` shows `measured 2.9 cores of 1 declared` under each job, and, when
the machine load is above the limit, names the jobs that are over their width. Sampling costs about 1.5% of one core
while a job runs, and the sweep at the end adds about 55 ms to every call. A job that was throttled says so when it ends.

The estimate misses the CPU of processes that start and end between two samples, so a driver that starts a short runner
at a time reads far too low. Start those runners with `heavy -w K` (below): that holds them to the driver's width.

`-w` only means something if the runner agrees with it. Settings that mean "all cores" are the usual cause of an
overrun: `node --test --test-concurrency=0`, `pytest -n auto`, `make -j` without a number, a Playwright default,
`--maxWorkers` left out. Give the runner the same number you give `-w`.

A `heavy` called inside a heavy job takes no machine units, but it is charged against the width of the job it runs in: it
takes `-w` of that job's units (never more than the job holds, and it waits,
while sibling nested jobs hold the rest; a wide job is not starved by narrow ones, but equal waiters are not served in strict
arrival order),
and its own children draw on what it took. A wrapper that starts one `heavy -w 1` per child under an outer `-w 3` job runs
three of them at a time.

The nested mark is checked, not trusted. `HEAVY_HELD` and `HEAVY_LEASE` are believed only from inside the job whose
live lease they name (the caller is in that job's process group or has its `heavy` above it). A process that merely sets
them, or copies them from a job that is running or finished, gets one stderr line and queues for machine units like any
other job; it is never run bare. The one exception, for an upgrade window: a call whose ancestor `HEAVY_HELD` names is an
older `heavy` that made no leases (a `perl` running a script called `heavy`) still runs without units; a shell that merely
mentions `heavy` in its command line does not qualify.

### Classifying a command

`heavy classify` says what a shell command line would be to `heavy`, without running it. The classifier is the base of
the guard hook (below) and the log; it is also a command you can run and a table you can edit.

```
$ heavy classify -- 'git status | grep M; ./mvnw -T 2 verify'
heavy  width 2  mem 4G  limit 1800s  (b:mvn)
  light  (b:basics)  git status
  light  (b:basics)  grep M
  heavy 2  (b:mvn)  mvn -T 2 verify
```

The verdicts are `light` (no queue needed), `quick` (a short single check), `heavy`, `install` (package installs:
width 1, limit 600 s), `service` (a long-lived server or watcher), `unknown` and `wrapped` (everything in the line is
already under `heavy`). A line takes the most severe verdict of its parts; its width is the largest of a list's
parts and the sum of a pipeline's, capped at the units. `--json` prints the whole result, `--cwd DIR` classifies as
if run there.

It reads the line the way a shell would, but runs nothing and expands nothing: wrappers (`env`, `time`, `nice`,
`sudo`, `timeout` ...), runners (`npx`, `uv run`, `bundle exec` ...), `sh -c '...'`, `xargs`, `find -exec`, heredocs,
functions and `cd` are followed; `npm run NAME` is looked up in the `package.json` of the directory, a local script
and a `pre-push` or `pre-commit` hook are read (64 KiB, one level), and `python -c` is read for `subprocess` calls. What
it cannot read (an unbalanced quote, a command name that comes from a variable, a script that starts a script) is
`unknown`, never a guess. The work is bounded: files read are regular files of at most 64 KiB (a larger rules file is an error and is ignored; a larger `package.json` makes `npm run` heavy), and a line that expands into too many steps (functions or scripts calling each other, thousands of commands, a long chain of `cd`) or names a path over 1000 bytes or 100 components ends as `unknown`. A `HEAVY_*` assignment that would take a call out of the queue is not wrapped.

Rules are lines of `verdict [-w N] [-m SIZE] [-t SECONDS] [-n NAME] pattern`; the pattern is a glob (`*` and `?`,
anchored, over the normalised command) and the first match wins. The layers, in order: the repository's
`.heavy/rules` once trusted, the user's `rules` file in the config directory (`$HEAVY_CONFIG_DIR`, else `$XDG_CONFIG_HOME/heavy`, else `~/.config/heavy`), the built-in
table ([`share/heavy/rules.default`](share/heavy/rules.default)), and the repository's file while it is not trusted,
where a line can only tighten (`heavy`, `install`, `service`), never loosen. `heavy trust [FILE|DIR]` records the
SHA-256 of the repository's rules file (by its real path) in the `trusted` file of the config directory and prints the rules it now trusts; any edit makes it untrusted again.
`heavy check-rules [FILE...]` reports every bad line with its number and exits 1.

### `heavy --quick`

`heavy --quick <seconds> <command>` is the escape hatch for a short single check (a one-file test, a linter, a type check)
that should not wait in the line. It takes no units and waits for nothing, runs at nice 10 in its own process group, and its
limit is capped at `HEAVY_QUICK_MAX` (default 120 s). It is otherwise the same job as any other: the sampler measures it and
`HEAVY_ENFORCE` holds it to one core, the end sweep and `HEAVY_KEEP` apply, the caller's umask is given back. Inside a heavy
job it is charged one unit of the job's lease; a forged `HEAVY_HELD` makes it no more than the plain quick run it is.

It is audited, not free. Each run is written to the decisions log (`job.quick`). A run that took more than 30 s of wall
time or averaged more than 1.5 cores (counted from a second of wall time on) is logged as `quick.misuse` and prints
`heavy: this was not quick: next time use heavy -w N <seconds> <command>`. `Heavy::Log::quick_allowed(SESSION)` reads the
last 256 KiB of the log and says whether a session is still within `HEAVY_QUICK_PER_HOUR` (default 20) runs an hour and at most three misuses; the guard hook calls it for every `heavy --quick` it sees.

### The decisions log

`heavy` keeps a log of what it decided, in `HEAVY_STATE_DIR` (default `${XDG_STATE_HOME:-~/.local/state}/heavy`):
`decisions.jsonl` for decisions and `calls.jsonl` for the high-volume call records. One record is one JSON line, written with
one `O_APPEND` write of under 4 KiB (so concurrent writers never interleave), into a directory of mode 0700 and files of mode
0600. At `HEAVY_LOG_MAX` (default 8 MiB and 16 MiB; `N`, `NK`, `NM`) a file is rotated to `.1`, `.2`, `.3` under a lock.

**A record holds the shape of a command and no values.** `mvn test -T 2` is `mvn test -T <1>`: program, verb, flag names
and the count of the other arguments, plus the classifier's class and rule. No path, value or free text goes in; an unknown
event or field is dropped. To find a command later without storing it, the record holds `h`, the first 16 hex digits of
an HMAC-SHA-256 of the normalised command under a per-machine key (`key` in the state directory, mode 0600, never leaves
the machine). `HEAVY_LOG=redacted` (or `log_commands = redacted` in the config's `guard.conf`) also stores the command, with
URL credentials, header values, secret-named options and assignments, `-p` passwords and long token-like runs cut out and
at most 512 bytes. There is no mode that stores a command whole.

Logging fails open: a directory that cannot be made, a full disk, a FIFO or a symlink in the way, and the job runs
on; the records are dropped and one line on stderr says so. The module is loaded only by a call that logs, so `heavy 5 true`
does not compile it.

`heavy log` reads it:

```
heavy log                       the last 20 records, oldest first
heavy log -n all --since 2h     every record of the last two hours (90s, 30m, 2h, 7d, a plain number is minutes, or 2026-12-10)
heavy log --ev quick.misuse     an event; also the part after the dot (misuse) or a prefix (quick.*), comma separated
heavy log --mine                this Claude Code session; --session claude:ID for another
heavy log --cmd 'mvn test -T 2' the runs of that command, found by its hash although the log never held the text
heavy log --class heavy         by the classifier's verdict
heavy log --summary [--json]    counts per event, class and session instead of lines
heavy log --json                the records as they are stored; --calls reads calls.jsonl
```

It reads the rotated files too, skips damaged lines (a torn write) and says how many, and reads from the end of the
files, so the last records of a log at its cap come back in milliseconds.

### The guard hook

`bin/heavy-guard` is a hook for an agent's shell calls (Claude Code `PreToolUse` and `PostToolUse` on the `Bash` tool). It
reads the call as JSON on stdin, classifies the command with the classifier above, and decides by the table in
[`docs/design/guard-hook.md`](docs/design/guard-hook.md) section 3: a `heavy`, `install` or `service` command that is not
queued, or a `quick` one with no time limit, is one the guard would refuse, with the command to run instead.

Wire it with the opt-in plugin ([The guard plugin](#the-guard-plugin) below), or by hand with the two entries at the end of
[Install](#install).

**It starts in observe mode: it denies nothing but two things (below) and never says a word to the agent.** For every call the prefilter matches it logs
`guard.would_deny` (or `guard.pass`) to the decisions log: the verdict, the rule, the reason code, the shape of the command, and
the shape of the command it would have suggested. For every Bash call, matched or not, it logs a start record to `calls.jsonl`
(`call.start`: the call id, the session, whether the prefilter matched, the program name), and the async post hook logs the end
(`call.end`: the duration, the exit code when the payload has one, and for a call that took 30 s or more, the shape of the
command). Nothing of a command's values is logged, in either file. `heavy log --calls` reads them.

```
heavy guard                          the mode, and where it is set
heavy guard report [--since 30d]     what the guard saw: calls, passes, would-denies by rule (or --by session|class|head), whether
                  [--by ...] [--fp]  the agent ran the wrapped form afterwards; --fp adds the review of would-denies that finished
                  [--json]           in under 10 s (false-positive candidates, each with a rule line to consider) and of calls of
                                     30 s or more that were called light (false-negative candidates); the evidence checklist last
heavy report fn [--since 30d]        the false-negative candidates alone, with a corpus row for each
heavy guard enforce [--force]        the guard denies; refused until the checklist is met, unless --force
heavy guard observe | off            back to logging only, or to doing nothing at all
```

The report looks back 30 days by default (`--since`): the checklist asks for 7 days of data, and a 7-day window can never show a 7-day span.

The mode lives in `guard.conf` in the config directory (`mode = observe|enforce|off`; `HEAVY_GUARD_MODE` overrides it for one
process, for tests). A missing, unreadable, binary or oversized file, or any other word, means observe: a damaged file can never
turn enforcement on. `observe_hint = yes` adds the suggestion to the call as a note (no decision). Every change by `heavy guard
...` is logged as `guard.mode` with the mode before. The guard also refuses, in every mode
including observe (these are the only denials observe ever makes), a call that runs `heavy trust` or `heavy guard enforce|observe|off`
(also through `env`, `sudo`, `sh -c`, a path, or a link to heavy): an agent does not change its own guard or decide which rules count
(a speed bump, not a security boundary: file writes are not inspected, and Claude's Write and Edit tools never reach a Bash hook). They are logged as `guard.deny` with the reason `self-trust` or `self-guard`, and the
report counts them under those names.

In enforce mode the deny message is one line of why, the command to run (the agent's own text with `heavy -w N T` put in front of
each segment that needs the queue, and the worker flag its tool lacks after it), and at most three lines of options (run it in
the background when the queue's wait and the limit outlast the call's timeout; what exit 75 and 142 mean).

**It fails open.** Malformed input, a missing module, a classifier that dies, a log that cannot be written, a limit that is hit:
the call goes on, exit 0, nothing on stdout, at most one line on stderr, and a `guard.error` record when the log can be
written. A hang ends at a 3 s alarm. The fast path (a call the prefilter clears) loads only `strict`, `warnings`, `Fcntl` and a
few small modules of `lib/Heavy`: no JSON parser, no `POSIX`, no `Time::HiRes`, no child process. The prefilter is one regex of
every word that can start work the classifier knows (the built-in heads, the user's rules and the trusted repository rules), kept
in `prefilter` in the config directory and made again when a rules file or the code is newer; a call from a repository that has
its own `.heavy/rules` always goes on to the classifier, since an untrusted file may tighten. `tests/bench_guard.sh` measures
the latency against a bare `perl -e1`.

### The guard plugin

The guard is an add-on: nothing here installs it, and `heavy`, `mine` and `awake` work without it. The plugin (`plugin/`,
listed by `.claude-plugin/marketplace.json`, so this repository is the marketplace) is wiring only: a `PreToolUse` and an
async `PostToolUse` hook on the `Bash` tool, each running `plugin/hooks/run-guard`, a short `sh` script that runs the
`heavy-guard` that `install.sh` linked into `~/.local/bin`. The classifier exists once, in this checkout. The shim does nothing
and exits 0 when the guard is missing or not executable, when it crashes or exits non-zero, and when it prints anything but a
hook decision; it never writes and makes no connection. A guard that hangs is bounded by its own 3 s alarm and by the hook's
`timeout` (5 s), not by the shim: a replacement guard (`HEAVY_GUARD_BIN`) must bound itself. The plugin has no skills, agents, MCP
servers or `bin/`: it adds no context to a session (`claude plugin details heavy-guard@machine-tools` lists two hooks and about 0 tokens).

```
./install.sh                                                  # the tools, heavy-guard included (the plugin needs it)
claude plugin marketplace add ~/gits/claude-code-machine-tools
claude plugin install heavy-guard@machine-tools               # user scope; a session started afterwards has the hooks
heavy doctor                                                  # is the guard on? one report, read-only
```

- **Check**: `heavy doctor` (below). In a new session, any shell call is recorded: `heavy log --calls -n 3`.
- **Disable for a while**: `claude plugin disable heavy-guard@machine-tools`, then `/reload-plugins` or a new session
  (`claude plugin enable ...` undoes it). To stop recording but keep the hooks: `heavy guard off`.
- **What the commands write** (Claude Code does this, not `install.sh`): `marketplace add` and `install` put `extraKnownMarketplaces`
  and `enabledPlugins` entries into the `settings.json` of Claude Code's configuration directory (user scope), and write its
  plugin state files and a backup of `.claude.json`.
- **Remove**: `claude plugin uninstall heavy-guard@machine-tools`, and `claude plugin marketplace remove machine-tools`. They take
  the entries out of `settings.json` and the plugin and marketplace files (an empty `enabledPlugins` and `extraKnownMarketplaces`
  stay), but **the cache directory `plugins/cache/machine-tools` stays** (seen in 2.1.345). As an optional last step, delete it:
  `rm -r ~/.claude/plugins/cache/machine-tools` (the configuration directory is `CLAUDE_CONFIG_DIR` when that is set). The logs
  and `guard.conf` are heavy's own and stay.
- **Update**: what Claude Code does with a plugin from a local checkout is not settled here. In the version tried (2.1.345)
  `claude plugin install` makes a copy under its cache, `claude plugin list --json` lists that copy (`installPath`) and the
  folder in the checkout (`readFromFolder`, `folderVersion`), and `claude plugin update heavy-guard@machine-tools` answers
  "heavy-guard is read from its folder ...: nothing to update. Edits there take effect at the next session start or
  /reload-plugins". A change to the plugin's own files (`plugin/`) reaches a session after a new session or `/reload-plugins`
  if it loads the folder, and only after a version bump if it loads the copy; which one a live session loads cannot be told
  without a signed-in session (see the table below for the check). The guard and the classifier behind the shim are live from
  this checkout through the link either way. `heavy doctor` warns when the installed copy's version differs from the
  folder's, and says that it may or may not matter. Auto-update is off for a marketplace you added yourself.
- **A repository can switch it off.** Its committed `.claude/settings.json` may set `disableAllHooks` or `enabledPlugins` to
  false for the plugin, and only managed settings (an administrator's) prevent that. The threat model is a forgetful agent, not
  a hostile one, so this is accepted and detected: `heavy doctor` lists the sessions that ran shell calls and left no guard
  record, and the settings file that explains it, when one does.

**What observe means.** The default mode records and says nothing: no denial (but the two self-protection refusals above), no
note to the agent, no change to what runs. It is how you find out, over a week or more, what the guard would have refused.
`heavy guard report` shows it: the calls the guard saw, the would-denies by rule, the ones that look wrong (`--fp`, commands it
would have refused that finished in under 10 s: each with a rule line to consider), the long calls it called light
(false negatives), and the checklist of evidence for switching. **Read the checklist, not the totals**: it asks for 7 days of
data on 3 different days, 200 matching calls and 30 would-denies, at most 5% false positives, no guard error in 3 days with
the guard's latency in budget, and that the suggested commands were taken. **Switching to enforce is deliberate**: `heavy guard enforce` (refused, with the
unmet items, until the checklist is met; `--force` overrides, the person decides) and `heavy guard observe` takes it back at
the next call. Enforce denies a `heavy`, `install` or `service` call that is not queued, with the command to run in the message.
Even then the guard is a speed bump, not a security boundary: a person's own shell is not covered, file writes are not
inspected, Claude's Write and Edit tools never reach a Bash hook, and anything that can edit `guard.conf` or the
plugin's settings can switch it off.

**What was checked, and what was not.** Checked with a throwaway `CLAUDE_CONFIG_DIR` and `HOME`, never the real ones:
`claude plugin validate` passes for the plugin and the marketplace, also with `--strict`; the marketplace adds from a local
path, the plugin installs (user scope) with its two hooks, `claude plugin list --json` shows it with `enabled`, and `disable`
sets `enabledPlugins` to false in `settings.json`; the install keeps the shim's execute bit; `claude plugin update` says the
plugin is read from its folder (see Update above). Not checked, because it needs a
live, signed-in session that this repository's tests do not have; each has a check you can run (in a scratch directory, not in
a repository you care about):

| Not verified | The check |
|---|---|
| The hooks fire at all, with the exec form (`command` plus `args`) | start a new session, run `ls`; `heavy log --calls -n 2` shows a `call.start`. Without one, `heavy doctor` reports the gap after the first session |
| A subagent's Bash calls reach the hook | ask for a subagent that runs `echo hi`; the calls log gets a start record with an `agent_type` |
| `claude -p` runs fire them | `claude -p "run echo hi with the Bash tool"`, then the same `heavy log --calls` |
| A project's `disableAllHooks: true` also stops the plugin's hooks | in a scratch project with `.claude/settings.json` `{"disableAllHooks": true}`, run a shell call; no record appears, and `heavy doctor` names the settings file |
| `--bare` runs load no plugins | `claude --bare -p "run echo hi"`: no record means unguarded, as assumed |
| The hook's `session_id` is the `CLAUDE_CODE_SESSION_ID` of the shell calls | `heavy log --calls` shows `claude:<id>`; the session's `echo $CLAUDE_CODE_SESSION_ID` is the same id |

`heavy doctor` itself reads Claude Code's own files (`plugins/installed_plugins.json`, `settings.json`, the session transcripts
under `projects/`), which are internal to it: a shape it does not know shows as `unknown` with the reason, never as a guess.

### `heavy doctor`

```
heavy doctor [--json] [--since 24h]
```

One read-only report (it makes no connection and changes nothing, not even a permission; the only processes it starts are the probe commands, each under a time limit) with an overall
line, "the guard is ON (observe mode)" or "OFF: why" (the plugin not installed or disabled, `heavy-guard` not linked or
dangling, mode off in `guard.conf` or in the environment), and one line per check: `ok`, `info` (not a fault, for example the
opt-in plugin not being installed), `unknown` (it could not tell, and why), `warn` or `fail`. Exit 0 when nothing needs attention
(no `warn`, no `fail`), 1 when something does, 2 for a bad argument.

- **install**: seven of the links `install.sh` makes, those of `heavy`, `heavy-guard`, `mine`, `awake`, the identity hook and the two
  agents (`install.sh --check` covers them all). They are compared by the file they lead to, so a symlinked checkout path or HOME is the
  same link; it says where each points when it is not into this checkout; a dangling link is `broken`.
- **plugin**: installed and enabled, from Claude Code's files, with the installed version against the folder's (or this
  checkout's): a difference is a `warn` that says it may or may not matter. A stale version does not turn the verdict to OFF.
- **guard**: the mode and `guard.conf` (a mode it does not know, which the guard treats as observe), `off` and when it was
  switched, and `HEAVY_GUARD_MODE`, `HEAVY_LIB` or `HEAVY_GUARD_BIN` set in the environment of the doctor (a process that inherits them runs the
  guard differently).
- **log**: size, files, last write and permissions of both logs, whether the state directory is writable, and the guard errors of
  the last 3 days (stage and count: the text is `heavy log --ev guard.error`).
- **heartbeat**: the sessions of the last 24 hours (`--since`) that ran shell calls, from the agent's own transcripts
  (best effort) and from `heavy`'s job records, and left no guard record: the plugin is installed and its hook is not firing
  there. Each is listed with its working directory and the settings file that disables the plugin or all hooks, when one does.
  Sessions that began before the plugin was installed are not counted (a session loads its hooks at its start), and that also
  hides an old session that was resumed after the install: it is not checked until it has guard records or is new. A transcript
  is read by pattern, for `{"type":"tool_use", ... "name":"Bash"` in the order Claude Code writes it (spaces around the colons are
  fine); another order, an object between the two, or an id longer than 200 characters is not seen: the check then undercounts
  (it can miss a gap, never invent one).
- **probes**: which probes read (load, memory pressure, memory, swap, thermal, power, low power mode), their figures, the gates
  that hold new jobs now (not a fault), and the thermal level checked against macOS's own (`NSProcessInfo`, one short
  `osascript` call): serious in macOS and nominal in `notifyutil` means the name `notifyutil` reads has changed and the
  thermal gate is blind (`warn`). A failing probe is a `warn` that names what is off. Each command runs under a time limit; nothing is
  written, not even the probe snapshot.

The report holds codes, counts, times and working directories, never the text of a command. Doctor reads every file without
blocking (a FIFO where a settings file should be is "not a regular file"), and has an alarm of its own (20 s,
`HEAVY_DOCTOR_TIMEOUT`): it then prints what it has, says what it was reading and exits 1.

### Leftovers

When a job ends (on its own, by its limit, or on a signal), `heavy` stops what it left behind (TERM, then KILL after
`HEAVY_GRACE`) and says `heavy: N leftover processes stopped`. That includes background work the command did not wait for
and processes that left the job's process group (a runner whose workers start their own group). The process group,
the sampler's memory of the tree, and a `HEAVY_JOB` marker in the job's environment find them. **macOS shows no
environment for Apple's own binaries** (`sleep`, `perl`, `zsh`), so one of those that left the group between two samples
is missed; `mine` has the same blind spot. `HEAVY_SWEEP=off` leaves leftovers alone, for a job that starts a daemon on purpose.
A process outside the job's process group whose command line matches `HEAVY_KEEP` (a pattern matched against the command
line only, never the environment; anchor it with `^`), and what runs below it, is left alone: the sweep does not stop it,
the throttle does not freeze it, and its CPU is not counted against the job's width. Daemons are shared (Gradle reuses one
across builds, an ssh multiplexing master carries other sessions' connections), so a job that ends or overruns must not
stop one another job is using. The default list for every such process: Gradle daemons, an ssh `[mux]` master, and the
container VM hosts `krunkit`, `vfkit`, `limactl` and `qemu-system-*`. A process that only the job's `HEAVY_JOB` marker ties
to it is also kept when it runs from `/Applications`, `/System`, `/Library` or the system `bin` directories (an app a job
opened with `open` inherits the marker); a worker that left the process group from one of those paths (a system python,
chrome or chromedriver under a test run) is the job's own, so it is swept and its CPU counted, provided its parent was alive at one sample (`HEAVY_SAMPLE`, 3 s); a
worker that detaches within the first sample is known only by the marker and is kept. Setting `HEAVY_KEEP`
replaces both lists. A daemon that matches nothing is stopped like any leftover and starts again at the next call. To start
a VM through `heavy` (`podman machine start`, `colima start`) whose host is none of the above, use `HEAVY_SWEEP=off`.

## repo-sync

```
repo-sync [--all | --repo PATH] [--dry-run] [--quiet]
```

`--repo PATH` takes any path inside a repo or one of its linked worktrees (default `.`); the target is always the repo's **main
checkout**, found through `git rev-parse --git-common-dir`. `--all` walks the immediate children of `${REPO_SYNC_ROOT:-$HOME/gits}`
that are main checkouts (the `worktrees` directory, bare repos, linked worktrees and symlinks are skipped; a symlink to a repo is
listed as `skipped: symlink` but not counted in the summary).

Per repo it runs `git fetch origin` (30 s limit) and then `git merge --ff-only --no-overwrite-ignore` of the default branch
(`origin/HEAD`, else `main`, else `master`), only if all of these hold:

- that branch is the checked-out one;
- no merge, rebase, cherry-pick, revert or bisect is in progress;
- there are no staged or modified tracked files;
- the local branch has no commit origin lacks;
- no untracked or **ignored** file or symlink (dangling ones included) sits where the update writes a file, or where it needs a
  directory (every leading path component is looked at, names are taken literally, `a*` is a name and not a pattern; a tracked
  file that upstream turns into a directory, or a tracked directory into a file, is fine). This holds in a **sparse** checkout too:
  there every untracked or ignored path where the update writes is a blocker, even outside the cone (conservative on purpose:
  git itself overwrites an untracked file inside the cone and ignores `--no-overwrite-ignore`). The check asks git a fixed
  number of questions however many paths the update adds (one read of the index), so a large update costs no more git calls;
- the default branch is not also checked out in a linked worktree (moving the ref under it would show the update reversed
  there as staged changes);
- at least `REPO_SYNC_MERGE_MARGIN` seconds (10) of the overall time budget are left.

Another program working inside the checkout does **not** hold an update back: the clean-tree, ahead and blocker checks protect the
data, and a plain `git pull` has the same tiny window.

It never runs `reset`, `checkout -f`, `clean`, `stash` or anything with `--force`, never touches another branch, a linked worktree,
a stash or a remote, and never deletes or moves a file. No text of git's own errors is printed (a remote URL can hold a credential),
and control characters in file or path names (including the 8-bit C1 range, U+0080 to U+009F, and the bidirectional controls
U+200E, U+200F, U+061C, U+202A to U+202E and U+2066 to U+2069, which reorder the rest of a terminal line) are replaced by `?`, so a
repo is always one line and reads in order. ssh is run with `BatchMode=yes` unless the caller has set `GIT_SSH_COMMAND` or `GIT_SSH`, or the repo has
`core.sshCommand`, which is then used untouched.

One line per repo, then a summary:

| Result | Meaning |
|---|---|
| `updated <n> commits` / `would update <n> commits` | fast-forwarded (`--dry-run` fetches nothing and changes nothing, not even the index, so it reads the refs as of the last fetch) |
| `current` | nothing to do |
| `skipped: dirty` | a tracked file is modified or staged |
| `skipped: off-default-branch` | another branch (or a detached HEAD) is checked out in the main checkout |
| `skipped: ahead` / `skipped: diverged` | the local default branch has commits origin lacks |
| `skipped: op-in-progress` | merge, rebase, cherry-pick, revert or bisect |
| `skipped: blocked-by-untracked <paths>` | git would overwrite or remove these files or symlinks (`(ignored)` marks an ignored one); they are left alone |
| `skipped: out-of-time` | too little of the time budget was left to start the merge |
| `skipped: default-branch-in-other-worktree` | a linked worktree has the default branch checked out too; nothing is moved (silent in the hook) |
| `skipped: merge-failed` | `git merge` failed and nothing on disk or in HEAD changed: git refused before it changed anything (for instance an assume-unchanged file that upstream changed) |
| `skipped: merge-failed (work tree may be half-updated: see git status)` | `git merge` failed after it had started to write (a failing smudge filter or hook, a missing `git-lfs`): HEAD or `git status` differs from before the merge, new files included; look at `git status` |
| `skipped: fetch-failed (timeout\|exit N)`, `no-origin`, `no-default-branch`, `symlink`, `not-a-repo`, `bare` | what the name says |

A line `note: hooksPath points at <path>` under a repo means its `core.hooksPath` is an absolute path outside its own `.githooks` /
`.husky`: the hooks of every worktree come from there. The exit status is 0 whatever the results (a skip is information); 2 for a
usage error. `--quiet` prints only repos that changed or were skipped for a reason other than `current`, and the summary only when
`--all` printed something.

**Limits, and the one thing never signalled.** The whole run is cut at `REPO_SYNC_TIMEOUT` seconds (120 for `--all`, 60 otherwise), each
fetch at `REPO_SYNC_FETCH_TIMEOUT` (30). Each is a positive integer; anything else (empty, `abc`, `0`, a negative or fractional number)
means the default, never "no limit"; `REPO_SYNC_MERGE_MARGIN` is a non-negative integer. `REPO_SYNC_DEBUG=1` prints the limits in force.
Every limited command runs in its own process group, and the group ids (with their start times) go into one registry file in
`$TMPDIR` that the outermost limit owns; the file is removed on exit and on INT, TERM and HUP, and a stale one older than a day is
swept. When the run is torn down, every registered group that is still ours (its leader is gone, or it started when it was
registered) is killed, so nothing a fetch started outlives the command, whichever limit fires first or whichever process of the
run dies alone (a helper that ignores TERM included). The bookkeeping variables `REPO_SYNC_INNER`, `REPO_SYNC_PGFILE` and
`REPO_SYNC_DEADLINE` are read once and then removed before the first git call, and every git call (the read-only ones, the fetch,
the blocker check, the merge) goes through one wrapper, so no git command, fetch helper, `core.fsmonitor` program, filter or hook
sees them.

A running `git merge` is the exception, **never signalled**, and it has no guard process: killed half-way it would leave a
half-updated work tree that reads as "dirty" for good. So the merge is a plain foreground child in a group of its own, outside the
registry, and starts only if the margin above is left; a signal to repo-sync's group (Ctrl-C, the hook's limit) does not reach it, and it
finishes by itself. A merge that hangs for good (a smudge filter or hook waiting for the network) is that filter's problem: it holds
`index.lock` until it ends.

### The SessionStart hook

`hooks/repo-sync-session.sh` runs `repo-sync --repo "$PWD" --quiet` with a 20 s limit (`REPO_SYNC_HOOK_LIMIT`, a positive integer) and
prints at most 3 lines. The fetch gets the limit minus the merge margin minus one second (9 s by default, at least 3 s; a
caller's `REPO_SYNC_FETCH_TIMEOUT` does not apply), so a fetch that finishes always leaves the merge its time, and a fetch that
hangs is cut by its own share (`fetch-failed (timeout)`), never by the hook's limit. `out-of-time` is still possible (a very slow
start, a margin larger than the limit): the hook is silent about it, the command line prints it. It prints **only** what changed or needs a decision: `updated`, `diverged`, `blocked-by-untracked`,
`merge-failed`. It is silent for `off-default-branch`, `dirty`, `fetch-failed`, `no-origin`, `no-default-branch`, `ahead`,
`op-in-progress`, `out-of-time`, `symlink`, `default-branch-in-other-worktree` and `current`, because a line that appears at every session start is soon ignored, and the
session's context gets it too. The command line prints everything. The hook never fails the session: it always exits 0. To run it at
the start of every session, add this to `~/.claude/settings.json` (the install links the hook, it does not edit the file):

```json
"hooks": {
  "SessionStart": [{"matcher": "startup|resume", "hooks": [{"type": "command", "command": "bash ~/.claude/hooks/repo-sync-session.sh", "timeout": 25}]}]
}
```

The session's repo is synced once per session start, which costs one `git fetch` (about a second). To sync every repo, run
`repo-sync --all` by hand or from a scheduler.

## worktree-new

```
worktree-new <repo> <name> [ref]
worktree-new --link [dir]
```

A fresh `git worktree` has no `.venv` or `node_modules`, so its hooks and test runs fail until someone links or builds them. The
same holds for worktrees a harness makes for a subagent (the `implementer` and `reviewer` agents run `worktree-new --link` first).

**Create** (`worktree-new <repo> <name> [ref]`): `<repo>` is a checkout at `${WORKTREE_GITS:-$HOME/gits}/<repo>` or a path to one
(or to a worktree of one: the main checkout counts). It runs `git fetch origin` (limit `WORKTREE_NEW_FETCH_TIMEOUT` seconds, a
positive integer, default 60; the whole process group is killed at the limit or on a TERM, INT or HUP), then
`git worktree add --no-track -b <name> ${WORKTREE_GITS:-$HOME/gits}/worktrees/<repo>/<name> <ref>`, `<ref>` defaulting to origin's
default branch (`origin/HEAD`, else `origin/main`, else `origin/master`). The branch is new and tracks nothing. It refuses, and changes
nothing, when branch `<name>` exists, when anything exists at the path (an empty directory or a dangling link too), when the ref is
unknown, when there is no `origin` or the fetch fails (a stale base is a failure, not a fallback), when git still has a worktree on record
at that path whose directory was deleted by hand (it says to run `git worktree prune`; otherwise `git worktree add -b` would leave the branch
behind), and for a `<name>` that is not letters, digits, `.`, `_`, `-` or that `git check-ref-format --branch` refuses (exit 2). A dangling
`origin/HEAD` is treated as none. `CDPATH` and the caller's `GIT_*` variables that redirect git (`GIT_DIR`, `GIT_CONFIG_COUNT`, ...) are unset. It never resets, forces, reuses or deletes. The main checkout's files are not touched, dirty or on
another branch or not. Then it does the link step below.

**Link** (`worktree-new --link [dir]`, `dir` defaulting to the current directory): the main checkout is found from
`git rev-parse --git-common-dir`. For `.venv` (manifests `requirements*.txt`, `uv.lock`, `pyproject.toml`, `poetry.lock`, `Pipfile.lock`,
`.python-version`) and `node_modules` (`package.json`, `package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `bun.lock`, `bun.lockb`,
`npm-shrinkwrap.json`, `.nvmrc`), one line says what happened:

| Line | Meaning |
|---|---|
| `linked: <dir> -> <path>` | symlinked to the main checkout's directory |
| `kept: <dir> exists here` | something is already at that path (a directory, a file, a dangling link): left alone |
| `not linked: <dir>: none in the main checkout` | nothing to link |
| `not linked: <dir>: <file> differs from the main checkout; build its own: <command>` | the manifests are not byte-identical (the files on disk, uncommitted edits included; a manifest on one side only counts as differing), so a shared directory would be the wrong dependencies |
| `not linked: <dir>: an editable install (<file>: <path>) points into the main checkout, ...` | the main `.venv`'s site-packages holds an editable install of the main checkout (a `*.pth` line, an `__editable__*` finder, a `direct_url.json` with `"editable": true`), so tests in the worktree would import the main checkout's code |
| `not linked: node_modules: a workspace link (<link> -> <path>) points into the main checkout, ...` | a symlink in main's `node_modules` (three levels deep at most) leads into the main checkout outside `node_modules`, so the worktree would run the main checkout's packages |
| `not linked: <dir>: cannot link into <worktree>` | the link could not be made: exit 1 |
| `note: <dir> is not ignored by git here ...` | a `.gitignore` pattern such as `node_modules/` matches directories only (or the repo has no `.gitignore`), so git lists the link; keep it out of commits |

Exit 0 when nothing is wrong (also when nothing needed linking, and in the main checkout itself, where it links nothing and says so), 1
when a link could not be made or `dir` is no git work tree, 2 for a usage error. Nothing is overwritten, nothing is written into the main
checkout, and no `.env` or other secret file is ever linked. The links are untracked files: `git worktree remove` needs `--force` while they
are there, and `git add -A` stages them where `.gitignore` only has `.venv/` or `node_modules/` patterns (the `note:` line says so).

Limits: a linked directory is the main checkout's, so it must not point back into it; the checks above refuse the usual cases (editable
installs, workspace links). They do not see an editable install made another way (`PYTHONPATH`, a path file outside the main `.venv`),
symlinks deeper than three levels in `node_modules`, or a monorepo's sub-packages (only the repo's top directory is looked at): build the
worktree's own copy there. Test: `tests/test_worktree_new.sh`.

## worktree-prune

```
worktree-prune [--repo PATH | --all] [--dry-run] [--quiet] [--budget SECONDS]
```

`gh pr merge --delete-branch` leaves the local worktree behind when the merge happens elsewhere (another directory, a cloud
session), and git refuses a plain `git worktree remove` for a worktree that holds a submodule. Finished worktrees then pile up,
each with its own `node_modules` or build output. `worktree-prune` removes one only when **all** of these hold:

- it is on a branch (a detached worktree is taken for a tool's checkout) and not locked;
- GitHub has a merged pull request with exactly this branch and this commit as its head, merged at least 24 hours ago (the
  newest 300 merged pull requests are read, with `gh`);
- its HEAD has not moved for 24 hours and no process has its current directory in it;
- there is no change and no untracked file (a `.venv` or `node_modules` symlink, as `worktree-new` makes, does not count);
- every git-ignored path is known to be rebuildable (`node_modules`, `.venv`, `target`, `dist`, `build`, `.next`, caches, test
  reports; the whole directory, not a file inside a tracked one), is a symlink, or is a file identical to the main checkout's. Anything else, such as a database or a different
  `.env`, keeps the worktree and is named;
- the same holds for its submodules' files, and their repositories have no stash and no commit that is on no remote;
- nothing is hidden or fragile in it: no `skip-worktree` or `assume-unchanged` file, no commit made on a detached HEAD that is on
  no branch, no read-only directory (git would stop there half way).

When a question cannot be answered (`gh` offline, `lsof` failing), the worktree stays. The branch is never deleted.
What it cannot see: a session that works in the worktree from another directory and has made no commit for a day.

- **Keep a worktree:** `git worktree lock --reason "why" <path>`.
- **Say what a repository can rebuild:** `git config --add worktreePrune.rebuildable derived/` (a path from the top, in the main
  checkout; one entry per path).
- **See why something stays:** `worktree-prune --dry-run`, one line per worktree: `would remove`, `kept` or `look` (needs a person).

To run it at the start of every session, for that session's repo, add this beside the `repo-sync` hook in
`~/.claude/settings.json`. It prints one line, and only when it removed something, something needs a look, or it could not do its work (GitHub or `lsof`
gave no answer, the time ran out). `--budget` ends the checks after 20 seconds; a removal that has started is finished, never cut off half way:

```json
{"type": "command", "command": "~/.local/bin/worktree-prune --repo \"$PWD\" --quiet --budget 20 2>/dev/null || true", "timeout": 60}
```

Test: `tests/test_worktree_prune.sh`.

## The full gate once, before the merge

A repository opts in with a tracked file `.gate-at-merge`: the first line that is not a comment is the command of its full
gate, with its own time limit and nothing that weakens it (`env -u SKIP_SLOW heavy -w 3 1500 bash scripts/pre-push.sh`, where
`SKIP_SLOW` is that hook's escape variable). One simple command, not ending in a pipeline: the pass is its exit status.
`deploys: <branch>` lines name further branches whose push still needs the gate. The design is
[`docs/design/gate-at-merge.md`](docs/design/gate-at-merge.md).

```
gate-pass run                  run the gate on a work tree equal to HEAD; exit 0 records HEAD's tree for 7 days
gate-pass check [<commit>]     exit 0 when the commit's tree has a pass, 1 when not, 2 on an error
gate-pass push [<remote>]      in a pre-push hook, with git's lines on stdin: prints `skip: why`, `quick: why` or `full: why`
```

A hook treats everything but `skip:` and `quick:` with exit 0 as `full` (no output, another exit code, no `gate-pass`). The
history checks run for a `skip` too, except deletes only:

```sh
in=$(cat)
[ -n "$1" ] && [ -z "$in" ] && exit 0    # nothing to push
v=$(printf '%s\n' "$in" | gate-pass push "$1") || v=full
[ "$v" = "skip: deletes only" ] && exit 0
run_history_checks || exit 1    # author identity and the like: a tree id does not cover them
case $v in
  skip:*) ;;
  quick:*) run_quick_checks || exit 1; echo "before the merge: gate-pass run" >&2 ;;
  *) run_full_gate ;;
esac
```

`quick` is answered only where `hooks/merge-gate-guard` is wired in `~/.claude/settings.json` and executable. The guard looks
at every Bash call of a session, does nothing unless the text holds `merge`, and uses no network. A merge's repository is its
`-R/--repo` or pull request URL, else that of the call's directory, moved only by literal `cd DIR` commands at the very start.
Anything else that could move it (another `cd`, `source`, `env -C`, `GH_REPO`, text that cannot be parsed) makes it unknown,
and it is denied, asking for `-R owner/name`, where any clone under `GATE_CLONES` (default `~/gits`) is opted in. It does not
see a merge made in a browser or on another machine, inside a script or through `curl`, a `gh` alias or a wrapper such as `ssh`
(all limits: the design). `GATE_SETTINGS` and `GATE_GUARD` point `gate-pass push` at another settings
file and hook (tests).

## Install

```
git clone <this repo> ~/gits/claude-code-machine-tools
~/gits/claude-code-machine-tools/install.sh           # symlinks into ~/.local/bin, ~/.claude/hooks, ~/.claude/agents
~/gits/claude-code-machine-tools/install.sh --check   # ok / missing / differs per item; exit 1 if anything is off
```

Make sure `~/.local/bin` is on your `PATH`. An existing, different regular file at a target is copied to
`<name>.bak-<date>` first. The links point into the checkout, so develop in a `git worktree` rather than switching
branches in it.

The install links `heavy-guard` too and prints the three plugin commands (above); it does not install the plugin and does not
touch any Claude settings file. Without plugin support, wire the guard by hand in `~/.claude/settings.json` (replace the path):

```json
"hooks": {
  "PreToolUse":  [{"matcher": "Bash", "hooks": [{"type": "command", "command": "/path/to/claude-code-machine-tools/bin/heavy-guard --agent claude", "timeout": 5}]}],
  "PostToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "/path/to/claude-code-machine-tools/bin/heavy-guard --agent claude --post", "timeout": 5, "async": true}]}]
}
```

To wire the identity hook, add this to `~/.claude/settings.json` (it needs `jq`):

```json
"hooks": {
  "PreToolUse":  [{"matcher": "Bash", "hooks": [{"type": "command", "command": "bash ~/.claude/hooks/junk-identity-guard.sh", "timeout": 20}]}],
  "PostToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "bash ~/.claude/hooks/junk-identity-guard.sh", "timeout": 20}]}]
}
```

To wire the merge guard (only needed where a repository has `.gate-at-merge`):

```json
"hooks": {
  "PreToolUse":  [{"matcher": "Bash", "hooks": [{"type": "command", "command": "~/.claude/hooks/merge-gate-guard", "timeout": 30}]}]
}
```

## Tests

```
for t in tests/test_*.sh hooks/test_junk_identity_guard.sh; do bash "$t"; done
```

`tests/test_classifier.sh` (about 1 s) runs the classifier's unit tests, its corpus (`tests/classifier/corpus.tsv`, one
command and its expected verdict per row, with fixtures beside it) and the `classify`, `check-rules` and `trust`
subcommands. `tests/test_heavy.sh` takes about two minutes and uses its own `HEAVY_DIR`, so it neither waits on nor
blocks the real queue; run it directly, never under `heavy` (a nested `heavy` would only run the command, not test
it). `tests/test_log.sh` (about a minute) runs the unit tests in `tests/log/` (the writer, the shape of a command and the
redaction, the queries), the concurrency and rotation tests (20 writers of 200 records, rotation under writers),
fail-open cases, a corpus of fake secrets that must not reach a record, and `--quick`. `tests/test_guard.sh` (about 15 s) drives `bin/heavy-guard` with hook payloads: every row of the decision table in observe and
enforce mode, the settings file, malformed input and every fail-open path, the hot path counted (modules loaded, children
started), the calls log, 12 guards writing at once, a corpus of fake secrets that must not reach either log or any report, and
`heavy guard`; `tests/guard/unit_report.pl` checks the reports against golden files (`GOLDEN=update` rewrites them).
`tests/test_plugin.sh` (about 8 s) tests the shim (a guard that is missing, not executable, crashes, exits 2, prints garbage
or half a decision: the shim stays silent and exits 0; the real guard told to hang ends at its own alarm; 1 MB of stdin reaches the
guard intact under sh, bash, zsh, dash and ksh) and `claude plugin validate` of the plugin and the marketplace (skipped
with a notice when there is no `claude`). `tests/test_doctor.sh` (about 6 s) runs `heavy doctor` on fixture homes (healthy,
guard not linked, plugin missing, disabled or stale, a heartbeat gap and its cause, mode off, an unwritable log, an
environment override) against golden output in `tests/doctor/golden/` (`GOLDEN=update` rewrites them), and checks that it changes
nothing and leaks no command text; `tests/doctor/unit_transcript.pl` holds the transcript scan to what a full JSON decode gives
and to a budget of executed statements. `tests/test_probe.sh` (about half a minute) runs the unit tests of the probe parsers and the gate decisions (`tests/probe/`, against
real recorded output of `pmset`, `notifyutil`, `vm_stat` and `sysctl` in `tests/probe/fixtures/` and synthetic variants of it),
counts the commands a start runs, walks the hysteresis and battery sequences, checks the failure of each probe (one warning, the
other gates still work) and the `--status` and doctor lines, and reads the live machine once. `tests/test_job.sh` (about half a minute) runs the job events: their order, the exact fields of each record, that nothing but the design's records is written on the fast path and no command text anywhere, the nested-call records, the failing sampler and the missing throttle helper, a log that cannot be written, and twelve heavies appending at once. `tests/test_mine.sh` needs `node`. `tests/test_repo_sync.sh` (about a minute, one core: `heavy -w 1 600 bash tests/test_repo_sync.sh`) builds real repositories in a temp directory (with no `GIT_*` variable of the caller's) and covers every skip reason, the worktree resolution, `--all`, `--dry-run`, `--quiet`, a fetch that blocks (also one that ignores TERM, ten runs each), a merge that must never be signalled, ignored files and symlinks in the way, `core.sshCommand`, signals to the process group, and the `SessionStart` hook; run it under `heavy` like any suite (only `heavy`'s own tests are run directly). `tests/test_worktree_new.sh` (about 15 seconds, light) builds real repositories and worktrees in a temp directory and covers both modes: identical and differing manifests of each kind, existing targets, a missing or dangling main directory, an unwritable worktree, the refusals (each leaves the repo as it was), the default ref, a fetch that hangs and a TERM, INT or HUP during it (nothing left running), and a caller's `GIT_*` variables. `tests/test_gate_pass.sh` and `tests/test_merge_gate_guard.sh` (seconds each) build throwaway
clones with their own `HOME`: every refusal of `gate-pass run`, every row of the push table, and the guard's decisions over
hook payloads.

## Known limits

- `mine` cannot attribute processes whose environment macOS hides: Apple platform binaries (`/bin/bash`,
  `/usr/bin/perl`, `/bin/sleep`, ...). Browsers, adb, node and venv pythons, which are what actually get left
  behind, work.
- `mine` never kills a command that starts under `/Applications`, `/System`, `/Library`, `/usr/bin`, `/usr/sbin` or `/usr/libexec` (`/usr/local` is not protected): a GUI app launched
  by `open` or `osascript` from a session inherits the session's id, so the id alone does not prove a leftover. Such
  processes are listed under "kept". `MINE_KEEP` overrides the pattern (an extended regex matched against the command).
- The push guard recognises a `git push` written as a command of its own, not one hidden in `bash -c "..."` or after a global option other than `-c` and `-C` (`git --no-pager push`). Without `jq` it says so and exits 1.
- The guard plugin has the limits listed under [The guard plugin](#the-guard-plugin): a repository's own settings can switch
  it off (detected by `heavy doctor`, not prevented), and six points about Claude Code's behaviour are not verified, each with
  a check you can run.
- A live browser shows helper processes with parent 1 while it runs: run `mine --kill` only after the job has finished.

## License

[MIT](LICENSE)
