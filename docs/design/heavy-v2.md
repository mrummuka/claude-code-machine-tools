# heavy v2: design

Status: proposal, not implemented. Date: 2026-12-07.

> **Baseline note (2026-12-10).** Sections 2 to 5 describe `bin/heavy` as it was on 2026-12-07. Since then
> `heavy` gained a measured width (a process-tree CPU sampler with `HEAVY_ENFORCE=throttle|warn|kill|off`,
> exit 76), nested jobs charged against their parent's width, and a sweep of leftover descendants. The
> sampler overlaps the design's memory sampler and the nested-call rules in 5.3. Reconcile this document
> with that code (and re-check each "weak point" below against it) before phase 0 starts.

This is the design for the next version of `heavy` and the tools around it. It covers nine feature
areas. Six of them have their own file because the detail would make this one unreadable:

| File | Covers |
|---|---|
| [classifier.md](classifier.md) | which commands are heavy, the rules file and its trust model, the test corpus, false-negative measurement (feature 4) |
| [guard-hook.md](guard-hook.md) | the guard: observe and enforce modes, `heavy guard report`, latency, adapters (Claude Code now, GitHub Copilot CLI deferred), subagent-launch logging (features 1, 2, 3, 5) |
| [packaging.md](packaging.md) | the guard as an opt-in Claude Code plugin: options compared, verified plugin facts, layout, install, what the plugin must not do |
| [machine-probes.md](machine-probes.md) | probe layer and cache, swap-out rate, thermal state, battery policy, "real free RAM", QoS, memory monitoring and reservations (features 6, 7) |
| [decisions-log.md](decisions-log.md) | the append-only decisions log, shape-only records, rotation, query commands (feature 8) |
| [containers.md](containers.md) | Docker, Podman and similar runtimes (feature 9) |

This file holds what spans all of them: what exists, verified facts, architecture, layout,
failure modes, threat model, performance budgets, compatibility, phases, the proposed issue list
and the decisions taken.

## 1. Summary

`heavy` today is a polite queue: it works for agents that remember to use it. Agents forget,
improvise, or do not know. v2 adds a **guard**: a small, fast hook executable, packaged as an
opt-in Claude Code plugin, that every shell call of an agent passes through. It recognises heavy
commands that are not wrapped in `heavy`. It starts in **observe** mode: it logs what it would
have denied, with the exact wrapped command, and lets the command run. Only after a week of data
supports it does the person switch it to **enforce** (`heavy guard enforce`), where it denies with
that wrapped command as the message. Around that:

- a **classifier** shared by the guard and `heavy` (one place that knows that `mvn test` is
  heavy, `mvn --version` is not, `npm ci` is an install, and `npm run check` is whatever
  `package.json` says);
- a **decisions log** (JSON Lines) that records every decision as the command's shape, never its
  arguments, so false positives, false negatives, bypasses and gate trips can be counted rather
  than guessed;
- a **probe layer** that replaces today's per-poll process spawns and the 2-second swap sample
  with one batched, cached snapshot, and adds swap-out rate, thermal pressure and battery state;
- **memory monitoring first**: every job's peak memory is recorded per command class, and
  `heavy suggest-memory` proposes per-class reservations from that data; `-m` reservations are
  accounted next to the existing core units;
- **subagent-launch logging** (the machine's state at each launch and what followed), with a
  measurable criterion for building a launch gate later;
- **container rules** that count container work as heavy and make leftovers findable;
- an **agent-agnostic core with thin adapters**: Claude Code now; GitHub Copilot CLI designed but
  deferred, not scheduled.

The core tools stay standalone: a person who installs `heavy` without the plugin gets no hooks and
sees no change apart from the fixes and new options.

The first shippable phase is the classifier, the observe-mode guard as a plugin, and the log,
because that measures the largest gap (unwrapped heavy commands) without any risk of blocking
work, and produces the data every later step is tuned with.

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
- U10. Resolved: read first-hand in https://code.claude.com/docs/en/hooks-guide. Without managed
  settings and without Team or Enterprise sign-in, a plugin "mod" can approve a call a PreToolUse
  hook blocked. Accepted with the other "the person can bypass it" cases (5.2).
- U11. Claude Code details reported by a research summary but not read first-hand: `Task` as an
  older name of the launch tool (the wiring matches `Agent|Task` to be safe), the hook
  `statusMessage` field, and the Bash tool's default timeout of 2 minutes (the reference's example
  input shows `120000` ms).
- U12. Plugin facts that could not be confirmed (whether a project's `disableAllHooks` also stops
  plugin hooks, plugin hooks inside subagents, `--bare` runs): see packaging.md section 1, which also
  lists the plugin facts that were verified.

## 4. Architecture

```
     opt-in plugin "heavy-guard": hooks/hooks.json + hooks/run-guard (shim, no logic)
                              |
            agent tool call (Bash / Agent; Copilot later)
                              |
                 +------------v-------------+
                 |  bin/heavy-guard         |  adapter: claude (copilot deferred)
                 |    normalise -> decide   |  mode: observe (default) | enforce
                 +----+------------+--------+
                      |            |
          Heavy::Classify     launch logging (Agent calls)
          Heavy::Shell             |
          Heavy::Rules        Heavy::Probe  <--- snapshot cache (5 s TTL)
                      |            |
                      +-----+------+
                            v
                      Heavy::Log  ---> decisions.jsonl, calls.jsonl  (command shapes only)
                            ^
                            |
   bin/heavy (CLI) ---------+--- units, line, urgent (unchanged flock design)
     -w N, -m SIZE, --quick, --status, --urgent
     heavy guard report|enforce|observe, heavy log, heavy explain, heavy report, heavy classify,
     heavy suggest-memory, heavy check-rules, heavy trust, heavy doctor
     lease files authenticate HEAVY_HELD; a sampler records each job's memory
```

New commands are words (`heavy guard report`), not options. They cannot clash with the job form,
whose first argument is always a number of seconds or an option. The existing `--status` and
`--urgent` keep their spelling.

### 4.1 Components

- **`bin/heavy`** stays the one command users and agents call. New options and commands are
  additive. It never needs the plugin.
- **The plugin** (packaging.md) carries only hook wiring and a shim that runs the installed
  `heavy-guard`; it is the only thing that makes the guard run, and it is opt-in.
- **`bin/heavy-guard`**: the hook entry point, separate so that its start-up loads only what the
  common path needs. It is called as `heavy-guard --agent claude` (`--agent copilot` later). Linked
  by `install.sh` but inert until the plugin is installed. A second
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
  launch logging and `--status`.
- **`Heavy::Log`**: append-only JSON Lines writer, command shapes (and opt-in redaction), rotation,
  readers for the reports.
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
| Decisions log, calls log, the hashing key | `${XDG_STATE_HOME:-~/.local/state}/heavy/` | `HEAVY_STATE_DIR` | dir 0700, files 0600 |
| Copilot session map (deferred) | `$HEAVY_STATE_DIR/sessions/` | as above | 0600 |
| Plugin (wiring only) | `plugin/` in this repo, installed through Claude Code's plugin manager | none | as installed |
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
2. `copilot:<sessionId>` for Copilot CLI (deferred with its adapter; kept here so the core does
   not block it). The hook input carries the id; children may not (U2).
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

Where this section says the guard denies, that is enforce mode. In the default observe mode the
same decision is logged as a would-deny and the call runs (guard-hook.md section 2); the two
refusals that protect the guard's own settings (`heavy trust`, `heavy guard ...`) apply in both.

### 5.1 Fail open or fail closed, per component

| Component | On its own failure | Why | Who notices |
|---|---|---|---|
| Guard hook (any internal error, bad input, missing module, missing or non-executable `heavy-guard`) | **open**: exit 0, no decision | A broken guard must not block every shell call of every session. The plugin shim passes when the guard is missing (packaging.md). Copilot (deferred) treats a non-zero exit as deny, so the guard wraps everything in `eval` and always exits 0 except for a deliberate deny. | `guard.error` in the log; `heavy --status` prints "guard errors in the last 24 h: N (last: ...)" in its first lines; the guard also writes one line to stderr (where each agent shows hook stderr on a successful exit is not relied on) |
| Guard timeout (hook config `timeout` 5 s for shell calls) | open (both agents) | Same | The guard logs its own duration; calls above 1 s are reported by `heavy report guard` |
| Rules file syntax error | that line ignored, others apply | One typo must not disable all rules | `heavy check-rules`; a deny message names a broken rules file once a day |
| Classifier says "unknown" | open (pass, logged) | Denying the unknown would deny most of what agents run | `heavy report unknown`, long-running unknowns as false-negative candidates |
| A probe fails (sysctl key missing, `vm_stat` format change) | open for that gate only | A changed OS output must not stop all work for 15 minutes at a time | stderr line on every `heavy` start ("heavy: memory probe failed, memory gate OFF"), a red line at the top of `--status`, `probe.error` in the log. This replaces today's silent behaviour |
| All load-bearing probes fail at once | closed (treat as busy) | Then heavy knows nothing; waiting and saying so is safer | exit 75 after `HEAVY_MAX_WAIT` with the reason |
| Lock directory unusable | closed (exit with an error) | Unchanged; without locks there is no queue | the caller sees the error |
| Log write fails (disk full, permissions) | open | Logging must never stop a job | one stderr line per process |
| Lease check of `HEAVY_HELD` fails | take units normally, with a fallback (5.3) | A forged mark must not skip the queue | `held.forged` in the log |
| Launch logging error | open (the launch proceeds; logging never blocks) | Same reason as the guard | `guard.error` |

### 5.2 Threat model

The adversary is an agent that is not malicious but is lazy, forgetful and creative. It will find
bypasses by accident. It does not try to defeat a check it has been told about, but it will copy
any pattern that worked once. A determined user of the same account can always bypass everything
here (they own the files); that is out of scope.

| Bypass | Defence |
|---|---|
| Just running `mvn test` | observe mode: logged as `guard.would_deny` with the wrapped command; enforce mode: denied with that command as the message |
| `HEAVY_HELD=1 mvn test` or `HEAVY_HELD=1 heavy 600 mvn test` | the guard ignores `HEAVY_HELD` entirely (it is not a wrapper). `heavy` authenticates it (5.3) |
| `sh -c 'mvn test'`, `bash -lc`, `eval`, `$(...)`, heredoc to `bash` | the parser recurses into the string (classifier.md) |
| `cd x && mvn test \| tee log`, `FOO=1 mvn test`, `time`, `nice`, `env`, `sudo` | wrappers and env prefixes are unwrapped; every simple command in a list is classified |
| `npm run check` where `check` runs vitest | `package.json` scripts are resolved |
| `./run-tests.sh` | local scripts are read one level deep |
| `mvn test &` or Bash `run_in_background: true` | backgrounding does not change the verdict; the deny message tells how to background the wrapped command |
| `python -c "import subprocess; subprocess.run(['mvn','test'])"` | not caught in general (string heads inside other languages are scanned only for known tool names in `-c` strings; see classifier.md). Measured as false negatives through the calls log |
| Writing a new script and running it | caught when the script is read (one level); a script that builds commands dynamically is not |
| A repo whose `.heavy/rules` marks everything light | repo rules can only tighten until the user runs `heavy trust` (classifier.md) |
| A repo whose `.claude/settings.json` sets `disableAllHooks`, or disables the plugin in `enabledPlugins` | not preventable without managed settings, which need administrator rights (excluded). Accepted and detected: `heavy doctor` and `heavy --status` report sessions with shell calls but no guard records (packaging.md section 6) |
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
| Guard, call that matches nothing (most calls) | 8 / 14 ms | the plugin shim (`sh`, about 2 ms measured, run in exec form), then `perl` with only `strict`/`warnings`, read stdin, one precompiled keyword regex over the raw JSON text, one append of a small start record to the calls log, exit. No JSON parse, no other file reads than the prefilter file, no child processes |
| Guard, heavy-looking call | 25 / 40 ms | `JSON::PP` (+5 ms), parse, classify, rules, one log append |
| Guard, with `package.json` or script resolution | 35 / 60 ms | plus file reads |
| Guard, subagent launch (logging only) | 15 / 30 ms | probe cache hit and one log append; a miss adds one batched `sysctl`, `vm_stat`, `notifyutil` (about 6 ms) |
| `heavy` job start on an idle machine | 40 ms overhead | today at least 2 s (the swap sample). One probe snapshot, no sleep |
| `heavy --status` | about 1.3 s (unchanged) | dominated by `top -l 2 -s 1`, which is needed for a current CPU figure |
| Sampler of a running job (always on: memory monitoring) | under 0.2% of one core | one `ps` (12 ms) every 10 s |

Proof is in tests, not in prose:

- **Deterministic checks** (in the normal test run): the guard's non-matching path is run with
  `HEAVY_TRACE=1`, which makes it print the modules in `%INC` and a count of child processes at
  exit; the test asserts no `POSIX`, `Time::HiRes`, `JSON::PP`, and zero children. A regression
  that adds a `use POSIX` or a `sysctl` call to that path fails at once, on any machine, with no
  timing flakiness.
- **A benchmark script** (`tests/bench_guard.sh`, not part of the normal run, run under
  `heavy -w 1`): 200 calls over a sample of the corpus, prints p50/p95 per path and compares them
  to the table above; run before each release and after any change to the guard.
- The guard logs its own duration in each decision record; `heavy report guard` shows the
  real distribution from daily use.

### 5.6 Compatibility and migration

- `heavy [-w N] <seconds> <command>`, `--status`, `--urgent [TIME|off]`, every existing
  environment variable and every exit code keep their meaning. The existing test suite must pass
  unchanged at every phase; new behaviour gets new tests.
- Two behaviour changes are deliberate and called out in the release notes: a job starts up to
  2 s sooner (no swap sample), and `HEAVY_HELD` must be authentic. `HEAVY_SWAP_SAMPLE` is accepted
  and ignored (the swap-out rate replaces it) for one release.
- `install.sh` links `heavy-guard`, `lib/` and `share/` alongside the existing items; `--check`
  covers them. It does not install the plugin and does not edit any settings file. Rejected:
  editing `~/.claude/settings.json` automatically (it is the person's file, other tools edit it,
  and a JSON merge without `jq` risks damage).
- The guard is enabled only by installing the plugin (packaging.md); nothing changes for anyone who
  does not. It starts in observe mode, so installing it cannot block work.
- Rollback: `claude plugin disable heavy-guard@machine-tools` (or uninstall). The rest is inert
  without it.
- The hand-edited settings snippet stays documented as a fallback (packaging.md, option b): the
  same `run-guard` shim, called by absolute path.

GitHub Copilot CLI wiring is designed in guard-hook.md section 5 and deferred (decision 8).

## 6. Feature decisions in one place

Each line: the pick, then the rejected alternative. Details are in the feature files.

1. **The guard observes first; enforcement is a deny with a teaching message, switched on by the
   person**, not a transparent rewrite and not an ask. Rewrite hides the queue's exit codes 75 and
   142 from an agent that did not ask for them, does not fit inside the Bash tool's own timeout for
   queued jobs, and needs a correct shell re-serialiser for compound commands; ask interrupts the
   person. Rewrite is an opt-in mode for single simple commands only. (guard-hook.md)
2. **The guard is an opt-in plugin that carries only wiring** and runs the installed
   `heavy-guard`, rather than a hand-edited settings snippet, managed settings, per-repo settings,
   or a plugin with its own copy of the classifier. (packaging.md)
3. **Unknown commands pass and are logged**, rather than denied or asked. (classifier.md)
4. **Package installs are their own class, `install`**, rather than `heavy` or `light`.
   (classifier.md)
5. **Rules files are line-based** (`verdict [options] pattern`), rather than JSON, which needs a
   module on the hot path, or Perl, which would execute repo-supplied code. (classifier.md)
6. **Repo rules can only tighten until trusted by content hash**, rather than being trusted by
   location or ignored. (classifier.md)
7. **The log stores command shapes, never arguments**; an opt-in redacted mode exists for
   debugging, a full mode does not. (decisions-log.md)
8. **One cached probe snapshot with a swap-out counter**, rather than per-gate spawns and a sleep.
   (machine-probes.md)
9. **Thermal state from `notifyutil`**, rather than a compiled helper or `osascript` on every
   check. (machine-probes.md)
10. **Memory: monitor first, then reserve from data.** No default reservation; every job's peak is
    recorded per class and `heavy suggest-memory` proposes defaults. Enforcement stays opt-in
    group termination by the sampler, not `taskpolicy -m`, which was measured not to cover
    children or an `exec`. (machine-probes.md)
11. **Battery: halve the units on battery, hold new jobs below 20% charge until AC returns**, rather
    than ignoring the battery or waiting for AC. (machine-probes.md)
12. **Keep `nice 10`; offer `taskpolicy -b` only as `--background`**, since it ran a CPU-bound
    loop 5.6 times slower. (machine-probes.md)
13. **Subagent launches are logged, not gated**, with a stated criterion for building the gate.
    (guard-hook.md)
14. **Containers: classify the client command, record labels and compose projects, bound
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
- **Cut: a "full" command mode in the log.** Shapes, or redacted text when opted in, are enough to
  tune the classifier; full text would make the log a place where tokens collect.
- **Deferred: the subagent-launch gate**, until launch logging meets the criterion in
  guard-hook.md section 6.
- **Deferred, not scheduled: the GitHub Copilot CLI adapter.** Designed (guard-hook.md section 5),
  so the agent-agnostic core does not block it.
- **Deferred: transparent rewrite beyond single simple commands** (needs a shell re-serialiser and
  agent-side verification of `modifiedArgs`, U3).
- **Deferred: injecting `-Xmx`, `MAVEN_OPTS`, `NODE_OPTIONS`**: it changes how builds behave;
  advice in deny messages only.
- **Deferred: adapters for other agents** (Cursor, Gemini CLI, OpenAI Codex CLI, Cline). The core
  is agent-agnostic. Cursor appears to document `beforeShellExecution`/`preToolUse` hooks with decisions
  (https://cursor.com/docs/agent/hooks, reported by a search, not read first-hand); the others are UNVERIFIED.
- **Deferred: Makefile target analysis.** `make` is heavy unless a rule says otherwise.

### Additional proposals (not on the original list)

- **Long-lived commands as their own verdict, `service`.** Dev servers, watch modes
  (`vitest` without `run`, `tsc --watch`, `jest --watch`), emulators, `docker compose up` never
  end. They are the most common source of leftover processes. The guard requires them to be
  wrapped with a time limit and run in the background; watch modes get the one-shot form
  (`vitest run`). This is the cheapest high-value addition.
- **A record of every shell call's duration** (`calls.jsonl`), which is the only way to measure
  false negatives, and doubles as the guard's heartbeat.
- **`heavy doctor`**: checks the install, the plugin and its wiring, probe health (including the
  thermal name cross-check), state permissions, the last guard error, and sessions whose shell
  calls left no guard records. One command to answer "is the guard actually on?".

## 7. Phases

Each phase is shippable on its own and leaves the tools better than before.

### Phase 0: fix what is broken today (small, ships first)

Scope: status and tickets escape newlines and control characters in commands (show `\n`); state
directory and files created 0700/0600 (and existing ones tightened on first run); one batched
`sysctl` per poll; probe failures print a warning instead of passing silently. No new features.
Tests: a multi-line command in a unit file shows as one line in `--status`; directory modes after
a run; a stub `sysctl` that fails the pressure key produces the warning and the job still runs.
Risk: low. Existing suite unchanged.

### Phase 1: classifier, observe-mode guard as a plugin, decisions log

Scope: `Heavy::Shell`, `Heavy::Classify` (including the `install` class), `Heavy::Rules` with the
built-in rules file; `heavy classify [--cwd DIR] -- '<command>'`; `heavy check-rules`;
`heavy trust`; `heavy-guard --agent claude` in observe mode (and the enforce mode, off);
`heavy guard report`, `heavy guard enforce`, `heavy guard observe`; `Heavy::Log` writer with
command shapes, the keyed hash, rotation, `heavy log`; the calls log (start record on every call,
end record from the async post hook); `heavy --quick`; the plugin (`plugin/`, marketplace file,
shim); `install.sh` links; `heavy doctor` (install, plugin, heartbeat parts).
Tests: the classifier corpus (hundreds of rows, one Perl process, under 2 s); guard golden tests
(stdin JSON in, stdout JSON and exit code out) for observe, enforce, pass, malformed input,
missing module (fail open); shim tests; `claude plugin validate`; the deterministic hot-path test
(5.5); log concurrency test (20 writers x 200 records, every line parses); rotation under
concurrent writers; shape extraction table test; `guard report` golden output from fixture logs.
Risk: low by construction: observe mode cannot block anything. The switch to enforce is a separate,
explicit act after a week of data (guard-hook.md section 2).

### Phase 2: heavy core: probe layer, authentic nesting, job events, memory monitoring

Scope: `Heavy::Probe` (snapshot cache, swap-out rate, thermal, battery and low-power mode,
hysteresis state); gates use it; thermal gate; battery policy; `HEAVY_HELD` leases; job
lifecycle events (`job.queued`, `job.wait`, `job.start`, `job.end` with CPU time, peak memory and
class, `job.timeout`, `job.giveup`); the always-on memory sampler; `heavy explain <job>`;
`HEAVY_SESSION`/`HEAVY_JOB` exported; `mine` reads `HEAVY_SESSION`; subagent-launch logging
(machine state at each launch, and the follow-up join in `heavy report launches`).
Tests: stubbed `sysctl`/`vm_stat`/`notifyutil`/`pmset` via `HEAVY_SYSCTL`, `HEAVY_VM_STAT`,
`HEAVY_NOTIFYUTIL`, `HEAVY_PMSET` (the existing pattern) with recorded outputs; swap-out rate
from two stubbed snapshots; hysteresis sequences; battery policy sequences; forged, legacy and
genuine `HEAVY_HELD`; job start latency (no sleep) asserted by counting stub invocations rather than
timing; sampler with a stub `ps`; launch-log golden tests.
Risk: a mistaken probe parse gates everything. Mitigation: recorded fixtures from real output,
and fail-open per probe with loud warnings.

### Phase 3: memory reservations from data

Scope: `heavy suggest-memory` (needs phase 2 data: at least the "enough data" rule in
machine-probes.md section 6), `-m SIZE` admission by available memory, class defaults written by
the person into rules files (`-m` option in a rule), `res.exceeded`, opt-in `--mem-hard`,
`heavy report mem`. `-m` given explicitly is accounted from phase 2 on; this phase adds the
admission check and defaults.
Tests: admission arithmetic with stubbed memory and stubbed lease files; release on kill -9 (lock
dropped); `suggest-memory` golden output from fixture logs (too few samples, enough samples,
skewed distributions); one real test that a job allocating 200 MB under `-m 100M` is reported
(and with `--mem-hard`, terminated).
Risk: reservations make jobs wait for nothing. Mitigation: defaults come only from observed peaks,
and only when the person writes them.

### Phase 4: containers

Scope: container verdicts, labels and compose-project recording, `--hold-container`, container
VMs in `--status`, `mine --containers`.
Tests: classifier rows; argument injection golden tests; a stub `docker` executable recording
its calls for `--hold-container` and the sweep. One manual check with a real runtime (U7, U9).
Risk: runtime CLI differences. Mitigation: only flags common to Docker and Podman.

### Phase 5 (conditional): subagent-launch gate

Built only when the launch log meets the criterion in guard-hook.md section 6. Scope as designed
there: calm/busy with hysteresis, short hold, deny with retry hint, burst budget, exemptions,
observe mode first.

### Deferred, not scheduled: GitHub Copilot CLI adapter

Scope when scheduled: `--agent copilot` input/output, `sessionStart` session map, ancestor-based
session lookup in `heavy` and `mine`, wiring file. First task: capture real `preToolUse`
payloads for `bash` and `task` with a logging-only hook (settles U1, U2) and commit them as
fixtures. Tests: golden tests from the captures; every internal error path exits 0 (Copilot denies
on other non-zero exits).

## 8. Proposed GitHub issues

Titles and scope; not created.

1. **heavy: escape control characters in unit files, tickets and --status** — a job whose command
   contains newlines prints as many lines in `--status`; store and show `\n`. Phase 0.
2. **heavy: create state 0700/0600 and tighten existing state** — command lines can carry
   secrets; the slot directory is 0755 and files 0644 today. Phase 0.
3. **heavy: read all gate values with one sysctl call; warn when a probe fails** — today 6 to 8
   spawns per poll, and a failed pressure or memory probe silently opens its gate. Phase 0.
4. **Shell parser and command classifier with a table-driven corpus** — `Heavy::Shell`,
   `Heavy::Classify`, built-in rules including the `install` class, `heavy classify`,
   `tests/classifier/corpus.tsv`. Phase 1.
5. **Rules files: user and repo layers, trust by content hash, heavy check-rules** — format and
   trust model per classifier.md. Phase 1.
6. **Decisions log: shape-only records, keyed hash, rotation, heavy log** — per
   decisions-log.md; redacted mode opt-in, no full mode. Phase 1.
7. **heavy-guard for Claude Code in observe mode** — adapter, would-deny records with the exact
   wrapped command, enforce mode present but off, fail-open, hot-path test. Phase 1.
8. **heavy-guard plugin: marketplace file, wiring-only plugin, shim** — per packaging.md, with
   `claude plugin validate` in the tests. Phase 1.
9. **heavy guard report / enforce / observe** — what would have been denied by rule, session and
   class; false-positive review; the explicit switch and its evidence checklist. Phase 1.
10. **heavy --quick: audited escape hatch for small runs** — capped limit, misuse detection, rate
    limit. Phase 1.
11. **Calls log and false-negative report** — start record on every call, async end record,
    `heavy report fn`, corpus candidates. Phase 1.
12. **heavy doctor and the guard heartbeat check** — install, plugin, probes, permissions, sessions
    with shell calls but no guard records. Phase 1 (heartbeat), extended in phase 2 (probes).
13. **Probe layer: snapshot cache, swap-out rate, thermal gate, battery policy** — replaces the
    2 s swap sample. Phase 2.
14. **Authenticate HEAVY_HELD with lease files** — token, lock, ancestor check, legacy window.
    Phase 2.
15. **Job lifecycle events, always-on memory sampler, heavy explain** — peak memory per class
    in `job.end`. Phase 2.
16. **mine: attribute processes by HEAVY_SESSION too** — Phase 2.
17. **Subagent-launch logging and heavy report launches** — machine state at each launch, gate
    trips and queue give-ups in the following 10 minutes, the build criterion computed. Phase 2.
18. **heavy suggest-memory** — per-class median, p90, max of peak memory, the "enough data" rule,
    proposed rule lines. Phase 3.
19. **Per-job memory reservations: admission, res.exceeded, --mem-hard** — Phase 3.
20. **Container verdicts, labels, --hold-container, mine --containers** — Phase 4.
21. **Subagent-launch gate** — only when issue 17's criterion is met. Phase 5, conditional.
22. **GitHub Copilot CLI adapter** — deferred, not scheduled; payload capture first.

## 9. Decisions

Taken on 2026-12-07. Each with the reason in one line.

1. **Guard rollout: observe first.** The default mode is `observe`; `heavy guard enforce` is a
   separate, explicit act, never automatic. Why: a week of real calls shows the false positives
   before any agent is blocked by them.
2. **Package installs count as heavy work, in their own class `install`** (small width, a time
   limit, network-aware defaults). Why: they burn CPU and disk on extraction and native builds, but
   are short and mostly waiting on the network, so they need the queue without a large reservation.
3. **Battery: `halve` by default, hold new jobs below 20% until AC returns; `ignore|halve|wait`
   configurable; the power state is in every job and gate record.** Why: work keeps going unplugged at
   a visible, halved cost, and only a nearly empty battery stops new jobs; rejected `ignore` (drains
   and heats a laptop) and `wait` (stops all work when unplugged). (machine-probes.md section 4)
4. **Default memory reservation: none at first; monitor, then suggest.** Why: any default chosen
   now would be a guess; per-class peaks measured on this machine are not.
5. **Subagent-launch gate: not built now; launch logging ships, with a build criterion.** Why:
   the local cost of a subagent is the heavy jobs it starts, which already queue, so whether launches
   into a busy machine hurt is a question to measure before denying work; rejected building the
   gate now. (guard-hook.md section 6)
6. **The guard is an opt-in plugin; the core stays standalone; the "a repo can switch hooks off"
   risk is accepted and detected.** Why: only a plugin is opt-in, versioned and removable in one
   command; the tamper-proof alternative needs administrator rights (packaging.md).
7. **The log stores command shapes only; redacted text is opt-in; there is no full mode.** Why:
   the reports need the kind of command, not its arguments, and pattern redaction leaves every
   secret it does not recognise; rejected redacted text by default. What is lost (replaying exact
   commands) is covered by the opt-in mode and by lookup with `--cmd`. (decisions-log.md section 5)
8. **GitHub Copilot CLI support: later.** The adapter stays designed and the core agent-agnostic,
   but it is deferred and not scheduled. Why: one agent done well first; Copilot's payload
   details are still unverified and its fail-closed exit handling needs care.
