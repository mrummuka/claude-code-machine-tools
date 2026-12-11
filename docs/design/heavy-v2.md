# heavy v2: design

Status: proposal, not implemented. Date: 2026-12-07. Reconciled against `bin/heavy` @ 8a19dbb on 2026-12-10.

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

`heavy` today is a polite queue: it works for agents that remember to use it. Since 8a19dbb it
also measures each wrapped job against its declared width, throttles one that overruns, charges
nested calls to their job, and stops what a job leaves behind; none of that reaches a command
that is not wrapped. Agents forget, improvise, or do not know. v2 adds a **guard**: a small, fast hook executable, packaged as an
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
- **memory monitoring first**: the CPU sampler `heavy` already runs for every job also records
  its memory, every job's peak is logged per command class, and `heavy suggest-memory` proposes
  per-class reservations from that data; `-m` reservations are accounted next to the existing core
  units. Its sibling `heavy suggest-width` compares declared `-w` with measured cores;
- **subagent-launch logging** (the machine's state at each launch and what followed), with a
  measurable criterion for building a launch gate later;
- **container rules** that count container work as heavy and make leftovers findable;
- an **agent-agnostic core with thin adapters**: Claude Code now; GitHub Copilot CLI designed but
  deferred, not scheduled.

The core tools stay standalone: a person who installs `heavy` without the plugin gets no hooks and
sees no change apart from the fixes and new options.

After phase 0 (the open defects, including the nested-call forgery and the shared-daemon sweep
found in the current code, section 2.1), the first feature phase is the classifier, the
observe-mode guard as a plugin, and the log,
because that measures the largest gap (unwrapped heavy commands) without any risk of blocking
work, and produces the data every later step is tuned with.

## 2. What exists, and what is weak

`bin/heavy` @ 8a19dbb (Perl, 958 lines, macOS only). Line numbers below refer to that commit.

- **Queue** (unchanged since this design was first written): units are `flock(2)` locks on
  `slot<i>` files; one FIFO line of ticket files named `<rank>-<monotonic µs>-<pid>`; urgent rank
  per `CLAUDE_CODE_SESSION_ID`; gates on 1-minute load, Activity-Monitor-style memory in use,
  kernel memory pressure, and swap growth over a 2-second sample; `nice 10`; `SIGALRM` time limit;
  own process group with TERM then KILL; `--status`.
- **Measured width** (header lines 46-61, code 749-917). Every `HEAVY_SAMPLE` seconds (default 3)
  the wrapper runs one `ps -Ao pid=,ppid=,pgid=,time=,lstart=` and builds the job's tree: its
  process group, everything below its first process, and everything below any pid the sampler saw
  in the tree before (remembered with its start time, so a reused pid is not mistaken for it).
  Every fifth sample adds a `ps -E` scan for the `HEAVY_JOB` marker. CPU used since the last
  sample over the interval gives cores. Above `HEAVY_OVERRUN_FACTOR` (1.5) times the width,
  averaged over `HEAVY_OVERRUN_WINDOW` (10 s), it prints one report and `HEAVY_ENFORCE` acts:
  `throttle` (default; `SIGSTOP`/`SIGCONT` in cycles of `HEAVY_THROTTLE_PERIOD`, 0.5 s, the run
  share recomputed each sample, released at 1.1 times the width or less), `warn`, `kill` (TERM,
  KILL after `HEAVY_GRACE`, exit 76) or `off` (no sampling at all). While throttled, a helper in
  its own session continues the tree if the wrapper dies. Each sample rewrites
  `measure/<wrapper pid>` (`epoch cores width duty% state`); `--status` prints
  `measured X cores of N declared` under each job and, when the load is above the limit, names
  the jobs over their width.
- **Leases and nested calls** (header 62-67, code 271-326 and 526-604). Each job holds
  `lease/<job id>` locked for its life; the job id is `<wrapper pid>.<epoch>` and the file says
  `pid N, width W`. Its sub-units are `lease/<id>.s1` to `.s<W>`, and `<id>.q` is the waiters' lock.
  The job's environment carries `HEAVY_HELD=<wrapper pid>`, `HEAVY_LEASE=<id>` and
  `HEAVY_JOB=<id>`. A nested `heavy` (any positive number in `HEAVY_HELD`) takes K of the W
  sub-units, waiting up to `HEAVY_MAX_WAIT` (then exit 75), makes its own lease `<id>.n<pid>` for
  its children, takes no machine units, and runs no sampler and no sweep of its own (the outer
  job measures the whole tree). When `HEAVY_LEASE` names no live lease, it runs the command bare
  under its limit.
- **Sweep at the end of every job** (header 68-79, code 934-952): what is still in the group, in
  the remembered tree, or carries `HEAVY_JOB=<id>` gets CONT, TERM, then KILL after
  `HEAVY_GRACE`, with the note `N leftover processes stopped`. Marker-only members whose command
  line matches `HEAVY_KEEP` (default: programs under `/Applications`, `/System`, `/Library`, the
  system `bin` directories) are left alone. `HEAVY_SWEEP=off` disables it.
- **Exit codes**: 75 busy, 76 overran its width under `HEAVY_ENFORCE=kill`, 142 the limit fired,
  otherwise the job's own.
- **Costs**, measured 2026-12-10 in a scratch `HEAVY_DIR` at a machine load of about 4: a job of
  `sleep 10` cost the wrapper 0.17 s of CPU with the defaults and 0.05 s with
  `HEAVY_ENFORCE=off HEAVY_SWEEP=off`, so sampling plus the end sweep is about 1.2% of one core
  (the header states about 1.5%, and 55 ms of wall time for the sweep). Both runs took 12.1 s of
  wall time for a 10 s job: the 2 s swap sample is still there. At 900 processes the sampler's
  `ps` took 16 ms and the `ps -E` scan 32 ms (medians; the code's comments say 13 and 54 ms).

`bin/mine` sweeps a session's orphans by the inherited session id; it reads no `HEAVY_*`
variable. The existing hook (`junk-identity-guard.sh`) shows the house style for hooks: bash plus
`jq`, exit 2 to block.

Weak points found on 2026-12-07 and filed as issues #8 to #12; their state at 8a19dbb. Phase 0
fixes them:

1. **Every gate poll spawns 6 processes and sleeps 2 s** (#9, still true). `busy()` (608-621)
   calls `sysctl` once per key (load, pressure, memsize, swap twice), runs `vm_stat`, and sleeps
   `HEAVY_SWAP_SAMPLE` (2 s). One `sysctl` call with all keys takes 1.6 ms.
2. **Probe failures pass silently** (#10, still true). `pressure()` maps a failed `sysctl` to
   `normal` (153-156); `mem()` returning undef skips the memory gate (613-614).
3. **Nested calls are trusted** (#11, still true in a new form; finding F1 below).
4. **Multi-line commands break `--status`** (#12, still true). Unit files and tickets store
   `join(' ', @cmd)` verbatim (657, 706).
5. **State is world-readable** (#8, still true and wider). The new `lease/` and `measure/`
   directories are created the same way (134): 0755 directories, 0644 files, checked in a scratch
   `HEAVY_DIR`. Lease and measure files hold no command lines; slot and ticket files do.
6. **Ownership in `--status` only knows Claude Code** (still true: `top_processes` looks for a
   `claude` ancestor, 420).
7. **No record of anything** (partly addressed). While a job runs, its measure file and stderr
   notes (overrun, throttled time, leftovers) now say what happened; once it ends, nothing persists.

### 2.1 Findings about the current code

- **F1. A nested call is trusted on the strength of two environment variables.** `HEAVY_HELD`
  is checked only for being a positive number (533); `HEAVY_LEASE` only for naming a lease that
  is locked by someone (275-280). Nothing checks that the caller is in that lease's job. Three
  ways through, all reproduced in a scratch `HEAVY_DIR`: `HEAVY_HELD=1 heavy -w 4 10 <cmd>` with
  no lease ran bare with 0 units (536-542); an unrelated shell with `HEAVY_HELD=1
  HEAVY_LEASE=<another running job's id>` took that job's only sub-unit and ran outside its tree,
  so that job's sampler never saw its CPU; a third caller on the same lease then gave up with exit
  75, which is how a forged borrower starves a job's own nested calls. Lease ids are the file
  names in `lease/`. `tests/test_heavy.sh:478` asserts the bare-run fallback. Fix design: 5.3.
  Proposed action: update issue #11 with this.
- **F2. The sweep and the throttle act on daemons that other jobs share.** The header (78-79)
  says the sweep stops daemons a job started, naming the ssh ControlPersist master and the Gradle
  daemon. Gradle reuses a compatible daemon across builds of the same user, so job B of another
  session can be running in a daemon that job A started. A's end sweep (937-951) then kills B's
  build; while A is throttled, `signal_tree` (776) stops the daemon and stalls B; and B's work in
  it counts toward A's measured cores (829-840), so A is throttled for B's work. An ssh
  ControlMaster carries the other sessions' multiplexed connections the same way. `HEAVY_KEEP`
  does not help: it is applied only to members found by the marker alone (256), not to members the
  sampler remembered (940); for a daemon found by the marker alone, its default makes the outcome
  depend on where the JDK is installed (`/Library/Java` kept, Homebrew or SDKMAN killed). Container VMs started through `heavy`
  (`podman machine start`, `colima start`) are expected to be swept the same way when the start
  command returns (read from the code, not run: starting a VM on this machine was not worth it).
- **F3. Throttle safety gaps (low).** `signal_tree` sends STOP and CONT to the outside members of
  the last sample by pid (776), a list up to `HEAVY_SAMPLE` seconds old, without the start-time
  check the helper uses (797): a pid reused in that window would be stopped. If the helper cannot
  be forked, `start_deadman` returns silently (780-782) and throttling goes on (857) with nobody to
  continue the tree if the wrapper dies.
- **F4. Consequences for v2 (by design, not defects):**
  - The limit is wall time (`alarm`, 740), and stopped time counts: a throttled job gets less CPU
    within its limit, so its exit 142 may not be a hang. `heavy` prints the throttled seconds at
    the end (953); v2 logs them with `job.timeout` and `job.end`.
  - The sampler misses processes that start and end between two samples (documented, 58-61), so
    memory peaks of short-lived compilers are missed too; its first sample comes `HEAVY_SAMPLE`
    seconds after the start (771), so a job under 3 s is never measured; container VM CPU is not
    in the job's tree (containers.md section 1).
  - `HEAVY_ENFORCE=off` turns measurement off entirely (757, 892), so such jobs will have no
    memory data either.
  - `HEAVY_DIR`, `HEAVY_UNITS`, `HEAVY_MAX_LOAD`, `HEAVY_MAX_MEM` and `HEAVY_ENFORCE` are read from
    the caller's environment (96-127): `HEAVY_DIR=/tmp/q heavy ...` is a private queue of one,
    and `HEAVY_ENFORCE=off` an unmeasured job. The tests need them, so `heavy` keeps them; the
    guard treats them (5.2).
  - Nested jobs are invisible in `--status`, which reads only machine units (368-404).
  - No v2 state may use a blocking lock that a process inside a job's tree can hold, because the
    throttle stops that process for up to half a second per cycle with the lock held. The v2
    design already complies: log rotation takes `rotate.lock` non-blocking, and the probe cache and
    gate state are replaced by rename. A lock outside heavy (a Gradle cache lock, `index.lock`)
    held by a throttled process delays others by at most a stop phase per cycle; accepted.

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
| The sampler's `ps -Ao pid=,ppid=,pgid=,time=,lstart=`, with and without `,rss=` (900 processes, 2026-12-10) | 16 ms either way | 20 runs each, medians |
| The sweep's `ps -Aww -E -o pid=,pgid=,stat=,command=` (same day) | 32 ms | 5 runs, median |
| Wrapper CPU over a 10 s idle job: defaults / `HEAVY_ENFORCE=off HEAVY_SWEEP=off` (same day) | 0.17 / 0.05 s | `/usr/bin/time -p`, scratch `HEAVY_DIR` |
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
     heavy suggest-memory, heavy suggest-width, heavy check-rules, heavy trust, heavy doctor
     existing: leases charge nested calls, the sampler measures and throttles, the sweep ends leftovers
     new: nested calls authenticated against the lease; the same sampler also records memory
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
- **`Heavy::Job`**: the sampler, throttle, helper and sweep that `bin/heavy` has today, moved out
  first with no change in behaviour (the existing tests pass unchanged), then extended with memory
  (machine-probes.md section 6) and log events.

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
| Leases of running jobs (exist: `<job id>`, sub-units `<id>.s<i>`, waiters' lock `<id>.q`, nested leases `<id>.n<pid>`); v2 adds `pgid` and the memory reservation to the lease line | `$HEAVY_DIR/lease/` | as above | 0600 (0644 today) |
| What the sampler last measured (exists: `measure/<wrapper pid>`, one line); v2 appends current and peak memory | `$HEAVY_DIR/measure/` | as above | 0600 (0644 today) |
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

`heavy` already exports `HEAVY_JOB=<job id>` (`<wrapper pid>.<epoch>`, the lease's name) into
every job, for its sweep. v2 adds `HEAVY_SESSION=<key>`, so processes started through `heavy` are
attributable by `mine` even under agents that export nothing. `mine` learns to read
`HEAVY_SESSION` besides `CLAUDE_CODE_SESSION_ID` (a small change to `bin/mine` that keeps it
composable). Both share one blind spot: macOS shows no environment for Apple's own binaries. Urgency keys on the session key; the existing `urgent/<id>` files for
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
| Nested-call check fails (no live lease, or the caller is not in the lease's job) | queue for machine units like any job, except the legacy rule (5.3) | A forged or copied mark must not skip the queue (today it runs bare: F1) | `held.forged` in the log, one stderr line |
| The sampler's `ps` fails or prints nothing | open: that sample measures 0 cores and nothing is throttled | Measuring must never stop work | silent today; v2: `probe.error` with source `sampler`, and `measured: false` in `job.end` |
| The throttle's helper cannot be forked | v2: that job is not throttled; it is treated as `warn` | A stopped tree with nobody to continue it is worse than an overrun (today it is throttled anyway: F3) | stderr line; `job.overrun` with `action: warn-nohelper` |
| Launch logging error | open (the launch proceeds; logging never blocks) | Same reason as the guard | `guard.error` |

### 5.2 Threat model

The adversary is an agent that is not malicious but is lazy, forgetful and creative. It will find
bypasses by accident. It does not try to defeat a check it has been told about, but it will copy
any pattern that worked once. A determined user of the same account can always bypass everything
here (they own the files); that is out of scope.

| Bypass | Defence |
|---|---|
| Just running `mvn test` | observe mode: logged as `guard.would_deny` with the wrapped command; enforce mode: denied with that command as the message |
| `HEAVY_HELD=1 mvn test` or `HEAVY_HELD=1 heavy 600 mvn test` | the guard never counts `HEAVY_HELD` as a wrapper, and in front of `heavy` it makes the call not wrapped (an agent's tool call is never inside a job). `heavy` today runs the second form bare (F1); v2 queues it (5.3) |
| `HEAVY_HELD=1 HEAVY_LEASE=<another job's id> heavy ...` | today it borrows that job's units and runs unmeasured outside its tree (F1); v2 requires the caller to be in the lease's job (5.3); the guard treats it as not wrapped |
| `HEAVY_DIR=/tmp/q heavy ...`, `HEAVY_UNITS=`, `HEAVY_MAX_LOAD=`, `HEAVY_MAX_MEM=`, `HEAVY_ENFORCE=off` or `warn` as a prefix | `heavy` honours them (tests need them). The guard treats such a call as **not wrapped** (it leaves the shared queue or its checks) and logs the override; `HEAVY_SWEEP=off`, `HEAVY_KEEP`, `HEAVY_GRACE`, `HEAVY_MAX_WAIT` are accepted and logged (classifier.md section 3) |
| Declaring `-w 1` for a runner that uses every core | measured by the sampler that exists and throttled to one core; the guard adds advice when the runner's worker flag is missing (guard-hook.md section 3) |
| Escaping the job's tree (`setsid`, double fork, `nohup ... &`) | the marker scan finds it within five samples (15 s) and at the end; Apple's own binaries show no environment and escape the marker; processes that start and end between samples escape measurement. Accepted and documented |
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

### 5.3 Authenticating nested calls

What 8a19dbb trusts (F1): `HEAVY_HELD` only as a flag (any positive number), and `HEAVY_LEASE` as
the name of a lease that someone holds locked. Nothing relates the caller to that lease's job,
and without a live lease the command runs bare. The lease files and the charging of nested calls
against them stay as built. v2 changes only what is accepted:

- The lease line gains the job's process group: `pid <wrapper>, width W, pgid P` (and the memory
  reservation, machine-probes.md section 6).
- A nested `heavy` accepts `HEAVY_LEASE` only if the lease is live (its lock is held) **and** the
  lease's `pid` is one of the caller's ancestors or the caller is in process group `P`. One
  `ps -Ao pid=,ppid=,pgid=` on the nested path only (under the 16 ms measured for the sampler's
  wider `ps`). Then it charges the lease as today and logs `held.nested`.
- Otherwise it logs `held.forged` with the reason (`no live lease`, `not in the job`), prints one
  line, and queues for machine units like any job. (Built in phase 1: the test that asserted the
  bare run, `tests/test_heavy.sh:478` at the time, was replaced by the forged-mark cases.)
- Legacy rule, for one release: no live lease, but `HEAVY_HELD` names a live ancestor whose command
  is `heavy` (an outer `heavy` older than 8a19dbb that is still running during an upgrade). Then it
  runs under its limit as 8a19dbb does and logs `held.legacy`. Without that, a nested call would
  wait on units its own parent holds until `HEAVY_MAX_WAIT`. This also covers the earlier draft's
  `held.degraded` case, which is dropped.
- No token. The earlier draft's 128-bit token guarded against pid reuse and copied environments.
  The lock already ties the lease to a live holder (the kernel drops it when the holder dies, so
  the pid in a live lease cannot have been reused), and the ancestry test rejects a copied
  environment.
- Known gap: a process that left the job's tree (`setsid`, reparented to launchd) and then calls
  `heavy` is refused, queues on units its own job holds, and gives up with exit 75 unless the job
  ends first. Rare (a daemon that calls `heavy`); `held.forged` makes it visible.

The ancestor test is what stops an agent typing the variables. A same-user process that starts
its work under a genuine `heavy` ancestor passes it; that is out of scope (5.2).

### 5.4 The sanctioned escape hatch: `--quick`

Some runs of heavy tools are small: one test file, one test case, `pytest --lf` after a fix. The
working rule many users already follow is that a single test file under about 30 seconds needs
no unit, only a time limit.

`heavy --quick <seconds> <command>` runs the command with no units and no waiting, at nice 10, in
its own process group, with the time limit capped at `HEAVY_QUICK_MAX` (default 120 s). It is a
width-1 job in every other respect: the existing sampler measures it and `HEAVY_ENFORCE` holds it
to one core, and the end sweep runs (about 55 ms, on a run of seconds). It is logged as
`job.quick`. After the run, if it used more than 30 s of wall time or more than 1.5 cores on
average (the sampler's CPU total over the wall time; Perl's `times` when it ended before the first
sample), it logs `quick.misuse` and prints "this was not quick: next time use heavy -w N ...". The guard accepts `heavy --quick` for verdicts `quick` and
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
| `heavy` job start on an idle machine | 40 ms overhead | today at least 2 s (the swap sample; a 10 s job measured 12.1 s). One probe snapshot, no sleep |
| `heavy` job end | about 55 ms (exists, unchanged) | the sweep's `ps -E` scan (32 ms measured) and signalling; `HEAVY_SWEEP=off` skips it |
| `heavy --status` | about 1.3 s (unchanged) | dominated by `top -l 2 -s 1`, which is needed for a current CPU figure |
| Sampler of a running job (exists; v2 adds memory to it) | about 1.2 to 1.5% of one core, unchanged by v2 | one `ps` every 3 s and a `ps -E` every fifth sample (section 2); the RSS column costs nothing measurable (16 ms with or without it). The earlier draft's second sampler (one `ps` every 10 s) is dropped |

Neither the sampler nor the sweep is on the guard's path or the probe layer's: the guard never
starts `heavy`, and the probe snapshot uses `sysctl`, `vm_stat`, `notifyutil` and `pmset` only. Their
budgets above are unchanged. Nested calls run no sampler and no sweep (the outer job covers the
tree), so a pre-push hook that calls `heavy` pays the ancestry `ps` of 5.3, the loading of
`Heavy::Job` and, for its `held.nested` record, `Heavy::Log` (a few milliseconds), and nothing
more. What the job events add (phase 2, measured over 40 runs of `heavy 5 true`, warm and cold):
about 10 ms of wall time, nearly all of it `Heavy::Shape` and the classifier making the command
fields of `job.queued` and `job.end`. On a job that starts at once that work is done after the
command is released, beside it, and `job.queued` is written then with `t` set to the time the
ticket was taken, so the start is not delayed (0.6 ms measured) and the ten milliseconds are
only in the total of a job that lasts less than about that. A job that has to wait writes
`job.queued` before its first `job.wait`, so a heavy that gives up loads the log and the
classifier too. `heavy --status` and a heavy that only classifies load none of the job side.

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
  2 s sooner (no swap sample), and a nested call must be in the job whose lease it names (5.3; a
  nested call without a live lease queues instead of running bare). `HEAVY_SWAP_SAMPLE` is accepted
  and ignored (the swap-out rate replaces it) for one release.
- Exit 76 keeps its meaning, "heavy ended the job for exceeding what it declared", and gains a
  second cause: memory under `--mem-hard` (machine-probes.md section 6). The stderr line and the
  log say which.
- `HEAVY_ENFORCE=off` keeps meaning "no measuring at all", so such jobs record no memory either
  (`measured: false`); `--mem-hard` with `HEAVY_ENFORCE=off` is a usage error (exit 2).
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
    recorded per class by the CPU sampler that already exists (one sampler, one tree walk), and
    `heavy suggest-memory` proposes defaults. Enforcement stays opt-in termination of the job's
    tree through the existing `kill` path (exit 76), not `taskpolicy -m`, which was measured not to
    cover children or an `exec`. (machine-probes.md)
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
  (`vitest --watch`, `tsc --watch`, `jest --watch`), emulators, `docker compose up` never
  end. They are the most common source of leftover processes. The guard requires them to be
  wrapped with a time limit and run in the background; watch modes get the one-shot form
  (`vitest run`). This is the cheapest high-value addition.
- **A record of every shell call's duration** (`calls.jsonl`), which is the only way to measure
  false negatives, and doubles as the guard's heartbeat.
- **`heavy suggest-width`**, the sibling of `suggest-memory`: per class, declared `-w` against
  the cores the sampler measured, a proposed width and runner flag, and where the classifier's
  built-in width hint is off by a unit or more (decisions-log.md section 6). The measurement
  exists already; only the logging and the report are new.
- **`heavy doctor`**: checks the install, the plugin and its wiring, probe health (including the
  thermal name cross-check), state permissions, the last guard error, and sessions whose shell
  calls left no guard records. One command to answer "is the guard actually on?".

## 7. Phases

Each phase is shippable on its own and leaves the tools better than before.

### Phase 0: fix what is broken today (small, ships first)

Scope: the open issues #8 to #12 and the findings F2 and F3 (section 2.1). Status and tickets
escape newlines and control characters in commands (show `\n`); state directories (including
`lease/` and `measure/`) and files created 0700/0600, existing ones tightened on first run; one
batched `sysctl` per poll; probe failures print a warning instead of passing silently; nested
calls authenticated against the lease (5.3; moved here from phase 2, since the leases now exist
and the fix is small); `HEAVY_KEEP` applied to every member outside the job's group, with defaults
for shared daemons; throttle signals checked by start time, and no throttle without its helper.
No new features.
Tests: a multi-line command in a unit file shows as one line in `--status`; directory modes after
a run; a stub `sysctl` that fails the pressure key produces the warning and the job still runs;
forged `HEAVY_HELD` without a lease, a foreign live lease, and genuine nesting (the bare-run test at
`tests/test_heavy.sh:478` is replaced); a kept daemon that left the group survives the sweep and
is neither stopped nor counted by the throttle.
Risk: low. Existing suite unchanged apart from the replaced nested-call test.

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

### Phase 2: heavy core: probe layer, job events, memory from the existing sampler

Scope: `Heavy::Probe` (snapshot cache, swap-out rate, thermal, battery and low-power mode,
hysteresis state); gates use it; thermal gate; battery policy; `Heavy::Job` (the existing
sampler, throttle and sweep moved out unchanged, then extended); job lifecycle events
(`job.queued`, `job.wait`, `job.start`, `job.overrun`, `job.throttle`, `job.end` with tree CPU,
measured cores, throttled time, leftovers, peak memory and class, `job.timeout`, `job.giveup`) and
nested-call events (`held.*`); memory (RSS) added to the existing sampler, first sample after 1 s;
nested jobs shown in `--status`; `heavy explain <job>`; `HEAVY_SESSION` exported; `mine` reads
`HEAVY_SESSION`; subagent-launch logging (machine state at each launch, and the follow-up join
in `heavy report launches`).
Tests: stubbed `sysctl`/`vm_stat`/`notifyutil`/`pmset`/`ps` via `HEAVY_SYSCTL`, `HEAVY_VM_STAT`,
`HEAVY_NOTIFYUTIL`, `HEAVY_PMSET`, `HEAVY_PS` (the existing pattern) with recorded outputs;
swap-out rate from two stubbed snapshots; hysteresis sequences; battery policy sequences; job
start latency (no sleep) asserted by counting stub invocations rather than timing; RSS summed over
the same tree the CPU figure uses; overrun and throttle events from the existing throttle tests;
launch-log golden tests.
Risk: a mistaken probe parse gates everything. Mitigation: recorded fixtures from real output,
and fail-open per probe with loud warnings.

### Phase 3: suggestions and memory reservations from data

Scope: `heavy suggest-memory` and `heavy suggest-width` (both need phase 2 data: the "enough
data" rule in machine-probes.md section 6), `heavy report width`, the guard's width advice
backed by measured data, `-m SIZE` admission by available memory, class defaults written by the
person into rules files (`-m` and `-w` options in a rule), `res.exceeded`, opt-in `--mem-hard`
(through the existing `kill` path, exit 76), `heavy report mem`. `-m` given explicitly is
accounted from phase 2 on; this phase adds the admission check and defaults.
Tests: admission arithmetic with stubbed memory and stubbed lease and measure files; release on
kill -9 (lock dropped); `suggest-memory` and `suggest-width` golden output from fixture logs (too
few samples, enough samples, skewed distributions, throttled jobs counted by their unthrottled
estimate); one real test that a job allocating 200 MB under `-m 100M` is reported (and with
`--mem-hard`, ended with exit 76).
Risk: reservations make jobs wait for nothing. Mitigation: defaults come only from observed peaks,
and only when the person writes them.

### Phase 4: containers

Scope: container verdicts, labels and compose-project recording, `--hold-container`, container
VMs in `--status`, container jobs marked "not measurable" there (the sampler cannot see VM CPU),
`mine --containers`.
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

Titles and scope. Rows 1 to 5 are open GitHub issues (#8 to #12, all still true at 8a19dbb);
the rest are not created. Renumbered on 2026-12-10: the earlier draft's issue 14 (authenticate
`HEAVY_HELD`) became row 5 and moved to phase 0, rows 6, 7 and 22 are new, and the memory
sampler row now extends the existing sampler.

1. **#12 heavy --status garbles output when a job's command contains a newline** — store and show
   `\n`. Phase 0.
2. **#8 heavy: state directory and files are world-readable** — create 0700/0600 and tighten
   existing state; covers the new `lease/` and `measure/` directories too. Phase 0.
3. **#9 heavy: every gate poll spawns 6 processes and sleeps 2 s** — phase 0 batches the
   `sysctl` calls; the sleep goes with the probe layer (row 17), which closes #9.
4. **#10 heavy: a failed memory or pressure probe silently switches that gate off** — Phase 0.
5. **#11 heavy: HEAVY_HELD can be forged by any process to skip the queue** — still true, and
   `HEAVY_LEASE` adds two forms (F1). Fix per 5.3: live lease plus ancestor or process-group
   check, no bare run, legacy window, no token. Proposed: comment on #11 with F1. Phase 0.
6. **heavy: the sweep and the throttle stop daemons that other jobs share** (new, F2) — apply
   `HEAVY_KEEP` to every member outside the job's group, not only to marker-only ones; kept
   processes are neither swept, stopped nor counted; add defaults for the Gradle daemon, the ssh
   multiplexing master and container VM hosts (`krunkit`, `vfkit`, `limactl`, `qemu-system-*`);
   document `HEAVY_SWEEP=off` for VM starts until then. Phase 0.
7. **heavy: throttle signals stale pids, and throttles without its helper** (new, F3, low) —
   check start times before STOP/CONT of outside members; fall back to `warn` when the helper
   cannot be forked. Phase 0.
8. **Shell parser and command classifier with a table-driven corpus** — `Heavy::Shell`,
   `Heavy::Classify`, built-in rules including the `install` class, `heavy classify`, wrapper
   recognition with every `-w` spelling and the `HEAVY_*` override rules,
   `tests/classifier/corpus.tsv`. Phase 1.
9. **Rules files: user and repo layers, trust by content hash, heavy check-rules** — format and
   trust model per classifier.md. Phase 1.
10. **Decisions log: shape-only records, keyed hash, rotation, heavy log** — per
    decisions-log.md; redacted mode opt-in, no full mode. Phase 1.
11. **heavy-guard for Claude Code in observe mode** — adapter, would-deny records with the exact
    wrapped command, enforce mode present but off, fail-open, hot-path test, runner-flag advice
    for wrapped calls. Phase 1.
12. **heavy-guard plugin: marketplace file, wiring-only plugin, shim** — per packaging.md, with
    `claude plugin validate` in the tests. Phase 1.
13. **heavy guard report / enforce / observe** — what would have been denied by rule, session and
    class; false-positive review; the explicit switch and its evidence checklist. Phase 1.
14. **heavy --quick: audited escape hatch for small runs** — capped limit, width 1 under the
    existing sampler, misuse detection, rate limit. Phase 1.
15. **Calls log and false-negative report** — start record on every call, async end record,
    `heavy report fn`, corpus candidates. Phase 1.
16. **heavy doctor and the guard heartbeat check** — install, plugin, probes, permissions, sessions
    with shell calls but no guard records. Phase 1 (heartbeat), extended in phase 2 (probes).
17. **Probe layer: snapshot cache, swap-out rate, thermal gate, battery policy** — replaces the
    2 s swap sample; closes #9. Phase 2.
18. **Move the sampler, throttle and sweep into Heavy::Job; job lifecycle and overrun events;
    memory from the same sampler; heavy explain** — no second sampler; RSS column added to the
    existing `ps`; first sample after 1 s; nested jobs in `--status`. Phase 2.
19. **mine: attribute processes by HEAVY_SESSION too** — Phase 2.
20. **Subagent-launch logging and heavy report launches** — machine state at each launch, gate
    trips and queue give-ups in the following 10 minutes, the build criterion computed. Phase 2.
21. **heavy suggest-memory** — per-class median, p90, max of peak memory, the "enough data" rule,
    proposed rule lines. Phase 3.
22. **heavy suggest-width and heavy report width** (new) — declared against measured cores per
    class, proposed `-w` and runner flag, classifier hints that are off. Phase 3.
23. **Per-job memory reservations: admission, res.exceeded, --mem-hard** — Phase 3.
24. **Container verdicts, labels, --hold-container, mine --containers** — Phase 4.
25. **Subagent-launch gate** — only when row 20's criterion is met. Phase 5, conditional.
26. **GitHub Copilot CLI adapter** — deferred, not scheduled; payload capture first.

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

The code of 2026-12-10 (8a19dbb) changes none of these decisions. One affects how decision 4 is
carried out: the always-on sampler it relies on is now the CPU sampler that exists, so memory is
recorded for every job except those run with `HEAVY_ENFORCE=off`, which measures nothing; those
jobs count as "no data" in `suggest-memory`.
