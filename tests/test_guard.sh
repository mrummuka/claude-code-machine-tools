#!/bin/bash
# test_guard.sh — tests for the guard hook (bin/heavy-guard, lib/Heavy/Guard*.pm, Suggest.pm, Prefilter.pm): golden input and
# output for every row of the decision table in observe and enforce mode, the fail-open paths, the calls log, `heavy guard
# report|enforce|observe|off` and `heavy report fn`.
#
#   test_guard.sh              test the guard and heavy of this repository (HEAVY_BIN, HEAVY_GUARD_BIN override)
#
# Every case uses a state directory, a config directory and a home of its own in a temporary directory: nothing here touches the
# real log, the real settings or the real queue. The guard never starts a job, so nothing here is heavy.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=${HEAVY_BIN:-$ROOT/bin/heavy}
GUARD=${HEAVY_GUARD_BIN:-$ROOT/bin/heavy-guard}
T=$(mktemp -d "${TMPDIR:-/tmp}/heavy-guard.XXXXXX" | sed "s#//*#/#g")
T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
unset HEAVY_HELD HEAVY_LEASE HEAVY_JOB HEAVY_DEFAULT_WIDTH CLAUDE_CODE_SESSION_ID HEAVY_LOG HEAVY_LOG_MAX HEAVY_ENFORCE HEAVY_QUICK_MAX \
      HEAVY_QUICK_PER_HOUR HEAVY_GUARD_MODE HEAVY_GUARD_FAULT HEAVY_TEST HEAVY_TRACE HEAVY_LIB HEAVY_DIR HEAVY_NOW PERL5OPT
export HOME="$T/home" HEAVY_UNITS=4 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_STATE_HOME="$T/xdg-must-stay-empty" XDG_CONFIG_HOME="$T/xdg-must-stay-empty"
mkdir -p "$HOME" "$T/work"
cd "$T/work" || exit 1
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 (no '$3' in: $2)" ;; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1 ('$3' is in: $2)" ;; *) ok "$1" ;; esac; }
fresh() { export HEAVY_STATE_DIR="$T/state.$1" HEAVY_CONFIG_DIR="$T/cfg.$1"; S=$HEAVY_STATE_DIR; D=$S/decisions.jsonl; C=$S/calls.jsonl; mkdir -p "$HEAVY_CONFIG_DIR"; unset HEAVY_GUARD_MODE; }
# jf FILE FIELD [EVENT]: the FIELD of the last record (of EVENT) in FILE, "-" when it has none
jf() {
  perl -MJSON::PP -e '
    my ($file, $field, $ev) = @ARGV; my $v;
    open my $h, "<", $file or do { print "-\n"; exit };
    while (<$h>) { my $r = eval { decode_json($_) } or next; next if defined $ev && length $ev && ($r->{ev} // "") ne $ev; $v = $r->{$field} if exists $r->{$field} }
    print defined $v ? (JSON::PP::is_bool($v) ? ($v ? 1 : 0) : ref $v ? join(",", @$v) : $v) : "-", "\n";' "$1" "$2" "${3:-}"
}
nrec() { perl -MJSON::PP -e 'my ($f, $ev) = @ARGV; $ev = undef unless defined $ev && length $ev; my $n = 0; open my $h, "<", $f or do { print "0\n"; exit }; while (<$h>) { my $r = eval { decode_json($_) } or next; $n++ if !defined $ev || ($r->{ev} // "") eq $ev } print "$n\n"' "$1" "${2:-}"; }
# pay COMMAND [key=value ...]: the payload of a hook call, in $T/pay
pay() { perl "$ROOT/tests/guard/mkpayload.pl" "$@" >"$T/pay"; }
# run the guard on $T/pay (or the file in $1): OUT, ERR and RC; under a time limit, which is a failure when it fires
run() { OUT=$(perl -e 'alarm shift; exec @ARGV' 20 "$GUARD" --agent claude <"${1:-$T/pay}" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err"); }
# jq-less: the permission decision, the reason and the additional context of the guard's output
dec() { printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $r = eval { decode_json(<STDIN>) } or do { print "-\n"; exit }; my $h = $r->{hookSpecificOutput} || {}; print $h->{$ARGV[0]} // "-", "\n"' "$1"; }

if [ ! -x "$GUARD" ]; then bad "bin/heavy-guard exists and is executable"; echo "$pass passed, $fail failed"; exit 1; fi

# --- observe mode (the default): never speaks, never denies, logs what it would have done ------------------------------------
fresh obs
pay 'mvn test' id=toolu_obs1 session=sess-obs; run
check "observe: a heavy call passes: exit 0" "$RC" 0
check "observe: ... with nothing on stdout" "$OUT" ""
check "observe: ... and nothing on stderr" "$ERR" ""
check "observe: a guard.would_deny is logged" "$(nrec "$D" guard.would_deny)" 1
check "observe: ... with the reason code" "$(jf "$D" reason guard.would_deny)" heavy
check "observe: ... the class" "$(jf "$D" class guard.would_deny)" heavy
check "observe: ... the rule" "$(jf "$D" rule guard.would_deny)" b:mvn
check "observe: ... the session key" "$(jf "$D" sess guard.would_deny)" claude:sess-obs
check "observe: ... the call id" "$(jf "$D" tool_use_id guard.would_deny)" toolu_obs1
check "observe: ... the shape of the command" "$(jf "$D" shape guard.would_deny)" "mvn test <0>"
check "observe: ... the shape of the command it would have suggested" "$(jf "$D" suggestion_shape guard.would_deny)" "heavy -w 3 1800 mvn test <0>"
check "observe: ... the width and limit it would reserve" "$(jf "$D" width guard.would_deny)/$(jf "$D" limit guard.would_deny)" "3/1800"
check "observe: ... the time the guard took" "$([ "$(jf "$D" dur_ms guard.would_deny)" != - ] && echo yes)" yes
check "observe: the calls log has the start of the call" "$(jf "$C" tool_use_id call.start)" toolu_obs1
check "observe: ... the prefilter matched" "$(jf "$C" pre call.start)" 1
check "observe: ... the program" "$(jf "$C" prog call.start)" mvn
check "observe: ... the session" "$(jf "$C" sess call.start)" claude:sess-obs
pay 'ls -la' id=toolu_obs2; run
check "observe: a light call passes silently" "$OUT$ERR$RC" 0
check "observe: ... and leaves no decision (the prefilter did not match)" "$(nrec "$D")" 1
check "observe: ... but its start is in the calls log, prefilter result false" "$(jf "$C" tool_use_id call.start)/$(jf "$C" pre call.start)/$(jf "$C" prog call.start)" "toolu_obs2/0/ls"
pay 'heavy -w 3 1800 mvn -T 3 test' id=toolu_obs3; run
check "observe: a wrapped call passes silently" "$OUT$ERR$RC" 0
check "observe: ... logged as a pass of class wrapped" "$(jf "$D" class guard.pass)/$(nrec "$D" guard.would_deny)" "wrapped/1"
pay 'heavy -w 2 1800 mvn test' id=toolu_obs4; run
check "observe: a wrapped call with advice passes silently" "$OUT$ERR$RC" 0
check "observe: ... the advice is logged (the width is below the hint, the runner's worker flag is missing)" "$(jf "$D" advice guard.pass)" "width,workers"
pay 'cd app && mvn test | tee log' id=toolu_obs5; run
check "observe: the suggestion for a compound line is logged as a shape" "$(jf "$D" suggestion_shape guard.would_deny)" "heavy -w 3 1800 mvn test <0>"
check "observe: ... of the heavy segment only (ncmd counts every command of the line)" "$(jf "$D" ncmd guard.would_deny)" 3


# --- enforce mode (forced by a settings file): the decision table, row by row -----------------------------------------------
fresh enf
printf 'mode = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"
deny_case() {    # deny_case NAME COMMAND WANTED-SUGGESTION [key=value ...]
  local name=$1 cmd=$2 want=$3; shift 3
  pay "$cmd" "$@"; run
  check "enforce: $name: exit 0" "$RC" 0
  check "enforce: $name: denied" "$(dec permissionDecision)" deny
  has "enforce: $name: the message has the command to run" "$(dec permissionDecisionReason)" "  $want"
}
deny_case "heavy" 'mvn test' 'heavy -w 3 1800 mvn test -T 3' id=toolu_e1
has "enforce: heavy: the message starts with one line of why" "$(dec permissionDecisionReason | head -1)" 'heavy: `mvn test` is a heavy job (about 3 cores)'
has "enforce: heavy: ... says how long the queue can wait, since it can outlast the call" "$(dec permissionDecisionReason)" "run_in_background: the queue can wait up to 15 min"
has "enforce: heavy: ... says what the exit codes mean" "$(dec permissionDecisionReason)" "Exit 75 = the machine stayed busy"
check "enforce: heavy: at most three lines of options" "$(dec permissionDecisionReason | sed '1,/^  heavy/d' | grep -c .)" 3
check "enforce: heavy: a guard.deny is logged, with the reason" "$(jf "$D" reason guard.deny)/$(nrec "$D" guard.would_deny)" "heavy/0"
check "enforce: heavy: ... and the shape it suggested" "$(jf "$D" suggestion_shape guard.deny)" "heavy -w 3 1800 mvn test <0>"
deny_case "a compound line keeps the agent's own text" 'cd app && mvn test | tee log' 'cd app && heavy -w 3 1800 mvn test -T 3 | tee log'
deny_case "two heavy commands in one line are both wrapped" 'mvn test && pytest -x' 'heavy -w 3 1800 mvn test -T 3 && heavy -w 1 900 pytest -x'
deny_case "an assignment before the program stays before heavy" 'CI=1 mvn test' 'CI=1 heavy -w 3 1800 mvn test -T 3'
deny_case "a redirection stays after the flag" 'mvn test > out.log 2>&1' 'heavy -w 3 1800 mvn test -T 3 > out.log 2>&1'
deny_case "a flag the tool already has is not added (and sets the width)" 'mvn -T 2 test' 'heavy -w 2 1800 mvn -T 2 test'
deny_case "a command inside a string given to a shell is suggested as its own words" 'bash -c "mvn test"' 'heavy -w 3 1800 mvn test -T 3'
deny_case "a command and a script in one line: the line goes to sh -c" 'cd x && bash -c "mvn test"' "heavy -w 3 1800 sh -c 'cd x && bash -c \"mvn test\"'"
deny_case "install" 'npm ci' 'heavy -w 1 600 npm ci'
deny_case "gradle always gets --no-daemon" 'gradle build' 'heavy -w 3 1800 gradle build --no-daemon'
deny_case "service (a watcher)" 'vitest --watch' 'heavy -w 1 3600 vitest --watch'
has "enforce: service: the message says to run it in the background" "$(dec permissionDecisionReason)" "run_in_background"
has "enforce: service: ... and that a watcher has a one-shot form" "$(dec permissionDecisionReason)" "without --watch"
deny_case "service in the background is still denied unless it is queued" 'vitest --watch' 'heavy -w 1 3600 vitest --watch' bg=1
pay 'heavy -w 1 3600 vitest --watch' bg=1; run
check "enforce: a queued service in the background passes" "$OUT/$RC" "/0"
pay 'heavy -w 1 3600 vitest --watch'; run
check "enforce: a queued service in the foreground is denied" "$(dec permissionDecision)" deny
has "enforce: ... with a message that says to run it in the background" "$(dec permissionDecisionReason)" "run_in_background"
check "enforce: ... reason service-foreground" "$(jf "$D" reason guard.deny)" service-foreground
pay 'heavy -w 3 1800 mvn -T 3 test'; run
check "enforce: a queued heavy call passes silently" "$OUT/$RC" "/0"
pay 'heavy -w 2 1800 mvn test'; run
check "enforce: a queued call with advice passes: no decision" "$(dec permissionDecision)" "-"
has "enforce: ... but a note: the width is below the hint" "$(dec additionalContext)" "needs about 3 cores"
has "enforce: ... and a note: the runner's worker flag is missing" "$(dec additionalContext)" "-T 3"
check "enforce: ... the note's hook event is PreToolUse" "$(dec hookEventName)" PreToolUse
pay 'ls -la; git status'; run
check "enforce: a light call passes silently" "$OUT/$RC" "/0"
pay 'frobnicate --now'; run
check "enforce: an unknown command passes silently" "$OUT/$RC" "/0"
pay 'timeout 60 pytest'; run
check "enforce: a heavy call with a time limit of its own is still denied" "$(dec permissionDecision)" deny
printf 'quick pytest tests/unit/*\nquick make lint\n' >"$HEAVY_CONFIG_DIR/rules"
deny_case "quick with no limit" 'make lint' 'heavy --quick 120 make lint'
check "enforce: ... reason quick-nolimit" "$(jf "$D" reason guard.deny)" quick-nolimit
pay 'timeout 60 make lint'; run
check "enforce: quick with a limit of its own passes" "$OUT/$RC" "/0"
pay 'heavy --quick 60 make lint'; run
check "enforce: heavy --quick of a quick command passes" "$OUT/$RC" "/0"
pay 'heavy --quick 60 pytest -x'; run
check "enforce: heavy --quick of a width-1 heavy call passes" "$OUT/$RC" "/0"
pay 'heavy --quick 60 mvn test'; run
check "enforce: heavy --quick of a wider job is denied" "$(dec permissionDecision)" deny
has "enforce: ... with the message that it is not quick" "$(dec permissionDecisionReason)" "is not quick"
has "enforce: ... and the queue form" "$(dec permissionDecisionReason)" "heavy -w 3 1800"
check "enforce: ... reason quick-width" "$(jf "$D" reason guard.deny)" quick-width
rm "$HEAVY_CONFIG_DIR/rules"

# the HEAVY_* settings that take a call out of the queue
for v in HEAVY_DIR=/x HEAVY_UNITS=2 HEAVY_MAX_LOAD=100 HEAVY_MAX_MEM=100 HEAVY_HELD=1 HEAVY_LEASE=x HEAVY_ENFORCE=off HEAVY_ENFORCE=warn; do
  pay "$v heavy -w 3 1800 mvn -T 3 test"; run
  check "enforce: $v on a queued line: denied" "$(dec permissionDecision)/$(jf "$D" reason guard.deny)" "deny/override"
done
has "enforce: ... the message names the setting and says to remove it" "$(dec permissionDecisionReason)" '`HEAVY_ENFORCE`'
check "enforce: ... the setting is logged as an override" "$(jf "$D" overrides guard.deny)" HEAVY_ENFORCE
for v in HEAVY_SWEEP=off HEAVY_KEEP=1 HEAVY_GRACE=5 HEAVY_MAX_WAIT=60; do
  pay "$v heavy -w 3 1800 mvn -T 3 test"; run
  check "enforce: $v on a queued line passes" "$OUT/$RC" "/0"
done
check "enforce: ... and is logged as an override of a pass" "$(jf "$D" overrides guard.pass)" HEAVY_MAX_WAIT

# the person's own commands
pay 'heavy trust'; run
check "enforce: heavy trust is denied" "$(dec permissionDecision)" deny
has "enforce: ... only a person runs it" "$(dec permissionDecisionReason)" "only a person runs"
pay 'cd x && heavy guard off'; run
check "enforce: heavy guard off is denied" "$(dec permissionDecision)" deny
has "enforce: ... only a person changes the mode" "$(dec permissionDecisionReason)" "only a person changes the guard"
pay 'sudo /opt/x/bin/heavy guard observe'; run
check "enforce: heavy guard observe by path is denied" "$(dec permissionDecision)" deny
pay 'heavy guard report'; run
check "enforce: heavy guard report is not denied" "$OUT/$RC" "/0"
fresh sp
pay 'heavy trust' id=toolu_sp1; run
check "observe: heavy trust is not denied (observe never denies) ..." "$OUT/$RC" "/0"
check "observe: ... but it is logged as a would-deny" "$(jf "$D" reason guard.would_deny)" self-trust

# the quick-run rate limit (heavy-v2.md 5.4): 20 runs an hour from one session
fresh rate
printf 'mode = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"
perl -e 'my $now = time; open my $f, ">>", "$ARGV[0]/decisions.jsonl" or die; for (1 .. 20) { printf $f qq({"t":%d,"ev":"job.quick","v":2,"sess":"claude:sess-rate","pid":1,"limit":60,"rc":0,"wall":1}\n), $now - 60 }' "$S" 2>/dev/null || { mkdir -p "$S" && perl -e 'my $now = time; open my $f, ">>", "$ARGV[0]/decisions.jsonl" or die; for (1 .. 20) { printf $f qq({"t":%d,"ev":"job.quick","v":2,"sess":"claude:sess-rate","pid":1,"limit":60,"rc":0,"wall":1}\n), $now - 60 }' "$S"; }
pay 'heavy --quick 60 true' session=sess-rate; run
check "enforce: the 21st quick run in an hour is denied" "$(dec permissionDecision)/$(jf "$D" reason guard.deny)" "deny/quick-rate"
has "enforce: ... the message says what the limit is and points to the queue" "$(dec permissionDecisionReason)" "the limit is 20"
pay 'heavy --quick 60 true' session=sess-other; run
check "enforce: another session's quick runs are not counted" "$OUT/$RC" "/0"

# --- the settings file ------------------------------------------------------------------------------------------------------
fresh conf
mode_of() { pay 'mvn test'; run; if [ "$(dec permissionDecision)" = deny ]; then echo enforce; elif [ "$(nrec "$D" guard.would_deny)" -gt 0 ]; then echo observe; else echo other; fi; rm -f "$D"; }
check "conf: no file: observe" "$(mode_of)" observe
printf 'mode = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"; check "conf: mode = enforce" "$(mode_of)" enforce
printf '# a comment\n  mode   =   enforce  # why\nlog_commands = redacted\n' >"$HEAVY_CONFIG_DIR/guard.conf"; check "conf: spaces and a comment" "$(mode_of)" enforce
printf 'mode = banana\n' >"$HEAVY_CONFIG_DIR/guard.conf"; check "conf: an unknown mode is observe, never enforce" "$(mode_of)" observe
printf 'mode = ENFORCE\n' >"$HEAVY_CONFIG_DIR/guard.conf"; check "conf: a mode in capitals is observe" "$(mode_of)" observe
printf 'mode = enforce\nmode = observe\n' >"$HEAVY_CONFIG_DIR/guard.conf"; check "conf: the first of two lines counts" "$(mode_of)" enforce
printf 'mod\000e = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"; check "conf: a file with a NUL byte is observe" "$(mode_of)" observe
head -c 3000 /dev/urandom >"$HEAVY_CONFIG_DIR/guard.conf"; check "conf: a file of random bytes is observe" "$(mode_of)" observe
perl -e 'print "mode = enforce\n" . ("# x\n" x 40000)' >"$HEAVY_CONFIG_DIR/guard.conf"; check "conf: a file over 64 KiB is observe" "$(mode_of)" observe
rm "$HEAVY_CONFIG_DIR/guard.conf"; mkdir "$HEAVY_CONFIG_DIR/guard.conf"; check "conf: a directory where the file should be is observe" "$(mode_of)" observe; rmdir "$HEAVY_CONFIG_DIR/guard.conf"
printf 'mode = observe\n' >"$HEAVY_CONFIG_DIR/guard.conf"; export HEAVY_GUARD_MODE=enforce; check "conf: HEAVY_GUARD_MODE overrides the file" "$(mode_of)" enforce; unset HEAVY_GUARD_MODE
printf 'mode = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"; export HEAVY_GUARD_MODE=banana; check "conf: ... an unknown override does not turn anything off or on" "$(mode_of)" enforce; unset HEAVY_GUARD_MODE
fresh off; printf 'mode = off\n' >"$HEAVY_CONFIG_DIR/guard.conf"; pay 'mvn test'; run
check "conf: mode off: exit 0, no output, no record at all" "$RC/$OUT/$(ls "$S" 2>/dev/null | grep -c jsonl)" "0//0"
printf 'mode = observe\nobserve_hint = yes\n' >"$HEAVY_CONFIG_DIR/guard.conf"; pay 'mvn test'; run
check "conf: observe_hint = yes: a note, not a decision" "$(dec permissionDecision)" "-"
has "conf: ... the note has the suggestion" "$(dec additionalContext)" "heavy -w 3 1800 mvn test -T 3"

# --- not a call the guard looks at, or not a call at all -----------------------------------------------------------------------
fresh bad
for case in 'garbage:not json at all' 'empty:' 'truncated:{"tool_name":"Bash","tool_input":{"command":"mvn te' 'array:[1,2,3]' 'number:42'; do
  name=${case%%:*}; body=${case#*:}
  pay x raw="$body"; run
  check "malformed input ($name): exit 0, nothing on stdout" "$RC/$OUT" "0/"
  [ "$(printf '%s\n' "$ERR" | grep -c .)" -le 1 ]; check "malformed input ($name): at most one line on stderr" "$?" 0
done
pay x raw='{"tool_name":"Bash","tool_use_id":"toolu_bad1","session_id":"s","tool_input":{"command":"mvn test'; run
check "truncated JSON that the prefilter matches: exit 0, nothing on stdout" "$RC/$OUT" "0/"
check "... a guard.error is logged (stage json), without the text of the input" "$(jf "$D" stage guard.error)/$(jf "$D" error guard.error)" "json/bad json"
fresh tools
pay 'mvn test' tool=Read; run
check "another tool: exit 0, no output" "$RC/$OUT/$ERR" "0//"
check "another tool: no record at all" "$(ls "$S" 2>/dev/null | grep -c jsonl)" 0
pay 'review the code' tool=Task; run
check "a Task (subagent launch) call: ignored, no record" "$RC/$OUT/$(ls "$S" 2>/dev/null | grep -c jsonl)" "0//0"
pay 'review the code' tool=Agent; run
check "an Agent (subagent launch) call: ignored, no record" "$RC/$OUT/$(ls "$S" 2>/dev/null | grep -c jsonl)" "0//0"
pay 'mvn test' agent=agent-7 id=toolu_sub1; run
check "a Bash call made inside a subagent is guarded like any other" "$(jf "$D" reason guard.would_deny)" heavy
pay 'mvn test' bg=1 timeout=600000 id=toolu_t1; run
check "the call's own flags are read: background" "$(jf "$D" bg guard.would_deny)" 1
printf '%s' '{"tool_name":"Bash","tool_input":{"description":"x"},"session_id":"s","tool_use_id":"toolu_nocmd"}' >"$T/nocmd"; run "$T/nocmd"
check "a Bash call with no command: exit 0, nothing on stdout" "$RC/$OUT" "0/"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
