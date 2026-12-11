# heavy v2: packaging the guard as an opt-in Claude Code plugin

Part of the [heavy v2 design](heavy-v2.md). The guard is an add-on: nobody who has not installed it
is affected, and the core tools (`heavy`, `mine`, `awake`) keep working on their own exactly as
before.

## 1. Verified facts

Read on 2026-12-07 from the Claude Code documentation. Pages:
[P1] https://code.claude.com/docs/en/plugins-reference (plugin manifest reference),
[P2] https://code.claude.com/docs/en/plugin-marketplaces (create a marketplace),
[P3] https://code.claude.com/docs/en/plugins/loading (plugin loading reference),
[P4] https://code.claude.com/docs/en/plugins/install (install and manage plugins),
[P5] https://code.claude.com/docs/en/hooks-guide, [P6] https://code.claude.com/docs/en/hooks.

| Fact | Source |
|---|---|
| The manifest is optional and lives at `<plugin root>/.claude-plugin/plugin.json`; `name` is the only required field; all other plugin files go at the plugin root, not inside `.claude-plugin/` | P1 |
| Hooks are declared in `hooks/hooks.json` (default location), which wraps the event map in a top-level `"hooks"` key; `plugin.json` can add more hook files or inline hooks, merged with `hooks/hooks.json` | P1 |
| `${CLAUDE_PLUGIN_ROOT}` resolves to the installed version's directory, in hook `command` and `args`; it is also exported to hook processes, with `CLAUDE_PLUGIN_DATA` and `CLAUDE_PROJECT_DIR` | P1 |
| `${CLAUDE_PLUGIN_DATA}` is `~/.claude/plugins/data/<id>/`, kept across updates, deleted on uninstall from the last scope by default | P1 |
| A plugin can ship scripts (hooks call them through `${CLAUDE_PLUGIN_ROOT}`); files in the plugin's `bin/` are put on the Bash tool's `PATH` while the plugin is enabled | P1 |
| Component paths must stay inside the plugin root (`..` and symlinks leading out are rejected) | P1, P3 |
| A plugin installed from a git marketplace is copied to `~/.claude/plugins/cache/<marketplace>/<plugin>/<version>/`; files outside the plugin directory are not copied | P3 |
| A plugin listed by relative path in a marketplace added from a **local path** loads in place from that directory; edits take effect at the next session start or `/reload-plugins` | P3; **see section 9: Claude Code 2.1.345 also keeps a cache copy, and which one a session loads is not established** |
| A repository is a marketplace when it has `.claude-plugin/marketplace.json` with `name`, `owner` and `plugins` (each with `name` and `source`); a `source` can be a relative path such as `"./plugin"` from the marketplace root | P2 |
| Install: `claude plugin marketplace add <user>/<repo>` (GitHub) or `<path>` (local), then `claude plugin install <plugin>@<marketplace>` (user scope by default) | P2, P4 |
| `claude plugin disable`, `enable`, `uninstall` change the same settings as the `/plugin` panel; changes apply at the next session start or `/reload-plugins` | P4 |
| Scopes: user (`~/.claude/settings.json`), project (`.claude/settings.json`), local (`.claude/settings.local.json`); for the same plugin, **local overrides project and project overrides user**; managed overrides all | P3, P4 |
| A plugin's `version` field pins users to that version until the author changes it; without it, a git source's version is its commit | P1, P3 |
| Auto-update is **off by default** for every marketplace except Anthropic's official ones and marketplaces added from claude.ai | P3, P4 |
| Plugins already installed **do load** in `claude -p` runs | P4 |
| In `-p` runs, async hooks still running at teardown are killed (outcome `cancelled`) | P6 |
| The `/plugin` details pane lists the hooks a plugin adds and warns "A plugin can run hooks and MCP servers, so read the pane before you install" | P4 |
| `disableAllHooks` in a settings file: "Claude Code reads the value left after settings precedence applies, so a project's settings file can override yours. Hooks configured in managed settings still run unless `disableAllHooks` is also set there." | P5 |
| A PreToolUse `deny` blocks the tool in every permission mode, including `bypassPermissions` | P5 |
| Without managed settings and without Team/Enterprise sign-in, a plugin "mod" can approve a call a PreToolUse hook blocked (U10 in heavy-v2.md, now read first-hand) | P5 |

**UNVERIFIED**:

- That a project-level `disableAllHooks: true` also turns off **plugin** hooks. The guide exempts only
  managed hooks, so this design assumes plugin hooks are turned off too.
- That plugin hooks fire for tool calls made **inside subagents** (a research summary of P6 said
  settings, managed and plugin hooks do). Phase 1 checks it with a real subagent.
- Whether `--bare` runs load plugins or hooks. Assumed not: bare runs are unguarded.
- The exact user-visible output field of a `SessionStart` hook for a one-line warning.

## 2. The options

| | (a) Plugin, user scope | (b) Hand-edited user `settings.json` (today's push guard) | (c) Managed settings | (d) Project `.claude/settings.json` in each repo |
|---|---|---|---|---|
| Opt-in, affects nobody else | yes | yes | **no**: every user of the machine | **no**: every collaborator of the repo |
| Install / remove | two commands / one command | paste JSON / delete JSON by hand | administrator edits a root-owned file | commit per repo |
| Switch off temporarily | `claude plugin disable` | edit the file | administrator | commit |
| Needs administrator rights | no | no | **yes** (excluded) | no |
| Versioned with the code | yes (pinned `version`) | no (snippet drifts from the docs) | no | per repo |
| A repo can switch it off | yes: project `enabledPlugins: false` for it, or `disableAllHooks` | yes: `disableAllHooks` | **no** | yes (it is the repo's own file) |
| Visible in `/plugin` and `/hooks` | yes, with its hook list | `/hooks` only | yes | `/hooks` only |
| Runs in `-p`, subagents | `-p` yes (P4); subagents UNVERIFIED | yes | yes | after workspace trust |
| Also seen by other agents | no | no | no | Copilot CLI reads a repo's `.claude/settings.json` hooks |
| Cost | context cost zero (hooks only, no skills or agents) | same | same | same |

Decision: **(a)**. It is the only option that is opt-in, versioned, removable with one command,
and inspectable in `/plugin`. (b) stays documented as a fallback for setups without plugin support,
and the push guard keeps using it. (c) would be the only tamper-proof option, but it needs
administrator rights and binds every account on the machine; it is excluded, and its one benefit
(a repo cannot switch it off) is replaced by detection (section 6). (d) pushes the guard on
collaborators who may not have `heavy` installed and must be repeated per repo.

## 3. Ship the logic, or only the wiring?

The plugin cannot reach files outside its own directory once it is installed from a git
marketplace (copied into the cache, P3). Two plausible designs:

- **Wiring only (picked)**: the plugin contains `hooks/hooks.json` and a 10-line shim that runs the
  `heavy-guard` that `install.sh` links into `~/.local/bin` from the repo checkout. One copy of the
  classifier exists, shared by `heavy classify`, `heavy` and the guard, so they cannot disagree.
  The plugin has no logic to update, so it never needs to change when the classifier does.
- **Self-contained copy**: the plugin carries `heavy-guard` and `lib/`. Works without `install.sh`,
  but makes two copies of the classifier that drift (the plugin is pinned by version; the core is
  a live checkout), and the guard's suggestions would name `heavy` options that the installed
  `heavy` might not have. Rejected.

The shim (`plugin/hooks/run-guard`, POSIX sh, run in exec form: `command` plus `args`) as built (section 9 says why it differs from
the first draft, which was `exec "$g" --protocol 1 --agent "$@"`):

```sh
g=${HEAVY_GUARD_BIN:-$HOME/.local/bin/heavy-guard}
[ -f "$g" ] && [ -x "$g" ] || exit 0                         # missing or not executable: do nothing
out=$("$g" --agent "$@") || exit 0                           # the answer in a variable; a non-zero exit is swallowed
case " $* " in *" --post "*) exit 0 ;; esac                  # the post hook only records; it has nothing to say
case $out in '{"hookSpecificOutput":{'*'}}') printf '%s' "$out" ;; esac    # only a hook decision is passed on
exit 0
```

- **No `--protocol 1`.** The guard returns 0 and passes the call on an argument it does not know, so it would go silent for every
  call instead of failing visibly; a protocol number would have to be understood by the guard first. A newer guard keeps serving an
  older plugin by keeping `--agent claude [--post]` as it is.
- **Exit codes are swallowed.** The real guard always exits 0 (it wraps everything in `eval`; heavy-v2.md 5.1), so swallowing a
  non-zero exit loses nothing, and it protects against what an exit 2 would do (it blocks the call in Claude Code) when the guard
  itself cannot start (a damaged `lib/`, a changed Perl). Output that is not one hook decision is dropped for the same reason.
- **The shim writes nothing and does not bound the guard.** A hung guard is ended by the guard's own 3 s alarm, and the hook's
  `timeout` (5 s) bounds the call; whether the hook runner signals the shim's children when it gives up is not verified. A replacement
  guard (`HEAVY_GUARD_BIN`) must bound itself. A version of the shim that ran the guard as a child, killed it on TERM/HUP/ALRM and kept
  its answer in a temporary file was built and dropped: a re-review measured about 4.5 ms more per call, a temporary file could hold the command
  text of a deny message after a KILL, and the only gain (stopping a guard the hook runner abandoned) is already bounded by the alarm.
- A missing guard is shown by `heavy doctor`, not by a line at every session start (there is no `--session-start` yet).

Cost, measured on 2026-12-11 (p50 of 40 runs after 5 warm-ups, the real guard in observe mode, each started through `sh -c`, which
is included in both columns):

| call | guard alone | through the shim | the shim adds |
|---|---|---|---|
| `ls` (the prefilter clears it) | 9.0 ms | 11.7 ms | 2.7 ms |
| `mvn test` (classified) | 26.0 ms | 28.7 ms (28.9 in a second run) | 2.7 to 2.9 ms |

p90 is within 0.5 ms of p50 in all four rows. The common-path budget in heavy-v2.md 5.5 includes it.

## 4. Repository layout

```
.claude-plugin/marketplace.json        the repository is the marketplace
plugin/
  .claude-plugin/plugin.json           name "heavy-guard", pinned version, no other components
  hooks/hooks.json                     the wiring below
  hooks/run-guard                      the shim
bin/heavy, bin/heavy-guard, bin/mine   core tools, linked by install.sh (unchanged role)
lib/Heavy/*.pm                         shared modules, linked by install.sh
share/heavy/rules.default              built-in rules
```

`marketplace.json`:

```json
{"name": "machine-tools", "owner": {"name": "machine-tools maintainers"},
 "plugins": [{"name": "heavy-guard", "source": "./plugin",
              "description": "Observe (and optionally deny) heavy commands that bypass heavy"}]}
```

`plugin/hooks/hooks.json` as built:

```json
{"hooks": {
  "PreToolUse": [
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/run-guard", "args": ["claude"], "timeout": 5}]}
  ],
  "PostToolUse": [
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/run-guard", "args": ["claude", "--post"], "timeout": 5, "async": true}]}
  ]
}}
```

There is no `Agent|Task` entry: launch logging is phase 2 and the guard does not read those payloads yet (it would only log noise).
There is no `SessionStart` entry: the guard has no `--session-start`, and the "guard missing" warning it was for is `heavy doctor`'s
job. Both come back with the code that needs them. The guard's own alarm (3 s) stays below the hook timeout (5 s).

The exec-form spelling (`command` plus `args`) passes `claude plugin validate --strict` (section 9); that the runtime honours it is
not verified.

## 5. Install, update, remove

```
~/gits/claude-code-machine-tools/install.sh            # core tools, as today, plus heavy-guard and lib/
claude plugin marketplace add ~/gits/claude-code-machine-tools
claude plugin install heavy-guard@machine-tools         # user scope
heavy doctor                                             # wiring, guard, probes, state: one report
```

- The guard and classifier behind the shim follow the checkout through the links. What a session loads of the plugin itself
  (a cache copy or the checkout's `plugin/` folder) is not established, section 9. The existing advice applies: keep the
  checkout on `main` and develop in a worktree.
- Installing from GitHub (`claude plugin marketplace add <github-user>/claude-code-machine-tools`)
  also works, because the plugin carries only wiring; it is then pinned by `version` and does not
  auto-update (third-party marketplaces are off by default).
- `claude plugin disable heavy-guard@machine-tools` stops the hooks from the next session or
  `/reload-plugins`; `claude plugin uninstall ...` removes them. The log and state are `heavy`'s,
  in the `heavy` state directory, and stay.
- `install.sh` does not install the plugin and does not edit any settings file; it prints the three commands as a hint. `install.sh
  --check` checks the links only and does not report the plugin: `heavy doctor` does (from Claude Code's own files, not by
  starting `claude`).
- Removing the core tools while the plugin stays installed is safe: the shim finds no guard and
  passes every call.

## 6. "A repository can switch the guard off": accepted, detected, documented

A repository's committed `.claude/settings.json` can set `disableAllHooks: true` (P5) or set the
plugin to `false` in `enabledPlugins` (project overrides user, P3/P4). Only managed settings
prevent this, and they are excluded. The threat model (heavy-v2.md 5.2) is a lazy agent, not a
hostile one; an agent is unlikely to commit such a change as a bypass, and a person reviewing the
commit would see it. So the risk is accepted, and it is detected:

- **Heartbeat**: every shell call through the guard writes a `call.start` record (decisions-log.md),
  even in observe mode, so a session with the guard active leaves a trail.
- **`heavy doctor`** compares, per session over the last 24 hours, the Bash calls recorded in the
  agent's own session transcripts (read-only, `~/.claude/projects/*/*.jsonl`; their format is
  internal to Claude Code, so this check is best-effort and says so when it cannot parse them) with
  the guard's `call.start` records. A session with Bash calls and no guard records is reported
  with its working directory, and `doctor` checks that directory's `.claude/settings*.json` for
  `disableAllHooks` or a `false` for the plugin, naming the cause when it finds one.
- **Cheaper signal without transcripts**: `heavy` jobs carry `HEAVY_SESSION`; a session that ran
  `heavy` jobs but has no `call.start` records in the same hour is shown in `heavy --status` as
  "guard silent for session ...".
- Documented in the README's known limits.

## 7. What the plugin must not do

- No network access: the shim and the guard make no connections, and `plugin.json` declares no
  `network` hosts.
- No writes outside `heavy`'s state directory (`$HEAVY_STATE_DIR`, `$HEAVY_DIR`): not into the
  plugin directory, not into `${CLAUDE_PLUGIN_DATA}`, not into any settings file. The shim writes nothing at all (a test greps it).
- No auto-update surprises: `version` is pinned and raised only in a release commit; the README
  says that auto-update is off unless the person turns it on.
- No `bin/` directory (it would put a second `heavy-guard` on the Bash tool's `PATH` that could
  shadow the installed one), no skills, agents, MCP servers or monitors: nothing that costs
  context or runs in the background.
- No install-time actions, and no changes to permissions.
- Never block a call because of its own failure: missing guard, crash, timeout all pass (heavy-v2.md 5.1).

## 8. Testing

- `claude plugin validate ./plugin` and `claude plugin validate .` (marketplace) in the normal test
  run when `claude` is on `PATH`; skipped with a notice otherwise.
- Shim tests (`tests/test_plugin.sh`): guard missing, not executable, a directory; guard present (arguments and stdin passed
  through unchanged, its decision passed on), `HEAVY_GUARD_BIN` and the default path; a guard that dies, exits 2, prints garbage or half
  a decision, is killed, or prints a decision and exits non-zero: the shim exits 0 and says nothing (the exit code is swallowed, not
  passed through: the guard always exits 0, so nothing is lost); the real guard told to hang (`HEAVY_GUARD_FAULT=hang`) ends at its
  own alarm within 5 s, silent, exit 0 (a fake guard cannot be bounded by the shim, and is not tested for it); 1 MB of stdin reaches
  the guard byte for byte under sh, bash, zsh, dash and ksh, and the real guard answers it; the shim writes nowhere.
- A manual check per Claude Code release used: install from the local marketplace in a scratch
  `HOME`-like setup is not possible without touching the real settings, so it is done once on the
  real machine in observe mode: a Bash call produces a `call.start`, a subagent's Bash call does too
  (settles the subagent UNVERIFIED item), a `claude -p` run does too, and `disable` stops them.

## 9. What phase 1c part ii verified, and where the build differs from sections 1 to 8

Verified on 2026-12-11 with Claude Code 2.1.345 in a throwaway `HOME` and `CLAUDE_CONFIG_DIR` (never the real ones; `claude plugin
validate` reads files only):

- `claude plugin validate plugin/`, `validate .` (the marketplace) and `validate --strict plugin/` pass; `--strict` needs an `author`
  field, so `plugin.json` has one. The `command` plus `args` exec form is listed (`PreToolUse Bash command
  ${CLAUDE_PLUGIN_ROOT}/hooks/run-guard ["claude"]`).
- `claude plugin marketplace add <path>` and `claude plugin install heavy-guard@machine-tools` work offline; `claude plugin list
  --json` shows the plugin with `enabled`, `version` and `installPath`; `claude plugin details` shows two hooks, no skills, agents or
  MCP servers and about 0 tokens; `claude plugin disable` writes `"enabledPlugins": {"heavy-guard@machine-tools": false}` to the
  config directory's `settings.json`, `enable` undoes it.
- **Both of these were seen, and together they leave the loading model open** (correction to the "loads in place" row of section 1):
  - `install` copies the plugin to `<config>/plugins/cache/<marketplace>/<plugin>/<version>/` even for a local-path marketplace,
    and the shim's execute bit survives; `list --json` shows `installPath` (that copy) beside `readFromFolder` (the checkout's
    `plugin/`) and `folderVersion`; a version bump creates a new cache directory.
  - `claude plugin update heavy-guard@machine-tools` answers: "heavy-guard is read from its folder, <checkout>/plugin: nothing to
    update. Edits there take effect at the next session start or /reload-plugins."
  Which copy a live session loads therefore cannot be told without a signed-in session. The README gives the check. `heavy doctor`
  compares the installed copy's version with the folder's (`readFromFolder` when the file records it, else this checkout's
  `plugin/`), warns on a difference, says it may or may not matter, and does not turn "the guard is ON" into OFF for it.
- Files `heavy doctor` reads instead of starting `claude`: `plugins/installed_plugins.json` (`{"version":2,"plugins":{"<id>":[{scope,
  installPath, version, installedAt, ...}]}}`) and `settings.json` (`enabledPlugins`) in the config directory, and the session
  transcripts `projects/<dir>/<session id>.jsonl` (one JSON object per line; an assistant line holds `{"type":"tool_use","id":..,
  "name":"Bash",...}` items and, after the message, `timestamp`, `cwd`, `sessionId`). A shape it does not know is `unknown` with the
  reason. `marketplace add` and `install` write `extraKnownMarketplaces` and `enabledPlugins` into the config directory's `settings.json`,
  plus the plugin state files and a backup of `.claude.json`; whether `list` writes was not checked. After `uninstall` and `marketplace
  remove` the entries are gone from the plugin files and `settings.json` keeps empty `enabledPlugins` and `extraKnownMarketplaces`
  objects, but **`plugins/cache/machine-tools/` stays**; the README gives `rm -r` of it as an optional last step.
- The transcript scan finds `{"type":"tool_use" ... "name":"Bash"` (spaces around the colons allowed) in an assistant line, which is
  the order and shape Claude Code writes. A different order, an object field between `type` and `name`, or an id longer than 200
  characters is not seen: the heartbeat then undercounts (a missed gap, never an invented one).

Not verified (needs a live, signed-in session; the README table gives a person-runnable check for each): that the hooks fire with the
exec form; that a subagent's Bash calls and `claude -p` runs reach them; the effect of a project's `disableAllHooks` on plugin hooks;
`--bare`; that the hook's `session_id` equals the shell calls' `CLAUDE_CODE_SESSION_ID`; which copy of the plugin a session loads.

Differences from sections 3 and 4: no `--protocol 1`, no `Agent|Task` and no `SessionStart` entry, the shim also drops a decision from
`--post` and anything that is not one hook decision, swallows a non-zero exit, with a `timeout` on the post hook (all above). `heavy doctor`'s heartbeat counts the sessions of the last 24 hours with Bash calls in their transcript (or
`job.*` and `quick.*` records of `heavy`) and no `call.start` or `guard.*` record; sessions that began before the plugin was installed
are not counted, whichever record shows them (this hides an old session resumed after the install until it has records or is new), and
the window is cut to what the calls log still holds. Doctor reads every file without blocking and has an alarm of its own (20 s).
That a hook timeout sends any signal to the shim is **not verified**. The `heavy --status` line
"guard silent for session ..." (section 6) is not built.
