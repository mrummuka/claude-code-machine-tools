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
export HOME="$T/home" HEAVY_UNITS=4 HEAVY_ON_BATTERY=ignore HEAVY_MAX_THERMAL=5 HEAVY_MAX_SWAPOUT=1000000000 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_STATE_HOME="$T/xdg-must-stay-empty" XDG_CONFIG_HOME="$T/xdg-must-stay-empty"
mkdir -p "$HOME" "$T/work"
cd "$T/work" || exit 1
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 (no '$3' in: $2)" ;; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1 ('$3' is in: $2)" ;; *) ok "$1" ;; esac; }
fresh() { export HEAVY_STATE_DIR="$T/state.$1" HEAVY_CONFIG_DIR="$T/cfg.$1"; S=$HEAVY_STATE_DIR; D=$S/decisions.jsonl; C=$S/calls.jsonl; mkdir -p "$HEAVY_CONFIG_DIR"; unset HEAVY_GUARD_MODE; }
# jf FILE FIELD [EVENT]: the FIELD of the last record (of EVENT) in FILE, "-" when it has none or the record lacks the field
jf() {
  perl -MJSON::PP -e '
    my ($file, $field, $ev) = @ARGV; my $v;
    open my $h, "<", $file or do { print "-\n"; exit };
    while (<$h>) { my $r = eval { decode_json($_) } or next; next if defined $ev && length $ev && ($r->{ev} // "") ne $ev; $v = $r->{$field} }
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
deny_case "a flag is not added after --" 'mvn test -- foo' 'heavy -w 3 1800 mvn test -- foo'
check "enforce: ... the command line is exactly that" "$(dec permissionDecisionReason | sed -n 3p)" "  heavy -w 3 1800 mvn test -- foo"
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
check "enforce: ... the suggestion replaces the quick wrapper, it does not nest in it" "$(dec permissionDecisionReason | sed -n 3p | sed 's/^  //')" "heavy -w 3 1800 mvn test -T 3"
pay 'cd app && heavy --quick 60 mvn test | tee log'; run
check "enforce: ... in a line of other commands too" "$(dec permissionDecisionReason | sed -n 3p | sed 's/^  //')" "cd app && heavy -w 3 1800 mvn test -T 3 | tee log"
pay 'heavy  --quick   60  mvn   test'; run
check "enforce: ... with the agent's own spacing" "$(dec permissionDecisionReason | sed -n 3p | sed 's/^  //')" "heavy -w 3 1800 mvn   test -T 3"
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
# the two refusals hold in every mode, observe included (guard-hook.md section 2): they are the only things observe ever denies
fresh sp
pay 'heavy trust' id=toolu_sp1; run
check "observe: heavy trust is denied ..." "$(dec permissionDecision)/$RC" "deny/0"
has "observe: ... with the message that only a person runs it" "$(dec permissionDecisionReason)" "only a person runs"
check "observe: ... logged as a real denial with its reason, not as a would-deny" "$(jf "$D" reason guard.deny)/$(nrec "$D" guard.would_deny)" "self-trust/0"
pay 'heavy guard off' id=toolu_sp2; run
check "observe: heavy guard off is denied, reason self-guard" "$(dec permissionDecision)/$(jf "$D" reason guard.deny)" "deny/self-guard"
ln -s "$BIN" "$T/work/h"
for c in 'heavy  trust' 'command heavy trust' 'env X=1 heavy guard off' "sh -c 'heavy guard off'" '/opt/x/bin/heavy guard observe' './bin/heavy guard off' 'cd x && heavy trust' \
         'sudo -u me heavy guard enforce' "heavy 'guard' off" "eval 'heavy trust'" 'timeout 5 heavy trust' 'nohup heavy guard off' 'mvn test && heavy trust' \
         './h trust' "$T/work/h guard off" 'heavy -w 1 60 heavy guard off' 'FOO=1 heavy trust ~/repo' \
         '/usr/bin/env heavy trust' '/usr/bin/sudo heavy trust' '/usr/bin/timeout 5 heavy trust' '/usr/bin/env -i X=1 heavy trust' '/usr/bin/nohup heavy guard off' \
         './sudo heavy trust' '/usr/bin/env ./h trust' '/usr/bin/env /opt/x/bin/heavy guard observe'; do
  for m in observe enforce; do
    printf 'mode = %s\n' "$m" >"$HEAVY_CONFIG_DIR/guard.conf"
    pay "$c"; run
    check "$m: '$c' is denied" "$(dec permissionDecision)" deny
  done
done
for c in '/usr/bin/echo heavy trust' '/usr/bin/env echo heavy trust' '/bin/cat heavy guard off' 'heavy guard report' 'heavy guard status' 'heavy guard' 'echo heavy trust' 'grep -r "heavy trust" docs' 'git commit -m "heavy guard off"' 'cat heavy trust' 'heavy 5 echo heavy trust' 'heavy log' 'heavy trustworthy' 'ls ./h'; do
  printf 'mode = observe\n' >"$HEAVY_CONFIG_DIR/guard.conf"
  pay "$c"; run
  check "observe: '$c' is not denied" "$(dec permissionDecision)" "-"
done
printf 'mode = observe\n' >"$HEAVY_CONFIG_DIR/guard.conf"
pay 'mvn test' ; run
check "observe: nothing else is ever denied (a heavy call)" "$OUT/$RC" "/0"
printf 'mode = off\n' >"$HEAVY_CONFIG_DIR/guard.conf"
pay 'heavy trust'; run
check "off: the guard does nothing at all, these two included" "$OUT/$RC" "/0"
rm -f "$T/work/h"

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
mkfifo "$HEAVY_CONFIG_DIR/guard.conf"; start=$(date +%s); m=$(mode_of); end=$(date +%s); check "conf: a FIFO where the file should be is observe, and does not block" "$m/$([ $((end - start)) -le 2 ] && echo fast)" observe/fast; rm "$HEAVY_CONFIG_DIR/guard.conf"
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
check "... and the kind of subagent is logged" "$(jf "$D" agent_type guard.would_deny)/$(jf "$C" agent_type call.start)" "general-purpose/general-purpose"
pay 'mvn test' bg=1 timeout=600000 id=toolu_t1; run
check "the call's own flags are read: background" "$(jf "$D" bg guard.would_deny)" 1
printf '%s' '{"tool_name":"Bash","tool_input":{"description":"x"},"session_id":"s","tool_use_id":"toolu_nocmd"}' >"$T/nocmd"; run "$T/nocmd"
check "a Bash call with no command: exit 0, nothing on stdout" "$RC/$OUT" "0/"


# --- fail-open: whatever goes wrong, the call goes on ---------------------------------------------------------------------------
# silent MODE: the guard in MODE on `mvn test` says nothing, exits 0, leaves at most one line on stderr
silent() {
  local name=$1; shift
  [ "$RC" = 0 ]; check "$name: exit 0" "$?" 0
  check "$name: nothing on stdout" "$OUT" ""
  check "$name: at most one line on stderr" "$([ "$(printf '%s' "$ERR" | grep -c .)" -le 1 ] && echo yes)" yes
}
fresh open
printf 'mode = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"
pay 'mvn test' id=toolu_f0
HEAVY_LIB="$T/no-such-lib" run
silent "a missing library"
has "a missing library: one line says so" "$ERR" "heavy-guard: cannot run"
broken_lib() { mkdir -p "$T/$1"; cp -R "$ROOT/lib" "$T/$1/lib"; cp -R "$ROOT/share" "$T/$1/share"; printf '%s\n' "$3" >"$T/$1/lib/Heavy/$2.pm"; }
broken_lib cls Classify 'package Heavy::Classify; die "classifier is broken\n";'
HEAVY_LIB="$T/cls/lib" run
silent "a classifier that dies"
check "a classifier that dies: guard.error with the stage" "$(jf "$D" stage guard.error)" classify
broken_lib log Log 'package Heavy::Log; use strict; $x = ;'
HEAVY_LIB="$T/log/lib" run
silent "a log module that does not compile"
broken_lib sug Suggest 'package Heavy::Suggest; die "suggest is broken\n";'
HEAVY_LIB="$T/sug/lib" run
silent "a message builder that dies (enforce mode: no deny)"
check "... guard.error says where" "$(jf "$D" stage guard.error)" suggest
export HEAVY_TEST=1
for stage in read prefilter log json classify decide suggest; do
  rm -f "$D" "$C"; HEAVY_GUARD_FAULT=$stage run
  silent "fault in stage $stage"
  [ "$stage" = read ] || check "fault in stage $stage: guard.error names it" "$(jf "$D" stage guard.error)" "$stage"
done
pay 'mvn test' event=post id=toolu_f0 rc=0; rm -f "$D" "$C"; HEAVY_GUARD_FAULT=post "$GUARD" --agent claude --post <"$T/pay" >"$T/o" 2>"$T/e"; RC=$?; OUT=$(cat "$T/o"); ERR=$(cat "$T/e")
silent "fault in the post hook"
check "fault in the post hook: guard.error names it" "$(jf "$D" stage guard.error)" post
unset HEAVY_TEST
pay 'mvn test'; rm -f "$D"; HEAVY_GUARD_FAULT=classify run
check "HEAVY_GUARD_FAULT does nothing without HEAVY_TEST: the call is guarded" "$(dec permissionDecision)" deny
# a hang ends at the alarm
export HEAVY_TEST=1
# Alarms.pm notes every alarm the guard sets: one of 3 s and no `alarm 0` after it is a guard that was cut there
mkdir -p "$T/alarms"
cat >"$T/alarms/Alarms.pm" <<'PM'
package Alarms;
BEGIN { *CORE::GLOBAL::alarm = sub { if ($0 =~ /heavy-guard/) { open my $h, ">>", $ENV{ALARMS}; print $h "$_[0]\n"; close $h } CORE::alarm($_[0]) } }
1;
PM
ALARMS=$T/alarms/log PERL5OPT="-I$T/alarms -MAlarms" HEAVY_GUARD_FAULT=hang run
silent "a hang"
check "a hang: ends at the guard's alarm of 3 s" "$(tr '\n' ' ' <"$T/alarms/log")" "3 "
unset HEAVY_TEST
# the log cannot be written
fresh nolog
printf 'mode = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"
: >"$T/a-file"; export HEAVY_STATE_DIR="$T/a-file/state"
pay 'mvn test'; run
check "an unwritable log (a file in the path): the deny is still given" "$(dec permissionDecision)/$RC" "deny/0"
check "an unwritable log: at most one line on stderr" "$([ "$(printf '%s' "$ERR" | grep -c .)" -le 1 ] && echo yes)" yes
export HEAVY_STATE_DIR="$T/state.nolog"; mkdir -p "$HEAVY_STATE_DIR"; chmod 500 "$HEAVY_STATE_DIR"
run
check "a read-only state directory: the deny is still given" "$(dec permissionDecision)/$RC" "deny/0"
check "a read-only state directory: at most one line on stderr" "$([ "$(printf '%s' "$ERR" | grep -c .)" -le 1 ] && echo yes)" yes
printf 'mode = observe\n' >"$HEAVY_CONFIG_DIR/guard.conf"; run
silent "a read-only state directory in observe mode"
chmod 700 "$HEAVY_STATE_DIR"
# the classifier's budget: a line too long to follow is unknown, which passes
fresh budget
printf 'mode = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"
long=$(perl -e 'print "echo a; " x 30000, "mvn test"')
pay "$long"; run
silent "a command too long for the classifier"
check "a command too long for the classifier: logged as a pass of class unknown" "$(jf "$D" class guard.pass)" unknown
perl -e 'print "echo ", "a" x 1100000' >"$T/huge.cmd"; pay x file="$T/huge.cmd"; run
silent "a command over 1 MiB"
# a symlink where a log should be is not written through
fresh link
mkdir -p "$S"; : >"$T/target"; ln -s "$T/target" "$C"
pay 'ls'; run
silent "a symlink in place of the calls log"
check "... is not written through" "$(wc -c <"$T/target" | tr -d ' ')" 0

# --- the hot path, counted --------------------------------------------------------------------------------------------------------
fresh hot
trace() { TRACE=$(HEAVY_TRACE=1 perl -e 'alarm shift; exec @ARGV' 20 "$GUARD" --agent claude <"$T/pay" 2>&1 >/dev/null | grep '^heavy-guard trace'); }
pay 'ls -la'; run; trace    # the first call makes the prefilter; the second is the one that is counted
check "hot path: a light call loads only the guard's own modules" "$TRACE" "heavy-guard trace: loaded=Heavy/Fs.pm,Heavy/Guard.pm,Heavy/GuardConf.pm,Heavy/Log.pm,Heavy/Prefilter.pm children=0"
pay 'cat README.md | grep -n foo | wc -l'; trace
hasnt "hot path: a pipeline of light commands loads no JSON::PP" "$TRACE" "JSON"
hasnt "hot path: ... no POSIX" "$TRACE" "POSIX"
hasnt "hot path: ... no Time::HiRes" "$TRACE" "Time/"
hasnt "hot path: ... no classifier" "$TRACE" "Classify"
has "hot path: ... and starts no child" "$TRACE" "children=0"
check "hot path: the second run finds the prefilter made by the first (the rules were not read)" "$(ls "$HEAVY_CONFIG_DIR" | grep -c '^prefilter$')" 1
pay 'mvn test'; trace
has "hot path: a call the prefilter matches loads the classifier" "$TRACE" "Heavy/Classify.pm"
has "hot path: ... and the JSON parser" "$TRACE" "JSON/PP.pm"
has "hot path: ... and still starts no child" "$TRACE" "children=0"
# the prefilter follows the rules
fresh pf
pay 'mytool run'; run
check "prefilter: a command no rule knows is not matched" "$(jf "$C" pre call.start)" 0
printf 'heavy -w 2 -t 300 mytool *\n' >"$HEAVY_CONFIG_DIR/rules"
pay 'mytool run'; run
check "prefilter: a new rule of the user's is matched at once (the prefilter is made again)" "$(jf "$C" pre call.start)/$(jf "$D" reason guard.would_deny)" "1/heavy"
mkdir -p "$T/repo/.git" "$T/repo/.heavy" "$T/repo/sub"; printf 'heavy -w 2 -t 300 repotool *\n' >"$T/repo/.heavy/rules"
pay 'repotool zzz' cwd="$T/repo/sub"; run
check "prefilter: a call from a repository with its own rules file is looked at (an untrusted file may tighten)" "$(jf "$C" pre call.start)/$(jf "$D" reason guard.would_deny)" "1/heavy"
pay 'repotool zzz' cwd="$T/work"; run
check "prefilter: ... one from elsewhere is not" "$(jf "$C" pre call.start)" 0
printf 'heavy -w 2 -t 300 mytool *\nbroken line here\n' >"$HEAVY_CONFIG_DIR/rules"
pay 'mytool run'; run
check "prefilter: a rules file with a bad line still works" "$(jf "$C" pre call.start)" 1

# a rules file that arrives with an old mtime (cp -p, rsync -t, mv of an old file) or as another target of a link is still picked up
fresh pfo
pay 'mytool build'; run
check "prefilter (old file): before the rules file arrives, 'mytool build' is not matched" "$(jf "$C" pre call.start)" 0
printf 'heavy -n mytool -w 2 -t 600 mytool *\n' >"$T/rules.old"; touch -t 200001010000 "$T/rules.old"; mv "$T/rules.old" "$HEAVY_CONFIG_DIR/rules"
pay 'mytool build'; run
check "prefilter (old file): a rules file moved in with the date of the year 2000 is picked up" "$(jf "$C" pre call.start)/$(jf "$D" reason guard.would_deny)" "1/heavy"
rm "$HEAVY_CONFIG_DIR/rules"
pay 'mytool build'; run
check "prefilter (old file): ... and when it is gone the prefilter forgets it" "$(jf "$C" pre call.start)" 0
fresh pfl
printf 'heavy -n toola -w 2 -t 600 toola *\n' >"$T/rules.a"; printf 'heavy -n toolb -w 2 -t 600 toolb *\n' >"$T/rules.b"
touch -t 200001010000 "$T/rules.a" "$T/rules.b"
ln -s "$T/rules.a" "$HEAVY_CONFIG_DIR/rules"
pay 'toola x'; run
check "prefilter (link): a rules file that is a link to a file is read" "$(jf "$C" pre call.start)" 1
pay 'toolb x'; run
check "prefilter (link): ... and the other file's rule is not matched" "$(jf "$C" pre call.start)" 0
rm "$HEAVY_CONFIG_DIR/rules"; ln -s "$T/rules.b" "$HEAVY_CONFIG_DIR/rules"
pay 'toolb x'; run
check "prefilter (link): the link moved to another file (same date): its rule is matched" "$(jf "$C" pre call.start)" 1

# an edit in the second the cache was made, same size, same mtime, same inode: nothing but "as new as the cache" tells
fresh pfs
printf 'heavy -n toola -w 2 -t 600 toola *\n' >"$HEAVY_CONFIG_DIR/rules"
pay 'toola x'; run
touch -r "$HEAVY_CONFIG_DIR/rules" "$T/ref"
printf 'heavy -n toolb -w 2 -t 600 toolb *\n' >"$HEAVY_CONFIG_DIR/rules"    # in place: the same inode, as long as the name is the same
touch -r "$T/ref" "$HEAVY_CONFIG_DIR/rules"; touch -r "$T/ref" "$HEAVY_CONFIG_DIR/prefilter"
pay 'toolb x'; run
check "prefilter (same second): an edit as new as the cache is seen" "$(jf "$C" pre call.start)" 1

for c in 'watch ls' 'docker-compose build' 'podman-compose up -d' 'run-s lint build' 'run-p a b' 'npm-run-all x' 'm""vn test' "'mvn' test"; do
  pay "$c"; run
  check "prefilter: '$c' is matched" "$(jf "$C" pre call.start)" 1
done
out=$(perl -e 'alarm shift; exec @ARGV' 120 perl "$ROOT/tests/guard/unit_prefilter.pl" 2>&1); rc=$?
echo "$out" | grep -E '^(FAIL|Can.t|syntax error)'
check "unit_prefilter.pl (every non-light row of the classifier's corpus is matched): $(echo "$out" | tail -1)" "$rc" 0
# the prefilter belongs to the code that made it: another tree with another head list makes it again
for t in t1 t2; do mkdir -p "$T/$t"; cp -R "$ROOT/lib" "$ROOT/share" "$ROOT/bin" "$T/$t/"; done
sed -i.bak 's/qw(cargo go java node docker podman docker-compose podman-compose)/qw(cargo go java node docker podman docker-compose podman-compose zzhead)/' "$T/t2/lib/Heavy/Tools.pm"
find "$T/t1" "$T/t2" -type f -exec touch -t 202001010000 {} +    # older than any prefilter: only the tree can tell them apart
fresh trees
pay 'ls'
"$T/t2/bin/heavy-guard" --agent claude <"$T/pay" >/dev/null 2>&1
check "prefilter: made by tree 2 it has tree 2's head" "$(grep -c zzhead "$HEAVY_CONFIG_DIR/prefilter")" 1
"$T/t1/bin/heavy-guard" --agent claude <"$T/pay" >/dev/null 2>&1
check "prefilter: tree 1 finds it made by another tree and makes it again" "$(grep -c zzhead "$HEAVY_CONFIG_DIR/prefilter")" 0
"$T/t2/bin/heavy-guard" --agent claude <"$T/pay" >/dev/null 2>&1
check "prefilter: ... and so does tree 2 after it" "$(grep -c zzhead "$HEAVY_CONFIG_DIR/prefilter")" 1

# --- the calls log: start and end ----------------------------------------------------------------------------------------------
fresh calls
pay 'sleep 100' id=toolu_c1 session=sess-c; run
now=$(date +%s)
perl -e 'my ($f, $n) = @ARGV; local $/; open my $h, "<", $f or die; my $t = <$h>; close $h; $t =~ s/^\{"t":\d+/{"t":@{[$n - 45]}/; open $h, ">", $f or die; print $h $t' "$C" "$now"
pay 'sleep 100' event=post id=toolu_c1 session=sess-c rc=0
HEAVY_TEST=1 HEAVY_TEST_NOW=$now "$GUARD" --agent claude --post <"$T/pay" >"$T/o" 2>"$T/e"; RC=$?    # the log's clock is the test's: a second boundary cannot move the duration
check "post: exit 0, nothing on stdout, nothing on stderr" "$RC/$(cat "$T/o")/$(cat "$T/e")" "0//"
check "post: a call.end is logged" "$(nrec "$C" call.end)" 1
check "post: ... with the call id and the session" "$(jf "$C" tool_use_id call.end)/$(jf "$C" sess call.end)" "toolu_c1/claude:sess-c"
check "post: ... the duration since the start record (45 s, to the second)" "$(jf "$C" dur call.end)" 45
check "post: ... the exit code the payload has" "$(jf "$C" rc call.end)" 0
check "post: ... a call over 30 s carries the shape and class of its command" "$(jf "$C" shape call.end)/$(jf "$C" class call.end)" "sleep <1>/light"
pay 'ls' id=toolu_c2; run
pay 'ls' event=post id=toolu_c2
"$GUARD" --agent claude --event post <"$T/pay" >"$T/o" 2>"$T/e"
check "post (--event post): a short call has a duration and no command fields" "$(jf "$C" tool_use_id call.end)/$(jf "$C" dur call.end)/$(jf "$C" shape call.end)/$(jf "$C" rc call.end)" "toolu_c2/0/-/-"
pay 'ls' event=post id=toolu_nostart
"$GUARD" --agent claude --post <"$T/pay" >"$T/o" 2>"$T/e"
check "post: a call with no start record has an end record with no duration" "$(jf "$C" tool_use_id call.end)/$(jf "$C" dur call.end)" "toolu_nostart/-"
pay 'ls' event=post tool=Read
n=$(nrec "$C"); "$GUARD" --agent claude --post <"$T/pay" >"$T/o" 2>"$T/e"
check "post: another tool leaves no record" "$(nrec "$C")" "$n"
printf 'mode = off\n' >"$HEAVY_CONFIG_DIR/guard.conf"; pay 'ls' event=post id=toolu_off
"$GUARD" --agent claude --post <"$T/pay" >"$T/o" 2>"$T/e"
check "post: mode off leaves no record" "$(nrec "$C")" "$n"
rm "$HEAVY_CONFIG_DIR/guard.conf"
pay 'ls' event=post id=toolu_c2; printf '%s' 'not json' | "$GUARD" --agent claude --post >"$T/o" 2>"$T/e"; check "post: garbage input: exit 0" "$?" 0
"$GUARD" --agent nobody <"$T/pay" >"$T/o" 2>"$T/e"; check "an unknown agent: exit 0, nothing on stdout" "$?/$(cat "$T/o")" "0/"
"$GUARD" --bogus <"$T/pay" >"$T/o" 2>"$T/e"; check "an unknown option: exit 0, nothing on stdout" "$?/$(cat "$T/o")" "0/"
"$GUARD" <"$T/pay" >"$T/o" 2>"$T/e"; check "no arguments: exit 0" "$?" 0

# run through a symlink (the installed form), the guard finds its library
ln -s "$GUARD" "$T/linked-guard"; fresh link2
pay 'mvn test' id=toolu_ln1; OUT=$("$T/linked-guard" --agent claude <"$T/pay" 2>"$T/err"); RC=$?
check "run through a symlink: exit 0, silent, and the decision is logged" "$RC/$OUT/$(cat "$T/err")/$(jf "$D" reason guard.would_deny)" "0///heavy"
# rotation under guards: a small log limit, every line of every generation still parses
fresh rotg
pids=""
for i in 1 2 3 4; do ( for j in $(seq 25); do perl "$ROOT/tests/guard/mkpayload.pl" 'mvn test' id="toolu_r${i}_$j" session="sess-$i" | HEAVY_LOG_MAX=6K perl -e 'alarm shift; exec @ARGV' 20 "$GUARD" --agent claude >/dev/null 2>&1; done ) & pids="$pids $!"; done
wait $pids
[ "$(ls "$S" | grep -c "jsonl\.[123]")" -ge 1 ]; check "4 guards x 25 calls under a 6 KiB log limit: the log rotated" "$?" 0
check "... and every line of every generation parses" "$(cat "$S"/*.jsonl* 2>/dev/null | perl -MJSON::PP -e 'my ($n, $bad) = (0, 0); while (<STDIN>) { next unless /\S/; $n++; $bad++ unless eval { decode_json($_) } } print $n > 100 ? "$bad bad" : "only $n lines"')" "0 bad"

# --- many guards at once: no record torn, none lost --------------------------------------------------------------------------------
fresh conc
pids=""
for i in $(seq 12); do
  ( for j in $(seq 15); do perl "$ROOT/tests/guard/mkpayload.pl" 'mvn test' id="toolu_c${i}_$j" session="sess-$i" | perl -e 'alarm shift; exec @ARGV' 20 "$GUARD" --agent claude >/dev/null 2>&1; done ) & pids="$pids $!"
done
wait $pids
check "12 guards x 15 calls: 180 start records, 180 decisions" "$(nrec "$C" call.start)/$(nrec "$D" guard.would_deny)" "180/180"
check "... every line of both logs parses, none is empty" "$(perl -MJSON::PP -e 'my $bad = 0; for my $f (@ARGV) { open my $h, "<", $f or die; while (<$h>) { $bad++ unless eval { decode_json($_) } } } print $bad' "$C" "$D")" 0
check "... every call id once" "$(perl -MJSON::PP -e 'my %s; open my $h, "<", $ARGV[0] or die; while (<$h>) { my $r = decode_json($_); $s{$r->{tool_use_id}}++ } print scalar(keys %s), "/", scalar(grep { $_ > 1 } values %s)' "$C")" "180/0"

# --- nothing of a command's values reaches a log ----------------------------------------------------------------------------------
fresh leak
W=ZXQSECRET9
export HEAVY_TEST=1
leak_calls() {
  for mode in observe enforce; do
    printf 'mode = %s\n' "$mode" >"$HEAVY_CONFIG_DIR/guard.conf"
    for c in "mvn test -Dpassword=$W" "API_KEY=$W mvn test" "npm run $W" "git push https://user:$W@host/repo.git" "echo '$W' && mvn test" \
             "heavy -w 3 1800 mvn test -Dtoken=$W" "heavy -w 2 600 pytest --token=$W" "curl -H 'Authorization: Bearer $W' https://example.com" "pytest -k $W" \
             "bash -c 'mvn test -Dsecret=$W'" "heavy --quick 60 echo $W" "cd $W && mvn test" "vitest --watch --reporter $W"; do
      pay "$c" id="toolu_$RANDOM" session="sess-leak"; run
      pay "$c" event=post id="$(jf "$C" tool_use_id call.start)" rc=0
      "$GUARD" --agent claude --post <"$T/pay" >/dev/null 2>&1
    done
  done
}
leak_calls
export HEAVY_NOW_OFFSET=0
# make the long ones count too: an end record 40 s after the start
perl -e 'my ($f) = @ARGV; local $/; open my $h, "<", $f or die; my $t = <$h>; close $h; $t =~ s/^\{"t":(\d+)/{"t":@{[$1 - 50]}/mg; open $h, ">", $f or die; print $h $t' "$C"
for c in "mvn test -Dpassword=$W" "echo $W"; do pay "$c" id=toolu_long; run; perl -e 'my ($f) = @ARGV; local $/; open my $h, "<", $f or die; my $t = <$h>; close $h; $t =~ s/^\{"t":(\d+)(.*toolu_long.*)$/{"t":@{[$1 - 50]}$2/mg; open $h, ">", $f or die; print $h $t' "$C"; pay "$c" event=post id=toolu_long rc=0; "$GUARD" --agent claude --post <"$T/pay" >/dev/null 2>&1; done
unset HEAVY_TEST
check "leak: the logs exist and have records" "$([ "$(nrec "$D")" -gt 20 ] && [ "$(nrec "$C")" -gt 20 ] && echo yes)" yes
check "leak: the word is in no file of the state directory" "$(grep -rlF "$W" "$S" | tr '\n' ' ')" ""
check "leak: ... nor in the config directory" "$(grep -rlF "$W" "$HEAVY_CONFIG_DIR" | wc -l | tr -d ' ')" 0
check "leak: heavy log shows none of it" "$("$BIN" log -n all | grep -cF "$W")" 0
check "leak: ... nor heavy log --json" "$("$BIN" log -n all --json | grep -cF "$W")" 0
check "leak: ... nor heavy log --calls" "$("$BIN" log -n all --calls --json | grep -cF "$W")" 0
check "leak: ... nor the key file's directory listing" "$(ls -la "$S" | grep -cF "$W")" 0
unset W


# --- the report, on logs made by tests/guard/Fixture.pm ---------------------------------------------------------------------------
out=$(perl -e 'alarm shift; exec @ARGV' 120 perl "$ROOT/tests/guard/unit_report.pl" 2>&1); rc=$?
echo "$out" | grep -E '^(FAIL|Can.t|syntax error)'
check "unit_report.pl: $(echo "$out" | tail -1)" "$rc" 0

# --- heavy guard status | enforce | observe | off ----------------------------------------------------------------------------------
fresh cli
H() { OUT=$(perl -e 'alarm shift; exec @ARGV' 60 "$BIN" "$@" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err"); }

# the answer is valid UTF-8 JSON for any text of the command (a Latin-1 letter, a character above U+00FF, raw UTF-8 and \u escapes)
fresh utf; printf 'mode = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"
for raw in '{"session_id":"u1","tool_name":"Bash","tool_use_id":"toolu_u1","cwd":"/tmp","tool_input":{"command":"echo héllo € 😀 && mvn test"}}' \
           "$(printf '{"session_id":"u1","tool_name":"Bash","tool_use_id":"toolu_u3","cwd":"/tmp","tool_input":{"command":"echo h\303\251llo && mvn test"}}')" \
           "$(printf '{"session_id":"u1","tool_name":"Bash","tool_use_id":"toolu_u2","cwd":"/tmp","tool_input":{"command":"echo h\303\251llo \342\202\254 && mvn test"}}')"; do
  OUT=$(printf '%s' "$raw" | perl -e 'alarm shift; exec @ARGV' 20 "$GUARD" --agent claude 2>"$T/err"); RC=$?; ERR=$(cat "$T/err")
  check "utf8: the call is denied, exit 0, no warning" "$(dec permissionDecision)/$RC/$ERR" "deny/0/"
  check "utf8: the answer is valid UTF-8 JSON that holds the text of the command" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = eval { JSON::PP->new->utf8->decode(<STDIN>) } or do { print "bad: $@"; exit }; my $m = $j->{hookSpecificOutput}{permissionDecisionReason}; print $m =~ /echo h\x{e9}llo/ ? "ok" : "text lost"')" ok
done

# the report's join: a would-denied call, then the suggestion as given (taken from the guard's own deny) in the same session, is
# "ran the wrapped form later", with real records made by the guard and not by hand (the hash of the wrapped line differs from the
# would-denied one: the join is on the command without the wrapper and the worker flag)
mkdir -p "$T/work/app" "$T/work/npmapp/app"
printf '{"scripts":{"test":"vitest run","e2e":"playwright test"},"devDependencies":{"vitest":"1"}}\n' >"$T/work/npmapp/package.json"
cp "$T/work/npmapp/package.json" "$T/work/npmapp/app/"
joined() {   # joined NAME CWD COMMAND [WANT_COMMAND]: the exact suggestion, run after the call, in the session of the call
  local name=$1 cwd=$2 cmd=$3 want=${4:-}
  fresh "j$name"; printf 'mode = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"
  pay "$cmd" session=jn cwd="$cwd" id=toolu_j0; run
  local sug; sug=$(dec permissionDecisionReason | sed -n 3p | sed 's/^  //')
  [ -n "$want" ] && check "join: the suggestion for '$cmd'" "$sug" "$want"
  printf 'mode = observe\n' >"$HEAVY_CONFIG_DIR/guard.conf"
  rm -f "$D" "$C"
  pay "$cmd" session=jn cwd="$cwd" id=toolu_j1; run
  pay "$sug" session=jn cwd="$cwd" id=toolu_j2; run
  check "join: the suggestion for '$cmd' passes as wrapped" "$(jf "$D" class guard.pass)" wrapped
  H guard report --json
  check "join: '$cmd' then its suggestion: ran wrapped later 1 of 1" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print $j->{summary}{would_deny_wrapped_later}, "/", $j->{summary}{would_deny}')" "1/1"
  H guard report
  check "join: ... the text of the report" "$(printf '%s' "$OUT" | grep -cE 'ran the wrapped form later +1 of 1')" 1
  check "join: ... accepted as suggested" "$(H guard report --json; printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print((grep { $_->{n} == 5 } @{ $j->{readiness} })[0]{detail} =~ /^(\d+ of \d+) would-denies later run wrapped took the suggestion as it was/ ? $1 : "no")')" "1 of 1"
}
joined mvn "$T/work/app" 'mvn test' 'heavy -w 3 1800 mvn test -T 3'
joined mvn2 "$T/work/app" 'mvn test -T 2' 'heavy -w 2 1800 mvn test -T 2'    # the call had its own flag: its hash is not the wrapped line's
joined cmp "$T/work/app" 'cd app && mvn test | tee log' 'cd app && heavy -w 3 1800 mvn test -T 3 | tee log'
joined cargo "$T/work/app" 'cargo test' 'heavy -w 3 1800 cargo test -j 3'
joined npm "$T/work/npmapp" 'npm test' 'heavy -w 3 900 npm test -- --maxWorkers=3'
# the worker flag of a package script reaches the script: after `--` for npm (which takes an option before it for itself), directly
# for the others (checked here for npm and bun; pnpm and yarn forward what follows the script name, as the manuals say)
sugg() {   # sugg CWD COMMAND: the suggested line of the deny
  fresh sg; printf 'mode = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"
  pay "$2" cwd="$1"; run
  SUG=$(dec permissionDecisionReason | sed -n 3p | sed 's/^  //')
}
while IFS=$'\t' read -r cmd want; do
  sugg "$T/work/npmapp" "$cmd"; check "suggestion: '$cmd'" "$SUG" "$want"
done <<'LIST'
npm run test	heavy -w 3 900 npm run test -- --maxWorkers=3
npm test -- --reporter=dot	heavy -w 3 900 npm test -- --reporter=dot --maxWorkers=3
npm run e2e	heavy -w 3 1800 npm run e2e -- --workers=2
cd app && npm test | tee log	cd app && heavy -w 3 900 npm test -- --maxWorkers=3 | tee log
pnpm test	heavy -w 3 900 pnpm test --maxWorkers=3
pnpm run test	heavy -w 3 900 pnpm run test --maxWorkers=3
yarn test	heavy -w 3 900 yarn test --maxWorkers=3
bun run test	heavy -w 3 900 bun run test --maxWorkers=3
npx vitest	heavy -w 3 900 npx vitest --maxWorkers=3
vitest run	heavy -w 3 900 vitest run --maxWorkers=3
sh -c "npm test"	heavy -w 3 900 npm run test -- --maxWorkers=3
bash -c 'npm run test'	heavy -w 3 900 npm run test -- --maxWorkers=3
sh -c "npm run test -- --reporter=dot"	heavy -w 3 900 npm run test -- --reporter=dot --maxWorkers=3
sh -c "pnpm test"	heavy -w 3 900 npm run test -- --maxWorkers=3
sh -c "cd app && npm test"	heavy -w 3 900 sh -c 'sh -c "cd app && npm test"'
LIST
sugg "$T/work/npmapp" 'sh -c "npm test"'
has "suggestion: in a string run by a shell the message says the flag goes after --" "$(dec permissionDecisionReason)" "after \`--\`"
sugg "$T/work/npmapp" "sh -c 'cd app && npm test'"
hasnt "suggestion: the whole-line fallback does not claim a flag it did not add" "$(dec permissionDecisionReason)" "keeps it to the cores"
# a HEAVY_* setting in the line is not carried into the suggestion (it would make the retry an override), wherever it stands
while IFS=$'\t' read -r cmd want; do
  sugg "$T/work/app" "$cmd"; check "suggestion without the HEAVY_ setting: '$cmd'" "$SUG" "$want"
done <<'LIST'
HEAVY_UNITS=2 mvn test	heavy -w 3 1800 mvn test -T 3
FOO=1 HEAVY_UNITS=2 BAR=2 mvn test -T 2	FOO=1 BAR=2 heavy -w 2 1800 mvn test -T 2
HEAVY_DIR='/a b' HEAVY_HELD=1 mvn test	heavy -w 3 1800 mvn test -T 3
env HEAVY_UNITS=2 mvn test	heavy -w 3 1800 env mvn test -T 3
cd x && HEAVY_DIR=y mvn test | tee log	cd x && heavy -w 3 1800 mvn test -T 3 | tee log
HEAVY_QUIET=1 mvn test	heavy -w 3 1800 mvn test -T 3
LIST
sugg "$T/work/app" "sh -c 'cd x; env HEAVY_UNITS=2 mvn test'"
has "suggestion: a setting inside a string run by a shell is named too" "$(dec permissionDecisionReason)" "HEAVY_UNITS"
sugg "$T/work/app" "bash -c 'HEAVY_UNITS=2 mvn test'"; check "suggestion: a command inside a string run by a shell, without its setting" "$SUG" "heavy -w 3 1800 mvn test -T 3"
sugg "$T/work/app" 'export HEAVY_UNITS=2; mvn test'
has "suggestion: a setting that cannot be left out of the line is named, not suggested around" "$(dec permissionDecisionReason)" "HEAVY_UNITS"
hasnt "suggestion: ... and the retry is not a command that forges" "$(dec permissionDecisionReason)" "heavy -w 3 1800 mvn"
sugg "$T/work/npmapp" 'npm test'
has "suggestion: the message says what the flag does for an npm script" "$(dec permissionDecisionReason)" "after \`--\`"
sugg "$T/work/app" 'gradle build'
hasnt "suggestion: gradle's --no-daemon is not said to limit the cores" "$(dec permissionDecisionReason)" "keeps it to the cores"
has "suggestion: ... it is said to stop the daemon outliving the job" "$(dec permissionDecisionReason)" "daemon"
sugg "$T/work/app" 'mvn test'
has "suggestion: -T keeps it to the cores it reserved" "$(dec permissionDecisionReason)" "keeps it to the cores it reserved"
# a different width or limit than the suggestion is joined, but not accepted as given
fresh jw; printf 'mode = observe\n' >"$HEAVY_CONFIG_DIR/guard.conf"
pay 'mvn test' session=jn cwd="$T/work/app" id=toolu_w1; run
pay 'heavy -w 1 1800 mvn test -T 1' session=jn cwd="$T/work/app" id=toolu_w2; run
H guard report --json
check "join: a smaller width is still the wrapped form later" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print $j->{summary}{would_deny_wrapped_later}')" 1
pay 'heavy -w 3 1800 mvn test -T 3' session=other cwd="$T/work/app" id=toolu_w3; run
H guard report --json
check "join: another session's wrapped call is not the same agent's" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print $j->{summary}{would_deny_wrapped_later}')" 1
# the two refusals are real denials: counted as such by reason, and apart from the would-denies the checklist is about
fresh selfr; printf 'mode = observe\n' >"$HEAVY_CONFIG_DIR/guard.conf"
pay 'heavy trust' session=sr id=toolu_sr1; run
pay 'env X=1 heavy guard off' session=sr id=toolu_sr2; run
pay 'heavy guard enforce' session=sr id=toolu_sr3; run
pay 'mvn test' session=sr id=toolu_sr4; run
H guard report --json
check "report: the refusals by reason, the would-denies without them" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); my $s = $j->{summary}; print join "/", map { $s->{$_} // "-" } qw(self_trust self_guard would_deny deny)')" "1/2/1/0"
H guard report
check "report: ... and a line of the text about them" "$(printf '%s' "$OUT" | grep -cE 'refused \(only a person\) +3 \(self-trust 1, self-guard 2\)')" 1
fresh cli
H guard status
check "guard status: no settings file: observe, exit 0" "$RC/$OUT" "$(printf '0/heavy guard: mode observe\n  settings: %s/guard.conf (not there: the default, observe)' "$HEAVY_CONFIG_DIR")"
H guard enforce
check "guard enforce with no evidence: refused, exit 1" "$RC" 1
has "guard enforce: ... the message lists what is missing" "$ERR" "5 of 5 items of the evidence checklist are not met"
has "guard enforce: ... and says how to force it" "$ERR" "heavy guard enforce --force"
check "guard enforce: ... the settings file is not made" "$(ls "$HEAVY_CONFIG_DIR" | grep -c guard.conf)" 0
check "guard enforce: ... no guard.mode is logged" "$(nrec "$D" guard.mode)" 0
printf '# my settings\nobserve_hint = yes\nmode = observe\n' >"$HEAVY_CONFIG_DIR/guard.conf"
H guard enforce --force
check "guard enforce --force: exit 0" "$RC" 0
has "guard enforce --force: says what changed, and that it was forced" "$OUT" "mode observe -> enforce (forced"
check "guard enforce --force: the mode is in the file" "$(grep -c '^mode = enforce$' "$HEAVY_CONFIG_DIR/guard.conf")" 1
check "guard enforce --force: the other lines are kept" "$(grep -c -e '^# my settings$' -e '^observe_hint = yes$' "$HEAVY_CONFIG_DIR/guard.conf")" 2
check "guard enforce --force: the file is for its owner only" "$(perl -e 'printf "%o", (stat shift)[2] & 0777' "$HEAVY_CONFIG_DIR/guard.conf")" 600
check "guard enforce --force: guard.mode is logged with the mode, the one before and why" "$(jf "$D" mode guard.mode)/$(jf "$D" prev guard.mode)/$(jf "$D" why guard.mode)" "enforce/observe/forced"
pay 'mvn test'; run
check "guard enforce --force: the guard denies at the next call" "$(dec permissionDecision)" deny
H guard status
has "guard status: enforce" "$OUT" "mode enforce"
H guard enforce
check "guard enforce when it is enforce already: says so, exit 0" "$RC/$OUT" "0/heavy guard: already in mode enforce"
check "... and logs no second guard.mode" "$(nrec "$D" guard.mode)" 1
H guard observe
check "guard observe: exit 0, the mode changes back" "$RC/$(grep -c '^mode = observe$' "$HEAVY_CONFIG_DIR/guard.conf")" "0/1"
check "guard observe: guard.mode is logged (no reason, no check)" "$(jf "$D" mode guard.mode)/$(jf "$D" prev guard.mode)/$(jf "$D" why guard.mode)" "observe/enforce/-"
run
check "guard observe: the guard no longer denies (the hint in the file is kept: a note, no decision)" "$(dec permissionDecision)/$(dec additionalContext | grep -c "heavy -w 3 1800 mvn test")" "-/1"
H guard off
check "guard off: exit 0, mode off" "$RC/$(grep -c '^mode = off$' "$HEAVY_CONFIG_DIR/guard.conf")/$(jf "$D" mode guard.mode)" "0/1/off"
export HEAVY_GUARD_MODE=enforce; H guard status
has "guard status: says when HEAVY_GUARD_MODE overrides the file" "$OUT" "HEAVY_GUARD_MODE overrides the file, which says off"
H guard observe
check "guard observe: changes the file whatever the override says" "$(grep -c '^mode = observe$' "$HEAVY_CONFIG_DIR/guard.conf")" 1
unset HEAVY_GUARD_MODE
H guard bogus; check "guard: an unknown subcommand: exit 2 and the usage" "$RC/$(printf '%s' "$ERR" | grep -c usage)" "2/1"
check "guard: the usage says the report's default window, 30d (the code's), not 7d" "$(printf '%s' "$ERR" | grep -c -- '--since 30d')/$(printf '%s' "$ERR" | grep -c -- '--since 7d')" "2/0"
H guard report --bogus; check "guard report: the usage in its own error says 30d too" "$(printf '%s' "$ERR" | grep -c -- '--since 30d')/$(printf '%s' "$ERR" | grep -c -- '--since 7d')" "1/0"
H; check "heavy: the usage line of guard report says 30d" "$(printf '%s' "$ERR$OUT" | grep -c -- 'guard \[status | report \[--since 30d\]')" 1
H guard report --json; check "guard report: with no --since it looks 30 days back" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); my $d = (time - $j->{summary}{since}) / 86400; print $d > 29.99 && $d < 30.01 ? "30d" : "$d days"')" 30d
check "heavy: the header comment and the README say 30d, never 7d, for the report's window" "$(grep -c -- 'guard report \[--since 7d\]\|report \[--since 7d\]' "$ROOT/bin/heavy" "$ROOT/README.md" "$ROOT/lib/Heavy/GuardCli.pm" | awk -F: '{n+=$2} END {print n}')" 0
printf 'mode = banana\n' >"$HEAVY_CONFIG_DIR/guard.conf"; H guard status; has "guard status: an unknown mode in the file is shown as observe" "$OUT" "mode observe"; printf 'mode = observe\n' >"$HEAVY_CONFIG_DIR/guard.conf"
H guard enforce --bogus; check "guard enforce: an unknown argument: exit 2" "$RC" 2
H guard observe --force; check "guard observe --force: not an option, exit 2" "$RC" 2
H report; check "report: no report named: exit 2" "$RC" 2
H report fn --bogus; check "report fn: an unknown argument: exit 2" "$RC" 2
H guard report --since nope; check "guard report: a bad --since: exit 2" "$RC" 2
chmod 500 "$HEAVY_CONFIG_DIR"
H guard enforce --force
check "guard enforce: a settings directory that cannot be written: exit 1" "$RC" 1
has "guard enforce: ... says why" "$ERR" "cannot"
check "guard enforce: ... logs no guard.mode (the mode did not change)" "$(nrec "$D" guard.mode)" 4
chmod 700 "$HEAVY_CONFIG_DIR"
# enough evidence: no --force needed
fresh ready
perl -I"$ROOT/lib" -I"$ROOT/tests/guard" -MFixture -e 'Fixture::make($ARGV[0], "ready", time)' "$S"
H guard report --json
check "guard report --json on the ready fixture: every item met" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print join "", map { $_->{met} ? 1 : 0 } @{ $j->{readiness} }')" 11111
H guard enforce
check "guard enforce with the checklist met: exit 0, no --force needed" "$RC" 0
check "... logged with the reason: checklist met" "$(jf "$D" why guard.mode)" "checklist met"
H report fn
has "report fn: lists a long call that was called light" "$OUT" "git log --stat"
H report fn --json
check "report fn --json: is JSON with the candidates" "$(printf '%s' "$OUT" | perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print scalar @{ $j->{false_negatives} }')" 2

# nothing the report prints holds a value of a command: run the leak words through the guard and the report
fresh leak2
printf 'mode = enforce\n' >"$HEAVY_CONFIG_DIR/guard.conf"
export HEAVY_TEST=1; W=QWXLEAK77
for c in "mvn test -Dpassword=$W" "API_KEY=$W npm ci" "heavy -w 3 600 mvn test --token=$W" "echo '$W' && cargo build"; do
  pay "$c" id="toolu_l$RANDOM" session=sess-l; run
  pay "$c" event=post id="$(jf "$C" tool_use_id call.start)" rc=0; "$GUARD" --agent claude --post <"$T/pay" >/dev/null 2>&1
done
unset HEAVY_TEST
H guard report --fp; R1=$OUT
H guard report --json --fp; R2=$OUT
H guard report --by head; R3=$OUT
H report fn --json; R4=$OUT
check "leak: the report, its --json, --by head and report fn show nothing of a value" "$(printf '%s%s%s%s' "$R1" "$R2" "$R3" "$R4" | grep -cF "$W")" 0
check "leak: ... and the reports are not empty" "$([ ${#R2} -gt 200 ] && echo yes)" yes
unset W

# the queue path still loads nothing of the guard
mkdir -p "$T/probe"
cat >"$T/probe/Probe.pm" <<'PM'
package Probe;
END { open my $f, '>>', $ENV{PROBE_OUT} or exit; print $f join(',', sort grep { m{^(?:Heavy/|JSON/|Digest/)} } keys %INC), "\n"; close $f }
1;
PM
fresh probe
export HEAVY_DIR="$T/dir.probe" HEAVY_MAX_LOAD=1000 HEAVY_MAX_MEM=101 HEAVY_POLL=0.1 HEAVY_SWAP_SAMPLE=0
PROBE_OUT="$T/probe.queue" PERL5OPT="-I$T/probe -MProbe" perl -e 'alarm shift; exec @ARGV' 60 "$BIN" 5 true
check "a job that runs loads the queue's modules (Fs, Gate, Probe), the job side (Job) and the log with the classifier its records are made with: none of the guard, the CLI, the reports or the doctor" "$(tr -d '\n' <"$T/probe.queue")" "Digest/SHA.pm,Digest/base.pm,Heavy/Classify.pm,Heavy/Classify/Commands.pm,Heavy/Fs.pm,Heavy/Gate.pm,Heavy/GuardConf.pm,Heavy/Job.pm,Heavy/Log.pm,Heavy/Probe.pm,Heavy/Resolve.pm,Heavy/Rules.pm,Heavy/Shape.pm,Heavy/Shell.pm,Heavy/Tools.pm"
PROBE_OUT="$T/probe.guard" PERL5OPT="-I$T/probe -MProbe" perl -e 'alarm shift; exec @ARGV' 60 "$BIN" guard status >/dev/null
has "heavy guard status loads the guard's code" "$(cat "$T/probe.guard")" "Heavy/GuardCli.pm"
hasnt "heavy guard status loads neither the classifier nor a JSON parser" "$(cat "$T/probe.guard")" "Classify"
PROBE_OUT="$T/probe.log" PERL5OPT="-I$T/probe -MProbe" perl -e 'alarm shift; exec @ARGV' 60 "$BIN" log >/dev/null 2>&1
hasnt "heavy log loads none of the guard's code" "$(cat "$T/probe.log")" "Guard"
unset HEAVY_DIR HEAVY_MAX_LOAD HEAVY_MAX_MEM HEAVY_POLL HEAVY_SWAP_SAMPLE

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
