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

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
