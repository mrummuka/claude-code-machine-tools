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
export HEAVY_MAX_LOAD=1000 HEAVY_MAX_MEM=101 HEAVY_POLL=0.1 HEAVY_SWAP_SAMPLE=0 HEAVY_ON_BATTERY=ignore HEAVY_MAX_THERMAL=5 HEAVY_MAX_SWAPOUT=1000000000 HEAVY_MAX_WAIT=30
unset HEAVY_DEFAULT_WIDTH HEAVY_HELD CLAUDE_CODE_SESSION_ID  # each case names its session
export HEAVY_STATE_DIR="$T/state"  # the decisions log of these runs, never the person's (#85)
export HEAVY_UNITS=6  # the cases below were written for 6 units; the default is derived from the machine (see the default cases)
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
fresh() { export HEAVY_DIR="$T/dir.$1"; LOG="$T/log.$1"; : >"$LOG"; }

# Cases that only wait run side by side: `side NAME...` starts the functions c_NAME, each in a subshell (so with its own
# HEAVY_DIR and LOG), waits for all of them, then prints and counts their lines. One that did not reach its end is a failure.
side() {
  local c
  for c in "$@"; do
    declare -F "c_$c" >/dev/null || { bad "there is no case $c"; continue; }
    ( "c_$c"; : >"$T/side.$c.end" ) >"$T/side.$c" 2>&1 &
  done
  wait
  for c in "$@"; do
    declare -F "c_$c" >/dev/null || continue
    cat "$T/side.$c"
    pass=$((pass + $(grep -c '^ok ' "$T/side.$c"))) fail=$((fail + $(grep -c '^FAIL' "$T/side.$c")))
    [ -e "$T/side.$c.end" ] || bad "the case $c did not reach its end"
  done
}
# until CMD...: wait until CMD succeeds (20 s at most: then a failure, never a pass)
until_() { local i; for i in $(seq 200); do "$@" && return 0; sleep 0.1; done; bad "never came: $*"; return 1; }
in_line() { ls "$HEAVY_DIR/line" 2>/dev/null | grep -c '^[01]-'; }
line_is() { [ "$(in_line)" = "$1" ]; }
has_started() { [ -n "$(started "$1")" ]; }
run_now() { [ "$(grep -c ' start ' "$LOG")" -ge "$1" ]; }
until_line() { until_ line_is "$1"; }          # N jobs wait in line
until_started() { until_ has_started "$1"; }   # the job NAME runs
leased() { ls "$HEAVY_DIR/lease" 2>/dev/null | grep -qE '^[0-9]+\.[0-9]+$'; }   # a job holds its units

# A job of this case has tried to take units and found too few (heavy logs job.wait then, in the case's own log: own_log).
# Jobs that show who may run together are released only after that: a waiter in line may not have looked at the units yet.
own_log() { export HEAVY_STATE_DIR="$LOG.state"; }
turned_away() { grep -qs '"why":"this job needs [0-9]* units* and [0-9]* of [0-9]* are free"' "$HEAVY_STATE_DIR/decisions.jsonl"; }
tried() { turned_away || run_now "$1"; }   # ... or it was not turned away and runs, as the Nth job (which the check then sees)

# Naps.pm notes what a heavy run with it does that could make it late, and does it: "PID sleep SECONDS" for each sleep and
# "PID cont" for each CONT it sends, in $NAPS. A wait that is too long is then seen in what was asked for, not by timing it.
mkdir -p "$T/naps"
cat >"$T/naps/Naps.pm" <<'PM'
package Naps;
use Time::HiRes ();
sub note { return unless $0 =~ m{heavy\z}; local $!; if (open my $h, '>>', $ENV{NAPS}) { syswrite $h, "$$ @_\n"; close $h } }
BEGIN {
  *CORE::GLOBAL::sleep = sub (;$) { note("sleep @_"); @_ ? CORE::sleep($_[0]) : CORE::sleep() };
  *CORE::GLOBAL::kill = sub { note('cont') if $_[0] eq 'CONT'; CORE::kill(@_) };
  my %unit = (sleep => 1, usleep => 1e6, nanosleep => 1e9);
  for my $f (keys %unit) {
    no strict 'refs';
    no warnings qw(redefine prototype);
    my $real = \&{"Time::HiRes::$f"};
    *{"Time::HiRes::$f"} = sub (;@) { note('sleep', map { $_ / $unit{$f} } @_); $real->(@_) };
  }
}
1;
PM
naps_on() { echo "-I$T/naps -MNaps"; }   # for PERL5OPT

# job BIN NAME SECONDS [heavy options...]: a sleep under heavy that logs its start and end (SECONDS a path: until that file exists)
job() {
  local bin=$1 name=$2 secs=$3
  shift 3
  "$bin" "$@" 60 perl -MTime::HiRes=time,sleep -e '
    my ($log, $name, $secs) = @ARGV;
    open my $f, ">>", $log or die; printf $f "%s start %.3f\n", $name, time; close $f;
    if ($secs =~ m{/}) { sleep 0.05 until -e $secs } else { sleep $secs }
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
  "$bin" 5 perl -e 'kill "PIPE", $$; sleep 1'; check "$tag: the job keeps the default SIGPIPE (heavy ignores it for itself only)" $? 141
  "$bin" 5 2>/dev/null; check "$tag: no command is a usage error" $? 2
  "$bin" 0 true 2>/dev/null; check "$tag: a zero limit is a usage error" $? 2
  check "$tag: the job runs at nice 10" "$("$bin" 5 sh -c 'ps -o nice= -p $$' | tr -d ' ')" 10

  fresh "two.$tag"
  local state=$HEAVY_STATE_DIR
  own_log
  job "$bin" A "$LOG.go" & job "$bin" B "$LOG.go" &
  until_ run_now 2; job "$bin" C "$LOG.go" &
  until_ tried 3; touch "$LOG.go"; wait
  check "$tag: jobs without -w run two at a time" "$(overlap | cut -d' ' -f1)" max=2
  export HEAVY_STATE_DIR=$state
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
for args in "-w 0 5 true" "-w x 5 true" "-w" "--width" "-w 2" "-w 2 5" "--width=0 5 true"; do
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
fresh cap; HEAVY_UNITS=2 job "$BIN" W "$T/cap.go" -w 9 & until_started W; HEAVY_UNITS=2 HEAVY_MAX_WAIT=1 "$BIN" -w 1 5 true 2>/dev/null; check "a capped job takes every unit" $? 75; touch "$T/cap.go"; wait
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
# `sysctl -n KEY` (one value) or `sysctl KEY...` (KEY: value per line), with the load and swap in the caller's locale
sep=,; [ "$LC_ALL" = C ] && sep=.
n=; [ "$1" = -n ] && { n=1; shift; }
rc=0
for k in "$@"; do
  case "$k" in
    vm.loadavg) v="{ 4${sep}95 4${sep}90 4${sep}80 }" ;;
    vm.swapusage) v="total = 6144${sep}00M  used = 4842${sep}25M  free = 1301${sep}75M  (encrypted)" ;;
    *) v=$(/usr/sbin/sysctl -n "$k" 2>/dev/null) || { rc=1; continue; } ;;
  esac
  if [ -n "$n" ]; then echo "$v"; else echo "$k: $v"; fi
done
exit $rc
LOC
chmod +x "$T/sysctl_loc"
fresh locale
st=$(HEAVY_SYSCTL="$T/sysctl_loc" "$BIN" --status 2>/dev/null)
case $st in *"load 4.95 4.90 4.80 on"*) ok "the load is read in the C locale" ;; *) bad "locale load: $(echo "$st" | head -1)" ;; esac
case $st in *"swap 4.73 GB used"*) ok "the swap figure is read in the C locale" ;; *) bad "locale swap: $(echo "$st" | sed -n 3p)" ;; esac
HEAVY_SYSCTL="$T/sysctl_loc" HEAVY_MAX_LOAD=4.6 HEAVY_MAX_WAIT=1 "$BIN" 5 true 2>/dev/null; check "a load of 4.95 holds a job back under a decimal-comma locale" $? 75
(unset HEAVY_SYSCTL; HEAVY_SYSCTL="$T/sysctl_loc" "$BIN" 5 sh -c 'echo "${HEAVY_SYSCTL:-unset}"' > "$T/leak" 2>/dev/null); check "HEAVY_SYSCTL is not passed on to the job" "$(cat "$T/leak")" unset

# One sysctl call reads everything a gate poll needs, not one per key.
cat > "$T/sysctl_count" <<'CNT'
#!/bin/sh
echo "$*" >>"$SYSCTL_LOG"
exec /usr/sbin/sysctl "$@"
CNT
chmod +x "$T/sysctl_count"
fresh batch
export SYSCTL_LOG="$T/sysctl.log"; : >"$SYSCTL_LOG"
HEAVY_SYSCTL="$T/sysctl_count" "$BIN" 5 true; check "a job starts with the counting sysctl stub" $? 0
check "a job start makes 3 sysctl calls: the cpu count, one batch, one swap re-read" "$(wc -l <"$SYSCTL_LOG" | tr -d ' ')" 3
check "load, pressure, swap and memory size come in one call" "$(awk '/vm.loadavg/ && /kern.memorystatus_vm_pressure_level/ && /vm.swapusage/ && /hw.memsize/' "$SYSCTL_LOG" | wc -l | tr -d ' ')" 1
: >"$SYSCTL_LOG"
HEAVY_SYSCTL="$T/sysctl_count" "$BIN" --status >/dev/null 2>&1
check "--status makes 2 sysctl calls: the cpu count and one batch" "$(wc -l <"$SYSCTL_LOG" | tr -d ' ')" 2

# A probe that fails is reported, once per run on stderr, and its gate is off; with no probe at all the machine is "busy".
cat > "$T/sysctl_drop" <<'DROP'
#!/bin/sh
# the real sysctl, except that the keys in $SYSCTL_DROP do not exist
keys=; for k in "$@"; do case "$k" in -n) ;; *) case " $SYSCTL_DROP " in *" $k "*) ;; *) keys="$keys $k" ;; esac ;; esac; done
[ -n "$keys" ] || exit 1
if [ "$1" = -n ]; then exec /usr/sbin/sysctl -n $keys; else exec /usr/sbin/sysctl $keys; fi
DROP
chmod +x "$T/sysctl_drop"
PRESSURE=kern.memorystatus_vm_pressure_level
fresh probefail
HEAVY_SYSCTL="$T/sysctl_drop" SYSCTL_DROP=$PRESSURE "$BIN" 5 true 2>"$T/pf.err"; check "a failed pressure probe: the job still runs" $? 0
check "a failed pressure probe is reported" "$(cat "$T/pf.err")" "heavy: the pressure probe failed; the pressure gate is off for this run"
HEAVY_SYSCTL="$T/sysctl_drop" SYSCTL_DROP=$PRESSURE HEAVY_MAX_MEM=0 HEAVY_MAX_WAIT=1 "$BIN" 5 true 2>"$T/pf.err"; check "a gate that waits for a second polls many times" $? 75
check "a failed probe is reported once per run, not once per poll" "$(grep -c 'pressure probe failed' "$T/pf.err")" 1
HEAVY_SYSCTL="$T/sysctl_drop" SYSCTL_DROP=hw.memsize "$BIN" 5 true 2>"$T/pf.err"; check "a failed memory probe: the job still runs" $? 0
check "a failed memory probe is reported" "$(cat "$T/pf.err")" "heavy: the memory probe failed; the memory gate is off for this run"
HEAVY_SYSCTL="$T/sysctl_drop" SYSCTL_DROP=vm.swapusage "$BIN" 5 true 2>"$T/pf.err"; check "a failed swap probe: the job still runs" $? 0
check "a failed swap probe is reported" "$(cat "$T/pf.err")" "heavy: the swap probe failed; the swap gate is off for this run"
HEAVY_SYSCTL="$T/sysctl_drop" SYSCTL_DROP=vm.loadavg HEAVY_MAX_LOAD=0 "$BIN" 5 true 2>"$T/pf.err"; check "with the load probe failed, the load gate is off" $? 0
check "a failed load probe is reported" "$(cat "$T/pf.err")" "heavy: the load probe failed; the load gate is off for this run"
HEAVY_SYSCTL="$T/sysctl_drop" SYSCTL_DROP="vm.loadavg $PRESSURE hw.memsize" HEAVY_MAX_WAIT=1 "$BIN" 5 true 2>"$T/pf.err"; check "with no load, pressure and memory probe, the job waits and gives up (75)" $? 75
case $(cat "$T/pf.err") in *"no machine probe works"*) ok "and says why" ;; *) bad "the give-up note did not say the probes failed: $(head -3 "$T/pf.err")" ;; esac
st=$(HEAVY_SYSCTL="$T/sysctl_drop" SYSCTL_DROP=$PRESSURE "$BIN" --status 2>/dev/null)
check "--status names a failed probe in its first line" "$(printf '%s\n' "$st" | head -1)" "heavy: probes failing: pressure; their gates are off"
check "--status with every probe working has no such line" "$("$BIN" --status 2>/dev/null | grep -c '^heavy: probes failing')" 0

c_seven() {
fresh seven                                                # seven jobs that run until seven.go exists
for n in 1 2 3 4 5 6 7; do job "$BIN" "N$n" "$T/seven.go" -w 1 & done
until_ run_now 6; check "six 1-unit jobs run at once" "$(overlap | cut -d' ' -f1)" max=6
until_line 1; sleep 0.5                                    # the seventh is in line, and stays there for some polls
touch "$T/seven.go"; wait
check "a seventh 1-unit job waits" "$(overlap | cut -d' ' -f1) $(grep -c ' end ' "$LOG")" "max=6 7"
}
c_fit() {
fresh fit
job "$BIN" W "$LOG.go" -w 4 & job "$BIN" N "$LOG.go" -w 2 &
until_ run_now 2; touch "$LOG.go"; wait
check "4 + 2 units run together" "$(overlap | cut -d' ' -f1)" max=2
}
c_nofit() {
fresh nofit
own_log
job "$BIN" W "$LOG.go" -w 4 & until_started W
job "$BIN" M "$LOG.go" -w 3 &
until_ tried 2; touch "$LOG.go"; wait
check "4 + 3 units never overlap" "$(overlap | cut -d' ' -f1)" max=1
}
c_default3() {
fresh default3
own_log
job "$BIN" D "$LOG.go" & job "$BIN" M "$LOG.go" -w 3 &
until_ run_now 2; job "$BIN" N "$LOG.go" -w 1 &
until_ tried 3; touch "$LOG.go"; wait
check "a job without -w takes 3 units" "$(overlap | cut -d' ' -f1)" max=2
}
# --- the queue ---------------------------------------------------------------------------------
c_queue() {
fresh queue
(
  export HEAVY_MAX_HOPS=0
  job "$BIN" A "$T/queue.go" -w 5 & until_started A
  job "$BIN" B 0.5 -w 6 & until_line 1   # 1 unit is free: B waits for all 6, holding the queue
  job "$BIN" C 0.5 -w 1 & until_line 2; sleep 0.5; touch "$T/queue.go"   # 1 unit is free, but B is ahead: with no passes allowed C must not jump the queue
  wait
)
if [ -n "$(ended B)" ] && later_or_same "$(started B)" "$(ended A)" && later_or_same "$(started C)" "$(ended B)"; then
  ok "a narrow job does not jump a waiting wide one"
else
  bad "a narrow job jumped the queue: $(overlap); A ended $(ended A), B started $(started B), C started $(started C)"
fi
}
# Arrival order holds for the whole line, not only its head: waiters behind the head must not race on their
# own polls, or a late arrival that polls more often (E, every 0.1 s) would start before earlier ones that poll less (C, D: 3 s).
c_fifo() {
fresh fifo
(
  export HEAVY_UNITS=1
  # A holds the unit until every waiter's first note (after a second of waiting, and a second of top) is done.
  job "$BIN" A "$T/fifo.go" -w 1 & until_started A
  job "$BIN" B 0.3 -w 1 & until_line 1
  HEAVY_POLL=3 job "$BIN" C 0.3 -w 1 & until_line 2
  HEAVY_POLL=3 job "$BIN" D 0.3 -w 1 & until_line 3
  job "$BIN" E 0.3 -w 1 & until_line 4
  sleep 2.5; touch "$T/fifo.go"
  wait
)
check "the whole line starts in arrival order" "$(overlap | cut -d' ' -f2)" order=A,B,C,D,E
}
# Passing: a job that fits in the free units goes ahead of waiting jobs that do not, a limited number of times.
# hold FILE: a job that keeps 5 of the 6 units until FILE exists
hold() { "$BIN" -w 5 60 sh -c 'echo "A start 0" >>"$1"; until [ -e "$2" ]; do sleep 0.1; done' sh "$LOG" "$1" 2>/dev/null; }

c_hop() {
fresh hop
hold "$T/hop.go" & until_started A
job "$BIN" B 0.1 -w 4 & until_line 1
for n in 1 2 3; do job "$BIN" "C$n" 0.1 -w 1; done        # each runs to its end while B waits
check "narrow jobs that fit pass a waiting wide one" "$(started B)$(awk '/^C. end/' "$LOG" | wc -l | tr -d ' ')" 3
case $("$BIN" --status) in *"next in line (passed 3x): pid "*) ok "status says how often a job was passed" ;; *) bad "status passed: $("$BIN" --status | grep 'in line')" ;; esac
HEAVY_MAX_WAIT=1 job "$BIN" C4 0.1 -w 1; check "the fourth has to wait: a job is passed 3 times" "$?$(started C4)" 75
touch "$T/hop.go"; wait
check "the passed job runs when its units are free" "$([ -n "$(started B)" ] && echo yes)" yes
}
c_hopno() {
fresh hopno
hold "$T/hopno.go" & until_started A
job "$BIN" B 0.1 -w 4 & until_line 1
HEAVY_MAX_WAIT=1 HEAVY_HOP_LIMIT=59 job "$BIN" L 0.1 -w 1; check "a job with a long limit does not pass" $? 75
HEAVY_MAX_WAIT=1 job "$BIN" W 0.1 -w 2; check "a job that does not fit does not pass" $? 75
HEAVY_MAX_WAIT=1 HEAVY_MAX_LOAD=0 job "$BIN" G 0.1 -w 1; check "a job does not pass while the machine is busy" $? 75
touch "$T/hopno.go"; wait
}
c_hoporder() {
fresh hoporder
hold "$T/hoporder.go" & until_started A
CLAUDE_CODE_SESSION_ID=u "$BIN" --urgent 1h 2>/dev/null
CLAUDE_CODE_SESSION_ID=u job "$BIN" U 0.1 -w 4 & until_line 1
HEAVY_MAX_WAIT=1 job "$BIN" N 0.1 -w 1; check "nobody passes an urgent job" $? 75
touch "$T/hoporder.go"; wait
}
c_hopfits() {
fresh hopfits                                              # B fits now but polls slowly: C, which would fit too, leaves it its turn
export HEAVY_UNITS=4                                       # B takes them all, so C cannot start beside it either
hold "$T/hopfits.go" & a=$!; until_started A
HEAVY_POLL=3 job "$BIN" B 0.1 -w 4 & until_line 1
touch "$T/hopfits.go"; wait "$a"
job "$BIN" C 0.1 -w 1; wait
check "no pass when a job ahead fits as well" "$(overlap | cut -d' ' -f2)" order=A,B,C
}
c_hopwait() {
fresh hopwait                                              # a pass adds the passing job's limit to the passed job's wait
hold "$T/hopwait.go" & until_started A
( HEAVY_POLL=5 HEAVY_MAX_WAIT=1 "$BIN" -w 6 60 true 2>"$T/hopwait.err"; echo $? >"$T/hopwait.rc" ) & b=$!; until_line 1
"$BIN" -w 1 40 sh -c 'echo "C start 1" >>"$1"; until [ -e "$2" ]; do sleep 0.1; done' sh "$LOG" "$T/hopwait.c" 2>/dev/null &
until_started C; touch "$T/hopwait.go"; sleep 6            # past B's second look, 5 s after its first: only the pass keeps it in line
check "a passed job outwaits the job that passed it" "$(in_line)" 1
touch "$T/hopwait.c"; wait
check "... and then runs" "$(cat "$T/hopwait.rc")" 0
}
c_hopend() {
fresh hopend                                               # without passes left it gives up, not before its own wait plus the limits
hold "$T/hopend.go" & until_started A
( HEAVY_POLL=5 HEAVY_MAX_WAIT=1 "$BIN" -w 4 60 true 2>"$T/hopend.err"; echo $? >"$T/hopend.rc" ) & b=$!; until_line 1
for n in 1 2; do "$BIN" -w 1 1 true 2>/dev/null; done
wait "$b"; touch "$T/hopend.go"; wait
check "the longer wait ends too" "$(cat "$T/hopend.rc") $(perl -ne 'print $1 >= 3 ? "after 3 s or more" : "after $1 s" if / after (\d+)s; giving up/' "$T/hopend.err")" "75 after 3 s or more"
}
c_hopmany() {
fresh hopmany                                              # 4 units free, jobs of 5 and 6 wait: a 1-unit job passes both and takes one unit
"$BIN" -w 2 60 sh -c 'echo "A start 0" >>"$1"; until [ -e "$2" ]; do sleep 0.1; done' sh "$LOG" "$T/hopmany.go" 2>/dev/null & until_started A
job "$BIN" B 0.1 -w 5 & until_line 1
job "$BIN" D 0.1 -w 6 & until_line 2
"$BIN" -w 1 60 sh -c 'echo "C start 0" >>"$1"; until [ -e "$2" ]; do sleep 0.1; done' sh "$LOG" "$T/hopmany.go" 2>/dev/null & until_started C
st=$("$BIN" --status)
check "the passing job takes only its own units" "$(printf '%s' "$st" | sed -n 's/^heavy units: \([0-9]*\) of.*/\1/p')" 3
check "every job it passed counts the pass" "$(printf '%s' "$st" | grep -c '(passed 1x): pid')" 2
touch "$T/hopmany.go"; wait
}
# A waiter killed with -9 leaves no ticket that blocks the line.
c_deadticket() {
fresh deadticket
(
  export HEAVY_UNITS=1
  job "$BIN" A "$T/dead.go" -w 1 & until_started A
  "$BIN" -w 1 60 true 2>/dev/null & dead=$!
  until_line 1
  echo "$(ls "$HEAVY_DIR/line" | wc -l | tr -d ' ')" > "$T/deadticket.before"
  kill -KILL "$dead"; wait "$dead" 2>/dev/null
  job "$BIN" C 0.1 -w 1 &
  cleared() { ! ls "$HEAVY_DIR/line" | grep -q -- "-$dead\$"; }; until_ cleared
  touch "$T/dead.go"; wait
)
check "the killed waiter had its ticket in line" "$(cat "$T/deadticket.before")" 1
check "a dead waiter's ticket is removed" "$(ls -A "$HEAVY_DIR/line" | wc -l | tr -d ' ')" 0
if later_or_same "$(started C)" "$(ended A)" && [ -n "$(started C)" ]; then
  ok "a waiter killed with -9 does not block the line"
else bad "a dead waiter blocked the line: A ended $(ended A), C started $(started C)"; fi
}
side seven fit nofit default3 queue fifo hop hopno hoporder hopfits hopwait hopend hopmany deadticket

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

c_urgentorder() {
fresh urgentorder
(
  export HEAVY_UNITS=1
  CLAUDE_CODE_SESSION_ID=u "$BIN" --urgent 1h 2>/dev/null
  CLAUDE_CODE_SESSION_ID=n job "$BIN" A "$T/uo.go" -w 1 & until_started A
  CLAUDE_CODE_SESSION_ID=n job "$BIN" N 0.2 -w 1 & until_line 1
  CLAUDE_CODE_SESSION_ID=n job "$BIN" M 0.2 -w 1 & until_line 2
  CLAUDE_CODE_SESSION_ID=u job "$BIN" U 0.2 -w 1 & until_line 3
  st=$("$BIN" --status)
  case $st in *"next in line (urgent): pid "*) echo "ok   status marks the urgent waiter first in line" ;; *) echo "FAIL status line: $st" ;; esac
  touch "$T/uo.go"; wait
)
check "an urgent session's job goes ahead of earlier normal ones" "$(overlap | cut -d' ' -f2)" order=A,U,N,M
check "a normal session's waiters keep their order behind it" "$(overlap | cut -d' ' -f2 | sed 's/.*U,//')" N,M
}
c_urgentlate() {
fresh urgentlate
(
  export HEAVY_UNITS=1
  CLAUDE_CODE_SESSION_ID=n job "$BIN" A "$T/ul.go" -w 1 & until_started A
  CLAUDE_CODE_SESSION_ID=n job "$BIN" N 0.2 -w 1 & until_line 1
  CLAUDE_CODE_SESSION_ID=w job "$BIN" W 0.2 -w 1 & until_line 2
  CLAUDE_CODE_SESSION_ID=w "$BIN" --urgent 1h 2>/dev/null   # flagged while W already waits
  moved() { ls "$HEAVY_DIR/line" | grep -q '^0-'; }; until_ moved; touch "$T/ul.go"
  wait
)
check "a job already waiting moves up when its session is flagged" "$(overlap | cut -d' ' -f2)" order=A,W,N
}
c_urgentgate() {
fresh urgentgate
(
  export HEAVY_UNITS=6 HEAVY_MAX_LOAD=0 HEAVY_MAX_WAIT=1
  CLAUDE_CODE_SESSION_ID=u "$BIN" --urgent 1h 2>/dev/null
  CLAUDE_CODE_SESSION_ID=u "$BIN" -w 1 5 true 2>/dev/null
  echo $? > "$T/urgentgate.rc"
)
check "an urgent job still waits for the load gate" "$(cat "$T/urgentgate.rc")" 75
}
c_giveup() {
fresh giveup
job "$BIN" H "$T/giveup.go" -w 6 & until_started H
HEAVY_MAX_WAIT=1 "$BIN" -w 1 5 true 2>/dev/null; check "waiting past HEAVY_MAX_WAIT is 75" $? 75
touch "$T/giveup.go"; wait
}
side urgentorder urgentlate urgentgate

# --- release -----------------------------------------------------------------------------------
# at_once: a job that needs every unit gets them without waiting (heavy says "got N units after" when it had to)
at_once() { "$BIN" -w 6 5 true 2>"$T/at_once.$1"; [ "$?" = 0 ] && [ ! -s "$T/at_once.$1" ]; }
c_term() {
fresh term
"$BIN" -w 6 60 sh -c 'echo up >"$1"; exec sleep 30' sh "$T/term.up" &
hp=$!
until_ [ -s "$T/term.up" ]
kill -TERM "$hp"
wait "$hp"; check "TERM is passed to the job: 143" $? 143
if at_once term; then ok "the units are free after a TERM"; else bad "the units were not freed after a TERM ($(head -1 "$T/at_once.term"))"; fi
}

c_kill9() {
fresh kill9
"$BIN" -w 6 60 sh -c 'echo up >"$1"; exec sleep 2' sh "$T/kill9.up" &
hp=$!
until_ [ -s "$T/kill9.up" ]
kill -KILL "$hp"
wait "$hp" 2>/dev/null
if at_once kill9; then ok "a holder killed with -9 leaves no stale unit"; else bad "a stale unit after kill -9 ($(head -1 "$T/at_once.kill9"))"; fi
sleep 2   # let the orphaned 'sleep 2' finish
}

# --- the job's whole process group -------------------------------------------------
# A timeout or a signal to heavy used to stop only the command heavy ran; what that command
# started (a pre-push hook's test runners) ran on with no session watching it.
# gone PIDFILE: true once the process named in PIDFILE has ended (waits up to 4 s)
# running PID: true while the process is alive (a zombie is not: kill -0 succeeds on one)
running() { case $(ps -o stat= -p "$1" 2>/dev/null) in ""|Z*) return 1 ;; *) return 0 ;; esac; }
gone() { local i; for i in $(seq 40); do kill -0 "$(cat "$1")" 2>/dev/null || return 0; sleep 0.1; done; return 1; }
c_group() {
fresh group
export HEAVY_GRACE=1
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
until_ [ -s "$T/pid.term" ]
kill -TERM "$hp"
wait "$hp"; check "TERM to heavy with a child running is 143" $? 143
if gone "$T/pid.term"; then ok "TERM to heavy stops what the job started"
else bad "a child outlived TERM to heavy"; kill "$(cat "$T/pid.term")"; fi
"$BIN" 5 sh -c 'exit 0'; check "a job that ends on its own keeps its status" $? 0
unset HEAVY_GRACE
}
c_tty() {
# In a terminal's foreground the job gets the terminal: reading it must not stop the job (SIGTTIN).
# The input comes after a pause: typed before the job reads, script(1) can lose it.
out=$( (sleep 1; printf 'hello\n'; sleep 2) | script -q /dev/null "$BIN" 5 sh -c 'read x </dev/tty; echo "got $x"' 2>&1 | tr -d '\r')
case $out in
  *"got hello"*) ok "a job in the terminal's foreground can read the terminal" ;;
  *) bad "a job could not read the terminal (got '$out')" ;;
esac
}
side term kill9 group tty giveup

# --- status ------------------------------------------------------------------------------------
c_status() {
fresh status
job "$BIN" S "$T/status.go" -w 2 & until_started S
job "$BIN" Q 0.1 -w 6 & until_line 1   # waits in the queue
st=$("$BIN" --status)
case $st in *"heavy units: 2 of 6 in use"*) ok "status counts the units in use" ;; *) bad "status count: $st" ;; esac
case $st in *"  2 units: pid "*) ok "status groups a job's units into one line" ;; *) bad "status grouping: $st" ;; esac
case $st in *"next in line: pid "*", 6 units, waiting since "*) ok "status names the queue head" ;; *) bad "status queue: $st" ;; esac
touch "$T/status.go"; wait
}
# --- control characters in a command are stored and shown escaped ------------------------------------
c_escape() {
fresh escape
nlcmd=$'one\ntwo\x1b[31m\tend'
"$BIN" -w 2 60 sh -c 'until [ -e "$1" ]; do sleep 0.1; done' "$nlcmd" "$T/escape.go" & until_ leased
"$BIN" -w 6 60 sh -c 'true' $'queued\nline' 2>/dev/null & until_line 1   # waits in the queue behind it
st=$("$BIN" --status)
check "a command with a newline is one line in the unit file" "$(cat "$HEAVY_DIR/slot1" | wc -l | tr -d ' ')" 1
check "a command with a newline is one line in the ticket" "$(cat "$HEAVY_DIR"/line/[01]-* | wc -l | tr -d ' ')" 1
case $st in *'one\ntwo\x1b[31m\tend'*) ok "status shows control characters escaped" ;; *) bad "status escape: $(printf %s "$st" | sed -n 4,8p)" ;; esac
case $st in *'queued\nline'*) ok "status shows the queued command escaped" ;; *) bad "status ticket escape: $(printf %s "$st" | sed -n 4,9p)" ;; esac
check "no status line starts inside a command" "$(printf '%s\n' "$st" | grep -c -e '^two' -e '^line' -e $'\x1b')" 0
check "a status line for the job holds the whole command" "$(printf '%s\n' "$st" | grep -c '^  2 units: pid .*\\tend')" 1
touch "$T/escape.go"; wait
}
side status escape

# --- state is private: the queue's directories 0700, its files 0600 -------------------------------------
# The command lines in unit files and tickets can carry secrets.
modes() { find "$HEAVY_DIR" \( -type d ! -perm 700 \) -o \( -type f ! -perm 600 \) | sed "s|$HEAVY_DIR|.|" | sort | tr '\n' ' '; }
fresh private
( umask 022; HEAVY_SAMPLE=0.3 "$BIN" -w 2 30 sh -c 'sleep 1; ls "$HEAVY_DIR/lease" "$HEAVY_DIR/measure" >"$1.seen"; find "$HEAVY_DIR" \( -type d ! -perm 700 \) -o \( -type f ! -perm 600 \) >"$1.bad"' sh "$T/private" )
check "while a job runs, every state directory and file is private" "$(tr '\n' ' ' <"$T/private.bad")" ""
case $(cat "$T/private.seen") in *"lease"*[0-9]*"measure"*[0-9]*) ok "the check saw a lease and a measure file" ;; *) bad "the lease or measure file was not there to check: $(tr '\n' ' ' <"$T/private.seen")" ;; esac
check "after a job, state is private" "$(modes)" ""
check "the state directory itself is 0700" "$(stat -f %Lp "$HEAVY_DIR")" 700
check "a job still gets the caller's umask" "$( (umask 022; "$BIN" 5 sh -c umask) )" 0022
check "a nested job still gets the caller's umask" "$( (umask 027; "$BIN" -w 1 20 "$BIN" -w 1 10 sh -c umask) )" 0027

fresh tighten
mkdir -p "$HEAVY_DIR"/{line,urgent,lease,measure}
chmod 755 "$HEAVY_DIR" "$HEAVY_DIR"/{line,urgent,lease,measure}
for f in slot1 slot2 urgent/s9 lease/99999.1 measure/99999 line/0-0000-1; do echo "pid 1, width 1" >"$HEAVY_DIR/$f"; chmod 644 "$HEAVY_DIR/$f"; done
(umask 022; "$BIN" 5 true)
check "an existing state directory is tightened on the first run" "$(modes)" ""
check "an existing urgent flag is tightened, not removed" "$(stat -f %Lp "$HEAVY_DIR/urgent/s9" 2>&1)" 600
check "an existing unit file is tightened" "$(stat -f %Lp "$HEAVY_DIR/slot2")" 600

# --- width: measured, reported and enforced ---------------------------------------------------------
# A job declares its width with -w; heavy samples the CPU of the job's whole process tree and
# compares. These cases use busy loops under a declared width of 1, never a real workload.
export HEAVY_SAMPLE=0.4 HEAVY_OVERRUN_WINDOW=1.2 HEAVY_THROTTLE_PERIOD=0.2
export HEAVY_PS="$(cd "$(dirname "$0")" && pwd)/burn_ps.pl"   # the sampler sees the loops use the CPU they would on an idle machine
# burn N OUT [PIDFILE]: N busy loops (BURN_SETSID=1: each in a session of its own, outside the job's group; BURN_SETSID=mixed: the last one
# only) until the file burn.go of this test exists, 25 s at most. The throttle stops and continues what it slows down, and nothing else does,
# so each loop notes every time it was continued: a byte in OUT.<its number> (OUT.<n> is made at the start, empty). That says who was
# throttled whatever else the machine is doing, which a CPU time does not.
cat > "$T/burn.sh" <<'BURN'
n=$1 out=$2 pids=${3:-/dev/null}
for i in $(seq "$n"); do
  perl -MTime::HiRes=time -e '
    my ($i, $n, $out, $pids, $go) = @ARGV;
    if ($ENV{BURN_SETSID} && ($ENV{BURN_SETSID} ne "mixed" || $i == $n)) { require POSIX; POSIX::setsid() }
    open my $c, ">", "$out.$i" or die; $SIG{CONT} = sub { syswrite $c, "c" };
    open my $p, ">>", $pids or die; print $p "$$\n"; close $p;
    my $end = time + 25; until (time > $end || -e $go) { 1 for 1 .. 20000 }' "$i" "$n" "$out" "$pids" "$BURN_GO" &
done
wait
BURN
export BURN_GO="$T/burn.go"
burning() { rm -f "$BURN_GO" "$1".[0-9]*; }                          # before a burn with OUT
conts() { cat "$1".[0-9]* | wc -c | tr -d ' '; }                     # how often the loops of OUT were continued, in all
each_cont() { local f; for f in "$1".1 "$1".2 "$1".3; do [ -e "$f" ] && [ "$(wc -c <"$f")" -ge "$2" ] || return 1; done; }   # each of three at least N times
says() { grep -q "$2" "$1"; }
# samples PID N: PID's heavy has taken N more samples of its job (each replaces the measure file): the time in which it would have acted
samples() { local n=$2 a b=; a=$(ls -i "$HEAVY_DIR/measure/$1" 2>/dev/null)
  while [ "$n" -gt 0 ] && kill -0 "$1" 2>/dev/null; do b=$(ls -i "$HEAVY_DIR/measure/$1" 2>/dev/null); [ "$a" = "$b" ] || { n=$((n - 1)); a=$b; }; sleep 0.05; done; }
lt() { perl -e 'exit($ARGV[0] < $ARGV[1] ? 0 : 1)' "$1" "$2"; }

fresh over
burning "$T/free"
HEAVY_ENFORCE=warn "$BIN" -w 1 30 sh "$T/burn.sh" 3 "$T/free" 2>"$T/free.err" & hp=$!
until_ says "$T/free.err" "over its width"; samples $hp 4; touch "$BURN_GO"
wait $hp; check "a job over its width, warn only, keeps its exit status" $? 0
check "warn only does not slow the job (its busy loops were never stopped)" "$(conts "$T/free")" 0
grep -q "heavy: this job uses [0-9.]* cores, over its width of 1" "$T/free.err"; check "the overrun is reported, with numbers" $? 0
check "the overrun is reported once" "$(grep -c 'over its width' "$T/free.err")" 1

# Two loops in the job's process group and one that left it (a runner that starts each worker in a session of its own): all are throttled,
# and the tree settles near its width, by heavy's own measure in the status.
fresh throttle
burning "$T/thr"
BURN_SETSID=mixed "$BIN" -w 1 30 sh "$T/burn.sh" 3 "$T/thr" "$T/thr.pids" 2>"$T/thr.err" & hp=$!
until_ each_cont "$T/thr" 8
# the share of the time the loops are stopped, seen from outside: 30 looks at the state of each (two thirds of them, for three cores on one)
for i in $(seq 30); do ps -o stat= -p "$(paste -sd, "$T/thr.pids")"; sleep 0.03; done >"$T/thr.states"
st=$("$BIN" --status)
c="$(wc -c <"$T/thr.1" | tr -d ' ') $(wc -c <"$T/thr.2" | tr -d ' ') $(wc -c <"$T/thr.3" | tr -d ' ')"
touch "$BURN_GO"; wait $hp; check "a throttled job keeps its exit status" $? 0
grep -q "throttl" "$T/thr.err"; check "throttling is announced" $? 0
grep -q "the job ran throttled for" "$T/thr.err"; check "a throttled job says so when it ends" $? 0
grep -q "ran throttled" "$T/free.err"; check "a job that was only warned about does not claim it was throttled" $? 1
set -- $c
if [ "$1" -ge 8 ] && [ "$2" -ge 8 ]; then ok "throttling stops and continues the job's process group"; else bad "the group was not throttled (continued $1 and $2 times)"; fi
if [ "$3" -ge 8 ]; then ok "throttling reaches workers outside the process group"; else bad "a worker outside the group was not throttled (continued $3 times)"; fi
t=$(grep -c '^T' "$T/thr.states")
if [ "$t" -ge 40 ] && [ "$t" -le 80 ]; then ok "throttling keeps the loops stopped about two thirds of the time ($t of 90 looks)"
else bad "the loops were not stopped about two thirds of the time ($t of 90 looks)"; fi
case $st in *"measured "*" cores of 1 declared"*"throttled to "*) ok "status shows measured against declared, and the throttle" ;; *) bad "status measure line: $st" ;; esac
m=$(printf '%s\n' "$st" | sed -n 's/.*measured \([0-9.]*\) cores of 1 declared.*/\1/p' | head -1)
if [ -n "$m" ] && lt "$m" 1.6; then ok "the measured CPU of the throttled tree is near its width ($m of 1)"
else bad "measured CPU not near the width: '$m'"; fi

fresh within
burning "$T/in"
"$BIN" -w 3 30 sh "$T/burn.sh" 3 "$T/in" 2>"$T/in.err" & hp=$!
samples $hp 7; touch "$BURN_GO"; wait $hp; check "a job within its width: exit status" $? 0
check "a job within its width: no output at all" "$(cat "$T/in.err")" ""

fresh killmode
burning "$T/kill"
HEAVY_ENFORCE=kill "$BIN" -w 1 60 sh "$T/burn.sh" 3 "$T/kill" "$T/kill.pids" 2>"$T/kill.err"; check "HEAVY_ENFORCE=kill ends an overrunning job with 76" $? 76
grep -q "stopping it" "$T/kill.err"; check "kill mode says it is stopping the job" $? 0
sleep 0.5
alive=0; for p in $(cat "$T/kill.pids"); do kill -0 "$p" 2>/dev/null && alive=$((alive + 1)); done
check "kill mode leaves none of the job's processes" "$alive" 0

fresh enforceoff
burning "$T/off"
HEAVY_ENFORCE=off "$BIN" -w 1 30 sh "$T/burn.sh" 3 "$T/off" 2>"$T/off.err" & hp=$!
sleep 3; touch "$BURN_GO"; wait $hp; check "HEAVY_ENFORCE=off: exit status" $? 0
check "HEAVY_ENFORCE=off: no output" "$(cat "$T/off.err")" ""
HEAVY_ENFORCE=bogus "$BIN" 5 true 2>/dev/null; check "an unknown HEAVY_ENFORCE is refused" $? 255

# A throttled tree is stopped part of the time: a timeout or a signal must still end it.
fresh throttleend
: >"$T/te.pids"; burning "$T/te"
HEAVY_GRACE=1 "$BIN" -w 1 3 sh "$T/burn.sh" 3 "$T/te" "$T/te.pids" 2>/dev/null; check "a throttled job still ends at its time limit (142)" $? 142
sleep 0.5
alive=0; for p in $(cat "$T/te.pids"); do kill -0 "$p" 2>/dev/null && alive=$((alive + 1)); done
check "a throttled job's processes are gone after the time limit" "$alive" 0

# The CPU of workers that left the job's process group counts: three busy /usr/bin processes in sessions of their own under -w 1
cat > "$T/burn2.sh" <<'BURN2'
for i in 1 2 3; do /usr/bin/perl -e 'use POSIX; POSIX::setsid(); my $e = time + 25; until (time > $e || -e $ENV{BURN_GO}) { 1 for 1 .. 20000 }' & done
wait
BURN2
fresh burnsys
rm -f "$BURN_GO"; "$BIN" -w 1 30 sh "$T/burn2.sh" 2>"$T/bs.err" & hp=$!
until_ says "$T/bs.err" "over its width of 1"; touch "$BURN_GO"; wait $hp; check "a job whose workers run from /usr/bin outside its group: exit status" $? 0
grep -q "over its width of 1" "$T/bs.err"; check "the CPU of workers run from /usr/bin outside the group is counted" $? 0

# Members outside the job's group that HEAVY_KEEP names (a shared daemon) are not the job's: their CPU is not counted
# against its width, so they are not throttled, and the job is not reported for them.
fresh throttlekept
burning "$T/burnkept"
BURN_SETSID=1 HEAVY_KEEP=burnkept "$BIN" -w 1 30 sh "$T/burn.sh" 3 "$T/burnkept" 2>"$T/tk.err" & hp=$!
samples $hp 8; touch "$BURN_GO"; wait $hp; check "a job whose outside workers are kept: exit status" $? 0
check "its kept outside workers are not counted against its width: no report" "$(cat "$T/tk.err")" ""
check "its kept outside workers run unthrottled (never stopped)" "$(conts "$T/burnkept")" 0

# The throttle signals only the processes the sampler saw: a pid given to another process since is left alone. A pid
# cannot be reused on demand, so this runs the function that picks the members to signal (live_outside, taken out of
# the script, now in lib/Heavy/Job.pm) on a live process with a right and a wrong start time, and on a pid nobody has.
cat > "$T/live_outside.pl" <<'LIVE'
my ($src, $victim) = @ARGV;
open my $f, '<', $src or die; local $/; my $text = <$f>; close $f;
my ($sub) = $text =~ /^(sub live_outside \{.*?^\})/ms or die "no live_outside in $src\n";
my (%outside, %known);
eval "$sub; 1" or die $@;
my $ls = `LC_ALL=C /bin/ps -o lstart= -p $victim`; $ls =~ s/^\s+//; chomp $ls;    # padded as the sampler keeps it
%outside = ($victim => 1); %known = ($victim => $ls);
my @r = (join ',', live_outside());
$known{$victim} = 'Mon Jan  1 00:00:00 1990';
push @r, join ',', live_outside();
%outside = (2147483 => 1); %known = (2147483 => $ls);
push @r, join ',', live_outside();
my ($signal) = $text =~ /^(sub signal_tree \{.*?^\})/ms;    # and signal_tree sends everything but CONT only to those
my $calls = () = $signal =~ /live_outside/g;
push @r, $signal =~ /eq 'CONT'.*live_outside\(\)/s && $calls == 1 ? 'used' : 'unused';
print join('|', @r), "\n";
LIVE
sleep 30 & vp=$!
check "the throttle signals a process with the start time the sampler saw, not one with another, nor an absent one" "$(perl "$T/live_outside.pl" "$(dirname "$BIN")/../lib/Heavy/Job.pm" "$vp" 2>&1)" "$vp|||used"
kill "$vp"; wait "$vp" 2>/dev/null

# Without the helper that continues a stopped tree if heavy dies, the job is not throttled: it is only reported.
fresh nohelper
burning "$T/nh"
HEAVY_TEST_NO_HELPER=1 "$BIN" -w 1 30 sh "$T/burn.sh" 3 "$T/nh" 2>"$T/nh.err" & hp=$!
until_ says "$T/nh.err" "over its width"; samples $hp 4; touch "$BURN_GO"; wait $hp; check "a job whose helper cannot be forked keeps its exit status" $? 0
grep -q "cannot fork the helper" "$T/nh.err"; check "the missing helper is reported" $? 0
grep -q "this job uses [0-9.]* cores, over its width of 1" "$T/nh.err"; check "the overrun is still reported" $? 0
grep -q "ran throttled" "$T/nh.err"; check "the job was not throttled without its helper" $? 1
check "it ran unthrottled (never stopped)" "$(conts "$T/nh")" 0
check "the test hook is not passed on to the job" "$(HEAVY_TEST_NO_HELPER=1 "$BIN" 5 sh -c 'echo ${HEAVY_TEST_NO_HELPER:-unset}')" unset

# heavy killed with -9 while it holds the tree stopped: nothing stays stopped. The workers are outside the job's group,
# so the kernel's own "orphaned group" continue does not reach them: only the helper can.
# held PIDFILE: one of the processes is stopped right now; let_go PIDFILE: none is (or they are gone)
# helper_did NAPS PID: what the helper of the heavy PID noted (every line of Naps.pm that is not heavy's own)
helper_did() { awk -v h="$2" '$1 != h && $2 == "cont" { c = "continued" } $1 != h && $2 == "sleep" { s = s " " $3 } END { print (c ? c : "no CONT seen") ", slept:" s }' "$1"; }
held() { local p; for p in $(cat "$1"); do case $(ps -o stat= -p "$p" 2>/dev/null) in T*) return 0 ;; esac; done; return 1; }
let_go() { ! held "$1"; }
fresh deadman
: >"$T/dm.pids"; burning "$T/dm"   # stopped for 1.3 s of every 2 s: long enough to be seen stopped and killed in that state
BURN_SETSID=1 HEAVY_THROTTLE_PERIOD=2 NAPS="$T/dm.naps" PERL5OPT=$(naps_on) "$BIN" -w 1 30 sh "$T/burn.sh" 3 "$T/dm" "$T/dm.pids" 2>/dev/null &
hp=$!
until_ held "$T/dm.pids"
kill -KILL "$hp"; wait "$hp" 2>/dev/null
until_ let_go "$T/dm.pids"; check "after heavy dies with -9, none of its throttled tree stays stopped" $? 0
check "... and the helper continued it at once: it slept nowhere" "$(helper_did "$T/dm.naps" "$hp")" "continued, slept:"
check "the helper's code waits for nothing but the pipe (no sleep, no select)" "$(perl -0777 -ne 'my ($s) = /^(sub start_deadman \{.*?^\})/ms or do { print "no start_deadman"; exit }; my @w = $s =~ /\b(sleep|usleep|nanosleep|select|alarm)\b/g; print @w ? "@w" : "none"' "$(dirname "$BIN")/../lib/Heavy/Job.pm")" none
for p in $(cat "$T/dm.pids"); do kill "$p" 2>/dev/null; done
# ... also when heavy and its whole process group are killed together
fresh deadman2
: >"$T/dm2.pids"; burning "$T/dm"
set -m
BURN_SETSID=1 HEAVY_THROTTLE_PERIOD=2 NAPS="$T/dm2.naps" PERL5OPT=$(naps_on) "$BIN" -w 1 30 sh "$T/burn.sh" 3 "$T/dm" "$T/dm2.pids" 2>/dev/null &
hp=$!
set +m
until_ held "$T/dm2.pids"
kill -KILL -- "-$hp" 2>/dev/null; wait "$hp" 2>/dev/null
until_ let_go "$T/dm2.pids"; check "after heavy and its group are killed together, none of the tree stays stopped" $? 0
check "... and the helper continued it at once then too" "$(helper_did "$T/dm2.naps" "$hp")" "continued, slept:"
for p in $(cat "$T/dm2.pids"); do kill "$p" 2>/dev/null; done

# --- nested jobs are charged against the job they run in ----------------------------------------------
# noted N TEXT: wait until N waiting nested jobs have said TEXT (after a second of it), 20 s at most
noted() { local i; for i in $(seq 200); do [ "$(grep -c "$2" "$LOG.err" 2>/dev/null)" -ge "$1" ] && break; sleep 0.1; done; }
export -f job noted; export LOG BIN
c_idle() {
fresh idle
"$BIN" -w 1 30 sleep 3 2>"$T/idle.err"; check "an idle job: exit status" $? 0
check "an idle job: no output at all" "$(cat "$T/idle.err")" ""
}
c_nestcap() {
fresh nestcap
HEAVY_UNITS=4 "$BIN" -w 1 20 "$BIN" -w 4 10 true 2>"$T/nc.err"; check "a nested -w above the outer job's width is capped, not refused" $? 0
grep -q "taking 1" "$T/nc.err"; check "the nested cap is announced" $? 0
}
c_nestpool() {
fresh nestpool
HEAVY_UNITS=4 "$BIN" -w 1 30 bash -c 'job "$BIN" A "$LOG.go" -w 1 & job "$BIN" B "$LOG.go" -w 1 & noted 1 "waiting for 1 of the 1"; touch "$LOG.go"; wait'
check "two nested -w 1 jobs inside a -w 1 job run one at a time" "$(overlap | cut -d' ' -f1)" max=1
}
c_nestpool2() {
fresh nestpool2
HEAVY_UNITS=4 "$BIN" -w 2 30 bash -c 'job "$BIN" A "$LOG.go" -w 1 & job "$BIN" B "$LOG.go" -w 1 & job "$BIN" C "$LOG.go" -w 1 & noted 1 "waiting for 1 of the 2"; touch "$LOG.go"; wait'
check "three nested -w 1 jobs inside a -w 2 job run two at a time" "$(overlap | cut -d' ' -f1)" max=2
}
# Nested waiters look often, whatever HEAVY_POLL is. Four nested jobs under a width of 1: the one that gets the unit keeps it
# until each of the other three has slept while it waited (10 s at most), and Naps.pm says for how long.
c_nestfast() {
fresh nestfast
export NAPS="$T/nestfast.naps" GO="$T/nestfast.go"
: >"$NAPS"
HEAVY_POLL=600 HEAVY_UNITS=4 PERL5OPT=$(naps_on) "$BIN" -w 1 25 bash -c 'for i in 1 2 3 4; do "$BIN" -w 1 20 sh -c "until [ -e \"\$GO\" ]; do sleep 0.05; done" & done
  for i in $(seq 200); do [ "$(LC_ALL=C awk "\$2 == \"sleep\" && \$3 >= 0.1 { print \$1 }" "$NAPS" | sort -u | wc -l)" -ge 3 ] && break; sleep 0.05; done
  touch "$GO"; wait' 2>/dev/null
check "four nested jobs under a width of 1 all end (the poll interval is longer than the outer job's limit)" $? 0
check "a waiting nested job looks again after 0.1 s: the sleeps of the three that waited" "$(LC_ALL=C awk '$2 == "sleep" && $3 >= 0.1 { w[$1] = 1; if ($3 > max) max = $3 } END { for (p in w) n++; print (n >= 3 ? "3 waiters" : n + 0 " waiters"), "at most", max + 0 }' "$NAPS")" "3 waiters at most 0.1"
}
# A wide nested job waiting is not starved by a later narrow one.
c_nestfair() {
fresh nestfair
HEAVY_UNITS=4 "$BIN" -w 2 30 bash -c 'job "$BIN" A "$LOG.go" -w 1 & for i in $(seq 200); do grep -q "A start" "$LOG" && break; sleep 0.1; done
  job "$BIN" B 0.3 -w 2 & noted 1 "waiting for 2 of the 2"; job "$BIN" C 0.3 -w 1 & noted 1 "waiting for 1 of the 2"; touch "$LOG.go"; wait'
check "a waiting wide nested job is served before a later narrow one" "$(overlap | cut -d' ' -f2)" order=A,B,C
}
# A nested job's own children draw on what the nested job holds, not on the outer pool again.
c_nestlease() {
fresh nestdeep
HEAVY_UNITS=4 "$BIN" -w 1 30 "$BIN" -w 1 20 "$BIN" -w 1 10 true 2>/dev/null; check "a heavy inside a heavy inside a heavy does not deadlock" $? 0
fresh nestlease
HEAVY_UNITS=4 "$BIN" -w 2 30 sh -c 'ls "$HEAVY_DIR/lease" | grep -vc "\.s[0-9]"' >"$T/nl.out"
check "the outer job holds a lease while it runs" "$(cat "$T/nl.out")" 1
check "no lease files are left after the job" "$(ls -A "$HEAVY_DIR/lease" | wc -l | tr -d ' ')" 0
# a lease nobody holds (its job was killed with -9) is cleared by the next heavy
mkdir -p "$HEAVY_DIR/lease"; echo "pid 1, width 2" >"$HEAVY_DIR/lease/99999.1"; : >"$HEAVY_DIR/lease/99999.1.s1"
"$BIN" 5 true; check "a heavy call after the stale lease" $? 0
check "a stale lease is cleared" "$(ls -A "$HEAVY_DIR/lease" | wc -l | tr -d ' ')" 0
# an environment copied out of a finished job does not buy a free pass: the call queues like any other job
HEAVY_HELD=1 HEAVY_LEASE=99999.1 "$BIN" 5 true 2>"$T/stale.err"; check "a stale HEAVY_LEASE queues like any job, and runs when the machine has room" $? 0
grep -q "queueing like any other job" "$T/stale.err"; check "a stale HEAVY_LEASE is reported" $? 0
}
# --- a nested call is believed only inside the job whose live lease it names ----------------------------
# With the machine full, a forged mark that skipped the queue would run at once; queued, it waits and gives up (75).
c_forged() {
fresh forged
HEAVY_UNITS=1 "$BIN" -w 1 60 sleep 30 & hp=$!
until_ leased
lease=$(ls "$HEAVY_DIR/lease" | grep -E '^[0-9]+\.[0-9]+$')
HEAVY_UNITS=1 HEAVY_MAX_WAIT=1 HEAVY_HELD=1 "$BIN" -w 1 10 true 2>"$T/forged.err"; check "HEAVY_HELD alone (no lease) queues like any job" $? 75
grep -q "HEAVY_LEASE names no live lease; queueing like any other job" "$T/forged.err"; check "the forged mark is reported with its reason" $? 0
HEAVY_UNITS=1 HEAVY_MAX_WAIT=1 HEAVY_HELD=$hp HEAVY_LEASE=$lease "$BIN" -w 1 10 true 2>"$T/forged.err"; check "another job's live lease, from outside that job, queues like any job" $? 75
grep -q "not in the job its lease names; queueing like any other job" "$T/forged.err"; check "the borrowed lease is reported with its reason" $? 0
kill "$hp"; wait "$hp" 2>/dev/null
}
# the legacy rule needs an ancestor that IS a heavy, not a shell whose command line mentions one
c_forgedlegacy() {
fresh forgedlegacy
HEAVY_UNITS=1 "$BIN" -w 1 60 sleep 30 & hp=$!
until_ leased
HEAVY_UNITS=1 HEAVY_MAX_WAIT=1 sh -c 'HEAVY_HELD=$$ "$1" -w 1 10 true; exit $?  # heavy -w 1 true' sh "$BIN" 2>"$T/fl.err"; check "a shell naming heavy in its command line, with HEAVY_HELD set to itself, queues (75)" $? 75
grep -q "queueing like any other job" "$T/fl.err"; check "and is reported" $? 0
kill "$hp"; wait "$hp" 2>/dev/null
}
# a genuine nested call is accepted wherever it stands in the job: in its process group, or below its wrapper
c_genuine() {
fresh genuine
HEAVY_UNITS=1 HEAVY_MAX_WAIT=1 "$BIN" -w 1 20 perl -MPOSIX -e 'if (!fork) { POSIX::setsid(); exec @ARGV } wait; exit $? >> 8' "$BIN" -w 1 10 true 2>/dev/null
check "a nested call from a session of its own, below the job's process, is accepted" $? 0
HEAVY_UNITS=1 HEAVY_MAX_WAIT=1 "$BIN" -w 1 20 sh -c '( ( sleep 0.3; "$1" -w 1 10 true; echo $? >"$2" ) & ); for i in $(seq 200); do [ -s "$2" ] && break; sleep 0.05; done' sh "$BIN" "$T/orphan.rc" 2>/dev/null
check "a nested call whose parents are gone, still in the job's process group, is accepted" "$(cat "$T/orphan.rc")" 0
# an outer heavy older than the leases runs a nested call in HEAVY_HELD's terms alone: accepted without units, for one release
HEAVY_UNITS=1 HEAVY_MAX_WAIT=1 "$BIN" -w 1 20 sh -c 'env -u HEAVY_LEASE "$1" -w 1 10 true' sh "$BIN" 2>"$T/legacy.err"
check "a nested call under an outer heavy with no lease (an older heavy) runs" $? 0
grep -q "older heavy" "$T/legacy.err"; check "and says it took the legacy path" $? 0
}
side nestcap nestpool nestpool2 nestfast nestfair nestlease forged forgedlegacy genuine idle

# --- leftovers: what leaves the job's process group is stopped when the job ends ------------------------
export HEAVY_GRACE=1
# for a job: wait until the sampler has replaced the measure file twice, so that it has seen everything the job started before
cat > "$T/sampled.sh" <<'SAMPLED'
f=$HEAVY_DIR/measure/$HEAVY_HELD; a=$(ls -i "$f" 2>/dev/null); n=2
for i in $(seq 400); do b=$(ls -i "$f" 2>/dev/null); [ "$a" = "$b" ] || { a=$b; n=$((n - 1)); }; [ $n -gt 0 ] || exit 0; sleep 0.05; done
SAMPLED
export SAMPLED="$T/sampled.sh"
c_swept() {
fresh sweep
"$BIN" 30 sh -c 'perl -e "use POSIX; POSIX::setsid(); exec q(sleep), q(30)" & echo $! >"$1"; sh "$SAMPLED"' sh "$T/sw.pid" 2>"$T/sw.err"
check "a job that detaches a child and ends normally keeps its status" $? 0
sleep 0.3
if kill -0 "$(cat "$T/sw.pid")" 2>/dev/null; then bad "a detached child outlived its job"; kill -KILL "$(cat "$T/sw.pid")"; else ok "a child that left the process group is stopped when the job ends"; fi
grep -q "1 leftover process stopped" "$T/sw.err"; check "the sweep reports what it stopped" $? 0
}
c_swepttimeout() {
"$BIN" 1 sh -c 'perl -e "use POSIX; POSIX::setsid(); exec q(sleep), q(30)" & echo $! >"$1"; sleep 5' sh "$T/sw2.pid" 2>/dev/null; check "a timeout with a detached child is 142" $? 142
sleep 0.3
if kill -0 "$(cat "$T/sw2.pid")" 2>/dev/null; then bad "a detached child outlived the timeout"; kill -KILL "$(cat "$T/sw2.pid")"; else ok "a timeout also stops a child that left the process group"; fi
}
# macOS shows no environment for Apple's own binaries, so a process of theirs that leaves the group is found by the
# sampler's memory of the tree (the cases above, which run longer than a sample). One that leaves the group before the
# first sample and shows its environment is found by the HEAVY_JOB marker: a re-signed copy of sleep stands in for it.
cp /bin/sleep "$T/msleep" && codesign -s - -f "$T/msleep" 2>/dev/null
c_marker() {
fresh sweepmark
if [ -x "$T/msleep" ]; then
  HEAVY_SAMPLE=30 "$BIN" 30 sh -c 'perl -e "use POSIX; POSIX::setsid(); exec \$ARGV[0], q(30)" "$1" & echo $! >"$2"; until ps -o command= -p $! | grep -q "msleep 30\$"; do sleep 0.05; done' sh "$T/msleep" "$T/sw5.pid" 2>"$T/sw5.err"
  sleep 0.3
  if kill -0 "$(cat "$T/sw5.pid")" 2>/dev/null; then bad "a detached child showing its environment outlived the job"; kill -KILL "$(cat "$T/sw5.pid")"; else ok "the HEAVY_JOB marker finds a detached child before any sample saw it"; fi
  # An app the job opened carries the marker too (open and osascript pass the environment on): the keep list protects it.
  HEAVY_KEEP="msleep" HEAVY_SAMPLE=30 "$BIN" 30 sh -c 'perl -e "use POSIX; POSIX::setsid(); exec \$ARGV[0], q(30)" "$1" & echo $! >"$2"; until ps -o command= -p $! | grep -q "msleep 30\$"; do sleep 0.05; done' sh "$T/msleep" "$T/sw6.pid" 2>"$T/sw6.err"
  sleep 0.3
  if kill -0 "$(cat "$T/sw6.pid")" 2>/dev/null; then ok "a process matching HEAVY_KEEP is left alone when only the marker ties it to the job"; kill -KILL "$(cat "$T/sw6.pid")"; else bad "HEAVY_KEEP did not protect the process"; fi
  check "nothing is reported for a process that was kept" "$(cat "$T/sw6.err")" ""
fi
}
HEAVY_KEEP='(' "$BIN" 5 true 2>/dev/null; check "an invalid HEAVY_KEEP is refused" $? 255
# HEAVY_KEEP covers every member outside the job's process group, not only those the marker alone finds: here a process
# the sampler remembered (an Apple binary shows no environment, so it has no marker to find).
c_keep() {
fresh sweepkeep
HEAVY_KEEP='^sleep 31' "$BIN" 30 sh -c 'perl -e "use POSIX; POSIX::setsid(); exec q(sleep), q(31)" & echo $! >"$1"; sh "$SAMPLED"' sh "$T/sw7.pid" 2>"$T/sw7.err"
sleep 0.3
if kill -0 "$(cat "$T/sw7.pid")" 2>/dev/null; then ok "a remembered process matching HEAVY_KEEP survives the sweep"; kill -KILL "$(cat "$T/sw7.pid")"; else bad "HEAVY_KEEP did not protect a remembered process"; fi
check "nothing is reported for it" "$(cat "$T/sw7.err")" ""
}
# The system-path defaults (/usr/bin, /Applications ...) protect an app the job opened, found by the marker alone: not a worker
# that left the process group, which is the job's own (a system python or chrome driving a test run).
c_system() {
fresh sweepsystem
"$BIN" 30 sh -c '/usr/bin/perl -e "use POSIX; POSIX::setsid(); sleep 31" & echo $! >"$1"; sh "$SAMPLED"' sh "$T/sw10.pid" 2>"$T/sw10.err"
sleep 0.3
if running "$(cat "$T/sw10.pid")"; then bad "a detached /usr/bin worker outlived its job"; kill -KILL "$(cat "$T/sw10.pid")"; else ok "a detached worker run from /usr/bin is swept, system path or not"; fi
grep -q "1 leftover process stopped" "$T/sw10.err"; check "and reported" $? 0
}
# HEAVY_KEEP matches the command line, not the environment (which holds HEAVY_KEEP itself)
c_keepenv() {
fresh sweepenv
if [ -x "$T/msleep" ]; then
  for sample in 30 0.4; do   # found by the marker alone, then as a process the sampler remembered
    rm -f "$T/sw11.pid"
    HEAVY_KEEP="gradlething" HEAVY_SAMPLE=$sample "$BIN" 30 sh -c 'perl -e "use POSIX; POSIX::setsid(); exec \$ARGV[0], q(30)" "$1" & echo $! >"$2"; until ps -o command= -p $! | grep -q "msleep 30\$"; do sleep 0.05; done; [ "$3" = 30 ] || sh "$SAMPLED"' sh "$T/msleep" "$T/sw11.pid" $sample 2>/dev/null
    sleep 0.3
    if running "$(cat "$T/sw11.pid")"; then bad "an unanchored HEAVY_KEEP kept a process that its command line does not match (sample $sample)"; kill -KILL "$(cat "$T/sw11.pid")"; else ok "an unanchored HEAVY_KEEP does not match the job's environment (sample $sample)"; fi
  done
fi
}
# what runs below a kept process is the daemon's too (a Gradle daemon's workers)
cat > "$T/parentkid.pl" <<'PARENTKID'
use POSIX; POSIX::setsid();
my $k = fork; exec 'sleep', '32' unless $k;
open my $f, '>', $ARGV[1]; print $f $k; close $f;
sleep 31;
PARENTKID
c_keptkid() {
fresh sweepkid
HEAVY_KEEP='keptparent' "$BIN" 30 sh -c 'perl "$1" keptparent "$2" & echo $! >"$3"; sh "$SAMPLED"' sh "$T/parentkid.pl" "$T/sw8.kid" "$T/sw8.pid" 2>"$T/sw8.err"
sleep 0.3
if running "$(cat "$T/sw8.kid")"; then ok "what runs below a kept process survives the sweep too"; else bad "a kept process's child was swept"; fi
kill -KILL "$(cat "$T/sw8.pid")" "$(cat "$T/sw8.kid")" 2>/dev/null
}
# ... also one that starts after the last sample, below a process the sweep does stop
cat > "$T/latekid.pl" <<'LATEKID'
use POSIX; POSIX::setsid();
select undef, undef, undef, 1.2;
my $k = fork; exec { $^X } 'krunkit', '-e', 'sleep 31' unless $k;
open my $f, '>', $ARGV[0]; print $f $k; close $f;
sleep 31;
LATEKID
c_latekid() {
fresh sweeplate
HEAVY_SAMPLE=1 "$BIN" 30 sh -c 'perl "$1" "$2" & sleep 1.8' sh "$T/latekid.pl" "$T/sw9.kid" 2>"$T/sw9.err"
sleep 0.3
if kill -0 "$(cat "$T/sw9.kid")" 2>/dev/null; then ok "a shared daemon that started after the last sample, below a swept process, survives"; else bad "the sweep stopped a daemon below a process it swept"; fi
kill -KILL "$(cat "$T/sw9.kid")" 2>/dev/null
}
# the defaults: daemons that other jobs share (a Gradle daemon, an ssh multiplexing master, a container VM host)
cat > "$T/daemonize.pl" <<'DAEMONIZE'
use POSIX; POSIX::setsid();
my ($argv0, @extra) = @ARGV;
exec { $^X } $argv0, '-e', 'sleep 31', @extra;
DAEMONIZE
c_daemons() {   # one job starts them all, and one process that is no daemon
fresh sweepdaemons
"$BIN" 30 sh -c 'i=0; d=$1 t=$2; shift 2; while [ $# -gt 0 ]; do i=$((i + 1)); perl "$d" "$1" $2 & echo $! >"$t/dm$i.pid"; shift 2; done; sh "$SAMPLED"' sh "$T/daemonize.pl" "$T" \
  perl org.gradle.launcher.daemon.bootstrap.GradleDaemon "ssh: /tmp/cm-x [mux]" "" krunkit "" vfkit "" limactl "" qemu-system-aarch64 "" notakeeper "" 2>"$T/dm.err"
sleep 0.3
i=0
for d in "perl org.gradle.launcher.daemon.bootstrap.GradleDaemon" "ssh: /tmp/cm-x [mux]" krunkit vfkit limactl qemu-system-aarch64; do
  i=$((i + 1))
  if kill -0 "$(cat "$T/dm$i.pid")" 2>/dev/null; then ok "a shared daemon ($d) survives the sweep by default"; kill -KILL "$(cat "$T/dm$i.pid")"; else bad "the sweep stopped a shared daemon: $d"; fi
done
if kill -0 "$(cat "$T/dm7.pid")" 2>/dev/null; then bad "a detached process that is no daemon outlived its job"; kill -KILL "$(cat "$T/dm7.pid")"; else ok "a detached process that is no known daemon is still swept"; fi
}
c_background() {
fresh sweepbackground
"$BIN" 30 sh -c 'sleep 30 & echo $! >"$1"; sleep 0.2' sh "$T/sw3.pid" 2>/dev/null
sleep 0.3
if kill -0 "$(cat "$T/sw3.pid")" 2>/dev/null; then bad "a background child outlived a normal exit"; kill -KILL "$(cat "$T/sw3.pid")"; else ok "background work of a job that ends on its own is stopped"; fi
HEAVY_SWEEP=off "$BIN" 30 sh -c 'sleep 3 & echo $! >"$1"' sh "$T/sw4.pid" 2>"$T/sw4.err"
if kill -0 "$(cat "$T/sw4.pid")" 2>/dev/null; then ok "HEAVY_SWEEP=off leaves the job's leftovers alone"; kill "$(cat "$T/sw4.pid")"; else bad "HEAVY_SWEEP=off still swept"; fi
check "a job with no leftovers says nothing" "$("$BIN" 5 true 2>&1)" ""
}
side swept swepttimeout marker keep system keepenv keptkid latekid daemons background
unset HEAVY_GRACE

# --- status: who is over their width while the machine is loaded ---------------------------------------
fresh overstatus
burning "$T/os"
HEAVY_ENFORCE=warn "$BIN" -w 1 30 sh "$T/burn.sh" 3 "$T/os" 2>"$T/os.err" &
hp=$!
until_ says "$T/os.err" "over its width"
st=$(HEAVY_MAX_LOAD=0 "$BIN" --status)
case $st in *"over its width"*) ok "status flags a job over its width" ;; *) bad "status over: $st" ;; esac
case $st in *"load is above the limit"*"over their width"*) ok "status names the over-width jobs when the load is high" ;; *) bad "status load line: $st" ;; esac
touch "$BURN_GO"; wait "$hp"
fresh nostale
mkdir -p "$HEAVY_DIR/measure"; echo "1 1.00 1 100 ok" >"$HEAVY_DIR/measure/999999"; echo 5 >"$HEAVY_DIR/measure/$$"
"$BIN" 5 true
[ -e "$HEAVY_DIR/measure/999999" ]; check "a measure file of a dead job is removed by the next heavy" $? 1
[ -e "$HEAVY_DIR/measure/$$" ]; check "a measure file of a live process is left alone" $? 0
rm -f "$HEAVY_DIR/measure/$$"
check "a finished job leaves no measure file" "$(ls -A "$HEAVY_DIR/measure" 2>/dev/null | wc -l | tr -d ' ')" 0
unset HEAVY_SAMPLE HEAVY_OVERRUN_WINDOW HEAVY_THROTTLE_PERIOD HEAVY_PS

check "the jobs above were logged in the test's own state directory" "$([ -s "$T/state/decisions.jsonl" ] && echo yes)" yes

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
