#!/bin/bash
# test_log.sh — tests for the decisions log (lib/Heavy/{Log,Shape,Redact,LogRead}.pm), `heavy --quick` and `heavy log`.
#
#   test_log.sh                test $HEAVY_BIN (default: bin/heavy of this repo)
#
# The Perl unit tests run first (tests/log/unit_*.pl); the rest drives the real writers in parallel and `heavy` as a user
# would. Every case uses its own HEAVY_DIR and HEAVY_STATE_DIR in a temporary directory: nothing here touches the real
# queue or the real log. Every heavy call carries its own limit.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=${HEAVY_BIN:-$ROOT/bin/heavy}
T=$(mktemp -d "${TMPDIR:-/tmp}/heavy-log.XXXXXX" | sed "s#//*#/#g")
T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
export HEAVY_MAX_LOAD=1000 HEAVY_MAX_MEM=101 HEAVY_POLL=0.1 HEAVY_SWAP_SAMPLE=0 HEAVY_ON_BATTERY=ignore HEAVY_MAX_THERMAL=5 HEAVY_MAX_SWAPOUT=1000000000 HEAVY_MAX_WAIT=30 HEAVY_UNITS=6
unset HEAVY_HELD HEAVY_LEASE HEAVY_JOB HEAVY_DEFAULT_WIDTH CLAUDE_CODE_SESSION_ID HEAVY_LOG HEAVY_LOG_MAX HEAVY_ENFORCE HEAVY_QUICK_MAX HEAVY_QUICK_PER_HOUR
export HEAVY_CONFIG_DIR="$T/cfg" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_STATE_HOME="$T/xdg-must-stay-empty"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
# hold UNITS: a job of one unit until the file $HEAVY_DIR.go exists ($hold: its pid); it has the unit when hold returns
hold() { HEAVY_UNITS=$1 "$BIN" -w 1 50 sh -c 'until [ -e "$0" ]; do sleep 0.05; done' "$HEAVY_DIR.go" 2>/dev/null & hold=$!
  local i; for i in $(seq 200); do ls "$HEAVY_DIR"/lease/[0-9]* >/dev/null 2>&1 && return; sleep 0.1; done; bad "the holder never got its unit"; }
fresh() { export HEAVY_DIR="$T/dir.$1" HEAVY_STATE_DIR="$T/state.$1"; S=$HEAVY_STATE_DIR; D=$S/decisions.jsonl; }
# jf FILE FIELD [EVENT]: the FIELD of the last record (of EVENT) in FILE, "-" when it has none
jf() {
  perl -MJSON::PP -e '
    my ($file, $field, $ev) = @ARGV; my $v;
    open my $h, "<", $file or do { print "-\n"; exit };
    while (<$h>) { my $r = eval { decode_json($_) } or next; next if defined $ev && ($r->{ev} // "") ne $ev; $v = $r->{$field} if exists $r->{$field} }
    print defined $v ? (ref $v ? join(",", @$v) : $v) : "-", "\n";' "$1" "$2" "${3:-}"
}
nrec() { perl -MJSON::PP -e 'my ($f, $ev) = @ARGV; $ev = undef unless defined $ev && length $ev; my $n = 0; open my $h, "<", $f or do { print "0\n"; exit }; while (<$h>) { my $r = eval { decode_json($_) } or next; $n++ if !defined $ev || ($r->{ev} // "") eq $ev } print "$n\n"' "$1" "${2:-}"; }
spin() { perl -MTime::HiRes=time -e 'my $end = time + $ARGV[0]; 1 while time < $end' "$1"; }

# --- the Perl unit tests --------------------------------------------------------------------------------------------------
for t in unit_log unit_shape unit_read; do
  [ -f "$ROOT/tests/log/$t.pl" ] || continue
  out=$(perl -e 'alarm shift; exec @ARGV' 300 perl "$ROOT/tests/log/$t.pl" 2>&1); rc=$?
  echo "$out" | grep -E '^(FAIL|Can.t|syntax error)'
  check "$t.pl: $(echo "$out" | tail -1)" "$rc" 0
done

# --- many writers: no record lost or mixed ----------------------------------------------------------------------------------
W="$ROOT/tests/log/writer.pl"
fresh conc
pids=""
for i in $(seq 20); do perl -e 'alarm shift; exec @ARGV' 120 perl "$W" "$i" 200 >"$T/w.$i.out" & pids="$pids $!"; done
wait $pids
check "20 writers x 200 records: every writer reports 200 written" "$(cat "$T"/w.*.out | sort -u | tr '\n' ' ')" "200 "
perl -MJSON::PP -e '
    my (%seen, $bad, $long, $lines); open my $h, "<", $ARGV[0] or die;
    while (<$h>) { $lines++; $long++ if length > 4096; my $r = eval { decode_json($_) } or do { $bad++; next }; $seen{"$r->{stage}/$r->{error}"} = 1 if 0; my ($seq) = $r->{error} =~ /^sequence (\d+)/; $seen{"$r->{stage}:$seq"}++ }
    my $dups = grep { $_ > 1 } values %seen;
    print "lines=$lines bad=", $bad // 0, " distinct=", scalar(keys %seen), " dups=$dups long=", $long // 0, "\n"' "$D" >"$T/conc.res"
check "20 writers x 200 records: 4000 lines, every one parses, each record once, none over 4 KiB" "$(cat "$T/conc.res")" "lines=4000 bad=0 distinct=4000 dups=0 long=0"
fresh raw
export HEAVY_LOG_MAX=64M
pids=""
for i in $(seq 20); do perl -e 'alarm shift; exec @ARGV' 120 perl "$W" "$i" 200 raw >"$T/r.$i.out" & pids="$pids $!"; done
wait $pids
unset HEAVY_LOG_MAX
perl -MJSON::PP -e '
    my (%seen, $bad, $lines, $odd); open my $h, "<", $ARGV[0] or die;
    while (<$h>) { $lines++; $odd++ if length != 4096; my $r = eval { decode_json($_) } or do { $bad++; next }; $seen{"$r->{w}:$r->{seq}"}++ }
    print "lines=$lines bad=", $bad // 0, " distinct=", scalar(keys %seen), " odd=", $odd // 0, "\n"' "$D" >"$T/raw.res"
check "20 writers x 200 records of exactly 4 KiB: none torn, none lost" "$(cat "$T/raw.res")" "lines=4000 bad=0 distinct=4000 odd=0"

# --- rotation under concurrent writers --------------------------------------------------------------------------------------
fresh rot
export HEAVY_LOG_MAX=90000
pids=""
for i in $(seq 12); do perl -e 'alarm shift; exec @ARGV' 120 perl "$W" "$i" 100 small >"$T/o.$i.out" & pids="$pids $!"; done
wait $pids
unset HEAVY_LOG_MAX
ls "$S" | grep -c '^decisions.jsonl' >"$T/rot.n"
perl -MJSON::PP -e '
    my (%seen, $bad); for my $f (glob "$ARGV[0]/decisions.jsonl*") { open my $h, "<", $f or die; while (<$h>) { my $r = eval { decode_json($_) } or do { $bad++; next }; my ($seq) = $r->{error} =~ /^sequence (\d+)/; $seen{"$r->{stage}:$seq"}++ } }
    my $dups = grep { $_ > 1 } values %seen;
    print "bad=", $bad // 0, " distinct=", scalar(keys %seen), " dups=$dups\n"' "$S" >"$T/rot.res"
n=$(cat "$T/rot.n")
if [ "$n" -ge 2 ] && [ "$n" -le 4 ]; then ok "rotation: the log rotated into $n generations (at most 4)"; else bad "rotation: $n generations"; fi
check "rotation under 12 concurrent writers x 100 records (about 230 KB through a 90 KB maximum): none lost, duplicated or torn" "$(cat "$T/rot.res")" "bad=0 distinct=1200 dups=0"
rm -rf "$S"
export HEAVY_LOG_MAX=4096
pids=""
for i in $(seq 8); do perl -e 'alarm shift; exec @ARGV' 120 perl "$W" "$i" 60 >"$T/o2.$i.out" & pids="$pids $!"; done
wait $pids
unset HEAVY_LOG_MAX
ls "$S" | grep -c '^decisions.jsonl' >"$T/rot2.n"
check "rotation keeps at most 4 files however much is written" "$([ "$(cat "$T/rot2.n")" -le 4 ] && echo yes)" yes
check "rotation: no generation beyond .3" "$(ls "$S" | grep -c 'decisions.jsonl.[4-9]')" 0
perl -MJSON::PP -e 'my $bad = 0; for my $f (glob "$ARGV[0]/decisions.jsonl*") { open my $h, "<", $f or die; while (<$h>) { $bad++ unless eval { decode_json($_); 1 } } } print "$bad\n"' "$S" >"$T/rot2.bad"
check "rotation with a tiny maximum: no torn line in any generation" "$(cat "$T/rot2.bad")" 0


# --- heavy --quick ----------------------------------------------------------------------------------------------------------
fresh q1
t0=$(now); CLAUDE_CODE_SESSION_ID=sess-q1 "$BIN" --quick 10 true; check "quick: a job that succeeds exits 0" $? 0; t1=$(now)
check "quick: one job.quick record" "$(nrec "$D" job.quick)" 1
check "quick: the record names the session" "$(jf "$D" sess job.quick)" "claude:sess-q1"
case "$(jf "$D" job job.quick)" in [0-9]*.[0-9]*) ok "quick: the record carries the job id (wrapper pid and epoch)" ;; *) bad "quick: job id '$(jf "$D" job job.quick)'" ;; esac
check "quick: the record holds the limit" "$(jf "$D" limit job.quick)" 10
check "quick: ... the exit status" "$(jf "$D" rc job.quick)" 0
check "quick: ... the command's program" "$(jf "$D" prog job.quick)" true
check "quick: ... its class" "$(jf "$D" class job.quick)" light
case "$(jf "$D" h job.quick)" in [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ok "quick: ... the keyed hash" ;; *) bad "quick: h '$(jf "$D" h job.quick)'" ;; esac
perl -e 'exit($ARGV[0] =~ /^\d/ && $ARGV[0] <= $ARGV[2] - $ARGV[1] + 0.01 ? 0 : 1)' "$(jf "$D" wall job.quick)" "$t0" "$t1"; check "quick: ... the wall time, no more than the call took" $? 0
check "quick: no misuse record for a run of nothing" "$(nrec "$D" quick.misuse)" 0
check "quick: it says nothing" "$("$BIN" --quick 10 true 2>&1)" ""
"$BIN" --quick 5 sh -c 'exit 7'; check "quick: the exit status passes through" $? 7
"$BIN" --quick 1 sleep 5; check "quick: the time limit fires as 142" $? 142
"$BIN" --quick 5 sh -c 'kill -TERM $$'; check "quick: a signal death is 128 + signal" $? 143
"$BIN" --quick 5 /nonexistent/command 2>/dev/null; check "quick: a missing command is 127" $? 127
check "quick: the job runs at nice 10" "$("$BIN" --quick 5 sh -c 'ps -o nice= -p $$' | tr -d ' ')" 10
check "quick: the job leads its own process group" "$("$BIN" --quick 5 sh -c 'test "$(ps -o pgid= -p $$ | tr -d " ")" = "$$" && echo yes')" yes
check "quick: the job is marked HEAVY_JOB like any job" "$("$BIN" --quick 5 sh -c 'echo ${HEAVY_JOB:+set}')" set
check "quick: the job gets the caller's umask back" "$(umask 027; "$BIN" --quick 5 sh -c umask)" 0027
"$BIN" --quick >/dev/null 2>&1; check "quick: no limit and no command is a usage error" $? 2
"$BIN" --quick 5 >/dev/null 2>&1; check "quick: no command is a usage error" $? 2
"$BIN" --quick 0 true >/dev/null 2>&1; check "quick: a zero limit is a usage error" $? 2
"$BIN" --quick -w 2 5 true >/dev/null 2>&1; check "quick: -w is refused (a quick run is one core)" $? 2
"$BIN" -w 2 --quick 5 true >/dev/null 2>&1; check "quick: -w before --quick is refused too" $? 2
HEAVY_QUICK_MAX=0 "$BIN" --quick 5 true >/dev/null 2>&1; check "quick: a bad HEAVY_QUICK_MAX is refused" $? 255
HEAVY_QUICK_MAX=x "$BIN" --quick 5 true >/dev/null 2>&1; check "quick: a non-numeric HEAVY_QUICK_MAX is refused" $? 255

# no units, no waiting
fresh q2
hold 1
HEAVY_MAX_WAIT=2 "$BIN" --quick 5 true 2>"$T/q2.err"; rc=$?
kill -0 "$hold" 2>/dev/null; held=$?
check "quick: with every unit held it runs at once and exits 0" "$rc" 0
check "quick: ... without waiting for a unit (the holder still runs)" "$held" 0
check "quick: ... and says nothing" "$(cat "$T/q2.err")" ""
st=$(HEAVY_UNITS=1 "$BIN" --status | sed -n 's/^heavy units: \([0-9]* of [0-9]*\) in use.*/\1/p')
check "quick: the holder is still the only one in the units" "$st" "1 of 1"
touch "$HEAVY_DIR.go"; wait $hold
fresh q2b
HEAVY_MAX_LOAD=0 HEAVY_MAX_WAIT=1 "$BIN" 5 true 2>/dev/null; check "quick: (control) a queued job does wait on a busy machine and gives up with 75" $? 75
fresh q2c
HEAVY_MAX_LOAD=0 HEAVY_MAX_WAIT=1 "$BIN" --quick 5 true 2>/dev/null; check "quick: a busy machine does not stop it" $? 0
ls "$HEAVY_DIR" | grep -c '^slot' >"$T/q2.slots"
check "quick: no unit file is touched" "$(cat "$T/q2.slots")" 0
check "quick: no ticket is left in the line" "$(ls "$HEAVY_DIR/line" | wc -l | tr -d ' ')" 0

# the cap
fresh q3
HEAVY_QUICK_MAX=2 "$BIN" --quick 600 sleep 30 2>"$T/q3.err"; check "quick: a limit above HEAVY_QUICK_MAX is capped, and the cap fires as 142 (at the asked limit the command would have ended)" $? 142
grep -q 'capped at HEAVY_QUICK_MAX' "$T/q3.err"; check "quick: the cap is announced on stderr" $? 0
check "quick: the record holds the limit that applied" "$(jf "$D" limit job.quick)" 2
"$BIN" --quick 600 true 2>"$T/q3.err"; grep -q 'capped at HEAVY_QUICK_MAX (120)' "$T/q3.err"; check "quick: the default cap is 120 seconds" $? 0
"$BIN" --quick 120 true 2>"$T/q3.err"; check "quick: a limit of exactly the cap is not announced" "$(cat "$T/q3.err")" ""

# misuse: wall time and cores
fresh q4
HEAVY_TEST_QUICK_WALL=1 "$BIN" --quick 10 sleep 1.5 2>"$T/q4.err"; check "quick: a run over the wall limit keeps its exit status" $? 0
grep -q 'this was not quick: next time use heavy -w 1 ' "$T/q4.err"; check "quick: ... and says this was not quick, naming the width to use" $? 0
check "quick: ... one quick.misuse record" "$(nrec "$D" quick.misuse)" 1
check "quick: ... with the reason" "$(jf "$D" why quick.misuse)" wall
check "quick: ... and the job.quick record is there too" "$(nrec "$D" job.quick)" 1
check "quick: the message does not quote the command" "$(grep -c 'sleep' "$T/q4.err")" 0
HEAVY_TEST_QUICK_WALL=1 "$BIN" --quick 10 sleep 0.3 2>"$T/q4.err"; check "quick: a run under the wall limit is not misuse (no message)" "$(cat "$T/q4.err")" ""
check "quick: ... and no record" "$(nrec "$D" quick.misuse)" 1
# cores: a busy loop for 1.4 s or more (until it has used 0.6 s of CPU) with a threshold of 0.01 cores (the real threshold, 1.5, is tested in the unit tests)
HEAVY_TEST_QUICK_WALL=100 HEAVY_TEST_QUICK_CORES=0.01 "$BIN" --quick 60 sh -c 'perl -MTime::HiRes=time -e "my \$e = time + 1.4; 1 while time < \$e || (times)[0] < 0.6"' 2>"$T/q4.err"
grep -q 'this was not quick: next time use heavy -w [1-9] ' "$T/q4.err"; check "quick: a run over the cores limit is misuse too (a run that ended before the first sample, measured by times)" $? 0
check "quick: ... the reason is cores" "$(jf "$D" why quick.misuse)" cores
perl -e 'exit($ARGV[0] > 0.01 && abs($ARGV[0] - $ARGV[1] / $ARGV[2]) < 0.02 ? 0 : 1)' "$(jf "$D" cores_avg quick.misuse)" "$(jf "$D" cpu quick.misuse)" "$(jf "$D" wall quick.misuse)"; check "quick: ... with the cores it used" $? 0
perl -e 'exit($ARGV[0] > 0.5 ? 0 : 1)' "$(jf "$D" cpu quick.misuse)"; check "quick: ... and the CPU seconds" $? 0
HEAVY_SAMPLE=0.3 HEAVY_TEST_QUICK_WALL=100 HEAVY_TEST_QUICK_CORES=0.01 "$BIN" --quick 60 sh -c 'perl -MTime::HiRes=time -e "my \$e = time + 1.6; 1 while time < \$e || (times)[0] < 0.6"' 2>"$T/q4.err"
grep -q 'this was not quick' "$T/q4.err"; check "quick: ... also when the sampler measured it" $? 0
HEAVY_ENFORCE=off HEAVY_TEST_QUICK_WALL=100 HEAVY_TEST_QUICK_CORES=0.01 "$BIN" --quick 60 sh -c 'perl -MTime::HiRes=time -e "my \$e = time + 1.4; 1 while time < \$e || (times)[0] < 0.6"' 2>"$T/q4.err"
grep -q 'this was not quick' "$T/q4.err"; check "quick: ... and with HEAVY_ENFORCE=off, which measures nothing" $? 0
HEAVY_TEST_QUICK_CORES=0.05 "$BIN" --quick 10 sleep 1.2 2>"$T/q4.err"
check "quick: a run that only waits is not over the cores limit" "$(cat "$T/q4.err")" ""
HEAVY_TEST_QUICK_CORES=0.05 "$BIN" --quick 10 perl -e 'my $x = 0; $x++ for 1 .. 100000' 2>"$T/q4.err"
check "quick: a burst under a second is not misuse, however many cores it used" "$(cat "$T/q4.err")" ""

# the width is held to one core: HEAVY_ENFORCE applies to a quick run
cat > "$T/burn.sh" <<'BURN'
for i in $(seq "$1"); do perl -e 'my $end = time + 30; until (time > $end || -e $ARGV[0]) { 1 for 1 .. 20000 }' "$HEAVY_DIR.burn.go" & done
wait
BURN
fresh q5
export HEAVY_PS="$(cd "$(dirname "$0")" && pwd)/burn_ps.pl"   # the sampler sees the loops use the CPU they would on an idle machine
HEAVY_SAMPLE=0.4 HEAVY_OVERRUN_WINDOW=1.2 HEAVY_ENFORCE=kill HEAVY_TEST_QUICK_CORES=0.05 "$BIN" --quick 60 sh "$T/burn.sh" 3 2>"$T/q5.err"; check "quick: HEAVY_ENFORCE=kill ends a run that keeps three cores busy with 76 (it is a width-1 job)" $? 76
grep -q 'over its width of 1' "$T/q5.err"; check "quick: ... the overrun names a width of 1" $? 0
check "quick: ... the record has the exit status" "$(jf "$D" rc job.quick)" 76
check "quick: ... and it is misuse" "$(nrec "$D" quick.misuse)" 1
HEAVY_SAMPLE=0.4 HEAVY_OVERRUN_WINDOW=1.2 HEAVY_THROTTLE_PERIOD=0.2 "$BIN" --quick 60 sh -c 'sh "$0" 3 & for i in $(seq 200); do grep -q throttl "$1" && break; sleep 0.1; done; touch "$HEAVY_DIR.burn.go"; wait' "$T/burn.sh" "$T/q5.err" 2>"$T/q5.err"; check "quick: a throttled run keeps its exit status" $? 0
grep -q 'throttl' "$T/q5.err"; check "quick: ... and is throttled like any job" $? 0
unset HEAVY_PS

# the end sweep, HEAVY_KEEP
fresh q6
rm -f "$T/q6.pid"
"$BIN" --quick 30 sh -c 'sleep 30 & echo $! >"$1"; sleep 0.2' sh "$T/q6.pid" 2>"$T/q6.err"; check "quick: a run with a background child exits 0" $? 0
sleep 0.3
if kill -0 "$(cat "$T/q6.pid")" 2>/dev/null; then bad "quick: a background child outlived the run"; kill -KILL "$(cat "$T/q6.pid")"; else ok "quick: the end sweep stops what the run left behind"; fi
grep -q '1 leftover process stopped' "$T/q6.err"; check "quick: ... and says so" $? 0
check "quick: ... and the record counts it" "$(jf "$D" leftovers job.quick)" 1
rm -f "$T/q6.pid"
HEAVY_KEEP='^sleep 31' "$BIN" --quick 30 sh -c 'perl -e "use POSIX; POSIX::setsid(); exec q(sleep), q(31)" & echo $! >"$1"; sleep 1.2' sh "$T/q6.pid" 2>"$T/q6.err"
sleep 0.3
if kill -0 "$(cat "$T/q6.pid")" 2>/dev/null; then ok "quick: HEAVY_KEEP protects a process outside the group, as for any job"; kill -KILL "$(cat "$T/q6.pid")"; else bad "quick: HEAVY_KEEP did not protect it"; fi
rm -f "$T/q6.pid"
HEAVY_SWEEP=off "$BIN" --quick 30 sh -c 'sleep 3 & echo $! >"$1"' sh "$T/q6.pid" 2>/dev/null
if kill -0 "$(cat "$T/q6.pid")" 2>/dev/null; then ok "quick: HEAVY_SWEEP=off leaves the leftovers alone"; kill "$(cat "$T/q6.pid")"; else bad "quick: HEAVY_SWEEP=off still swept"; fi

# nested calls: authenticated, and charged against the lease
fresh q7
"$BIN" -w 2 30 "$BIN" --quick 5 true 2>"$T/q7.err"; check "quick: inside a genuine job it runs" $? 0
check "quick: ... without a word" "$(cat "$T/q7.err")" ""
check "quick: ... and is logged" "$(nrec "$D" job.quick)" 1
printf 'echo start >>"$1"; sleep 1; echo end >>"$1"\n' >"$T/turn.sh"
"$BIN" -w 1 30 sh -c '"$0" --quick 10 sh "$1" "$2" & "$0" --quick 10 sh "$1" "$2" & wait' "$BIN" "$T/turn.sh" "$T/turns" 2>/dev/null
check "quick: two quick runs inside a -w 1 job take turns (the lease charges them one unit each)" "$(tr '\n' ' ' <"$T/turns")" "start end start end "
# each ends well only when it has seen the other run
printf 'touch "$1.$2"; for i in $(seq 100); do [ -e "$1.$3" ] && exit 0; sleep 0.1; done; exit 1\n' >"$T/meet.sh"
"$BIN" -w 2 50 sh -c '"$0" --quick 20 sh "$1" "$2" a b & "$0" --quick 20 sh "$1" "$2" b a; r=$?; wait $! && exit $r' "$BIN" "$T/meet.sh" "$T/meet" 2>/dev/null
check "quick: ... and run side by side inside a -w 2 job" $? 0
"$BIN" -w 1 30 "$BIN" --quick 1 sleep 5 2>/dev/null; check "quick: a nested quick run keeps its limit (142)" $? 142
HEAVY_QUICK_MAX=1 "$BIN" -w 1 30 "$BIN" --quick 50 sleep 5 2>/dev/null; check "quick: ... and the cap" $? 142
# a forged mark does not borrow anything, and does not queue either: it runs as the plain quick run it is
fresh q8
HEAVY_HELD=1 "$BIN" --quick 5 true 2>"$T/q8.err"; check "quick: a forged HEAVY_HELD does not stop it" $? 0
grep -q 'HEAVY_HELD is set, but' "$T/q8.err"; check "quick: ... it says the mark is not believed" $? 0
grep -q 'queueing' "$T/q8.err"; check "quick: ... without claiming to queue" $? 1
check "quick: ... and it is logged as an ordinary quick run" "$(nrec "$D" job.quick)" 1
hold 1
lease=$(ls "$HEAVY_DIR/lease" | grep -E '^[0-9]+\.[0-9]+$' | head -1)
HEAVY_HELD=$$ HEAVY_LEASE=$lease "$BIN" --quick 5 true 2>"$T/q8.err"; check "quick: a copied lease of a running job does not stop it" $? 0
kill -0 "$hold" 2>/dev/null; held=$?
grep -q 'not in the job its lease names' "$T/q8.err"; check "quick: ... it says it is not in that job" $? 0
check "quick: ... and it did not wait on that job's units (which still runs)" "$held" 0
touch "$HEAVY_DIR.go"; wait $hold

# what is in the record, and what is not
fresh q9
CLAUDE_CODE_SESSION_ID=sess-q9 "$BIN" --quick 5 true --token s3cr3t-fake -H 'Authorization: Bearer fake-bearer-1' https://u:p4ss@host.example/x
check "quick: a command with secrets in its arguments runs" $? 0
check "quick: ... none of them is in the log" "$(grep -c -e s3cr3t-fake -e fake-bearer-1 -e p4ss -e host.example "$D")" 0
check "quick: ... the record has no cmd" "$(jf "$D" cmd job.quick)" -
check "quick: ... but has the shape" "$(jf "$D" shape job.quick)" "true --token -H <3>"
HEAVY_LOG=redacted "$BIN" --quick 5 true --token s3cr3t-fake -H 'Authorization: Bearer fake-bearer-1' https://u:p4ss@host.example/x
check "quick: in redacted mode, no secret is in the log either" "$(grep -c -e s3cr3t-fake -e fake-bearer-1 -e p4ss "$D")" 0
case "$(jf "$D" cmd job.quick)" in "true --token <redacted> -H"*) ok "quick: ... and cmd says what ran, redacted" ;; *) bad "quick: cmd '$(jf "$D" cmd job.quick)'" ;; esac
# a heavy under heavy --quick: the record has the shape of the command it wraps, and no word of its quoted values
fresh q9d
CLAUDE_CODE_SESSION_ID=sess-q9d "$BIN" --quick 20 "$BIN" 5 git -c 'user.name=Alice zorblux' --version >/dev/null 2>&1
check "quick: a wrapped command is one record" "$(nrec "$D" job.quick)" 1
check "quick: ... no word of its quoted value is in the log file" "$(grep -c zorblux "$D")" 0
check "quick: ... nor in the output of heavy log" "$("$BIN" log -n all | grep -c zorblux)" 0
check "quick: ... nor in heavy log --json" "$("$BIN" log -n all --json | grep -c zorblux)" 0
case "$("$BIN" log -n all --ev job.quick | head -1)" in *"  git -c --version <1>  wrapped/"*) ok "quick: ... and its shape is the wrapped command's" ;; *) bad "quick: wrapped shape: $("$BIN" log -n all --ev job.quick | head -1)" ;; esac

# the settings heavy takes out of the environment before the job still count as set
fresh q9c
HEAVY_TEST_QUICK_WALL=0.5 HEAVY_TEST_QUICK_CORES=9 HEAVY_TEST_NO_HELPER=1 "$BIN" --quick 5 true
case "$(jf "$D" overrides job.quick)" in *HEAVY_TEST_NO_HELPER*HEAVY_TEST_QUICK_CORES*HEAVY_TEST_QUICK_WALL*) ok "quick: settings that are not passed on to the job are still listed in overrides" ;; *) bad "quick: overrides: $(jf "$D" overrides job.quick)" ;; esac

# a quoted value with blanks in it is one value: none of its words becomes a verb or a flag in the shape
fresh q9b
export CLAUDE_CODE_SESSION_ID=sess-q9b
"$BIN" --quick 5 git -c 'user.name=Alice hunter2' version >/dev/null
"$BIN" --quick 5 git -c 'user.name=Alice Smith' --version >/dev/null
"$BIN" --quick 5 sh -c "git -c 'http.extraHeader=Authorization: hunter2' --version" >/dev/null
"$BIN" --quick 5 mvn -Dgpg.passphrase='correct hunter2' deploy >/dev/null 2>&1
"$BIN" --quick 5 make 'CFLAGS=-O2 -hunt' -n >/dev/null 2>&1
unset CLAUDE_CODE_SESSION_ID
check "quick: quoted values with blanks: five runs are five records" "$(nrec "$D" job.quick)" 5
check "quick: ... no word of a quoted value is in the log file" "$(grep -c -e hunter2 -e Alice -e Smith -e hunt "$D")" 0
check "quick: ... nor in the output of heavy log" "$("$BIN" log -n all | grep -c -e hunter2 -e Alice -e Smith -e hunt)" 0
check "quick: ... nor in heavy log --json" "$("$BIN" log -n all --json | grep -c -e hunter2 -e Alice -e Smith -e hunt)" 0
case "$("$BIN" log -n all | head -1)" in *"  git version -c <1>  "*) ok "quick: ... the shape of the first is the one without the value" ;; *) bad "quick: first shape: $("$BIN" log -n all | head -1)" ;; esac

HEAVY_LOG=redacted "$BIN" --quick 5 sh -c 'echo a
echo b' >/dev/null
check "quick: a newline in the command is escaped in cmd (still one line per record)" "$(jf "$D" cmd job.quick)" "sh -c 'echo a\\necho b'"
check "quick: ... every record is a single line" "$(wc -l <"$D" | tr -d ' ')" "$(nrec "$D")"
HEAVY_UNITS=2 HEAVY_ENFORCE=throttle HEAVY_OVERRUN_WINDOW=7 "$BIN" --quick 5 true
check "quick: the record names the HEAVY_* settings in force, never their values" "$(jf "$D" overrides job.quick | tr ',' '\n' | grep -c -e HEAVY_UNITS -e HEAVY_ENFORCE -e HEAVY_OVERRUN_WINDOW)" 3
check "quick: ... (the job's own marks are not among them)" "$(jf "$D" overrides job.quick | tr ',' '\n' | grep -c -e HEAVY_JOB -e HEAVY_HELD -e HEAVY_LEASE)" 0
check "quick: ... and no value is" "$(grep -c '"overrides":\[[^]]*[=0-9][^]]*\]' "$D")" 0

# the state is private, whatever the umask
fresh q10
(umask 000; "$BIN" --quick 5 true)
check "quick: the state directory is 0700 under umask 000" "$(stat -f %Lp "$S")" 700
check "quick: decisions.jsonl is 0600" "$(stat -f %Lp "$D")" 600
check "quick: the key is 0600 and 32 bytes" "$(stat -f %Lp "$S/key") $(wc -c <"$S/key" | tr -d ' ')" "600 32"
[ -e "$XDG_STATE_HOME" ]; check "quick: HEAVY_STATE_DIR keeps it out of the real state directory (the tests never write there)" $? 1

# fail open
fresh q11
mkdir -p "$S"; : >"$S/x"; export HEAVY_STATE_DIR="$S/x"
"$BIN" --quick 5 sh -c 'exit 5' 2>"$T/q11.err"; check "quick: an unusable log directory does not change the exit status" $? 5
check "quick: ... one line says so" "$(grep -c '^heavy: log: ' "$T/q11.err")" 1
fresh q12
mkdir -p "$S"; mkfifo "$D"
perl -e 'alarm shift; exec @ARGV' 20 "$BIN" --quick 5 true 2>"$T/q12.err"; check "quick: a FIFO where the log should be does not block it" $? 0
rm -f "$D"
fresh q13
mkdir -p "$S"; : >"$T/target"; ln -s "$T/target" "$D"
"$BIN" --quick 5 true 2>"$T/q13.err"; check "quick: a symlink where the log should be does not stop it" $? 0
check "quick: ... and is not written through" "$(wc -c <"$T/target" | tr -d ' ')" 0

# the start-up cost: a job loads the log code only once its command is running (job.queued is written beside it, see test_job.sh), a
# quick run only after the run; a heavy that only shows the status loads none
fresh probe
mkdir "$T/probe"
cat >"$T/probe/Probe.pm" <<'PM'
package Probe;
END { open my $f, '>>', $ENV{PROBE_OUT} or exit; print $f join(',', sort grep { m{^(?:Heavy/|JSON/|Digest/|Time/HiRes)} } keys %INC), "\n"; close $f }
1;
PM
PROBE_OUT="$T/probe.queue" PERL5OPT="-I$T/probe -MProbe" "$BIN" 5 true
check "a job that runs loads the log writer and the shape of its command, but no JSON::PP" "$(tr ',' '\n' <"$T/probe.queue" | grep -c -e Heavy/Log -e Heavy/Shape) $(tr ',' '\n' <"$T/probe.queue" | grep -c JSON)" "2 0"
PROBE_OUT="$T/probe.status" PERL5OPT="-I$T/probe -MProbe" "$BIN" --status >/dev/null
check "heavy --status loads no log code (no Heavy::Log, no JSON::PP, no Digest::SHA)" "$(tr ',' '\n' <"$T/probe.status" | grep -c -e Log -e JSON -e Digest -e Shape)" 0
PROBE_OUT="$T/probe.quick" PERL5OPT="-I$T/probe -MProbe" "$BIN" --quick 5 true
case "$(cat "$T/probe.quick")" in *Heavy/Log.pm*) ok "a quick run loads Heavy::Log" ;; *) bad "a quick run loads Heavy::Log (got $(cat "$T/probe.quick"))" ;; esac
check "the log writer loads no JSON::PP" "$(tr ',' '\n' <"$T/probe.quick" | grep -c JSON)" 0

# --- heavy log -----------------------------------------------------------------------------------------------------------------
fresh l1
export CLAUDE_CODE_SESSION_ID=sess-l1
"$BIN" --quick 5 true --verbose a b
"$BIN" --quick 5 sh -c 'exit 3'
HEAVY_TEST_QUICK_WALL=0.5 "$BIN" --quick 5 sleep 1 2>/dev/null
unset CLAUDE_CODE_SESSION_ID
out=$("$BIN" log)
check "log: three runs are three job.quick lines and one quick.misuse" "$(printf '%s\n' "$out" | awk '{print $3}' | tr '\n' ' ')" "job.quick job.quick job.quick quick.misuse "
case "$out" in *"claude:sess-l1  true --verbose <2>  "*) ok "log: a line shows the session, the shape and class/rule" ;; *) bad "log: line format: $out" ;; esac
check "log: --ev quick.misuse" "$("$BIN" log --ev quick.misuse | wc -l | tr -d ' ')" 1
check "log: --ev misuse (the part after the dot)" "$("$BIN" log --ev misuse | wc -l | tr -d ' ')" 1
check "log: -n 2 shows the last two" "$("$BIN" log -n 2 | wc -l | tr -d ' ')" 2
check "log: --session" "$("$BIN" log --session claude:sess-l1 | wc -l | tr -d ' ')" 4
check "log: --session of another session" "$("$BIN" log --session claude:other | wc -l | tr -d ' ')" 0
check "log: --mine without a Claude session" "$("$BIN" log --mine | wc -l | tr -d ' ')" 0
check "log: --mine in the session" "$(CLAUDE_CODE_SESSION_ID=sess-l1 "$BIN" log --mine | wc -l | tr -d ' ')" 4
check "log: --since 1h" "$("$BIN" log --since 1h | wc -l | tr -d ' ')" 4
check "log: --since a date in the future" "$("$BIN" log --since 2999-01-01 | wc -l | tr -d ' ')" 0
check "log: --cmd finds the runs of that command by hash" "$("$BIN" log --cmd 'true --verbose a b' | wc -l | tr -d ' ')" 1
check "log: --cmd of another command finds none" "$("$BIN" log --cmd 'true --verbose a c' | wc -l | tr -d ' ')" 0
check "log: --cmd normalises the text" "$("$BIN" log --cmd 'true   --verbose  a b' | wc -l | tr -d ' ')" 1
check "log: --class light" "$("$BIN" log --class light | wc -l | tr -d ' ')" 3
"$BIN" log --json | perl -MJSON::PP -e 'my $n = 0; while (<STDIN>) { decode_json($_); $n++ } exit($n == 4 ? 0 : 1)'; check "log: --json is one JSON object a line" $? 0
"$BIN" log --summary | grep -q '^decisions: 4 records'; check "log: --summary counts" $? 0
"$BIN" log --summary --json | perl -MJSON::PP -e 'my $j = decode_json(join "", <STDIN>); exit($j->{by_ev}{"job.quick"} == 3 && $j->{records} == 4 ? 0 : 1)'; check "log: --summary --json" $? 0
"$BIN" log --bogus >/dev/null 2>&1; check "log: an unknown option is a usage error" $? 2
HEAVY_DIR="$T/never-made" "$BIN" log >/dev/null; [ -e "$T/never-made" ]; check "log: it leaves the queue's state directory alone" $? 1
# the usage text names every option the query code takes
usage=$("$BIN" 2>&1 | grep 'heavy log' || true)
missing=""
for o in $(perl -ne 'print "$1\n" while /\$s eq \x27(--?[a-z]+)\x27/g' "$ROOT/lib/Heavy/LogRead.pm" | sort -u); do
  case "$usage" in *"$o"*) ;; *) missing="$missing $o" ;; esac
done
check "log: the usage line in bin/heavy lists every option heavy log takes" "$missing" ""
# a damaged line is skipped and counted
printf '{"t":1,"ev":"job.qu\n' >>"$D"
out=$("$BIN" log 2>"$T/l1.err" | wc -l | tr -d ' ')
check "log: a torn line is skipped" "$out" 4
check "log: ... and counted on stderr" "$(cat "$T/l1.err")" "1 damaged line skipped"
# rotated files are read too
cp "$D" "$D.1"; : >"$D"
check "log: the rotated generations are read (.1 now holds what the file did)" "$("$BIN" log | wc -l | tr -d ' ')" 4
"$BIN" --quick 5 true
check "log: ... in order, the newest file last" "$("$BIN" log -n 1 | awk '{print $3}')" job.quick
# a query makes no state
fresh l2
"$BIN" log 2>"$T/l2.err"; check "log: no log yet is not an error" $? 0
grep -q 'no decisions log yet' "$T/l2.err"; check "log: ... it says so" $? 0
"$BIN" log --cmd true 2>/dev/null; [ -e "$S/key" ]; check "log: --cmd does not make the key" $? 1
[ -e "$S" ]; check "log: ... nor the state directory" $? 1
# a perl run of log loads only what it needs
fresh l3
"$BIN" --quick 5 true
PROBE_OUT="$T/probe.log" PERL5OPT="-I$T/probe -MProbe" "$BIN" log >/dev/null
check "log: it loads no queue code and no classifier for a plain listing" "$(tr ',' '\n' <"$T/probe.log" | grep -c -e Classify -e Rules -e Shell)" 0

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
