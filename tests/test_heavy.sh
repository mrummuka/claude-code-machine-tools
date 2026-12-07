#!/bin/bash
# test_heavy.sh — behaviour tests for bin/heavy.
#
#   test_heavy.sh                     test $HEAVY_BIN (default: bin/heavy of this repo)
#
# Every case runs in its own HEAVY_DIR with the load, memory and swap gates opened and a short
# poll, so it neither waits on nor blocks the real machine-wide units. Every heavy call carries
# its own limit, so nothing outlives the script by more than a minute.
set -u
BIN=${HEAVY_BIN:-$(cd "$(dirname "$0")/.." && pwd)/bin/heavy}
T=$(mktemp -d "${TMPDIR:-/tmp}/heavy-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HEAVY_MAX_LOAD=1000 HEAVY_MAX_MEM=101 HEAVY_POLL=0.1 HEAVY_SWAP_SAMPLE=0 HEAVY_MAX_WAIT=30
unset HEAVY_DEFAULT_WIDTH HEAVY_HELD CLAUDE_CODE_SESSION_ID  # each case names its session
export HEAVY_UNITS=6  # the cases below were written for 6 units; the default is derived from the machine (see the default cases)
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
fresh() { export HEAVY_DIR="$T/dir.$1"; LOG="$T/log.$1"; : >"$LOG"; }
now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }

# job BIN NAME SECONDS [heavy options...]: a sleep under heavy that logs its start and end
job() {
  local bin=$1 name=$2 secs=$3
  shift 3
  "$bin" "$@" 60 perl -MTime::HiRes=time,sleep -e '
    my ($log, $name, $secs) = @ARGV;
    open my $f, ">>", $log or die; printf $f "%s start %.3f\n", $name, time; close $f;
    sleep $secs;
    open $f, ">>", $log or die; printf $f "%s end %.3f\n", $name, time; close $f;' "$LOG" "$name" "$secs" 2>>"$LOG.err"
}
# The most jobs that ran at once, and the order they started in.
overlap() {
  perl -e '
    my (@ev, %t);
    while (<>) { my ($n, $k, $t) = split; push @ev, [$t, $k eq "start" ? 1 : -1, $n]; $t{"$n.$k"} = $t }
    my ($cur, $max) = (0, 0);
    for (sort { $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] } @ev) { $cur += $_->[1]; $max = $cur if $cur > $max }
    my @order = map { $_->[2] } sort { $a->[0] <=> $b->[0] } grep { $_->[1] == 1 } @ev;
    print "max=$max order=", join(",", @order), "\n";' "$LOG"
}
started() { awk -v n="$1" '$1 == n && $2 == "start" {print $3}' "$LOG"; }
ended() { awk -v n="$1" '$1 == n && $2 == "end" {print $3}' "$LOG"; }
later_or_same() { perl -e 'exit($ARGV[0] >= $ARGV[1] - 0.001 ? 0 : 1)' "$1" "$2"; }

# --- basics ------------------------------------------------------
shared_cases() {
  local bin=$1 tag=$2
  fresh "rc.$tag"
  "$bin" 5 sh -c 'exit 7'; check "$tag: exit status passes through" $? 7
  "$bin" 1 sleep 5; check "$tag: the time limit fires as 142" $? 142
  "$bin" 5 sh -c 'kill -TERM $$'; check "$tag: a signal death is 128 + signal" $? 143
  "$bin" 5 /nonexistent/command 2>/dev/null; check "$tag: a missing command is 127" $? 127
  "$bin" 5 2>/dev/null; check "$tag: no command is a usage error" $? 2
  "$bin" 0 true 2>/dev/null; check "$tag: a zero limit is a usage error" $? 2
  check "$tag: the job runs at nice 10" "$("$bin" 5 sh -c 'ps -o nice= -p $$' | tr -d ' ')" 10

  fresh "two.$tag"
  job "$bin" A 1 & job "$bin" B 1 & job "$bin" C 1 &
  wait
  check "$tag: jobs without -w run two at a time" "$(overlap | cut -d' ' -f1)" max=2
}

shared_cases "$BIN" basic

# --- nesting: a heavy inside a heavy job takes no units ----------------------------------------------
fresh nest
HEAVY_UNITS=1 "$BIN" -w 1 20 "$BIN" -w 1 10 true 2>/dev/null; check "nested heavy with every unit held does not wait or deadlock" $? 0
HEAVY_UNITS=1 "$BIN" -w 1 20 "$BIN" 1 sleep 5 2>/dev/null; check "nested heavy keeps its own time limit (142)" $? 142
check "nested heavy passes the exit status through" "$(HEAVY_UNITS=1 "$BIN" -w 1 20 sh -c "\"$BIN\" -w 1 10 sh -c 'exit 9' 2>/dev/null; echo \$?")" 9
check "a plain call outside any heavy job is not marked as held" "$(env -u HEAVY_HELD sh -c 'echo ${HEAVY_HELD:-none}')" none
check "the job sees HEAVY_HELD" "$("$BIN" 5 sh -c 'echo ${HEAVY_HELD:+set}')" set
HEAVY_HELD=abc "$BIN" 5 true 2>/dev/null; check "a non-numeric HEAVY_HELD is ignored (normal path)" $? 0

# --- -w ----------------------------------------------------------------------------------------
fresh usage
for args in "-w 0 5 true" "-w 7 5 true" "-w x 5 true" "-w" "--width" "-w 2" "-w 2 5" "--width=0 5 true"; do
  # shellcheck disable=SC2086
  "$BIN" $args 2>/dev/null; check "usage error: heavy $args" $? 2
done
for args in "-w 2 5 true" "-w2 5 true" "--width 2 5 true" "--width=2 5 true" "-w 6 5 true"; do
  # shellcheck disable=SC2086
  "$BIN" $args; check "accepted: heavy $args" $? 0
done
HEAVY_UNITS=4 "$BIN" -w 5 5 true 2>"$T/w5.err"; check "-w above HEAVY_UNITS is capped, not refused" $? 0
grep -q "taking all 4" "$T/w5.err"; check "the cap is announced" $? 0
HEAVY_UNITS=4 "$BIN" -w 0 5 true 2>/dev/null; check "-w 0 is a usage error" $? 2
fresh cap; HEAVY_UNITS=2 job "$BIN" W 1 -w 9 & sleep 0.3; HEAVY_UNITS=2 HEAVY_MAX_WAIT=1 "$BIN" -w 1 5 true 2>/dev/null; check "a capped job takes every unit" $? 75; wait
HEAVY_UNITS=0 "$BIN" 5 true 2>/dev/null; check "HEAVY_UNITS=0 is refused" $? 255
want=$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo $(( $(sysctl -n hw.ncpu) / 2 )))
(unset HEAVY_UNITS; "$BIN" --status 2>/dev/null | grep -q "of $want in use"); check "the default is one unit per performance core ($want)" $? 0
(unset HEAVY_UNITS HEAVY_DEFAULT_WIDTH; "$BIN" --status 2>/dev/null | grep -q "a job without -w takes $(( want / 2 > 0 ? want / 2 : 1 ))"); check "the default width is half the units" $? 0
# the default from a stubbed sysctl: performance cores when reported, else half the cores (at least 1)
stub() { printf '#!/bin/sh\ncase "$2" in hw.perflevel0.physicalcpu) %s;; hw.ncpu) echo %s;; *) /usr/sbin/sysctl "$@";; esac\n' "$1" "$2" > "$T/sysctl"; chmod +x "$T/sysctl"; }
status_line() { (unset HEAVY_UNITS HEAVY_DEFAULT_WIDTH; HEAVY_SYSCTL="$T/sysctl" "$BIN" --status 2>/dev/null | grep '^heavy units'); }
stub 'echo 7' 12; case $(status_line) in *"of 7 in use (a job without -w takes 3)"*) ok "units follow the performance cores (7 reported)" ;; *) bad "stubbed perf cores: $(status_line)" ;; esac
stub 'exit 1' 12; case $(status_line) in *"of 6 in use (a job without -w takes 3)"*) ok "no performance cores reported: half the cores" ;; *) bad "stubbed fallback: $(status_line)" ;; esac
stub 'exit 1' 1; case $(status_line) in *"of 1 in use (a job without -w takes 1)"*) ok "a one-core machine still gets one unit" ;; *) bad "stubbed one core: $(status_line)" ;; esac
# sysctl follows the locale: with a decimal comma the load and swap figures must still be read right
cat > "$T/sysctl_loc" <<'LOC'
#!/bin/sh
sep=,; [ "$LC_ALL" = C ] && sep=.
case "$2" in
  vm.loadavg) echo "{ 4${sep}95 4${sep}90 4${sep}80 }" ;;
  vm.swapusage) echo "total = 6144${sep}00M  used = 4842${sep}25M  free = 1301${sep}75M  (encrypted)" ;;
  *) exec /usr/sbin/sysctl "$@" ;;
esac
LOC
chmod +x "$T/sysctl_loc"
fresh locale
st=$(HEAVY_SYSCTL="$T/sysctl_loc" "$BIN" --status 2>/dev/null)
case $st in *"load 4.95 4.90 4.80 on"*) ok "the load is read in the C locale" ;; *) bad "locale load: $(echo "$st" | head -1)" ;; esac
case $st in *"swap 4.73 GB used"*) ok "the swap figure is read in the C locale" ;; *) bad "locale swap: $(echo "$st" | sed -n 3p)" ;; esac
HEAVY_SYSCTL="$T/sysctl_loc" HEAVY_MAX_LOAD=4.6 HEAVY_MAX_WAIT=1 "$BIN" 5 true 2>/dev/null; check "a load of 4.95 holds a job back under a decimal-comma locale" $? 75
(unset HEAVY_SYSCTL; HEAVY_SYSCTL="$T/sysctl_loc" "$BIN" 5 sh -c 'echo "${HEAVY_SYSCTL:-unset}"' > "$T/leak" 2>/dev/null); check "HEAVY_SYSCTL is not passed on to the job" "$(cat "$T/leak")" unset

fresh six
for n in 1 2 3 4 5 6; do job "$BIN" "N$n" 2 -w 1 & done
wait
check "six 1-unit jobs run at once" "$(overlap | cut -d' ' -f1)" max=6

fresh seven
for n in 1 2 3 4 5 6 7; do job "$BIN" "N$n" 2 -w 1 & done
wait
check "a seventh 1-unit job waits" "$(overlap | cut -d' ' -f1)" max=6

fresh fit
job "$BIN" W 2 -w 4 & job "$BIN" N 2 -w 2 &
wait
check "4 + 2 units run together" "$(overlap | cut -d' ' -f1)" max=2

fresh nofit
job "$BIN" W 1 -w 4 & job "$BIN" M 1 -w 3 &
wait
check "4 + 3 units never overlap" "$(overlap | cut -d' ' -f1)" max=1

fresh default3
job "$BIN" D 1 & job "$BIN" M 1 -w 3 & job "$BIN" N 1 -w 1 &
wait
check "a job without -w takes 3 units" "$(overlap | cut -d' ' -f1)" max=2

# --- the queue ---------------------------------------------------------------------------------
fresh queue
job "$BIN" A 2 -w 5 &
sleep 0.4
job "$BIN" B 0.5 -w 4 &   # 1 unit is free: B waits for 4, holding the queue
sleep 0.4
job "$BIN" C 0.5 -w 1 &   # 1 unit is free, but B is ahead: C must not jump the queue
wait
if later_or_same "$(started C)" "$(ended A)" && later_or_same "$(started C)" "$(started B)"; then
  ok "a narrow job does not jump a waiting wide one"
else
  bad "a narrow job jumped the queue: $(overlap); A ended $(ended A), B started $(started B), C started $(started C)"
fi

# Arrival order holds for the whole line, not only its head: waiters behind the head must not race on their
# own polls, or a late arrival that polls more often (E, every 0.1 s) would start before earlier ones that poll less (C, D: 3 s).
fresh fifo
(
  export HEAVY_UNITS=1
  # A holds the unit for 4 s, long enough that every waiter's first note (a second of top) is done.
  job "$BIN" A 4 -w 1 & sleep 0.2
  job "$BIN" B 0.3 -w 1 & sleep 0.2
  HEAVY_POLL=3 job "$BIN" C 0.3 -w 1 & sleep 0.2
  HEAVY_POLL=3 job "$BIN" D 0.3 -w 1 & sleep 0.2
  job "$BIN" E 0.3 -w 1 &
  wait
)
check "the whole line starts in arrival order" "$(overlap | cut -d' ' -f2)" order=A,B,C,D,E

# A waiter killed with -9 leaves no ticket that blocks the line.
fresh deadticket
(
  export HEAVY_UNITS=1
  job "$BIN" A 1 -w 1 & sleep 0.3
  "$BIN" -w 1 60 true 2>/dev/null & dead=$!
  sleep 0.3
  echo "$(ls "$HEAVY_DIR/line" | wc -l | tr -d ' ')" > "$T/deadticket.before"
  kill -KILL "$dead"; wait "$dead" 2>/dev/null
  job "$BIN" C 0.1 -w 1
  wait
)
check "the killed waiter had its ticket in line" "$(cat "$T/deadticket.before")" 1
check "a dead waiter's ticket is removed" "$(ls -A "$HEAVY_DIR/line" | wc -l | tr -d ' ')" 0
if later_or_same "$(started C)" "$(ended A)" && [ -n "$(started C)" ] && perl -e 'exit($ARGV[0] - $ARGV[1] < 2 ? 0 : 1)' "$(started C)" "$(ended A)"; then
  ok "a waiter killed with -9 does not block the line"
else bad "a dead waiter blocked the line: A ended $(ended A), C started $(started C)"; fi

# --- urgent: a session flagged urgent goes ahead of normal ones in the line ---------
fresh urgentcli
for args in "--urgent x" "--urgent 0" "--urgent 13h" "--urgent 721m" "--urgent 2h extra" "--urgent=" "--urgent -1"; do
  # shellcheck disable=SC2086
  CLAUDE_CODE_SESSION_ID=s1 "$BIN" $args 2>/dev/null; check "usage error: heavy $args" $? 2
done
"$BIN" --urgent 2>/dev/null; check "--urgent without a Claude session is refused" $? 2
CLAUDE_CODE_SESSION_ID='../x' "$BIN" --urgent 2>/dev/null; check "--urgent with a session id that is not a plain name is refused" $? 2
for args in "--urgent" "--urgent 12h" "--urgent 90m" "--urgent=30s" "--urgent 45"; do
  # shellcheck disable=SC2086
  CLAUDE_CODE_SESSION_ID=s1 "$BIN" $args 2>/dev/null; check "accepted: heavy $args" $? 0
done
CLAUDE_CODE_SESSION_ID=s1 "$BIN" --urgent 2h 2>/dev/null
case $("$BIN" --status) in *"urgent until "*": session s1, set "*) ok "status lists an urgent session" ;; *) bad "status urgent: $("$BIN" --status)" ;; esac
CLAUDE_CODE_SESSION_ID=s1 "$BIN" --urgent off 2>/dev/null; check "--urgent off" $? 0
case $("$BIN" --status) in *"urgent until"*) bad "the flag outlived --urgent off" ;; *) ok "--urgent off ends the flag" ;; esac
CLAUDE_CODE_SESSION_ID=s1 "$BIN" --urgent 1s 2>/dev/null
sleep 1.5
case $("$BIN" --status) in *"urgent until"*) bad "an expired flag is still listed" ;; *) ok "a flag ends by itself" ;; esac
[ -e "$HEAVY_DIR/urgent/s1" ]; check "another session leaves an expired flag's file alone" $? 0
CLAUDE_CODE_SESSION_ID=s1 "$BIN" 5 true
[ -e "$HEAVY_DIR/urgent/s1" ]; check "its own session removes an expired flag's file" $? 1

fresh urgentorder
(
  export HEAVY_UNITS=1
  CLAUDE_CODE_SESSION_ID=u "$BIN" --urgent 1h 2>/dev/null
  CLAUDE_CODE_SESSION_ID=n job "$BIN" A 1.5 -w 1 & sleep 0.2
  CLAUDE_CODE_SESSION_ID=n job "$BIN" N 0.2 -w 1 & sleep 0.2
  CLAUDE_CODE_SESSION_ID=n job "$BIN" M 0.2 -w 1 & sleep 0.2
  CLAUDE_CODE_SESSION_ID=u job "$BIN" U 0.2 -w 1 & sleep 0.2
  st=$("$BIN" --status)
  case $st in *"next in line (urgent): pid "*) echo "ok   status marks the urgent waiter first in line" ;; *) echo "FAIL status line: $st" ;; esac
  wait
) > "$T/urgentorder.out"
cat "$T/urgentorder.out"
pass=$((pass + $(grep -c '^ok ' "$T/urgentorder.out"))); fail=$((fail + $(grep -c '^FAIL' "$T/urgentorder.out")))
check "an urgent session's job goes ahead of earlier normal ones" "$(overlap | cut -d' ' -f2)" order=A,U,N,M
check "a normal session's waiters keep their order behind it" "$(overlap | cut -d' ' -f2 | sed 's/.*U,//')" N,M

fresh urgentlate
(
  export HEAVY_UNITS=1
  CLAUDE_CODE_SESSION_ID=n job "$BIN" A 1.5 -w 1 & sleep 0.2
  CLAUDE_CODE_SESSION_ID=n job "$BIN" N 0.2 -w 1 & sleep 0.2
  CLAUDE_CODE_SESSION_ID=w job "$BIN" W 0.2 -w 1 & sleep 0.3
  CLAUDE_CODE_SESSION_ID=w "$BIN" --urgent 1h 2>/dev/null   # flagged while W already waits
  wait
)
check "a job already waiting moves up when its session is flagged" "$(overlap | cut -d' ' -f2)" order=A,W,N

fresh urgentgate
(
  export HEAVY_UNITS=6 HEAVY_MAX_LOAD=0 HEAVY_MAX_WAIT=1
  CLAUDE_CODE_SESSION_ID=u "$BIN" --urgent 1h 2>/dev/null
  CLAUDE_CODE_SESSION_ID=u "$BIN" -w 1 5 true 2>/dev/null
  echo $? > "$T/urgentgate.rc"
)
check "an urgent job still waits for the load gate" "$(cat "$T/urgentgate.rc")" 75

fresh giveup
job "$BIN" H 3 -w 6 &
sleep 0.4
HEAVY_MAX_WAIT=1 "$BIN" -w 1 5 true 2>/dev/null; check "waiting past HEAVY_MAX_WAIT is 75" $? 75
wait

# --- release -----------------------------------------------------------------------------------
fresh term
"$BIN" -w 6 60 sleep 30 &
hp=$!
sleep 0.5
kill -TERM "$hp"
wait "$hp"; check "TERM is passed to the job: 143" $? 143
t0=$(now)
"$BIN" -w 6 5 true; rc=$?
t1=$(now)
if [ "$rc" = 0 ] && perl -e 'exit($ARGV[1] - $ARGV[0] < 2 ? 0 : 1)' "$t0" "$t1"; then
  ok "the units are free after a TERM"
else bad "the units were not freed after a TERM (rc $rc, $t0 -> $t1)"; fi

fresh kill9
"$BIN" -w 6 60 sleep 2 &
hp=$!
sleep 0.5
kill -KILL "$hp"
wait "$hp" 2>/dev/null
t0=$(now)
"$BIN" -w 6 5 true; rc=$?
t1=$(now)
if [ "$rc" = 0 ] && perl -e 'exit($ARGV[1] - $ARGV[0] < 2 ? 0 : 1)' "$t0" "$t1"; then
  ok "a holder killed with -9 leaves no stale unit"
else bad "a stale unit after kill -9 (rc $rc, $t0 -> $t1)"; fi
sleep 2   # let the orphaned 'sleep 2' finish

# --- the job's whole process group -------------------------------------------------
# A timeout or a signal to heavy used to stop only the command heavy ran; what that command
# started (a pre-push hook's test runners) ran on with no session watching it.
fresh group
export HEAVY_GRACE=1
# gone PIDFILE: true once the process named in PIDFILE has ended (waits up to 4 s)
gone() { local i; for i in $(seq 40); do kill -0 "$(cat "$1")" 2>/dev/null || return 0; sleep 0.1; done; return 1; }
"$BIN" 1 sh -c 'sleep 30 & echo $! >"$1"; wait' sh "$T/pid.child"
check "a timeout with a child still running is 142" $? 142
if gone "$T/pid.child"; then ok "a timeout stops what the job started"
else bad "a child outlived the timeout"; kill "$(cat "$T/pid.child")"; fi
"$BIN" 1 sh -c 'perl -e "\$SIG{TERM} = q(IGNORE); sleep 30" & echo $! >"$1"; wait' sh "$T/pid.stubborn"
check "a timeout with a child ignoring TERM is 142" $? 142
if gone "$T/pid.stubborn"; then ok "a child ignoring TERM gets KILL after HEAVY_GRACE"
else bad "a child ignoring TERM outlived the timeout"; kill -KILL "$(cat "$T/pid.stubborn")"; fi
"$BIN" 60 sh -c 'sleep 30 & echo $! >"$1"; wait' sh "$T/pid.term" &
hp=$!
sleep 0.5
kill -TERM "$hp"
wait "$hp"; check "TERM to heavy with a child running is 143" $? 143
if gone "$T/pid.term"; then ok "TERM to heavy stops what the job started"
else bad "a child outlived TERM to heavy"; kill "$(cat "$T/pid.term")"; fi
"$BIN" 5 sh -c 'sleep 3 & echo $! >"$1"' sh "$T/pid.normal"
check "a job that ends on its own keeps its status" $? 0
if kill -0 "$(cat "$T/pid.normal")" 2>/dev/null; then ok "a job that ends on its own: its background work is left alone, as before"
  kill "$(cat "$T/pid.normal")"
else bad "a normal exit stopped the job's background work"; fi
unset HEAVY_GRACE
# In a terminal's foreground the job gets the terminal: reading it must not stop the job (SIGTTIN).
# The input comes after a pause: typed before the job reads, script(1) can lose it.
out=$( (sleep 1; printf 'hello\n'; sleep 2) | script -q /dev/null "$BIN" 5 sh -c 'read x </dev/tty; echo "got $x"' 2>&1 | tr -d '\r')
case $out in
  *"got hello"*) ok "a job in the terminal's foreground can read the terminal" ;;
  *) bad "a job could not read the terminal (got '$out')" ;;
esac

# --- status ------------------------------------------------------------------------------------
fresh status
job "$BIN" S 4 -w 2 &
sleep 0.4
job "$BIN" Q 0.1 -w 6 &   # waits in the queue
sleep 0.6
st=$("$BIN" --status)
case $st in *"heavy units: 2 of 6 in use"*) ok "status counts the units in use" ;; *) bad "status count: $st" ;; esac
case $st in *"  2 units: pid "*) ok "status groups a job's units into one line" ;; *) bad "status grouping: $st" ;; esac
case $st in *"next in line: pid "*", 6 units, waiting since "*) ok "status names the queue head" ;; *) bad "status queue: $st" ;; esac
wait

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
