# heavy v2: the guard hook and agent adapters

Part of the [heavy v2 design](heavy-v2.md). Features 1 (automatic enforcement), 2 (GitHub Copilot
CLI), 3 (PreToolUse hook) and 5 (holding subagent launches). Protocol facts are listed with sources
in heavy-v2.md section 3.

## 1. What the guard does

`heavy-guard --agent <name> [--post]` reads one hook payload on stdin and writes the agent's
decision format on stdout. For a shell call:

1. Fast path: read stdin as raw text; if it does not match the prefilter regex (classifier.md
   section 6), exit 0 with no output. No JSON parse, no other files, no child processes.
2. Parse the JSON (`JSON::PP`), normalise through the adapter into
   `{agent, session, cwd, kind, command, background, timeout_ms, tool_use_id}`.
3. Classify the command (classifier.md).
4. Decide (section 3) and log one decision record (decisions-log.md).
5. Render the decision for the agent and exit.

For a subagent launch (`kind = launch`) step 3 is the launch gate (section 6) instead.

Every step runs inside one `eval`; any error logs `guard.error` and exits 0 with no output
(fail open, heavy-v2.md 5.1).

## 2. Enforcement modes

Set in `$HEAVY_CONFIG_DIR/guard.conf` (line format `key = value`), overridable per process by
`HEAVY_GUARD_MODE` for tests:

| Mode | Behaviour |
|---|---|
| `observe` | never denies; logs `guard.would_deny` with the message it would have sent |
| `deny` (default after the observe week) | denies `heavy` and `service` verdicts and unlimited `quick`; passes the rest |
| `rewrite-simple` | as `deny`, except that a command line that is exactly one simple command (no list, pipe, substitution, redirection or background `&`) and whose wrapped form fits the agent's own tool timeout is rewritten instead of denied |
| `off` | exit 0 at once (keeps the hook wired while debugging) |

### Deny, rewrite or ask: the choice

**Deny with a teaching message (default).** The agent receives the reason and the exact
command to run, retries once, and from then on usually wraps on its own in that session. Costs one
extra tool round trip per first offence. Never changes what runs behind the agent's back. Works
identically in Claude Code (`permissionDecision: "deny"`) and Copilot CLI
(`permissionDecision: "deny"`).

**Transparent rewrite** (`updatedInput` in Claude Code, `modifiedArgs` in Copilot) was
considered for the default and rejected:

- Queued jobs can wait up to `HEAVY_MAX_WAIT` (900 s) and then run for their limit. A foreground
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

| Verdict (summary) | Wrapped? | Decision |
|---|---|---|
| light, unknown | n/a | pass (unknown is logged) |
| quick | has a time limit or `heavy --quick` | pass |
| quick | no limit | deny: "add a time limit: `heavy --quick 120 <cmd>`" |
| heavy | `heavy` (not `--quick`) | pass; width advice in `additionalContext` when the given `-w` is below the hint |
| heavy | `heavy --quick`, hint width 1 | pass (audited by `--quick` itself) |
| heavy | `heavy --quick`, hint width above 1 | deny: "this is not quick: `heavy -w 3 ...`" |
| heavy | no | deny with the wrapped form |
| service | `heavy` and backgrounded (`run_in_background` true, or Copilot equivalent) | pass |
| service | otherwise | deny with the wrapped and backgrounded form; watch modes: deny with the one-shot form |
| any | `--quick` rate limit exceeded for this session | deny `--quick`, suggest the queue |
| command contains `heavy --trust` | n/a | deny: "only a person runs this" |

### The deny message

It is the agent's only teacher, so it is concrete and short:

```
heavy: `mvn test` is a heavy job (Maven build, about 3 cores, 4 GB). Run it through the
machine's queue:

  heavy -w 3 -m 4G 1800 mvn -T 3 test

Run it with run_in_background: the queue can wait up to 15 min before the job starts.
Exit 75 = the machine stayed busy (retry later), 142 = the 1800 s limit fired (a hang).
A single test class is quick: heavy --quick 300 mvn -Dtest=MyTest test
```

Rules for the message:

- The suggested command keeps the agent's own text for everything else on the line: for
  `cd app && mvn test | tee log` it suggests `cd app && heavy -w 3 -m 4G 1800 mvn -T 3 test | tee log`,
  editing only the heavy segment, by re-inserting `heavy ...` before the segment's first word in
  the original string (offsets come from the tokenizer). This is a suggestion the agent
  executes, so a rare imperfect edit costs a retry, not a wrong execution.
- Background advice when `wait budget + limit` exceeds the call's `timeout` (or the agent's
  default of 2 minutes when absent).
- Concurrency flags (`-T 3`, `--maxWorkers=3`, `-n 3`, `--workers=2`, `-j 3`) are suggested
  only when the original has none, so the job does not keep more cores busy than it reserved.
- One line of why, at most three lines of options. No links, no essays.

## 4. Latency budget for the hook

Every shell call of every session passes through the guard, so the common path has a hard
budget: **p50 6 ms, p95 12 ms** on the design machine (heavy-v2.md 5.5 has the measurements: a
minimal Perl hook costs about 4 ms; the existing bash+jq push guard costs 18 ms per call, and runs
in parallel, so the new guard is not on the critical path while that one stays).

Design choices that keep the common path cheap:

- Perl with only `strict` and `warnings` at start (about 1 ms together); no `POSIX`, no
  `Time::HiRes`, no `JSON::PP` before the prefilter has matched.
- The prefilter is one regex compiled from the cached `prefilter` file: one `open`, one
  `readline`.
- No state is read on the common path (no probe, no lock directory, no log reading).
- One write: the calls log's start record (below).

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
record 1 in N non-matching calls and scale the counts in the report.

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
`agent_id`/`agent_type` (when the call comes from inside a subagent; logged, and used by the
launch gate to know that a subagent is launching another).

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

### GitHub Copilot CLI (`--agent copilot`)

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
- **Timeouts fail open** in both agents; the launch gate's hold must stay under the configured
  `timeoutSec` (30 s) with margin, so its hold is 20 s.
- **Session id is not known to child processes** (U2). The `sessionStart` event's handler writes
  `$HEAVY_STATE_DIR/sessions/copilot-<pid>` (pid of the nearest ancestor that is the Copilot CLI
  process, found with one `ps` walk) containing the session id; files older than 7 days whose pid
  is gone are removed by the next writer. `heavy` and `mine` look a session up by ancestor pid
  (heavy-v2.md 4.4).
- **No asynchronous hooks are documented** for Copilot, so its `postToolUse` handler delays the
  agent; it must stay under 20 ms (one backwards scan of at most 1 MiB and one append). If phase 3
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

## 6. Holding subagent launches until the machine is calm

### What a hook can and cannot do

- It can delay a launch by not returning (bounded by its timeout: 600 s default in Claude Code,
  30 s default in Copilot, both configurable) and then allow or deny.
- It cannot queue a launch for later or wake the agent when the machine becomes calm.
- Holding a hook blocks the agent's whole turn with only a spinner (`statusMessage` in Claude
  Code names the reason).
- `SubagentStart` (both agents) cannot block. PreToolUse on the launch tool can.
- Parallel launches in one turn arrive as separate hook calls, possibly concurrently (U4).

### Decision

Hold for at most **20 s** while busy (polling the probe cache every 2 s), then **deny** with a
retry hint. Rejected: holding for minutes (a frozen turn the person cannot tell from a hang,
and a timeout that fails open would let the launch through anyway). Rejected: entering the
FIFO line with a ticket (a launch is not a job; it holds no units while the subagent runs, and
the jobs the subagent starts will queue on their own).

Deny message:

```
heavy: the machine is busy (memory pressure warn; 3 jobs waiting, oldest 6 min). Not starting a
subagent now: it would add jobs to a full queue. Retry in a few minutes, or do this step in this
session. `heavy --status` shows who holds the machine. Your session's own jobs hold 2 of 4 units.
```

### "Calm", with hysteresis

The gate reads the probe snapshot (machine-probes.md) and the queue:

- **Busy** when any of: load above `HEAVY_MAX_LOAD`; memory in use above `HEAVY_MAX_MEM`;
  pressure not normal; swap-out rate above its threshold; thermal level 2 or more; 2 or more
  jobs waiting in line.
- **Calm** when all of: load below 75% of `HEAVY_MAX_LOAD`; memory in use 5 points below
  `HEAVY_MAX_MEM`; pressure normal; swap-out rate below half its threshold; thermal level 1 or
  less; at most 1 job waiting; and this has held for 60 s.
- Between the two: the previous state stands. The state and the time it was entered are kept in
  `$HEAVY_DIR/gate` (rewritten atomically by rename by whichever process notices a change), so
  every session sees one state and transitions are logged once (`gate.busy`, `gate.calm`).

### Bursts

Several launches in one turn all see the same calm state and would all pass. A burst budget
limits this: a launch takes one of `HEAVY_LAUNCH_BURST` (default 2) slot files
`$HEAVY_DIR/launch/<n>` by creating it with `O_EXCL`, or by replacing one older than 60 s. No
free slot: hold (as for busy) and then deny with "N subagents were just started on this machine".
The budget applies while the machine is calm but not idle (load above 25% of `HEAVY_MAX_LOAD`);
on an idle machine launches are not limited.

### Exemptions and deadlock

- Agent types that do read-only research (`Explore`, `Plan`, `claude-code-guide`, `web-fetch`
  and similar, configurable as `launch_exempt` in `guard.conf`) always pass: their local cost is
  near zero.
- The gate never takes units or tickets and never waits on them, so it cannot deadlock with jobs
  of the launching session. When the launching session's own jobs are a large part of the load
  (it holds units), the message says so, so the agent waits for its own job instead of retrying.
- A subagent launching a subagent (`agent_id` present) is gated the same way.

### Workflow runners

Claude Code may offer other launch tools (workflow runners, teammates); their tool names are not
in the reference read for this design. `guard.conf` has `launch_tools = Agent Task` (Claude) and
`task` (Copilot), extendable without code changes; the wiring matcher has to include the same
names.

## 7. Testing (no load on the machine)

- **Golden tests**: `tests/guard/<case>.in.json` with `<case>.out.json` and `<case>.rc`, for both
  agents and both dialects; run by a script that feeds each file to `heavy-guard` with
  `HEAVY_CONFIG_DIR`, `HEAVY_STATE_DIR`, `HEAVY_DIR` in a temp dir and compares. Cases: pass,
  deny, deny with compound edit, quick with and without limit, service with and without
  background, wrapped with low width (advice), observe mode, rewrite-simple accept and refuse,
  `heavy --trust` refusal, malformed JSON, empty stdin, missing fields, huge command, Copilot
  `toolArgs` as string and as object.
- **Fail-open tests**: `HEAVY_GUARD_FAULT=<stage>` (test-only variable, ignored unless
  `HEAVY_TEST=1`) throws at each stage; the test asserts exit 0, no stdout, a `guard.error` log
  record.
- **Hot-path test**: `HEAVY_TRACE=1` (heavy-v2.md 5.5): no `JSON::PP`/`POSIX`/`Time::HiRes` in
  `%INC` and zero child processes for a non-matching payload.
- **Launch gate**: probe snapshots injected through `HEAVY_PROBE_FILE`; sequences busy → calm
  under 60 s → calm after 60 s; burst test with 10 concurrent guard processes and a calm stub,
  asserting exactly `HEAVY_LAUNCH_BURST` pass immediately; the hold never exceeds its bound
  (asserted with a 1 s hold setting).
- **Real checks** (manual, once per agent version): a live Claude Code session and a live
  Copilot session each receive a deny and retry with the suggested command; the captured payloads
  become fixtures.

Mutation expectations: dropping the `eval` (fail closed) is caught by the fault tests; using exit 1
anywhere is caught by the Copilot fault tests; a `use POSIX` at the top of the guard is caught by
the hot-path test; a hysteresis that forgets the 60 s window is caught by the gate sequence test.
