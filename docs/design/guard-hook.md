# heavy v2: the guard hook and agent adapters

Part of the [heavy v2 design](heavy-v2.md). Features 1 (automatic enforcement, observe first), 2 (GitHub
Copilot CLI, deferred), 3 (PreToolUse hook) and 5 (subagent launches: logging now, a gate later if
the data supports it). Packaging as a plugin is in [packaging.md](packaging.md). Protocol facts are listed with sources
in heavy-v2.md section 3.

## 1. What the guard does

`heavy-guard --agent <name> [--post]` reads one hook payload on stdin and writes the agent's
decision format on stdout. For a shell call:

1. Fast path: read stdin as raw text and append the call's start record (section 4); if the text
   does not match the prefilter regex (classifier.md section 6), exit 0 with no output. No JSON
   parse, no other file reads, no child processes.
2. Parse the JSON (`JSON::PP`), normalise through the adapter into
   `{agent, session, cwd, kind, command, background, timeout_ms, tool_use_id}`.
3. Classify the command (classifier.md).
4. Decide (section 3) and log one decision record (decisions-log.md).
5. Render the decision for the agent and exit.

For a subagent launch (`kind = launch`) the guard logs the launch with the machine's state
(section 6) and passes it.

Every step runs inside one `eval`; any error logs `guard.error` and exits 0 with no output
(fail open, heavy-v2.md 5.1).

## 2. Modes: observe first, enforce by choice

Set in `$HEAVY_CONFIG_DIR/guard.conf` (line format `key = value`), overridable per process by
`HEAVY_GUARD_MODE` for tests:

| Mode | Behaviour |
|---|---|
| `observe` (**default**) | never denies (but for the two self-protection refusals below, which hold in every mode) and never speaks to the agent; logs `guard.would_deny` with the verdict, the rule that matched, the command's shape and the exact wrapped command it would have suggested |
| `enforce` | denies `heavy`, `install` and `service` verdicts and unlimited `quick`, with the suggested command as the message; passes the rest |
| `rewrite-simple` | as `enforce`, except that a command line that is exactly one simple command (no list, pipe, substitution, redirection or background `&`) and whose wrapped form fits the agent's own tool timeout is rewritten instead of denied |
| `off` | exit 0 at once (keeps the plugin installed while debugging) |

Observe mode is silent on purpose: a hint to the agent would change its behaviour and spoil the
baseline the week of data is meant to measure. `observe_hint = yes` in `guard.conf` adds the
suggestion as `additionalContext` (a nudge, not a block) for those who want it.

The mode changes only through `heavy guard enforce`, `heavy guard observe` and `heavy guard off`,
run by the person. Each writes `guard.conf` atomically and logs `guard.mode` with the previous
mode. Nothing switches modes automatically. The guard refuses (in every mode, as a deny even in
observe) a Bash call that contains `heavy guard enforce|observe|off`: an agent does not change
its own guard. That is a speed bump, not a security boundary (heavy-v2.md 5.2).

### `heavy guard report`

```
heavy guard report [--since 7d] [--by rule|session|class|head] [--fp] [--json]
```

- **Summary**: matching calls, passes by verdict, would-denies (observe) or denies (enforce), and
  for each would-deny whether the agent later ran the wrapped form anyway.
- **By rule**: which built-in, user or repo rule produced each would-deny, with counts and the
  median duration of the commands it caught (from the calls log). A rule whose catches mostly
  finish in a few seconds is a false-positive candidate.
- **By session**: would-denies per session key and working directory, so one repo's habits stand
  out.
- **`--fp` (false-positive review)**: the would-denied commands that finished in under 10 s, grouped
  by shape, each with a proposed rule line (`quick ...` or `light ...`) to paste into the user rules
  after review. Also the reverse view: `unknown` and `light` calls that ran over 30 s (false-negative
  candidates, the same data as `heavy report fn`).
- **Readiness**: the evidence checklist below, each line marked met or not met.

### When to switch to enforce

`heavy guard report` prints these as a checklist. All should hold before `heavy guard enforce`:

1. At least 7 days of observe data, covering at least 3 different working days.
2. At least 200 matching calls and at least 30 would-denies (enough to have seen the common forms).
3. False-positive share at most 5%: would-denied commands that finished in under 10 s, after the
   person reviewed `--fp` and added rules for the real ones, divided by all would-denies.
4. No `guard.error` in the last 3 days, and guard latency within budget (section 4) at p95 over the
   whole period.
5. The suggested commands were valid: in at least 90% of would-denies that the agent later ran
   wrapped, the wrapped form was the guard's suggestion or equivalent (the classifier's width and
   limit hints were accepted, not edited away), and at most 10% of those jobs overran their width
   (`job.overrun`, which `heavy` measures already). A suggestion whose width the job then exceeds
   would slow every job it teaches through throttling.

The checklist advises; the person decides. Switching back is one command and takes effect at the
next shell call.

### Deny, rewrite or ask: the choice

**Deny with a teaching message (enforce mode).** The agent receives the reason and the exact
command to run, retries once, and from then on usually wraps on its own in that session. Costs one
extra tool round trip per first offence. Never changes what runs behind the agent's back. Works
identically in Claude Code (`permissionDecision: "deny"`) and Copilot CLI
(`permissionDecision: "deny"`).

**Transparent rewrite** (`updatedInput` in Claude Code, `modifiedArgs` in Copilot) was
considered for the default and rejected:

- Queued jobs can wait up to `HEAVY_MAX_WAIT` (900 s, longer when other jobs pass them) and then run for their limit. A foreground
  Bash call has its own timeout (milliseconds in `tool_input.timeout`; a rewrite would have to
  raise it or switch to `run_in_background`, which changes how the agent gets the output). A
  rewritten command that times out in the tool looks to the agent like its own command hung.
- The agent does not know it is in a queue, so it misreads exit 75 ("machine busy") and 142
  (time limit) as test failures.
- Wrapping a compound command correctly means re-serialising shell syntax. Wrapping only the
  heavy segments of `cd x && mvn test | tee log` changes pipe semantics in subtle ways; wrapping
  the whole line in `sh -c` changes quoting and the shell (zsh to sh).
- In Claude Code, `updatedInput` paired with `allow` skips the permission prompt; paired with
  nothing, auto mode can deny the changed call (docs). The guard would be granting permissions,
  which is not its job.
- Copilot's `modifiedArgs` shape for `bash` is undocumented (U3).

Rewrite is therefore limited to `rewrite-simple` and is opt-in. In that mode the guard returns
`updatedInput` with every original field copied and `command` replaced, with **no**
`permissionDecision` (so the agent's normal permission rules decide, and the rewrite never
grants anything), plus `additionalContext` telling the agent "this ran under heavy; exit 75
means the machine was busy, 142 the limit". If auto mode then denies the changed call, that is
logged as `guard.rewrite_denied` and the mode is not worth keeping on.

**Ask** shows a prompt to the person. Rejected as a default: the person is often not watching;
in Copilot autopilot `ask` acts as deny anyway. Used in one place only: commands the guard
cannot parse within its limits (too deep, too long) that also contain a heavy keyword get
`ask` in Claude Code interactive sessions when `ask_on_unparseable = yes` (default no; they are
otherwise passed and logged).

## 3. The decision table

This is the enforce-mode table. In observe mode every "deny" below is logged as
`guard.would_deny` with the same message and the call passes; the two refusals in the last two rows
apply in every mode.

| Verdict (summary) | Wrapped? | Decision |
|---|---|---|
| light, unknown | n/a | pass (unknown is logged) |
| quick | has a time limit or `heavy --quick` | pass |
| quick | no limit | deny: "add a time limit: `heavy --quick 120 <cmd>`" |
| heavy | `heavy` (not `--quick`) | pass; advice in `additionalContext` when the given `-w` is below the hint, or when the runner's worker flag is missing so the runner defaults to all cores (`heavy` would throttle it to `-w`: slower, not lighter). From phase 3 the hint is the measured one (`suggest-width`) when the class has enough data |
| any of the above | `heavy` with `HEAVY_DIR`, `HEAVY_UNITS`, `HEAVY_MAX_LOAD`, `HEAVY_MAX_MEM`, `HEAVY_HELD`, `HEAVY_LEASE` or `HEAVY_ENFORCE=off\|warn` set on the line | as not wrapped (the call leaves the shared queue or its checks); `overrides` logged. `HEAVY_SWEEP=off`, `HEAVY_KEEP`, `HEAVY_GRACE`, `HEAVY_MAX_WAIT` pass and are logged |
| heavy | `heavy --quick`, hint width 1 | pass (audited by `--quick` itself) |
| heavy | `heavy --quick`, hint width above 1 | deny: "this is not quick: `heavy -w 3 ...`" |
| heavy | no | deny with the wrapped form |
| install | `heavy` | pass |
| install | no | deny with the wrapped form (`heavy -w 1 600 npm ci`) |
| service | `heavy` and backgrounded (`run_in_background` true, or Copilot equivalent) | pass |
| service | otherwise | deny with the wrapped and backgrounded form; watch modes: deny with the one-shot form |
| any | `--quick` rate limit exceeded for this session | deny `--quick`, suggest the queue |
| command contains `heavy trust` | n/a | deny: "only a person runs this" |
| command contains `heavy guard enforce`, `observe` or `off` | n/a | deny: "only a person changes the guard's mode" |

### The deny message

It is the agent's only teacher, so it is concrete and short:

```
heavy: `mvn test` is a heavy job (Maven build, about 3 cores). Run it through the
machine's queue:

  heavy -w 3 1800 mvn -T 3 test

Run it with run_in_background: the queue can wait up to 15 min before the job starts, longer when other jobs pass it.
heavy measures it: above 3 cores it is slowed down to fit.
Exit 75 = the machine stayed busy (retry later), 142 = the 1800 s limit fired (a hang).
A single test class is quick: heavy --quick 300 mvn -Dtest=MyTest test
```

Rules for the message:

- The suggested command keeps the agent's own text for everything else on the line: for
  `cd app && mvn test | tee log` it suggests `cd app && heavy -w 3 1800 mvn -T 3 test | tee log`,
  editing only the heavy segment, by re-inserting `heavy ...` before the segment's first word in
  the original string (offsets come from the tokenizer). This is a suggestion the agent
  executes, so a rare imperfect edit costs a retry, not a wrong execution.
- Background advice when `wait budget + limit` exceeds the call's `timeout` (or the agent's
  default of 2 minutes when absent).
- Concurrency flags (`-T 3`, `--maxWorkers=3`, `-n 3`, `--workers=2`, `-j 3`) are suggested
  only when the original has none, so the job does not keep more cores busy than it reserved.
  Since `heavy` throttles a job above 1.5 times its width, a missing flag now costs the agent
  time, which the message says in one line.
- For Gradle, `--no-daemon` is always suggested: `heavy`'s end sweep stops a daemon the job
  started (heavy-v2.md, finding F2), so a daemon's warm-up is paid and then thrown away.
- `-m SIZE` appears only when the command's class has a reservation that the person set in a rules
  file (from `heavy suggest-memory`, machine-probes.md section 6). Until then, suggestions carry
  width and limit only.
- One line of why, at most three lines of options. No links, no essays.

## 4. Latency budget for the hook

Every shell call of every session passes through the guard, so the common path has a hard
budget: **p50 8 ms, p95 14 ms** on the design machine, including the plugin's `sh` shim of about
2 ms (packaging.md section 3; heavy-v2.md 5.5 has the measurements: a minimal Perl hook costs
about 4 ms; the existing bash+jq push guard costs 18 ms per call, and runs
in parallel, so the new guard is not on the critical path while that one stays).

Design choices that keep the common path cheap:

- Perl with only `strict` and `warnings` at start (about 1 ms together); no `POSIX`, no
  `Time::HiRes`, no `JSON::PP` before the prefilter has matched.
- The prefilter is one regex compiled from the cached `prefilter` file: one `open`, one
  `readline`.
- No state is read on the common path (no probe, no lock directory, no log reading).
- One write: the calls log's start record (below).
- Nothing of `heavy`'s job machinery runs here: the sampler (about 1.2 to 1.5% of a core per
  running job) and the end sweep (about 55 ms per job) belong to `heavy` processes, so they cost
  the guard nothing.

The calls log needs a start time for every shell call to compute durations, including the calls
the prefilter passes (that is where false negatives hide). Options:

- (a) The PreToolUse guard appends a small start record for every call: one `open` with
  `O_APPEND` and one `syswrite` of about 120 bytes (`tool_use_id`, time, session key, prefilter
  result, first word of the command), well under 1 ms; the time comes from Perl's built-in `time` (whole
  seconds, enough for a 30 s threshold), so `Time::HiRes` stays unloaded.
- (b) The async PostToolUse hook records only the end, and durations come from the agent's
  transcript. Fragile and agent-specific.

On this path the ids are taken from the raw text with anchored regexes (`"tool_use_id":"..."`,
`"session_id":"..."`; ids contain no quotes or escapes), so no JSON parser loads.

Pick (a). If phase 1 measurement shows the append above 0.5 ms at p95, the fallback is sampling:
record 1 in N non-matching calls and scale the counts in the report (a session still leaves
records, so the heartbeat check keeps working).

Is a resident daemon worth it? A long-running guard server would remove Perl start-up (3 ms)
but needs a socket, a supervisor, start-up ordering and its own failure handling, for 3 ms on a
call that already takes hundreds of milliseconds end to end. Rejected.

The `if` field in Claude Code (`"if": "Bash(mvn *)"`) could skip spawning the guard for most calls,
but it holds one rule per hook entry, is documented as best-effort, and would need dozens of
entries kept in sync with the rules files. Not used; revisit only if the guard misses its budget.

## 5. Adapters

### Claude Code (`--agent claude`)

Input: `tool_name` `Bash` (shell) or `Agent`/`Task` (launch); `tool_input.command`,
`tool_input.run_in_background`, `tool_input.timeout`; `session_id`; `cwd`; `tool_use_id`;
`agent_id`/`agent_type` (when the call comes from inside a subagent; logged, and recorded by
launch logging as `nested`).

Output:

- deny: exit 0, stdout `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"<message>"}}`.
  Exit 2 with stderr would also deny; JSON is chosen because it is the documented structured form
  and leaves stderr for diagnostics.
- pass with advice: exit 0, `{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"<note>"}}`
  with no `permissionDecision` (silence never approves; the person's rules still apply).
- pass: exit 0, no output.
- `--post`: reads the PostToolUse payload and appends the end record; always exits 0 silently.
  Wired with `"async": true` so it never delays the agent.

Session key: `claude:<session_id>`. The hook input's `session_id` is the same id that Bash
children see as `CLAUDE_CODE_SESSION_ID` (to be confirmed by a test in phase 1 that compares
them in a real session; if they ever differ, the env value is authoritative for `heavy`).

### GitHub Copilot CLI (`--agent copilot`): deferred, not scheduled

This adapter is designed so that the agent-agnostic core does not block it, but it is not in the
phase plan (heavy-v2.md, decision 8). Two facts matter whenever it is built, and also today: Copilot
CLI treats a hook exit other than 0 and 2 as a deny, and it reads the hooks of a repository's
`.claude/settings.json`, so a repo that wires a hook there for Claude Code also wires it for Copilot.

Input (camelCase form, user-level hook files): `toolName` `bash` (shell) or `task` (launch),
`toolArgs` (object or JSON string: both accepted; the command is taken from `command`, else the
first string field, and the raw shape is logged once per CLI version until fixtures exist, U1),
`sessionId`, `cwd`, `timestamp`. The PascalCase form (`tool_name: "Bash"`, `tool_input`) is
also accepted, because Copilot reads a repository's `.claude/settings.json` hooks too; the
adapter detects the dialect from the keys present, not only from `--agent`.

Output: one JSON object on stdout, exit 0:
`{"permissionDecision":"deny","permissionDecisionReason":"<message>"}`. Pass is empty output.

Differences that matter:

- **A non-zero exit other than 2 is a deny in Copilot** (fail closed). The guard's outer `eval`
  and an `END` block guarantee exit 0 on every internal error path; a test kills each stage with
  an injected error and checks the exit code.
- **Timeouts fail open** in both agents; a launch gate's hold (if one is ever built) must stay under
  the configured `timeoutSec` (30 s) with margin, so its hold is 20 s.
- **Session id is not known to child processes** (U2). The `sessionStart` event's handler writes
  `$HEAVY_STATE_DIR/sessions/copilot-<pid>` (pid of the nearest ancestor that is the Copilot CLI
  process, found with one `ps` walk) containing the session id; files older than 7 days whose pid
  is gone are removed by the next writer. `heavy` and `mine` look a session up by ancestor pid
  (heavy-v2.md 4.4).
- **No asynchronous hooks are documented** for Copilot, so its `postToolUse` handler delays the
  agent; it must stay under 20 ms (one backwards scan of at most 1 MiB and one append). If its phase
  measures more, the Copilot post handler writes only the end time and the report does the join.
- **Background shell commands**: whether Copilot has an equivalent of `run_in_background` is not
  documented; the deny message for Copilot omits background advice and suggests `&` with output
  to a log file plus `heavy --status` to watch, only for `service` verdicts.
- Copilot also offers `--deny-tool 'shell(mvn)'` style rules. They match command prefixes only,
  so they catch `mvn test` but not `cd x && mvn test` (UNVERIFIED for compound commands) and give no
  teaching message. Not used.

### Later adapters (not designed)

Cursor appears to document `beforeShellExecution` and `preToolUse` hooks with allow/deny decisions
(https://cursor.com/docs/agent/hooks; not read first-hand); Gemini CLI, OpenAI Codex CLI and Cline may have similar
hooks (UNVERIFIED). Each would be one more input/output pair in the adapter table; the core is
unchanged.

## 6. Subagent launches: logged now, gated only if the data says so

### Decision

Build **launch logging** now; build the **gate** only when the log meets the criterion below.
Rejected: building the gate now. Subagents mostly spend remote model time; their local cost is the
heavy jobs they start, and those already queue through `heavy`. A gate denies work the person asked
for, on a guess about what the subagent will do. Whether launches into a busy machine actually make
things worse is a measurable question, so it is measured first. Rejected: no logging at all, which
would leave the question open for good.

### Launch logging (phase 2)

The `Agent|Task` hook entry ships with the plugin in phase 1, where it records each launch without
machine state; phase 2 adds the probe fields and the report.

The plugin's `Agent|Task` hook runs the guard, which never holds or denies a launch. It appends one
`launch` record: session key, `agent_type`, whether the launcher is itself a subagent (`agent_id`
present), and the machine state from the probe snapshot (load, memory in use, pressure, swap-out
rate, thermal level, power, units in use, jobs waiting, jobs over their width and throttled (read
from the measure files `heavy` already writes, one small file per running job), and whether the
gates below would call the machine busy). Cost: a probe cache hit, a directory read, and one
append (budget in heavy-v2.md 5.5).

`heavy report launches [--since 14d]` joins each launch with what followed in the next 10 minutes,
machine-wide: `gate.busy` transitions, jobs that gave up with exit 75, and the longest queue wait
that started in that window. Attribution to the launched subagent is not attempted (its jobs carry
the parent session's key in Claude Code, as observed for Bash children); the comparison is between
launches made when the machine was busy and launches made when it was calm.

### Criterion for building the gate

Over at least 14 days and at least 40 logged launches, build the gate when both hold:

1. At least 20% of launches happened while the machine was busy (by the gate definitions below).
2. Launches made while busy were followed, within 10 minutes, by a job giving up (exit 75) or by a
   queue wait over 10 minutes at least twice as often as launches made while calm.

If either fails, launching into a busy machine is either rare or harmless, and the gate would cost
more than it saves. `heavy report launches` prints both numbers and the verdict.

### The gate, as it would be built (phase 5, conditional)

The rest of this section is the design for that later phase.

#### What a hook can and cannot do

- It can delay a launch by not returning (bounded by its timeout: 600 s default in Claude Code,
  30 s default in Copilot, both configurable) and then allow or deny.
- It cannot queue a launch for later or wake the agent when the machine becomes calm.
- Holding a hook blocks the agent's whole turn with only a spinner (`statusMessage` in Claude
  Code names the reason).
- `SubagentStart` (both agents) cannot block. PreToolUse on the launch tool can.
- Parallel launches in one turn arrive as separate hook calls, possibly concurrently (U4).

#### Hold, then deny

Hold for at most **20 s** while busy (polling the probe cache every 2 s), then **deny** with a
retry hint; the hook's timeout is raised to 30 s for that phase. Rejected: holding for minutes (a
frozen turn the person cannot tell from a hang, and a timeout that fails open would let the launch
through anyway). Rejected: entering the FIFO line with a ticket (a launch is not a job; it holds no
units while the subagent runs, and the jobs the subagent starts will queue on their own). Like the
shell guard, the gate would start in observe mode.

Deny message:

```
heavy: the machine is busy (memory pressure warn; 3 jobs waiting, oldest 6 min). Not starting a
subagent now: it would add jobs to a full queue. Retry in a few minutes, or do this step in this
session. `heavy --status` shows who holds the machine. Your session's own jobs hold 2 of 4 units.
```

#### "Calm", with hysteresis

The gate (and, from phase 2, the launch log's "busy" field) reads the probe snapshot (machine-probes.md) and the queue:

- **Busy** when any of: load above `HEAVY_MAX_LOAD`; memory in use above `HEAVY_MAX_MEM`;
  pressure not normal; swap-out rate above its threshold; thermal level 2 or more; 2 or more
  jobs waiting in line.
- **Calm** when all of: load below 75% of `HEAVY_MAX_LOAD`; memory in use 5 points below
  `HEAVY_MAX_MEM`; pressure normal; swap-out rate below half its threshold; thermal level 1 or
  less; at most 1 job waiting; and this has held for 60 s.
- Between the two: the previous state stands. The state and the time it was entered are kept in
  `$HEAVY_DIR/gate` (rewritten atomically by rename by whichever process notices a change), so
  every session sees one state and transitions are logged once (`gate.busy`, `gate.calm`).

#### Bursts

Several launches in one turn all see the same calm state and would all pass. A burst budget
limits this: a launch takes one of `HEAVY_LAUNCH_BURST` (default 2) slot files
`$HEAVY_DIR/launch/<n>` by creating it with `O_EXCL`, or by replacing one older than 60 s. No
free slot: hold (as for busy) and then deny with "N subagents were just started on this machine".
The budget applies while the machine is calm but not idle (load above 25% of `HEAVY_MAX_LOAD`);
on an idle machine launches are not limited.

#### Exemptions and deadlock

- Agent types that do read-only research (`Explore`, `Plan`, `claude-code-guide`, `web-fetch`
  and similar, configurable as `launch_exempt` in `guard.conf`) always pass: their local cost is
  near zero.
- The gate never takes units or tickets and never waits on them, so it cannot deadlock with jobs
  of the launching session. When the launching session's own jobs are a large part of the load
  (it holds units), the message says so, so the agent waits for its own job instead of retrying.
- A subagent launching a subagent (`agent_id` present) is gated the same way.

#### Workflow runners

Claude Code may offer other launch tools (workflow runners, teammates); their tool names are not
in the reference read for this design. `guard.conf` has `launch_tools = Agent Task` (Claude) and
`task` (Copilot), extendable without code changes; the wiring matcher has to include the same
names.

## 7. Testing (no load on the machine)

- **Golden tests**: `tests/guard/<case>.in.json` with `<case>.out.json` and `<case>.rc`, for both
  agents and both dialects; run by a script that feeds each file to `heavy-guard` with
  `HEAVY_CONFIG_DIR`, `HEAVY_STATE_DIR`, `HEAVY_DIR` in a temp dir and compares. Cases, each in
  observe and enforce mode: pass, deny (observe: silent pass plus a `guard.would_deny` record with
  the suggestion), deny with compound edit, install, quick with and without limit, service with and
  without background, wrapped with low width (advice), wrapped without the runner's worker flag
(advice), wrapped with each `HEAVY_*` override (not wrapped) and with `HEAVY_SWEEP=off` (pass),
`heavy -w3`, `--width 3` and `--width=3` spellings, `observe_hint`, rewrite-simple accept and
  refuse, `heavy trust` and `heavy guard enforce` refusals (in both modes), malformed JSON, empty
  stdin, missing fields, huge command. Copilot cases (`toolArgs` as string and as object) are added
  with the deferred adapter.
- **Fail-open tests**: `HEAVY_GUARD_FAULT=<stage>` (test-only variable, ignored unless
  `HEAVY_TEST=1`) throws at each stage; the test asserts exit 0, no stdout, a `guard.error` log
  record.
- **Hot-path test**: `HEAVY_TRACE=1` (heavy-v2.md 5.5): no `JSON::PP`/`POSIX`/`Time::HiRes` in
  `%INC` and zero child processes for a non-matching payload.
- **Mode switching**: `heavy guard enforce|observe|off` rewrite `guard.conf` atomically and log
  `guard.mode`; a concurrent guard run sees either the old or the new mode, never a broken file.
- **`heavy guard report`**: golden output from fixture logs, including the readiness checklist with
  each criterion just met and just missed.
- **Launch logging**: a stubbed probe snapshot produces a `launch` record with every field; the
  launch always passes, also when the snapshot is missing or unreadable. `heavy report launches`
  golden output from fixture logs on both sides of the criterion.
- **Launch gate (only if built)**: probe snapshots injected through `HEAVY_PROBE_FILE`; sequences busy → calm
  under 60 s → calm after 60 s; burst test with 10 concurrent guard processes and a calm stub,
  asserting exactly `HEAVY_LAUNCH_BURST` pass immediately; the hold never exceeds its bound
  (asserted with a 1 s hold setting).
- **Real checks** (manual, once per Claude Code version used): in observe mode a live session's
  heavy command produces a `guard.would_deny`, a subagent's Bash call produces a `call.start`, and a
  `claude -p` run does too; after `heavy guard enforce`, a deny is retried with the suggested command;
  the captured payloads become fixtures.

Mutation expectations: dropping the `eval` (fail closed) is caught by the fault tests; using exit 1
anywhere would be caught by the Copilot fault tests (with that adapter); an observe mode that
emits a decision is caught by the observe golden cases; a `use POSIX` at the top of the guard is caught by
the hot-path test; a hysteresis that forgets the 60 s window is caught by the gate sequence test.
