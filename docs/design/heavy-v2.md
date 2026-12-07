# heavy v2: design

Status: proposal, not implemented. Date: 2026-12-07.

This is the design for the next version of `heavy` and the tools around it. It covers nine feature
areas. Five of them have their own file because the detail would make this one unreadable:

| File | Covers |
|---|---|
| [classifier.md](classifier.md) | which commands are heavy, the rules file and its trust model, the test corpus, false-negative measurement (feature 4) |
| [guard-hook.md](guard-hook.md) | enforcement through agent hooks: Claude Code and GitHub Copilot CLI adapters, deny/rewrite/ask, latency, the subagent-launch gate (features 1, 2, 3, 5) |
| [machine-probes.md](machine-probes.md) | probe layer and cache, swap-out rate, thermal state, battery, "real free RAM", QoS, per-job memory reservations (features 6, 7) |
| [decisions-log.md](decisions-log.md) | the append-only decisions log, redaction, rotation, query commands (feature 8) |
| [containers.md](containers.md) | Docker, Podman and similar runtimes (feature 9) |

This file holds what spans all of them: what exists, verified facts, architecture, layout,
failure modes, threat model, performance budgets, compatibility, phases, the proposed issue list
and the open decisions.

## 1. Summary

`heavy` today is a polite queue: it works for agents that remember to use it. Agents forget,
improvise, or do not know. v2 adds a **guard**: a small, fast hook executable that every agent
tool call passes through, which recognises heavy commands that are not wrapped and denies them
with the exact wrapped command to run instead. Around that:

- a **classifier** shared by the guard and `heavy` (one place that knows that `mvn test` is
  heavy, `mvn --version` is not, and `npm run check` is whatever `package.json` says);
- a **decisions log** (JSON Lines) that records every decision, so false positives, false
  negatives, bypasses and gate trips can be counted rather than guessed;
- a **probe layer** that replaces today's per-poll process spawns and the 2-second swap sample
  with one batched, cached snapshot, and adds swap-out rate, thermal pressure and battery state;
- **memory reservations** (`-m 4G`) next to the existing core units;
- an **agent-agnostic core with thin adapters**, Claude Code first, GitHub Copilot CLI second;
- a **subagent-launch gate** that denies (after a short hold) new subagents while the machine is busy;
- **container rules** that count container work as heavy and make leftovers findable.

The first shippable phase is the classifier plus the deny hook plus the log, because that alone
closes the largest gap (unwrapped heavy commands) and starts producing the data every later
phase is tuned with.

## 2. What exists, and what is weak

`bin/heavy` (Perl, about 480 lines, macOS only): units are `flock(2)` locks on `slot<i>` files;
one FIFO line of ticket files named `<rank>-<monotonic µs>-<pid>`; urgent rank per
`CLAUDE_CODE_SESSION_ID`; gates on 1-minute load, Activity-Monitor-style memory in use, kernel
memory pressure, and swap growth over a 2-second sample; `nice 10`; `SIGALRM` time limit; own
process group with TERM then KILL; `--status`; nested calls marked by `HEAVY_HELD=<pid>` take no
units. `bin/mine` sweeps a session's orphans by the inherited session id. The existing hook
(`junk-identity-guard.sh`) shows the house style for hooks: bash plus `jq`, exit 2 to block.

Weak points found while reading the code and probing the machine. Each is a defect to fix in
v2 (some are worth fixing before v2 starts; see phase 0):

1. **Every gate poll spawns 6 to 8 processes and sleeps 2 s.** `busy()` calls `sysctl` once per
   key (load, pressure, memsize, swap twice), runs `vm_stat`, and sleeps `HEAVY_SWAP_SAMPLE`
   (2 s) to measure swap growth. A job on an idle machine therefore starts at least 2 s late, and
   every waiter pays this on every poll. One `sysctl` call with all keys takes 1.6 ms (measured).
2. **Probe failures pass silently.** `pressure()` maps a failed `sysctl` to `normal`; `mem()`
   returning undef skips the memory gate. Nobody is told that gating is off.
3. **`HEAVY_HELD` is a bare number and is trusted.** `HEAVY_HELD=1 heavy 600 mvn test` takes no
   units. Any process can set it, by accident (copying an environment) or by an agent that read
   the source.
4. **Multi-line commands break `--status`.** Unit files and tickets store `join(' ', @cmd)`
   verbatim; a `bash -c` script with newlines prints across many lines and looks like several
   holders (seen live while writing this).
5. **State is world-readable.** `~/.cache/heavy-slots` is created 0755 and its files 0644; they
   hold full command lines, which can carry tokens.
6. **Ownership in `--status` only knows Claude Code** (`top_processes` looks for a `claude`
   ancestor).
7. **No record of anything.** Once a job ends, nothing says it waited, why, how long it ran, or
   whether it timed out.

## 3. Verified facts and unverified assumptions

Measured on the machine this was designed on: Apple Silicon, 10 cores (4 performance, 6
efficiency), 32 GB, macOS 27.2, system Perl 5.34.1, bash 3.2.57, `/usr/bin/jq` 1.7.1. Medians of
10 to 30 runs taken while the machine had other load (1-minute load about 2.5): treat them as
upper bounds.

| Fact | Value | Source |
|---|---|---|
| Process spawn, `/usr/bin/true` | 1.6 ms | timing loop |
| `perl -e 1` | 2.7 to 3.3 ms | timing loop |
| `perl -MFcntl` / `-MTime::HiRes` / `-MPOSIX` / `-MJSON::PP` / `-MDigest::SHA` | 3.7 / 5.1 / 7.8 / 8.9 / 5.1 ms | timing loop |
| `bash -c :` | 1.7 ms | timing loop |
| A minimal Perl hook (read stdin, one regex, exit) | about 4 ms | timing loop |
| The existing bash+jq push guard on a non-push command | 18 ms | timing loop |
| `sysctl -n` with 5 keys in one call | 1.6 ms | timing loop |
| `sysctl` with an unknown key | prints the others, exits 1 | `sysctl vm.loadavg bogus.key kern.memorystatus_level` |
| `vm_stat` | 1.4 ms | timing loop |
| `pmset -g therm` / `pmset -g batt` | 4.8 / 4.8 ms | timing loop |
| `pmset -g therm` on Apple Silicon | "No thermal warning level has been recorded" | command output |
| `notifyutil -g com.apple.system.thermalpressurelevel` | 1.9 ms; 0 now | timing loop |
| That notify name is `kOSThermalNotificationPressureLevelName` | yes | a 6-line C program printing the constant (compiled once for this check only) |
| macOS thermal pressure levels | 0 nominal, 1 moderate, 2 heavy, 3 trapping, 4 sleeping | `libkern/OSThermalNotification.h` in the macOS SDK |
| `notifyutil -g` of a name nobody posts | also prints 0 | `notifyutil -g com.example.bogus.name` |
| `NSProcessInfo.thermalState` via `osascript -l JavaScript` | works without sudo, 32 ms | timing loop |
| `NSProcessInfo.isLowPowerModeEnabled` via JXA | works (`false`); `lowPowerModeEnabled` does not | command output |
| `pmset -g` reports `lowpowermode` | yes | command output |
| Swap-out counter | `sysctl vm.compressor.swapper.swapouts_total` equals `vm_stat` "Swapouts" | both read side by side |
| Swap-out counter under memory pressure "warn" | grew by about 790,000 in about 15 minutes (about 875 per second) | two reads |
| `kern.memorystatus_level` | 32 to 36 while Activity-Monitor-style "used" was 86% | `sysctl`, `memory_pressure -Q` prints the same figure as "free percentage" |
| `ulimit -v` in bash on macOS | refused: "cannot modify limit: Invalid argument"; the allocation proceeds | test with a 300 MB allocation |
| `taskpolicy -m 100 <cmd>` (no sudo) | kills `<cmd>` with SIGKILL (exit 137) once it exceeds 100 MiB | test with a 300 MB allocation |
| ... the limit for children or an `exec` | not applied: a child of `bash -c` and an `exec`ed process both allocated 300 MB and survived | same test |
| CPU-bound loop: plain / `nice -n 10` / `taskpolicy -c utility` / `taskpolicy -b` | 598 / 585 / 594 / 3371 ms | 2 rounds each, same machine |
| `/usr/bin/time -l` | reports "maximum resident set size" and "peak memory footprint" | command output |
| `footprint <pid>` (own process, no sudo) | 12 ms per pid | timing loop |
| `ps -Ao pgid=,rss=` for all processes | 12 ms | timing loop |
| Claude Code Bash children inherit `CLAUDE_CODE_SESSION_ID`, `CLAUDECODE=1`, `CLAUDE_CODE_CHILD_SESSION=1` | observed | `env` inside a Bash tool call |
| Installed versions during design | Claude Code 2.1.337, Copilot CLI 1.0.70 | `--version` |
| Copilot CLI session ids | UUIDs (names of `~/.copilot/session-state/*`) | directory listing |

Claude Code hook protocol, from https://code.claude.com/docs/en/hooks (read 2026-12-07):

| Fact | Value |
|---|---|
| PreToolUse input | `session_id`, `cwd`, `hook_event_name`, `tool_name`, `tool_input`, `tool_use_id`, `permission_mode`, plus `agent_id`/`agent_type` inside subagents |
| Bash `tool_input` | `command`, `description`, `timeout` (ms), `run_in_background` |
| Deny | exit 0 with `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"..."}}`, or exit 2 with the reason on stderr |
| Decisions | `allow`, `deny`, `ask`, `defer` |
| `updatedInput` | "Replaces the entire input object"; permission rules are evaluated against the rewritten input; combine with `allow` to auto-approve or `ask` to show it; "Deny and ask rules are still evaluated regardless of what the hook returns" |
| Exit codes other than 0 and 2, invalid JSON, timeout | non-blocking: the tool call proceeds (fail open), unless the hook sets `"onFailure": "block"` (v2.1.295 and later) |
| Default hook timeout | 600 s for command hooks |
| Matching hooks of one event | run in parallel; deny wins over defer, ask, allow |
| `if` field | one permission rule such as `Bash(git *)`, filters before the hook is spawned; documented as best-effort, "use the permission system rather than a hook to enforce a hard allow or deny" |
| Subagent launch tool | `Agent` (input `prompt`, `description`, `subagent_type`, `model`) |
| `SubagentStart` event | exists, cannot block creation |
| Project settings vs user `disableAllHooks` | a project settings file can override it; only managed settings are tamper-resistant |

GitHub Copilot CLI hooks, from https://docs.github.com/en/copilot/reference/hooks-reference and
https://docs.github.com/en/copilot/how-tos/copilot-cli/use-copilot-cli/allowing-tools (read 2026-12-07):

| Fact | Value |
|---|---|
| Events | `sessionStart`, `sessionEnd`, `userPromptSubmitted`, `preToolUse`, `postToolUse`, `postToolUseFailure`, `permissionRequest`, `agentStop`, `subagentStart`, `subagentStop`, `errorOccurred`, `preCompact`, `notification` (PascalCase aliases exist) |
| Config | user: `~/.copilot/hooks/*.json` or a `hooks` key in `~/.copilot/settings.json`; repo: `.github/hooks/*.json`; the repo's `.claude/settings.json` and `.claude/settings.local.json` are also read |
| File schema | `{"version":1,"hooks":{"preToolUse":[{"type":"command","bash":"...","timeoutSec":30}]}}`, also `cwd`, `env`, `exec`+`args` |
| preToolUse input (camelCase form) | `sessionId`, `timestamp`, `cwd`, `toolName`, `toolArgs` (typed "unknown") |
| Shell tool name | `bash` (Unix); subagent tool `task` |
| Output | one JSON object on stdout: `permissionDecision` (`allow`/`deny`/`ask`), `permissionDecisionReason`, `modifiedArgs` (replaces the tool arguments) |
| Exit 2 | deny |
| Other non-zero exit | **deny** ("Denied by preToolUse hook (hook errored)"): fail closed, unlike Claude Code |
| Timeout | default 30 s; always fail open |
| Several hooks | any deny blocks |
| Prefix deny without hooks | `--deny-tool='shell(git push)'`, deny beats allow |

**UNVERIFIED** (designed around, to be checked in the phase that needs them):

- U1. The exact shape of Copilot's `toolArgs` for `bash` (a JSON string or an object, and the key
  holding the command). The adapter accepts both and logs the raw shape on first sight.
- U2. Whether Copilot CLI children inherit any session id or marker variable. The docs name none.
- U3. Whether Copilot's `modifiedArgs` for `bash` works, and its shape. Not needed by the default design.
- U4. Whether Claude Code runs PreToolUse hooks of parallel tool calls concurrently. The design is
  safe either way (the guard is stateless apart from appends).
- U5. Whether Claude Code PostToolUse input carries a duration. The design measures it itself.
- U6. The unit of `swapouts_total` (pages or compressor segments). The design uses it as a rate
  with an empirically set threshold, never as bytes.
- U7. That container VM vCPU threads show up in the host load average and VM memory in host
  memory statistics. Expected from how Hypervisor.framework works; not measured, because starting
  a VM on a memory-pressured machine was not worth it.
- U8. The exact formula behind `kern.memorystatus_level`.
- U9. Names of the host processes of Docker Desktop, Colima, OrbStack VMs; Podman's VM type
  `libkrun` was observed (`podman machine list`), its process name was not.
- U10. A research summary reported that, without managed settings, a Claude Code plugin "mod" can
  approve a call a PreToolUse hook blocked (https://code.claude.com/docs/en/permissions). Not read
  first-hand.
- U11. Claude Code details reported by a research summary but not read first-hand: `Task` as an
  older name of the launch tool (the wiring matches `Agent|Task` to be safe), the hook
  `statusMessage` field, and the Bash tool's default timeout of 2 minutes (the reference's example
  input shows `120000` ms).

## 4. Architecture

```
            agent tool call (Bash / Agent / Copilot bash / task)
                              |
                 +------------v-------------+
                 |  bin/heavy-guard         |  adapter: claude | copilot  (stdin JSON -> Call)
                 |    normalise -> decide   |  decision -> agent JSON / exit code
                 +----+------------+--------+
                      |            |
          Heavy::Classify     Heavy::Gate (agent launches only)
          Heavy::Shell             |
          Heavy::Rules        Heavy::Probe  <--- snapshot cache (5 s TTL)
                      |            |
                      +-----+------+
                            v
                      Heavy::Log  ---> decisions.jsonl, calls.jsonl
                            ^
                            |
   bin/heavy (CLI) ---------+--- units, line, urgent (unchanged flock design)
     -w N, -m SIZE, --quick, --status, --log, --report, --explain, --classify, --trust
     lease files authenticate HEAVY_HELD; sampler writes memory use of the running job
```

### 4.1 Components

- **`bin/heavy`** stays the one command users and agents call. New options are additive.
- **`bin/heavy-guard`**: the hook entry point, separate so that its start-up loads only what the
  common path needs. It is called as `heavy-guard --agent claude` or `--agent copilot`. A second
  executable rather than `heavy --guard`: `bin/heavy` loads `POSIX` and `Time::HiRes` at start
  (7 to 8 ms measured for those two alone) and will grow with the queue, status and reports; the
  guard's non-matching path must load none of that.
- **Adapters** live in the guard: each turns its agent's JSON into one internal record
  `{agent, session, cwd, kind: shell|launch|other, command, background, tool_use_id, raw_timeout}`
  and turns a decision `{verdict: pass|deny|rewrite|hold, reason, suggestion}` back into its
  agent's output and exit code. Everything else is shared.
- **`Heavy::Shell`**: a tokenizer and parser for the subset of POSIX sh agents write, producing
  simple commands (see classifier.md).
- **`Heavy::Classify`** and **`Heavy::Rules`**: verdicts and the rules files.
- **`Heavy::Probe`**: one snapshot of the machine, cached in a file, shared by `heavy`, the guard's
  launch gate and `--status`.
- **`Heavy::Log`**: append-only JSON Lines writer, redaction, rotation, readers for the reports.
- **`Heavy::State`**: paths, permissions, lease files, session identity.

### 4.2 Code layout: modules in `lib/`

Decision: plain Perl modules in `lib/Heavy/*.pm`, found relative to the resolved path of the
executable (follow the `~/.local/bin` symlink with `readlink` in a loop; no `FindBin`, which pulls
in `Cwd`). Rejected: one big file. The guard needs the shell parser and classifier on every
matching call and should not compile the queue, the status screen and the reports. Rejected:
copying the classifier into the guard, which would make two owners of one rule. Each module
stays small enough to read in one sitting (target under 400 lines), and `bin/heavy` keeps its
header comment as the user-facing documentation. Modules load lazily with `require` in the code
paths that need them.

No third-party dependencies. Core Perl modules only: `Fcntl`, `POSIX`, `Time::HiRes`, `JSON::PP`,
`Digest::SHA`, `File::Temp` (tests). `jq` is not needed: `JSON::PP` is core and only the guard's
matching path and the log readers load it. The existing push guard keeps using `jq`; it is out of
scope.

### 4.3 Config and state layout

| What | Path | Override | Mode |
|---|---|---|---|
| Units, line, urgent flags (unchanged) | `~/.cache/heavy-slots/` | `HEAVY_DIR` | dir 0700 (was 0755) |
| Lease files of running jobs, memory reservations | `$HEAVY_DIR/lease/<pid>` | as above | 0600 |
| Probe snapshot cache, gate hysteresis state | `$HEAVY_DIR/probe`, `$HEAVY_DIR/gate` | as above | 0600 |
| Decisions log, calls log | `${XDG_STATE_HOME:-~/.local/state}/heavy/` | `HEAVY_STATE_DIR` | dir 0700, files 0600 |
| Copilot session map | `$HEAVY_STATE_DIR/sessions/` | as above | 0600 |
| User rules, guard settings, trusted repo rules | `${XDG_CONFIG_HOME:-~/.config}/heavy/{rules,guard.conf,trusted}` | `HEAVY_CONFIG_DIR` | as the user's |
| Repo rules | `<repo root>/.heavy/rules` | none | untrusted by default |
| Built-in rules | `share/heavy/rules.default` in this repo | none | read-only |

Volatile coordination state stays in the cache directory (losing it is harmless; the locks are the
truth). The log is state, not cache, so it goes where a cache cleaner will not delete it.

Tests set `HEAVY_DIR`, `HEAVY_STATE_DIR`, `HEAVY_CONFIG_DIR` to temp directories, as the existing
tests do with `HEAVY_DIR`.

### 4.4 Session identity, for every agent

A **session key** is `<agent>:<id>`:

1. `claude:<CLAUDE_CODE_SESSION_ID>` when that variable is set (fast path; observed to be
   inherited by every child of a Claude Code session).
2. `copilot:<sessionId>` for Copilot CLI. The hook input carries the id; children may not (U2).
   The guard's `sessionStart` handler writes `sessions/copilot-<pid>` = id, where `<pid>` is the
   nearest ancestor of the hook process whose command is the Copilot CLI. `heavy` and `mine`
   resolve a session by walking their own ancestors (one `ps -Ao pid=,ppid=,comm=`, 12 ms) to a
   pid that has such a file. Only paid where the environment does not answer.
3. `tty:<tty name>` for a person in a terminal, `none` otherwise.

`heavy` exports `HEAVY_SESSION=<key>` and `HEAVY_JOB=<job id>` into every job, so processes
started through `heavy` are attributable by `mine` even under agents that export nothing. `mine`
learns to read `HEAVY_SESSION` besides `CLAUDE_CODE_SESSION_ID` (a small change to `bin/mine`
that keeps it composable). Urgency keys on the session key; the existing `urgent/<id>` files for
Claude sessions stay valid because the Claude key's id part is the same string.

## 5. Cross-cutting design

### 5.1 Fail open or fail closed, per component

| Component | On its own failure | Why | Who notices |
|---|---|---|---|
| Guard hook (any internal error, bad input, missing module) | **open**: exit 0, no decision | A broken guard must not block every shell call of every session. Copilot treats a non-zero exit as deny, so the guard wraps everything in `eval` and always exits 0 except for a deliberate deny. | `guard.error` in the log; `heavy --status` prints "guard errors in the last 24 h: N (last: ...)" in its first lines; the guard also writes one line to stderr (where each agent shows hook stderr on a successful exit is not relied on) |
| Guard timeout (hook config `timeout` 5 s for shell calls) | open (both agents) | Same | The guard logs its own duration; calls above 1 s are reported by `--report guard` |
| Rules file syntax error | that line ignored, others apply | One typo must not disable all rules | `heavy --check-rules`; a deny message names a broken rules file once a day |
| Classifier says "unknown" | open (pass, logged) | Denying the unknown would deny most of what agents run | `--report unknown`, long-running unknowns as false-negative candidates |
| A probe fails (sysctl key missing, `vm_stat` format change) | open for that gate only | A changed OS output must not stop all work for 15 minutes at a time | stderr line on every `heavy` start ("heavy: memory probe failed, memory gate OFF"), a red line at the top of `--status`, `probe.error` in the log. This replaces today's silent behaviour |
| All load-bearing probes fail at once | closed (treat as busy) | Then heavy knows nothing; waiting and saying so is safer | exit 75 after `HEAVY_MAX_WAIT` with the reason |
| Lock directory unusable | closed (exit with an error) | Unchanged; without locks there is no queue | the caller sees the error |
| Log write fails (disk full, permissions) | open | Logging must never stop a job | one stderr line per process |
| Lease check of `HEAVY_HELD` fails | take units normally, with a fallback (5.3) | A forged mark must not skip the queue | `held.forged` in the log |
| Agent-launch gate error | open (allow the launch) | Same reason as the guard | `gate.error` |

### 5.2 Threat model

The adversary is an agent that is not malicious but is lazy, forgetful and creative. It will find
bypasses by accident. It does not try to defeat a check it has been told about, but it will copy
any pattern that worked once. A determined user of the same account can always bypass everything
here (they own the files); that is out of scope.

| Bypass | Defence |
|---|---|
| Just running `mvn test` | the guard denies with the wrapped command |
| `HEAVY_HELD=1 mvn test` or `HEAVY_HELD=1 heavy 600 mvn test` | the guard ignores `HEAVY_HELD` entirely (it is not a wrapper). `heavy` authenticates it (5.3) |
| `sh -c 'mvn test'`, `bash -lc`, `eval`, `$(...)`, heredoc to `bash` | the parser recurses into the string (classifier.md) |
| `cd x && mvn test \| tee log`, `FOO=1 mvn test`, `time`, `nice`, `env`, `sudo` | wrappers and env prefixes are unwrapped; every simple command in a list is classified |
| `npm run check` where `check` runs vitest | `package.json` scripts are resolved |
| `./run-tests.sh` | local scripts are read one level deep |
| `mvn test &` or Bash `run_in_background: true` | backgrounding does not change the verdict; the deny message tells how to background the wrapped command |
| `python -c "import subprocess; subprocess.run(['mvn','test'])"` | not caught in general (string heads inside other languages are scanned only for known tool names in `-c` strings; see classifier.md). Measured as false negatives through the calls log |
| Writing a new script and running it | caught when the script is read (one level); a script that builds commands dynamically is not |
| A repo whose `.heavy/rules` marks everything light | repo rules can only tighten until the user runs `heavy --trust` (classifier.md) |
| A repo whose `.claude/settings.json` sets `disableAllHooks` | not preventable without managed settings, which need administrator rights (excluded). `heavy --status` warns when the calls log shows no guard activity from a session that ran `heavy` jobs (a silent-failure detector), see decisions-log.md |
| Abusing the escape hatch | `--quick` is capped and audited (5.4) |

### 5.3 Authenticating `HEAVY_HELD`

Today any number in `HEAVY_HELD` makes `heavy` skip the queue. v2:

- When a job starts, the `heavy` wrapper creates `$HEAVY_DIR/lease/<its pid>` with a random
  128-bit token (read from `/dev/urandom`), its process group, units and memory reservation, and
  holds an exclusive `flock` on it for the life of the job (the kernel drops it when the wrapper
  dies, as with units).
- The job gets `HEAVY_HELD=<pid>:<token>`.
- A nested `heavy` accepts the mark only if all hold: the lease file exists and is locked by
  someone (a non-blocking shared lock fails), its token matches, and `<pid>` is one of its own
  ancestors (one `ps` walk, about 12 ms, on the nested path only). Otherwise it logs
  `held.forged` with the reason, prints one line, and queues normally.
- Deadlock guard: if the check fails only because the lease file is unreadable but `<pid>` is a
  live ancestor whose command is `heavy`, it runs nested anyway and logs `held.degraded`. A
  wrong refusal would otherwise make a nested call wait on units its own parent holds until
  `HEAVY_MAX_WAIT`.
- Compatibility: a bare numeric `HEAVY_HELD` from an old outer `heavy` (mixed versions during an
  upgrade) is accepted for one release when the pid is a live ancestor running `heavy`
  (`held.legacy`), then dropped.

The token is not a secret from the same user (it is in the environment, visible to `ps -E`). It
exists to stop pid reuse and copied environments. The ancestor check is what stops an agent
typing the variable.

### 5.4 The sanctioned escape hatch: `--quick`

Some runs of heavy tools are small: one test file, one test case, `pytest --lf` after a fix. The
working rule many users already follow is that a single test file under about 30 seconds needs
no unit, only a time limit.

`heavy --quick <seconds> <command>` runs the command with no units and no waiting, at nice 10, in
its own process group, with the time limit capped at `HEAVY_QUICK_MAX` (default 120 s). It is
logged as `job.quick`. After the run, if it used more than 30 s of wall time or more than 1.5
cores on average (child CPU from Perl's `times`), it logs `quick.misuse` and prints "this was not
quick: next time use heavy -w N ...". The guard accepts `heavy --quick` for verdicts `quick` and
`heavy` with width 1, and denies it for wider verdicts (a full `vitest run` is not quick).

Rate limit: more than `HEAVY_QUICK_PER_HOUR` (default 20) quick runs, or more than 3
`quick.misuse`, from one session within an hour makes the guard deny further `--quick` for that
session with a message to use the queue. Counting reads the tail of the log (last 256 KiB), only
on that path.

The classifier also marks some commands `quick` by itself (a single named test file, see
classifier.md); for those the guard accepts either `heavy --quick` or any time-limit wrapper
(`perl -e 'alarm shift; exec @ARGV' N`, `timeout N`).

### 5.5 Performance budgets and how they are proven

The guard runs on every shell tool call. Claude Code runs matching hooks in parallel, so the
existing 18 ms push guard already sets the wall time of a Bash call's hooks; the new guard must
not become the slowest.

| Path | Budget (p50 / p95, this machine) | How |
|---|---|---|
| Guard, call that matches nothing (most calls) | 6 / 12 ms | `perl` with only `strict`/`warnings`, read stdin, one precompiled keyword regex over the raw JSON text, one append of a small start record to the calls log, exit. No JSON parse, no other file reads than the prefilter file, no child processes |
| Guard, heavy-looking call | 25 / 40 ms | `JSON::PP` (+5 ms), parse, classify, rules, one log append |
| Guard, with `package.json` or script resolution | 35 / 60 ms | plus file reads |
| Guard, subagent launch, machine calm | 15 / 30 ms | probe cache hit; a miss adds one batched `sysctl`, `vm_stat`, `notifyutil` (about 6 ms) |
| `heavy` job start on an idle machine | 40 ms overhead | today at least 2 s (the swap sample). One probe snapshot, no sleep |
| `heavy --status` | about 1.3 s (unchanged) | dominated by `top -l 2 -s 1`, which is needed for a current CPU figure |
| Sampler of a running job | under 0.2% of one core | one `ps` (12 ms) every 10 s |

Proof is in tests, not in prose:

- **Deterministic checks** (in the normal test run): the guard's non-matching path is run with
  `HEAVY_TRACE=1`, which makes it print the modules in `%INC` and a count of child processes at
  exit; the test asserts no `POSIX`, `Time::HiRes`, `JSON::PP`, and zero children. A regression
  that adds a `use POSIX` or a `sysctl` call to that path fails at once, on any machine, with no
  timing flakiness.
- **A benchmark script** (`tests/bench_guard.sh`, not part of the normal run, run under
  `heavy -w 1`): 200 calls over a sample of the corpus, prints p50/p95 per path and compares them
  to the table above; run before each release and after any change to the guard.
- The guard logs its own duration in each decision record; `heavy --report guard` shows the
  real distribution from daily use.

### 5.6 Compatibility and migration

- `heavy [-w N] <seconds> <command>`, `--status`, `--urgent [TIME|off]`, every existing
  environment variable and every exit code keep their meaning. The existing test suite must pass
  unchanged at every phase; new behaviour gets new tests.
- Two behaviour changes are deliberate and called out in the release notes: a job starts up to
  2 s sooner (no swap sample), and `HEAVY_HELD` must be authentic. `HEAVY_SWAP_SAMPLE` is accepted
  and ignored (the swap-out rate replaces it) for one release.
- `install.sh` links `heavy-guard` and `lib/` alongside the existing items; `--check` covers them.
  It does not edit any agent settings file. It prints the wiring snippets, and a new
  `install.sh --wiring claude|copilot` prints the exact JSON to paste. Rejected: editing
  `~/.claude/settings.json` automatically. It is the user's file, other tools edit it, and a JSON
  merge without `jq` risks damage.
- The guard ships with `mode = observe` available (log what it would deny, deny nothing), so
  the rules can be checked against a week of real use before enforcing. See the open decisions.
- Rollback: remove the hook entries; the rest is inert without them.

Claude Code wiring (user settings), with the push guard kept as is:

```json
"PreToolUse": [
  {"matcher": "Bash",       "hooks": [{"type": "command", "command": "~/.local/bin/heavy-guard --agent claude", "timeout": 5}]},
  {"matcher": "Agent|Task", "hooks": [{"type": "command", "command": "~/.local/bin/heavy-guard --agent claude", "timeout": 30,
                                       "statusMessage": "heavy: checking that the machine has room"}]}
],
"PostToolUse": [
  {"matcher": "Bash", "hooks": [{"type": "command", "command": "~/.local/bin/heavy-guard --agent claude --post", "async": true}]}
]
```

Copilot CLI wiring, `~/.copilot/hooks/heavy.json`:

```json
{"version": 1, "hooks": {
  "sessionStart": [{"type": "command", "bash": "~/.local/bin/heavy-guard --agent copilot", "timeoutSec": 5}],
  "preToolUse":   [{"type": "command", "matcher": "bash|task", "bash": "~/.local/bin/heavy-guard --agent copilot", "timeoutSec": 30}],
  "postToolUse":  [{"type": "command", "matcher": "bash", "bash": "~/.local/bin/heavy-guard --agent copilot --post", "timeoutSec": 5}]
}}
```

The reference documents `matcher` as a pattern anchored against the tool name; where it is not
honoured the guard still returns at once for other tool names. The placement of `matcher` in the
file is checked in phase 3 together with U1.

## 6. Feature decisions in one place

Each line: the pick, then the rejected alternative. Details are in the feature files.

1. **Enforcement is a deny with a teaching message**, not a transparent rewrite and not an ask.
   Rewrite hides the queue's exit codes 75 and 142 from an agent that did not ask for them, does
   not fit inside the Bash tool's own timeout for queued jobs, and needs a correct shell
   re-serialiser for compound commands; ask interrupts the person. Rewrite is an opt-in mode for
   single simple commands only. (guard-hook.md)
2. **Unknown commands pass and are logged**, rather than denied or asked. (classifier.md)
3. **Rules files are line-based** (`verdict [options] pattern`), rather than JSON, which needs a
   module on the hot path, or Perl, which would execute repo-supplied code. (classifier.md)
4. **Repo rules can only tighten until trusted by content hash**, rather than being trusted by
   location or ignored. (classifier.md)
5. **One cached probe snapshot with a swap-out counter**, rather than per-gate spawns and a sleep.
   (machine-probes.md)
6. **Thermal state from `notifyutil`**, rather than a compiled helper or `osascript` on every
   check. (machine-probes.md)
7. **Memory reservations are accounted and reported; enforcement is opt-in group termination by
   the sampler**, rather than `taskpolicy -m`, which was measured not to cover children or an
   `exec`. (machine-probes.md)
8. **Keep `nice 10`; offer `taskpolicy -b` only as `--background`**, since it ran a CPU-bound
   loop 5.6 times slower. (machine-probes.md)
9. **The subagent gate holds briefly (20 s) then denies with a retry hint**, rather than blocking
   for minutes inside a hook or entering the FIFO line. (guard-hook.md)
10. **Containers: classify the client command, record labels and compose projects, bound
    detached containers with an opt-in `--hold-container`**, rather than probing VM internals.
    (containers.md)

### What is cut or deferred, and why

- **Cut: a compiled thermal helper.** `notifyutil` gives the same number in 1.9 ms with nothing
  to compile, sign or trust.
- **Cut: `taskpolicy -m` as a memory limit.** Measured: it does not reach children or survive
  `exec`, which is how `mvn`, `gradle`, `npm` and test runners start their real work.
- **Cut: "make unwrapped heavy commands impossible".** No hook can see every way to start a
  process (a Python script that spawns `mvn`, a Makefile written on the fly). The honest goal is
  "loudly blocked for the common forms, and a measured false-negative rate for the rest".
- **Deferred: transparent rewrite beyond single simple commands** (needs a shell re-serialiser and
  agent-side verification of `modifiedArgs`, U3).
- **Deferred: learned memory defaults** (p90 of past peaks per command shape) until the log has
  data. The design leaves room for it.
- **Deferred: injecting `-Xmx`, `MAVEN_OPTS`, `NODE_OPTIONS`**: it changes how builds behave;
  advice in deny messages only.
- **Deferred: adapters for other agents** (Cursor, Gemini CLI, OpenAI Codex CLI, Cline). The core
  is agent-agnostic. Cursor appears to document `beforeShellExecution`/`preToolUse` hooks with decisions
  (https://cursor.com/docs/agent/hooks, reported by a search, not read first-hand); the others are UNVERIFIED.
- **Deferred: Makefile target analysis.** `make` is heavy unless a rule says otherwise.
- **Challenged: holding subagent launches.** Subagents are mostly remote model time; their local
  cost is the heavy jobs they start, which `heavy` already queues. The gate is kept small (phase
  4) and its value is to be measured from the log (how often launches met a busy machine and
  what followed) before it grows.

### Additional proposals (not on the original list)

- **Long-lived commands as their own verdict, `service`.** Dev servers, watch modes
  (`vitest` without `run`, `tsc --watch`, `jest --watch`), emulators, `docker compose up` never
  end. They are the most common source of leftover processes. The guard requires them to be
  wrapped with a time limit and run in the background; watch modes are denied with the one-shot
  form (`vitest run`). This is the cheapest high-value addition.
- **A post-tool-use record of every shell call's duration** (`calls.jsonl`), which is the only
  way to measure false negatives. It costs one asynchronous hook process per call.
- **`heavy --doctor`**: checks the install, the wiring of each agent (reads the settings files),
  probe health (including the thermal name cross-check), state permissions, and the last guard
  error. One command to answer "is enforcement actually on?".
- **Silent-guard detector**: `--status` warns when a session has run `heavy` jobs in the last
  hour but the guard has logged nothing for it (hooks disabled or not wired for that agent).

## 7. Phases

Each phase is shippable on its own and leaves the tools better than before.

### Phase 0: fix what is broken today (small, ships first)

Scope: status and tickets escape newlines and control characters in commands (show `\n`); state
directory and files created 0700/0600 (and existing ones tightened on first run); one batched
`sysctl` per poll; probe failures print a warning instead of passing silently. No new features.
Tests: a multi-line command in a unit file shows as one line in `--status`; directory modes after
a run; a stub `sysctl` that fails the pressure key produces the warning and the job still runs.
Risk: low. Existing suite unchanged.

### Phase 1: classifier, deny guard for Claude Code, decisions log

Scope: `Heavy::Shell`, `Heavy::Classify`, `Heavy::Rules` with the built-in rules file;
`heavy --classify [--cwd DIR] -- '<command>'` (prints verdict, width, memory, limit, reason);
`heavy --check-rules`; `heavy --trust`; `heavy-guard --agent claude` with deny and observe
modes; `Heavy::Log` writer, rotation, `heavy --log`; `heavy --quick`; the calls log
(PreToolUse start, async PostToolUse end); `install.sh` links and `--wiring`.
Tests: the classifier corpus (hundreds of rows, one Perl process, under 2 s); guard golden tests
(stdin JSON in, stdout JSON and exit code out) for deny, pass, observe, malformed input, missing
module (fail open); the deterministic hot-path test (5.5); log concurrency test (20 writers x 200
records, every line parses); rotation under concurrent writers; redaction table test.
Risk: false positives annoy agents and the person. Mitigation: ship in observe mode for a week,
review `--report would-deny`, then switch to deny.

### Phase 2: heavy core: probe layer, authentic nesting, job events

Scope: `Heavy::Probe` (snapshot cache, swap-out rate, thermal, battery and low-power mode,
hysteresis state); gates use it; thermal gate; `HEAVY_HELD` leases; job lifecycle events
(`job.queued`, `job.wait`, `job.start`, `job.end` with CPU time and peak memory, `job.timeout`,
`job.giveup`); `--explain <job>`; `HEAVY_SESSION`/`HEAVY_JOB` exported; `mine` reads
`HEAVY_SESSION`.
Tests: stubbed `sysctl`/`vm_stat`/`notifyutil`/`pmset` via `HEAVY_SYSCTL`, `HEAVY_VM_STAT`,
`HEAVY_NOTIFYUTIL`, `HEAVY_PMSET` (the existing pattern) with recorded outputs; swap-out rate
from two stubbed snapshots; hysteresis sequences; forged, legacy and genuine `HEAVY_HELD`; job
start latency (no sleep) asserted by counting stub invocations rather than timing.
Risk: a mistaken probe parse gates everything. Mitigation: recorded fixtures from real output,
and fail-open per probe with loud warnings.

### Phase 3: GitHub Copilot CLI adapter

Scope: `--agent copilot` input/output, `sessionStart` session map, ancestor-based session lookup
in `heavy` and `mine`, wiring output. First task of the phase: capture real `preToolUse` payloads
for `bash` and `task` with a logging-only hook (settles U1, U2) and commit them as fixtures.
Tests: golden tests from the captured payloads; a test that every internal error path exits 0
(Copilot denies on other non-zero exits).
Risk: undocumented payload details. Mitigation: the capture step comes first.

### Phase 4: subagent-launch gate

Scope: `Agent|Task` (Claude) and `task` (Copilot) through `Heavy::Gate`: calm/busy with
hysteresis, a short hold, deny with a retry hint, launch burst budget, exempt agent types.
Tests: stubbed probe sequences; concurrency test (10 simultaneous launches, at most the budget
pass); hold bounded by its limit.
Risk: denying launches the person wanted. Mitigation: observe mode first, and exempt read-only
agent types by default.

### Phase 5: memory reservations

Scope: `-m SIZE`, classifier defaults, admission by available memory, the sampler, peak memory
in `job.end`, `res.exceeded`, opt-in `--mem-hard`, `--report mem`.
Tests: admission arithmetic with stubbed memory and stubbed lease files; release on kill -9 (lock
dropped); sampler with a stub `ps`; one real test that a job allocating 200 MB under `-m 100M`
is reported (and with `--mem-hard`, terminated).
Risk: poor default reservations make jobs wait for nothing. Mitigation: defaults small at first;
learned defaults later.

### Phase 6: containers

Scope: container verdicts, labels and compose-project recording, `--hold-container`, container
VMs in `--status`, `mine --containers`.
Tests: classifier rows; argument injection golden tests; a stub `docker` executable recording
its calls for `--hold-container` and the sweep. One manual check with a real runtime (U7, U9).
Risk: runtime CLI differences. Mitigation: only flags common to Docker and Podman.

## 8. Proposed GitHub issues

Titles and scope; not created.

1. **heavy: escape control characters in unit files, tickets and --status** — a job whose command
   contains newlines prints as many lines in `--status`; store and show `\n`. Phase 0.
2. **heavy: create state 0700/0600 and tighten existing state** — command lines can carry
   secrets; the slot directory is 0755 and files 0644 today. Phase 0.
3. **heavy: read all gate values with one sysctl call; warn when a probe fails** — today 6 to 8
   spawns per poll, and a failed pressure or memory probe silently opens its gate. Phase 0.
4. **Shell parser and command classifier with a table-driven corpus** — `Heavy::Shell`,
   `Heavy::Classify`, built-in rules, `heavy --classify`, `tests/classifier/corpus.tsv`. Phase 1.
5. **Rules files: user and repo layers, trust by content hash, --check-rules** — format and trust
   model per classifier.md. Phase 1.
6. **Decisions log: writer, rotation, redaction, heavy --log** — per decisions-log.md. Phase 1.
7. **heavy-guard for Claude Code: deny unwrapped heavy commands (observe mode first)** — adapter,
   deny messages with the exact wrapped command, fail-open, hot-path test, wiring snippet. Phase 1.
8. **heavy --quick: audited escape hatch for small runs** — capped limit, misuse detection, rate
   limit. Phase 1.
9. **Calls log and false-negative report** — async PostToolUse records, `--report fn`,
   corpus candidates. Phase 1.
10. **Probe layer: snapshot cache, swap-out rate, thermal and battery gates with hysteresis** —
    replaces the 2 s swap sample. Phase 2.
11. **Authenticate HEAVY_HELD with lease files** — token, lock, ancestor check, legacy window.
    Phase 2.
12. **Job lifecycle events and heavy --explain** — Phase 2.
13. **Copilot CLI adapter and session mapping** — capture payloads first. Phase 3.
14. **mine: attribute processes by HEAVY_SESSION too** — Phase 2 or 3.
15. **Subagent-launch gate** — Phase 4.
16. **Per-job memory reservations (-m) and the sampler** — Phase 5.
17. **Container verdicts, labels, --hold-container, mine --containers** — Phase 6.
18. **heavy --doctor and the silent-guard warning** — any phase after 1.

## 9. Open decisions

These change scope, defaults that affect daily work, or need rights this design does not assume.
Everything else above is decided.

1. **Observe first or deny at once?** Recommended: one week of observe mode, then deny.
2. **Are package installs heavy?** (`npm ci`, `npm install`, `pnpm install`, `pip install -r`,
   `brew install`.) The built-in default here is heavy with width 1; it adds a deny-and-retry to a
   very common command. The alternative is quick (time limit only).
3. **Battery policy**: on battery, halve the units (default proposed), wait below 20%, or ignore.
4. **Default memory reservation for jobs without `-m`**: 1 GiB (proposed) or 0 (no change to
   today's admission).
5. **Subagent-launch gate**: build it in phase 4, or wait for log evidence that launches into a
   busy machine are a real problem.
6. **Hook tamper resistance**: a repo's project settings can disable user hooks; only managed
   settings prevent that, and installing them needs administrator rights. Accept the risk
   (proposed; the silent-guard warning detects it) or install managed settings by hand.
7. **What the log stores of a command**: redacted text (proposed, needed for false-positive
   review) or only the command's shape (program and subcommand).
8. **Copilot CLI priority**: phase 3 as planned, or only when Copilot sessions are used regularly
   on this machine.
