#!/bin/bash
# test_doctor.sh — `heavy doctor` (lib/Heavy/Doctor.pm) on fixture homes: healthy, guard not linked, plugin missing or disabled or
# stale, a heartbeat gap (and its cause), mode off, an unwritable log, an environment override, guard errors, a plugins file in a
# shape it does not know; the text and --json output, the exit codes, and that doctor reads only: nothing in a fixture changes, and
# no command text leaks into the report.
#
#   test_doctor.sh              GOLDEN=update test_doctor.sh   rewrites tests/doctor/golden/*.txt
#
# Every case has a home, a Claude configuration directory, a state directory and a config directory of its own in a temporary
# directory, and the clock is the test's (HEAVY_TEST=1, HEAVY_TEST_NOW): nothing here reads the real home or the real Claude
# configuration. No `claude` is started: the plugin's state is read from the files Claude Code writes.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
HEAVY=$ROOT/bin/heavy
GOLD=$ROOT/tests/doctor/golden
T=$(mktemp -d "${TMPDIR:-/tmp}/heavy-doctor.XXXXXX" | sed "s#//*#/#g")
T=$(cd "$T" && pwd -P)
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
unset HEAVY_HELD HEAVY_LEASE HEAVY_JOB HEAVY_GUARD_MODE HEAVY_GUARD_FAULT HEAVY_LIB HEAVY_DIR HEAVY_LOG_MAX CLAUDE_CODE_SESSION_ID PERL5OPT
# The probes line reads the machine: the tests give it a fixed snapshot (tests/doctor/probe_snapshot.txt: calm, on AC at 80%).
export HEAVY_PROBE_FILE="$ROOT/tests/doctor/probe_snapshot.txt"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_STATE_HOME="$T/xdg-must-stay-empty" XDG_CONFIG_HOME="$T/xdg-must-stay-empty" HEAVY_UNITS=4
NOW=1790000000
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 (no '$3' in: $2)" ;; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1 ('$3' is in: $2)" ;; *) ok "$1" ;; esac; }
iso() { perl -MPOSIX -e 'print strftime("%Y-%m-%dT%H:%M:%S.000Z", gmtime shift)' "$1"; }
settime() { perl -e 'utime $ARGV[0], $ARGV[0], @ARGV[1 .. $#ARGV]' "$@"; }
PLUGIN_VERSION=$(perl -MJSON::PP -e 'local $/; open my $h, "<", "$ARGV[0]/plugin/.claude-plugin/plugin.json"; print decode_json(<$h>)->{version}' "$ROOT")

# fix NAME: a healthy fixture: every link, the plugin installed and enabled three days ago, a state directory with one session that
# the guard has heard from (and its transcript), mode observe.
fix() {
  F=$T/$1; rm -rf "$F"; mkdir -p "$F/home" "$F/state" "$F/config" "$F/claude/plugins/cache/machine-tools/heavy-guard/$PLUGIN_VERSION" "$F/claude/projects/-work"
  chmod 700 "$F/state"
  HOME=$F/home "$ROOT/install.sh" >/dev/null 2>&1
  cp -R "$ROOT/plugin/." "$F/claude/plugins/cache/machine-tools/heavy-guard/$PLUGIN_VERSION/"
  printf '{"version":2,"plugins":{"heavy-guard@machine-tools":[{"scope":"user","installPath":"%s","version":"%s","installedAt":"%s"}]}}' \
    "$F/claude/plugins/cache/machine-tools/heavy-guard/$PLUGIN_VERSION" "$PLUGIN_VERSION" "$(iso $((NOW - ${INST_AGO:-259200})))" >"$F/claude/plugins/installed_plugins.json"
  printf '{"enabledPlugins":{"heavy-guard@machine-tools":true}}' >"$F/claude/settings.json"
  call_start AAAA $((NOW - 600)); transcript AAAA "$F/work" $((NOW - 3600)) $((NOW - 600)) $((NOW - 590))
  : >"$F/state/decisions.jsonl"; chmod 600 "$F/state/decisions.jsonl"
  record decisions "$((NOW - 600))" guard.pass AAAA
  settime $((NOW - 590)) "$F/state/calls.jsonl" "$F/state/decisions.jsonl"
}
record() { # record decisions|calls T EV SESSION [extra json fields]
  printf '{"t":%s,"ev":"%s","v":2,"sess":"claude:%s","pid":1,"cwd":"%s"%s}\n' "$2" "$3" "$4" "${CWD:-~}" "${5:-}" >>"$F/state/$1.jsonl"; chmod 600 "$F/state/$1.jsonl"; settime $((NOW - 590)) "$F/state/$1.jsonl"
}
call_start() { record calls "$2" call.start "$1" ',"tool_use_id":"toolu_1","pre":false'; }
# transcript ID CWD BEGAN CALL...: a session transcript in the shape Claude Code writes, one Bash tool call at each time given
transcript() {
  local id=$1 cwd=$2 began=$3; shift 3
  local f=$F/claude/projects/-work/$id.jsonl
  printf '{"type":"user","message":{"role":"user","content":"hello"},"timestamp":"%s","cwd":"%s","sessionId":"%s"}\n' "$(iso "$began")" "$cwd" "$id" >"$f"
  for t in "$@"; do
    printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_x","name":"Bash","input":{"command":"SECRETCMD-do-not-leak --token=abcdef0123456789abcdef"}}]},"timestamp":"%s","cwd":"%s","sessionId":"%s"}\n' "$(iso "$t")" "$cwd" "$id" >>"$f"
  done
  settime $((NOW - 60)) "$f"
}
d() { # d [args]: run doctor in the current fixture: OUT, RC (stdout), ERR
  OUT=$(cd "$F" && HOME=$F/home HEAVY_STATE_DIR=$F/state HEAVY_CONFIG_DIR=$F/config CLAUDE_CONFIG_DIR=$F/claude HEAVY_TEST=1 HEAVY_TEST_NOW=$NOW \
        perl -e 'alarm shift; exec @ARGV' 60 "$HEAVY" doctor "$@" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err")
}
golden() { # golden NAME: the output against tests/doctor/golden/NAME.txt, the fixture's directory written as <F>
  local got; got=$(printf '%s\n' "$OUT" | sed "s#$F#<F>#g; s#$ROOT#<ROOT>#g")
  if [ "${GOLDEN:-}" = update ]; then printf '%s\n' "$got" >"$GOLD/$1.txt"; ok "golden $1 rewritten"; return; fi
  if [ "$got" = "$(cat "$GOLD/$1.txt" 2>/dev/null)" ]; then ok "golden $1"; else bad "golden $1 differs"; printf '%s\n' "$got" | diff - "$GOLD/$1.txt" | head -20; fi
}

# --- healthy ---------------------------------------------------------------------------------------------------------------------
fix healthy; d
check "healthy: exit 0" "$RC/$ERR" "0/"
has "healthy: the guard is ON" "$OUT" "the guard is ON (observe mode)"
has "healthy: nothing needs attention" "$OUT" "nothing needs attention"
has "healthy: the probes line reads the snapshot" "$OUT" "[ok]    probes     load, memory pressure, memory, swap, thermal, power and low power mode all read; no gate is holding new jobs"
golden healthy
d --json
check "healthy --json: valid, ok true, guard_on true, 6 checks" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print join ",", $j->{ok} ? "ok" : "bad", $j->{guard_on} ? "on" : "off", scalar @{ $j->{checks} }, $j->{checks}[0]{id}')" "ok,on,6,install"
check "healthy --json: exit 0" "$RC" 0

# --- install ---------------------------------------------------------------------------------------------------------------------
fix noguard; rm "$F/home/.local/bin/heavy-guard"; d
check "guard not linked: exit 1" "$RC" 1
has "guard not linked: fail, and what it means" "$OUT" "heavy-guard is not linked"
has "guard not linked: the verdict is OFF, not ON" "$OUT" "the guard is OFF: heavy-guard is not linked: the hook has nothing to run"
d --json; check "guard not linked: --json guard_on is false" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{guard_on} ? "on" : "off"')" off
fix dangling; rm "$F/home/.local/bin/heavy-guard"; ln -s "$F/nowhere/heavy-guard" "$F/home/.local/bin/heavy-guard"; d
has "heavy-guard a dangling link: the verdict is OFF too" "$OUT" "the guard is OFF: heavy-guard is not linked: the hook has nothing to run"
fix noguard; rm "$F/home/.local/bin/heavy-guard"; d
golden guard_missing
fix nolink; rm "$F/home/.local/bin/mine"; d
check "mine not linked: attention (warn), exit 1" "$RC" 1
has "mine not linked: a warn" "$OUT" "[warn]  install"
fix elsewhere; rm "$F/home/.local/bin/awake"; ln -s /nonexistent/awake "$F/home/.local/bin/awake"; d
has "a dangling link: shown as broken, with where it points" "$OUT" "broken    ~/.local/bin/awake -> /nonexistent/awake"
rm "$F/home/.local/bin/awake"; ln -s "$ROOT/bin/heavy" "$F/home/.local/bin/awake"; d
has "a link to another file: shown with where it points" "$OUT" "differs   ~/.local/bin/awake -> $ROOT/bin/heavy"
# a link whose target is not executable: on a copy of the checkout, never on this one
CO=$T/checkout; mkdir -p "$CO"; cp -R "$ROOT/bin" "$ROOT/lib" "$ROOT/share" "$ROOT/agents" "$ROOT/hooks" "$ROOT/plugin" "$ROOT/install.sh" "$CO/"
fix notexec; rm -rf "$F/home"; mkdir "$F/home"; HOME=$F/home "$CO/install.sh" >/dev/null 2>&1; chmod -x "$CO/bin/mine"
OUT=$(cd "$F" && HOME=$F/home HEAVY_STATE_DIR=$F/state HEAVY_CONFIG_DIR=$F/config CLAUDE_CONFIG_DIR=$F/claude HEAVY_TEST=1 HEAVY_TEST_NOW=$NOW perl -e 'alarm shift; exec @ARGV' 60 "$CO/bin/heavy" doctor 2>&1); RC=$?
has "a linked tool that is not executable: shown" "$OUT" "not-executable ~/.local/bin/mine"
check "a linked tool that is not executable: exit 1" "$RC" 1

# --- plugin ----------------------------------------------------------------------------------------------------------------------
fix noplugin; rm "$F/claude/plugins/installed_plugins.json"; d
check "plugin not installed: exit 0 (it is opt-in), the guard is OFF" "$RC/$(printf '%s' "$OUT" | grep -c 'the guard is OFF')" "0/1"
has "plugin not installed: says how, as information" "$OUT" "[info]  plugin"
golden plugin_missing
fix disabled; printf '{"enabledPlugins":{"heavy-guard@machine-tools":false}}' >"$F/claude/settings.json"; d
check "plugin disabled: exit 1" "$RC" 1
has "plugin disabled: how to enable" "$OUT" "claude plugin enable heavy-guard@machine-tools"
golden plugin_disabled
fix stale; sed -i.bak "s/\"version\":\"$PLUGIN_VERSION\"/\"version\":\"0.0.1\"/" "$F/claude/plugins/installed_plugins.json"; rm "$F/claude/plugins/installed_plugins.json.bak"; d
check "plugin at another version than the checkout: exit 1, the verdict stays ON (the hooks are wiring only)" "$RC/$(printf '%s' "$OUT" | grep -c 'the guard is ON')" "1/1"
d --json; check "stale plugin: --json guard_on is true" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{guard_on} ? "on" : "off"')" on
d
has "stale plugin: says what differs and that it may not matter" "$OUT" "installed copy is version 0.0.1, this checkout has $PLUGIN_VERSION"
has "stale plugin: the check that settles it" "$OUT" "whether a session loads the installed copy or the folder depends on this Claude Code version"
fix folder; mkdir -p "$F/pf/.claude-plugin"; printf '{"name":"heavy-guard","version":"9.9.9"}' >"$F/pf/.claude-plugin/plugin.json"
sed -i.bak "s#\"installedAt\"#\"readFromFolder\":\"$F/pf\",\"installedAt\"#" "$F/claude/plugins/installed_plugins.json"; rm "$F/claude/plugins/installed_plugins.json.bak"; d
has "a plugin read from a folder (readFromFolder): that folder's version is the one compared" "$OUT" "the installed copy is version $PLUGIN_VERSION, $F/pf has 9.9.9"
fix noshim; chmod -x "$F/claude/plugins/cache/machine-tools/heavy-guard/$PLUGIN_VERSION/hooks/run-guard"; d
check "plugin hook script not executable: exit 1" "$RC" 1
has "plugin hook script not executable: a fail" "$OUT" "[fail]  plugin"
fix badjson; printf '{not json' >"$F/claude/plugins/installed_plugins.json"; d
check "unreadable plugins file: unknown, with the reason, and no attention" "$RC" 0
has "unreadable plugins file: the reason" "$OUT" "unknown: plugins/installed_plugins.json: it is not valid JSON"
fix newshape; printf '{"version":9,"plugins":[1,2]}' >"$F/claude/plugins/installed_plugins.json"; d
has "a plugins file of another shape: unknown, with the version" "$OUT" "has a shape this doctor does not know (version 9)"
fix noclaude; rm -rf "$F/claude"; d
has "no Claude configuration directory: unknown" "$OUT" "[unknown] plugin"
check "no Claude configuration directory: the other checks still run" "$(printf '%s' "$OUT" | grep -c '^  \[')" 6
fix noflag; printf '{}' >"$F/claude/settings.json"; d
has "installed but no enabled flag: unknown, not a guess" "$OUT" "does not say whether it is enabled"

# --- guard: mode, settings, environment --------------------------------------------------------------------------------------------
fix modeoff; printf 'mode = off\n' >"$F/config/guard.conf"; record decisions $((NOW - 7200)) guard.mode X ',"mode":"off","prev":"observe"'; d
check "mode off: exit 1" "$RC" 1
has "mode off: the verdict" "$OUT" "the guard is OFF: guard.conf says mode off"
has "mode off: when it was switched" "$OUT" "switched 2 h ago"
has "mode off: the heartbeat is not checked" "$OUT" "not checked: the guard is off"
golden mode_off
fix handoff; printf 'mode = off\n' >"$F/config/guard.conf"; d
has "mode off with no record of the switch: said" "$OUT" "no \`heavy guard off\` record in the last 14 days"
fix badmode; printf 'mode = enfroce\n' >"$F/config/guard.conf"; d
check "a mode the guard does not know: exit 1" "$RC" 1
has "a mode the guard does not know: treated as observe, said" "$OUT" "which is not observe, enforce or off (treated as observe)"
fix envmode; printf 'mode = observe\n' >"$F/config/guard.conf"
OUT=$(cd "$F" && HEAVY_GUARD_MODE=enforce HOME=$F/home HEAVY_STATE_DIR=$F/state HEAVY_CONFIG_DIR=$F/config CLAUDE_CONFIG_DIR=$F/claude HEAVY_TEST=1 HEAVY_TEST_NOW=$NOW perl -e 'alarm shift; exec @ARGV' 60 "$HEAVY" doctor 2>&1); RC=$?
check "HEAVY_GUARD_MODE set: exit 1" "$RC" 1
has "HEAVY_GUARD_MODE set: said, with what it overrides" "$OUT" "HEAVY_GUARD_MODE is set in this environment and overrides the file (observe) with enforce"
golden env_override
fix envlib
OUT=$(cd "$F" && HEAVY_LIB=$ROOT/lib HOME=$F/home HEAVY_STATE_DIR=$F/state HEAVY_CONFIG_DIR=$F/config CLAUDE_CONFIG_DIR=$F/claude HEAVY_TEST=1 HEAVY_TEST_NOW=$NOW perl -e 'alarm shift; exec @ARGV' 60 "$HEAVY" doctor 2>&1); RC=$?
check "HEAVY_LIB set: exit 1" "$RC" 1
has "HEAVY_LIB set: said" "$OUT" "HEAVY_LIB is set in this environment"

# --- the logs --------------------------------------------------------------------------------------------------------------------------
fix unwritable; chmod 500 "$F/state"; d; chmod 700 "$F/state"
check "log unwritable: exit 1" "$RC" 1
has "log unwritable: a fail, records are dropped" "$OUT" "[fail]  log"
has "log unwritable: why" "$OUT" "the state directory is not writable"
golden log_unwritable
fix loose; chmod 755 "$F/state"; chmod 644 "$F/state/decisions.jsonl"; d
has "log permissions: the state directory" "$OUT" "the state directory is mode 0755, should be 0700"
has "log permissions: a file" "$OUT" "decisions.jsonl is mode 0644, should be 0600"
fix errors; record decisions $((NOW - 3600)) guard.error X ',"stage":"classify","error":"SECRETCMD-in-an-error-text"'; record decisions $((NOW - 1800)) guard.error X ',"stage":"classify"'; d
check "guard errors: exit 1" "$RC" 1
has "guard errors: count, last time and stage" "$OUT" "2 guard errors in the last 3 days (last 30 min ago; stages classify x2)"
hasnt "guard errors: the text of an error is not repeated" "$OUT" "SECRETCMD"
fix oldeerr; record decisions $((NOW - 5 * 86400)) guard.error X ',"stage":"classify"'; d
check "a guard error older than 3 days: not counted" "$RC" 0
fix damaged; printf 'this is not json\n' >>"$F/state/decisions.jsonl"; d
has "a damaged log line: said" "$OUT" "1 damaged line in the logs"
fix nostate; rm -rf "$F/state"; d
has "no state directory yet: information" "$OUT" "[info]  log        no state directory yet"
fix nostate2; rm -rf "$F/state" "$F/claude/projects"; d
check "no state directory and no sessions: exit 0" "$RC" 0
fix rotated; for i in 1 2; do cp "$F/state/calls.jsonl" "$F/state/calls.jsonl.$i"; done; d
has "log generations are counted" "$OUT" "calls: 3 files"

# --- the heartbeat -----------------------------------------------------------------------------------------------------------------------
fix gap; mkdir -p "$F/work/.claude" "$F/work2"; printf '{"disableAllHooks": true}' >"$F/work/.claude/settings.local.json"
transcript BBBB "$F/work" $((NOW - 7200)) $((NOW - 3000)) $((NOW - 2900)) $((NOW - 2800)); d
check "heartbeat gap: exit 1" "$RC" 1
has "heartbeat gap: counts" "$OUT" "2 sessions with shell calls since 24 h ago, 1 with no guard record: the plugin is installed but its hook is not firing there"
has "heartbeat gap: the session, its calls and where" "$OUT" "claude:BBBB (3 shell calls, transcript, last 46 min ago)"
has "heartbeat gap: the cause, from the working directory's settings" "$OUT" "settings.local.json sets disableAllHooks"
golden heartbeat_gap
d --json
check "heartbeat --json: the silent session and its cause" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); my ($h) = grep { $_->{id} eq "heartbeat" } @{ $j->{checks} }; print "$h->{silent_sessions}/$h->{silent}[0]{sess}/$h->{silent}[0]{calls}/", ($h->{silent}[0]{cause} =~ /disableAllHooks/ ? "cause" : "nocause")')" "1/claude:BBBB/3/cause"
fix gap_plugin; mkdir -p "$F/work/.claude"; printf '{"enabledPlugins":{"heavy-guard@machine-tools":false}}' >"$F/work/.claude/settings.json"
transcript CCCC "$F/work" $((NOW - 7200)) $((NOW - 3000)); d
has "heartbeat gap: a project that disables the plugin is named" "$OUT" "settings.json disables heavy-guard@machine-tools"
fix gap_parent; mkdir -p "$F/work/.claude" "$F/work/sub/dir"; printf '{"disableAllHooks": true}' >"$F/work/.claude/settings.json"
transcript DDDD "$F/work/sub/dir" $((NOW - 7200)) $((NOW - 3000)); d
has "heartbeat gap: a parent directory's settings count" "$OUT" "settings.json sets disableAllHooks"
fix gap_none; transcript EEEE "$F/work" $((NOW - 7200)) $((NOW - 3000)); d
has "heartbeat gap with no settings cause: says so" "$OUT" "no settings file explains it"
fix preinstall; transcript FFFF "$F/work" $((NOW - 5 * 86400)) $((NOW - 3000)); d
check "a session that began before the plugin was installed: not a gap" "$RC" 0
has "a session that began before the plugin was installed: said" "$OUT" "1 began before the plugin was installed (not counted)"
fix userhooks; printf '{"enabledPlugins":{"heavy-guard@machine-tools":true},"disableAllHooks":true}' >"$F/claude/settings.json"; transcript MMMM "$F/work" $((NOW - 7200)) $((NOW - 3000)); d
has "heartbeat gap: the user settings' disableAllHooks is named" "$OUT" "the user settings set disableAllHooks"
fix callsonly; call_start NNNN $((NOW - 900)); transcript NNNN "$F/work" $((NOW - 7200)) $((NOW - 3000)); d
check "a session with only a call.start record is heard" "$RC" 0
fix undated; transcript PPPP "$F/work" $((NOW - 7200)) $((NOW - 4 * 86400)); f=$F/claude/projects/-work/PPPP.jsonl
{ printf '{"type":"summary","summary":"%s"}\n' "$(head -c 40000 /dev/zero | tr '\0' x)"; tail -n +2 "$f"; } >"$f.new"; mv "$f.new" "$f"; settime $((NOW - 60)) "$f"; d --since 7d
check "calls from before the plugin was installed are not counted, even when the transcript has no start time" "$RC" 0
fix oldcalls; transcript GGGG "$F/work" $((NOW - 3 * 86400 + 60)) $((NOW - 2 * 86400)); d
check "shell calls older than the window: not a gap" "$RC" 0
fix heavyjobs; record decisions $((NOW - 900)) job.quick HHHH ',"job":"j1"'; d
check "heavy's own job records without guard records: a gap, with that source" "$RC/$(printf '%s' "$OUT" | grep -c 'claude:HHHH (1 shell call, heavy jobs')" "1/1"
fix heard_by_decision; record decisions $((NOW - 900)) guard.pass IIII; transcript IIII "$F/work" $((NOW - 7200)) $((NOW - 3000)); d
check "a session with only a guard.pass record is heard" "$RC" 0
fix bigtranscript; head -c 100 /dev/zero | tr '\0' 'x' >"$F/claude/projects/-work/JJJJ.jsonl"; d
check "a transcript that is not JSON: skipped without failing" "$RC" 0
fix since; transcript KKKK "$F/work" $((NOW - 7200)) $((NOW - 3000)); d --since 30m
check "--since 30m: older calls are outside the window" "$RC" 0
d --since bogus; check "--since with a bad value: exit 2" "$RC" 2
d --bogus; check "an unknown argument: exit 2" "$RC" 2
fix rotatedlog; for i in 1 2; do printf '{"t":%s,"ev":"call.start","v":2,"sess":"claude:OLD","pid":1,"cwd":"~"}\n' $((NOW - 600)) >"$F/state/calls.jsonl.$i"; done
printf '{"t":%s,"ev":"call.start","v":2,"sess":"claude:AAAA","pid":1,"cwd":"~"}\n' $((NOW - 300)) >"$F/state/calls.jsonl"
transcript LLLL "$F/work" $((NOW - 7200)) $((NOW - 3000)); d
check "a session the guard has heard from in an older generation is heard" "$RC" 0

# --- fix round: findings of the review ---------------------------------------------------------------------------------------------------
# 1. a session that began before the install is out of the count whichever record shows it
INST_AGO=3600 fix preheavy; transcript OLD1 "$F/work" $((NOW - 2 * 86400)) $((NOW - 1800)); record decisions $((NOW - 1800)) job.quick OLD1 ',"job":"j1"'; d
check "a pre-install session that ran heavy jobs after the install is not a gap" "$RC" 0
has "... and the count line says so, consistently" "$OUT" "1 session with shell calls since 60 min ago, every one has guard records; 1 began before the plugin was installed (not counted)"
# 3. the verdict
fix envoff; transcript Q1 "$F/work" $((NOW - 7200)) $((NOW - 3000))
OUT=$(cd "$F" && HEAVY_GUARD_MODE=off HOME=$F/home HEAVY_STATE_DIR=$F/state HEAVY_CONFIG_DIR=$F/config CLAUDE_CONFIG_DIR=$F/claude HEAVY_TEST=1 HEAVY_TEST_NOW=$NOW perl -e 'alarm shift; exec @ARGV' 60 "$HEAVY" doctor 2>&1); RC=$?
has "HEAVY_GUARD_MODE=off in the environment: the verdict names the environment, not guard.conf" "$OUT" "the guard is OFF: HEAVY_GUARD_MODE=off is set in this environment"
hasnt "... and does not blame guard.conf" "$OUT" "guard.conf says mode off"
fix envbin
OUT=$(cd "$F" && HEAVY_GUARD_BIN=/nonexistent/guard HOME=$F/home HEAVY_STATE_DIR=$F/state HEAVY_CONFIG_DIR=$F/config CLAUDE_CONFIG_DIR=$F/claude HEAVY_TEST=1 HEAVY_TEST_NOW=$NOW perl -e 'alarm shift; exec @ARGV' 60 "$HEAVY" doctor 2>&1); RC=$?
check "HEAVY_GUARD_BIN set: exit 1" "$RC" 1
has "HEAVY_GUARD_BIN set: said, the hook runs another guard" "$OUT" "HEAVY_GUARD_BIN is set in this environment"
# 4. links through a symlinked checkout path and a symlinked HOME are the same links
fix symlink; ln -s "$ROOT" "$T/checkout-link"; rm -rf "$F/home"; mkdir "$F/real-home"; ln -s "$F/real-home" "$F/home"
HOME=$F/home "$T/checkout-link/install.sh" >/dev/null 2>&1; HOME=$F/home "$T/checkout-link/install.sh" --check >/dev/null 2>&1; ic=$?
d
check "install.sh from a symlinked checkout path and a symlinked HOME: --check passes" "$ic" 0
has "... and doctor agrees: every link points into this checkout" "$OUT" "all 7 links point into this checkout"
rm "$F/real-home/.local/bin/mine"; ln -s "$T/checkout-link/bin/mine" "$F/real-home/.local/bin/mine"; d
has "a link written through a symlinked path to the same file is the same link" "$OUT" "all 7 links point into this checkout"
HOME=$F/home "$ROOT/install.sh" --check >/dev/null 2>&1; check "... and install.sh --check agrees" "$?" 0
# 5. nothing a transcript or a settings file holds reaches the terminal as a control character
fix esc; mkdir -p "$F/work"; transcript ESC1 "$F/work" $((NOW - 7200)) $((NOW - 3000)); perl -pi -e 's#"cwd":"[^"]*"#"cwd":"/tmp/evil\\u001b[31mRED\\nNEWLINE\\u009b"#' "$F/claude/projects/-work/ESC1.jsonl"; d; escout=$OUT; d --json; escjson=$OUT
check "a cwd with escape sequences and a newline: no control character in the report" "$(printf '%s' "$escout" | LC_ALL=C grep -c "[^[:print:]]")" 0
has "... shown escaped" "$escout" '/tmp/evil\x1b[31mRED\nNEWLINE\u009b'
check "... the report is the same number of lines as without it" "$(printf '%s\n' "$escout" | wc -l | tr -d ' ')" "$(printf '%s\n' "$escout" | grep -c '^')"
check "... and --json parses, with no raw control character in a string" "$(printf '%s' "$escjson" | LC_ALL=C grep -c "[[:cntrl:]]" )" 0
check "... and in --json the working directory is the escaped text too" "$(printf '%s' "$escjson" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); my ($h) = grep { $_->{id} eq "heartbeat" } @{ $j->{checks} }; print $h->{silent}[0]{cwd}')" '/tmp/evil\x1b[31mRED\nNEWLINE\u009b'
fix esc2; sed -i.bak 's/"scope":"user"/"scope":"us\\u001b[31mer"/' "$F/claude/plugins/installed_plugins.json"; rm "$F/claude/plugins/installed_plugins.json.bak"; d
check "a name from Claude Code's files with an escape sequence: no control character in the report" "$(printf '%s' "$OUT" | LC_ALL=C grep -c "[^[:print:]]")" 0
# 6. the cause for a session known from heavy's records only: its cwd is ~/...
fix heavycause; mkdir -p "$F/home/proj/.claude"; printf '{"disableAllHooks":true}' >"$F/home/proj/.claude/settings.json"; CWD='~/proj' record decisions $((NOW - 900)) job.quick HJ ',"job":"j1"'; d
has "a heavy-jobs gap in ~/proj: the settings file there is named" "$OUT" "~/proj/.claude/settings.json sets disableAllHooks"
# 9. guard.conf is read by the guard's own reader
fix extra; printf 'mode = off extra\n' >"$F/config/guard.conf"; d
check "a mode line the guard cannot read: exit 1" "$RC" 1
has "... said, and that it is treated as observe" "$OUT" "a mode line the guard cannot read (treated as observe)"
# 10. paths in --json are ~-relative like the rest
fix jsonpath; d --json
check "--json: state_dir is ~-relative when under HOME" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{state_dir}')" "$F/state"
fix jsonhome; mkdir -p "$F/home/.local/state/heavy"
OUT=$(cd "$F" && HOME=$F/home HEAVY_STATE_DIR=$F/home/.local/state/heavy HEAVY_CONFIG_DIR=$F/config CLAUDE_CONFIG_DIR=$F/claude HEAVY_TEST=1 HEAVY_TEST_NOW=$NOW perl -e 'alarm shift; exec @ARGV' 60 "$HEAVY" doctor --json 2>&1)
check "--json: a state_dir under HOME is shown as ~/..." "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print $j->{state_dir}, " ", $j->{checks}[3]{state_dir}')" "~/.local/state/heavy ~/.local/state/heavy"

out=$(perl -e 'alarm shift; exec @ARGV' 120 perl "$ROOT/tests/doctor/unit_transcript.pl" 2>&1); rc=$?
check "unit_transcript.pl (the transcript scan gives what a full decode gives, and is fast): $(echo "$out" | tail -1)" "$rc" 0

# --- doctor reads, and tells nothing it should not ---------------------------------------------------------------------------------------
fix readonly; transcript BBBB "$F/work" $((NOW - 7200)) $((NOW - 3000)); printf 'mode = off\n' >"$F/config/guard.conf"
snap() { (cd "$F" && find . -print0 | sort -z | xargs -0 stat -f '%N %m %z %Lp' 2>/dev/null; find . -type f -print0 | sort -z | xargs -0 shasum | sort) | shasum | cut -d' ' -f1; }
before=$(snap); d; d --json; d --since 1h; after=$(snap)
check "doctor changes nothing in the fixture (no file made, none touched, none rewritten)" "$after" "$before"
check "no file was made in the fixture's home outside its own tree" "$([ -e "$T/xdg-must-stay-empty" ] && echo made)" ""
fix leak; transcript BBBB "$F/work" $((NOW - 7200)) $((NOW - 3000)); record decisions $((NOW - 700)) guard.would_deny BBBB ',"shape":"SECRETCMD-shape /home/x/secret.txt","error":"SECRETCMD"'; d; leak_text=$OUT; d --json; leak_json=$OUT
hasnt "no command text in the report" "$leak_text" "SECRETCMD"
hasnt "no command text in --json" "$leak_json" "SECRETCMD"
hasnt "no token in the report" "$leak_text" "abcdef0123456789"
hasnt "no token in --json" "$leak_json" "abcdef0123456789"
hasnt "no home path of the fixture is spelled out (it is ~)" "$leak_text" "$F/home"
check "paths in the report are the state directory, the checkout, the Claude directory's files or ~/ ones" "$(printf '%s\n%s\n' "$leak_text" "$leak_json" | grep -o '/[A-Za-z0-9._/-]*' | grep -v "^$F\|^$ROOT\|^/nonexistent\|^/[a-z]\{1,8\}\$\|^/[a-z]\{1,8\}/[a-z]\{1,8\}\$" | sort -u | tr '\n' ' ')" ""

# --- a FIFO (or anything that is not a regular file) where a file should be: never a hang ---------------------------------------------------
dq() { OUT=$(cd "$F" && HOME=$F/home HEAVY_STATE_DIR=$F/state HEAVY_CONFIG_DIR=$F/config CLAUDE_CONFIG_DIR=$F/claude HEAVY_TEST=1 HEAVY_TEST_NOW=$NOW "$@" \
        perl -e 'alarm shift; exec @ARGV' 12 "$HEAVY" doctor 2>"$T/err"); RC=$?; ERR=$(cat "$T/err"); }
fix fifo_conf; mkfifo "$F/config/guard.conf"; dq env
check "guard.conf a FIFO: doctor ends (not 142), exit 1" "$RC" 1
has "guard.conf a FIFO: said, treated as observe" "$OUT" "guard.conf cannot be read (treated as observe)"
fix fifo_plugins; rm "$F/claude/plugins/installed_plugins.json"; mkfifo "$F/claude/plugins/installed_plugins.json"; dq env
check "installed_plugins.json a FIFO: doctor ends, exit 0 (unknown is not attention)" "$RC" 0
has "installed_plugins.json a FIFO: unknown, with the reason" "$OUT" "unknown: plugins/installed_plugins.json: it is not a regular file"
fix fifo_settings; rm "$F/claude/settings.json"; mkfifo "$F/claude/settings.json"; dq env
check "settings.json a FIFO: doctor ends" "$([ "$RC" != 142 ] && echo ended)" ended
has "settings.json a FIFO: unknown, not a guess" "$OUT" "does not say whether it is enabled"
fix fifo_pjson; mkdir -p "$F/pf/.claude-plugin"; mkfifo "$F/pf/.claude-plugin/plugin.json"
sed -i.bak "s#\"installedAt\"#\"readFromFolder\":\"$F/pf\",\"installedAt\"#" "$F/claude/plugins/installed_plugins.json"; rm "$F/claude/plugins/installed_plugins.json.bak"; dq env
check "plugin.json of the folder a FIFO: doctor ends" "$([ "$RC" != 142 ] && echo ended)" ended
fix fifo_cause; mkdir -p "$F/work/.claude"; mkfifo "$F/work/.claude/settings.json"; transcript FFFO "$F/work" $((NOW - 7200)) $((NOW - 3000)); dq env
check "a project's settings.json a FIFO: doctor ends, the gap is still reported" "$RC/$(printf '%s' "$OUT" | grep -c 'claude:FFFO')" "1/1"
# the backstop: whatever else may block, doctor ends after its own alarm, says what it was reading, and exits non-zero
fix hang; start=$(date +%s); dq env HEAVY_DOCTOR_TIMEOUT=1 HEAVY_DOCTOR_HANG=1; end=$(date +%s)
check "a doctor that hangs: ends after its own alarm (1 s), not the test's (12 s)" "$([ $((end - start)) -le 5 ] && echo yes)" yes
check "a doctor that hangs: ends by its own alarm (not 142), exit 1" "$RC" 1
has "... says it timed out, and on what" "$OUT$ERR" "heavy doctor: timed out after 1 s while reading"
hasnt "... without a stack trace" "$OUT$ERR" " line "
OUT=$(cd "$F" && HOME=$F/home HEAVY_STATE_DIR=$F/state HEAVY_CONFIG_DIR=$F/config CLAUDE_CONFIG_DIR=$F/claude HEAVY_TEST=1 HEAVY_TEST_NOW=$NOW HEAVY_DOCTOR_TIMEOUT=1 HEAVY_DOCTOR_HANG=1 perl -e 'alarm shift; exec @ARGV' 12 "$HEAVY" doctor --json 2>/dev/null); RC=$?
check "... and with --json the answer is JSON with ok false and the error" "$RC/$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print $j->{ok} ? "ok" : "notok", defined $j->{error} ? ",error" : ""')" "1/notok,error"

# --- the doctor is lazy: bin/heavy loads it only for `heavy doctor` -------------------------------------------------------------------
check "bin/heavy requires Heavy::Doctor once, inside the doctor branch" "$(grep -B3 'require Heavy::Doctor' "$HEAVY" | grep -c "eq 'doctor'")/$(grep -c 'Heavy::Doctor' "$HEAVY")" "1/2"

echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
