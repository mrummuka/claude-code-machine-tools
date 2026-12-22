#!/bin/bash
# test_job.sh — the job events of the decisions log (docs/design/decisions-log.md section 3) as bin/heavy writes them while a job
# is queued, runs and ends, and the nested-call events (heavy-v2.md 5.3); the code is lib/Heavy/Job.pm and bin/heavy.
#
#   test_job.sh               test $HEAVY_BIN (default: bin/heavy of this repo)
#
# What is asserted: the events a job writes and in which order, the exact set of fields of each record (a field outside the design's
# table is a defect, a command's text in any field is a leak), that the plain fast path writes nothing beyond job.queued, job.start
# and job.end, that a log which cannot be written never changes what a job does, and that heavies appending at once do not mix records.
# Machine state comes from a snapshot file (HEAVY_PROBE_FILE), not from the real machine. Every case uses its own HEAVY_DIR and
# HEAVY_STATE_DIR in a temporary directory; every heavy call carries its own limit.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=${HEAVY_BIN:-$ROOT/bin/heavy}
T=$(mktemp -d "${TMPDIR:-/tmp}/heavy-job.XXXXXX" | sed "s#//*#/#g")
T=$(cd "$T" && pwd -P)
export HEAVY_MAX_LOAD=1000 HEAVY_MAX_MEM=101 HEAVY_POLL=0.1 HEAVY_MAX_WAIT=30 HEAVY_UNITS=4 HEAVY_ON_BATTERY=ignore HEAVY_SWAP_SAMPLE=0
unset HEAVY_HELD HEAVY_LEASE HEAVY_JOB HEAVY_DEFAULT_WIDTH CLAUDE_CODE_SESSION_ID HEAVY_LOG HEAVY_LOG_MAX HEAVY_ENFORCE HEAVY_SAMPLE \
      HEAVY_OVERRUN_WINDOW HEAVY_OVERRUN_FACTOR HEAVY_THROTTLE_PERIOD HEAVY_MAX_SWAPOUT HEAVY_MAX_THERMAL HEAVY_PROBE_FILE HEAVY_PROBE_TTL \
      HEAVY_SYSCTL HEAVY_VM_STAT HEAVY_NOTIFYUTIL HEAVY_PMSET HEAVY_TEST HEAVY_TEST_NOW HEAVY_PS HEAVY_KEEP HEAVY_SWEEP HEAVY_GRACE
export HEAVY_CONFIG_DIR="$T/cfg" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_STATE_HOME="$T/xdg-must-stay-empty"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
has() { case $2 in *"$3"*) ok "$1" ;; *) bad "$1 (no '$3' in: $(printf '%s' "$2" | head -c 400))" ;; esac; }
hasnt() { case $2 in *"$3"*) bad "$1 (found '$3' in: $(printf '%s' "$2" | head -c 400))" ;; *) ok "$1" ;; esac; }
lim() { perl -e 'alarm shift; exec @ARGV' 60 "$@"; }
# Burners carry a marker as their last argument, so that what is left of a case can be found by it (and removed) whatever it is doing.
# A run that is interrupted (or ends early) ends the heavy calls it left in the background and reaps every marker it used.
now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
sleepf() { perl -e 'select(undef, undef, undef, shift)' "$1"; }
mprocs() { ps -Ao pid=,stat=,command= | awk -v m=" $1" '$3 == "perl" && $4 == "-e" && substr($0, length($0) - length(m) + 1) == m { print $1, substr($2, 1, 1) }'; }
stopped_n() { mprocs "$1" | awk '$2 == "T"' | wc -l | tr -d ' '; }
reap_m() { for p in $(mprocs "$1" | awk '{print $1}'); do kill -CONT "$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null; done; }
wait_stopped() { local i; for i in $(seq 1 200); do [ "$(stopped_n "$1")" -ge 1 ] && return 0; sleepf 0.1; done; return 1; }
BURN='$e = time + 40; 1 while time < $e'
HPS=''; MARKS=''
reg() { MARKS="$MARKS $1"; }
cleanup() {
  local h m
  for h in $HPS; do kill -TERM "$h" 2>/dev/null; done
  for h in $(ps -Ao pid=,command= | awk -v t="$T/mperl -e" 'index($0, t) { print $1 }'); do kill -CONT "$h" 2>/dev/null; kill -KILL "$h" 2>/dev/null; done
  for m in $MARKS; do reap_m "$m"; done
  rm -rf "$T"
}
trap cleanup EXIT
trap 'exit 143' INT TERM HUP
fresh() { export HEAVY_DIR="$T/dir.$1" HEAVY_STATE_DIR="$T/state.$1"; S=$HEAVY_STATE_DIR; D=$S/decisions.jsonl; rm -rf "$HEAVY_DIR" "$S"; }
# pf [key=value ...]: a snapshot of a calm machine on AC, for HEAVY_PROBE_FILE (the same as test_probe.sh)
pf() {
  local f=$T/snap.$$.$RANDOM; : >"$f"
  perl -e '
    my %v = (ts => 1, mono => 1, load1 => "1.0", pressure => 1, swap_used => 10, swapouts => 5, memsize => 34359738368, mem_level => 50,
        mem_used => 1000, mem_cached => 1000, mem_free => 1000, mem_pct => 50, mem_available => 1000, thermal => 0, swap_rate => 0,
        load5 => "1.0", load15 => "1.0", rb_n => 5, rb_mono => 1, power => "ac", battery_pct => 80, low_power => 0, pts => 1, pmono => 1, ferr => "-", perr => "-");
    for (@ARGV[1 .. $#ARGV]) { my ($k, $x) = split /=/, $_, 2; $v{$k} = $x }
    open my $h, ">", $ARGV[0] or die; print $h map { "$_=$v{$_}\n" } sort keys %v' "$f" "$@"
  echo "$f"
}
# The log, read: evs FILE (the events in order, with the job's id when asked), jf FILE FIELD [EV] (the last value), ks FILE EV (the sorted
# field names of the last record of EV), nrec FILE [EV], bad_lines FILE (lines that are not one JSON object)
evs() { perl -MJSON::PP -e 'open my $h, "<", $ARGV[0] or exit; my @e; while (<$h>) { my $r = eval { decode_json($_) } or next; push @e, $r->{ev} unless $r->{ev} =~ /^(?:gate|probe)\./ } print join(" ", @e), "\n"' "$1"; }
jf() {
  perl -MJSON::PP -e '
    my ($file, $field, $ev) = @ARGV; my $v;
    open my $h, "<", $file or do { print "-\n"; exit };
    while (<$h>) { my $r = eval { decode_json($_) } or next; next if defined $ev && length $ev && ($r->{ev} // "") ne $ev; $v = $r->{$field} if exists $r->{$field} }
    print defined $v ? (ref $v eq "ARRAY" ? join(",", @$v) : JSON::PP::is_bool($v) ? ($v ? "true" : "false") : "$v") : "-", "\n";' "$1" "$2" "${3:-}"
}
ks() { perl -MJSON::PP -e 'my ($f, $ev) = @ARGV; my $k; open my $h, "<", $f or exit; while (<$h>) { my $r = eval { decode_json($_) } or next; $k = join " ", sort keys %$r if $r->{ev} eq $ev } print defined $k ? "$k\n" : "-\n"' "$1" "$2"; }
nrec() { perl -MJSON::PP -e 'my ($f, $ev) = @ARGV; $ev = undef unless defined $ev && length $ev; my $n = 0; open my $h, "<", $f or do { print "0\n"; exit }; while (<$h>) { my $r = eval { decode_json($_) } or next; $n++ if !defined $ev || $r->{ev} eq $ev } print "$n\n"' "$1" "${2:-}"; }
bad_lines() { perl -MJSON::PP -e 'my $n = 0; open my $h, "<", $ARGV[0] or do { print "0\n"; exit }; while (<$h>) { my $r = eval { decode_json($_) }; $n++ unless ref $r eq "HASH" } print "$n\n"' "$1"; }
jobevs() { perl -MJSON::PP -e 'my ($f, $job) = @ARGV; my @e; open my $h, "<", $f or exit; while (<$h>) { my $r = eval { decode_json($_) } or next; push @e, $r->{ev} if ($r->{job} // "") eq $job && $r->{ev} =~ /^job\./ } print join(" ", @e), "\n"' "$1" "$2"; }
sorted() { printf '%s\n' "$*" | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ $//'; }
COMMON="t ev v sess pid job cwd"
CMD="prog flags argc shape ncmd class rule h hi"
cpu_burn() { cat > "$T/burn.sh" <<'BURN'
n=$1 secs=$2
for i in $(seq "$n"); do perl -MTime::HiRes=time -e '$end = time + $ARGV[0]; 1 while time < $end' "$secs" & done
wait
BURN
}
cpu_burn
# the sampler and the throttle on a short clock
export HEAVY_SAMPLE=0.5 HEAVY_OVERRUN_WINDOW=1 HEAVY_THROTTLE_PERIOD=0.5

# --- the fast path: a job that starts at once and ends at once -------------------------------------------------------------------------
fresh fast
SNAP=$(pf power=ac battery_pct=80)
HEAVY_PROBE_FILE=$SNAP lim "$BIN" 5 true; check "a plain job runs" $? 0
check "the fast path writes job.queued, job.start and job.end, in this order, and nothing else" "$(evs "$D")" "job.queued job.start job.end"
check "no gate or probe record on a calm machine" "$(nrec "$D")" 3
check "job.queued: the common and command fields, width, limit, rank, overrides" "$(ks "$D" job.queued)" "$(sorted $COMMON $CMD width limit rank overrides)"
check "job.start: waited, units, enforce and the power state (and no command)" "$(ks "$D" job.start)" "$(sorted $COMMON waited passed units enforce power battery_pct low_power)"
check "job.end: the result and the measurements, no peak memory yet" "$(ks "$D" job.end)" "$(sorted $COMMON $CMD rc wall cpu cores_avg throttled_s leftovers measured)"
check "job.queued: width is the default of 2 units" "$(jf "$D" width job.queued)" 2
check "job.queued: limit and rank" "$(jf "$D" limit job.queued) $(jf "$D" rank job.queued)" "5 1"
check "job.queued: the command's shape, not its text" "$(jf "$D" shape job.queued)" "true <0>"
check "job.queued: the names of the variables set, not their values" "$(jf "$D" overrides job.queued)" "$(HEAVY_PROBE_FILE=x env | sed -n 's/^\(HEAVY_[A-Z_]*\)=.*/\1/p' | sort | paste -sd, -)"
check "... a value (here a temporary path) is nowhere in the log" "$(grep -c "$T" "$D")" 0
check "job.start: units taken, no wait, the enforcement and the power state" "$(jf "$D" units job.start) $(jf "$D" waited job.start) $(jf "$D" enforce job.start) $(jf "$D" power job.start) $(jf "$D" battery_pct job.start) $(jf "$D" low_power job.start)" "2 0 throttle ac 80 false"
check "job.end: exit status 0, nothing left, nothing throttled" "$(jf "$D" rc job.end) $(jf "$D" leftovers job.end) $(jf "$D" throttled_s job.end)" "0 0 0"
check "job.end: a job that ended before the first sample was not measured" "$(jf "$D" measured job.end)" false
check "job.end repeats the command's class and rule" "$(jf "$D" class job.end) $(jf "$D" rule job.end)" "$(jf "$D" class job.queued) $(jf "$D" rule job.queued)"
J1=$(jf "$D" job job.queued)
check "the three records carry one job id" "$(jf "$D" job job.start) $(jf "$D" job job.end)" "$J1 $J1"
check "... and it names the wrapper's pid" "$(printf '%s' "$J1" | cut -d. -f1)" "$(jf "$D" pid job.queued)"
fresh jobid
HEAVY_PROBE_FILE=$SNAP lim "$BIN" 5 sh -c 'echo $HEAVY_JOB' >"$T/jobid.out"
check "... which is the job's own HEAVY_JOB" "$(cat "$T/jobid.out")" "$(jf "$D" job job.queued)"
check "no record is longer than 4 KiB and every line is one JSON object" "$(awk 'length > 4095' "$D" | wc -l | tr -d ' ') $(bad_lines "$D")" "0 0"
check "the log is private to its owner" "$(perl -e 'printf "%04o\n", (stat shift)[2] & 07777' "$D")" 0600
check "job.queued is dated by the ticket: no later than job.start, within a second of it, and in real time" "$(perl -MJSON::PP -e 'my %t; open my $h, "<", $ARGV[0]; while (<$h>) { my $r = decode_json($_); $t{$r->{ev}} = $r->{t} } print $t{"job.queued"} <= $t{"job.start"} && $t{"job.start"} - $t{"job.queued"} < 1 && abs(time - $t{"job.queued"}) < 120 ? "ok" : "queued $t{q(job.queued)} start $t{q(job.start)}", "\n"' "$D")" ok
fresh testnow
HEAVY_PROBE_FILE=$SNAP HEAVY_TEST=1 HEAVY_TEST_NOW=1700000000 lim "$BIN" 5 true; check "a job under a test clock" $? 0
check "the test clock dates job.queued too (it is written after the start, with the ticket's time)" "$(jf "$D" t job.queued) $(jf "$D" t job.start) $(jf "$D" t job.end)" "1700000000 1700000000 1700000000"

# a job given a width and a limit
fresh width
HEAVY_PROBE_FILE=$SNAP lim "$BIN" -w 3 7 true
check "job.queued carries -w and the limit" "$(jf "$D" width job.queued) $(jf "$D" limit job.queued)" "3 7"
check "job.start says 3 units" "$(jf "$D" units job.start)" 3

# rank: 1, or 0 for a session flagged urgent
fresh rank
CLAUDE_CODE_SESSION_ID=rank-s lim "$BIN" 5 true
check "a job of a normal session has rank 1" "$(jf "$D" rank job.queued)" 1
CLAUDE_CODE_SESSION_ID=rank-s lim "$BIN" --urgent 1h >/dev/null 2>&1
CLAUDE_CODE_SESSION_ID=rank-s lim "$BIN" 5 true
check "... and one of a session flagged urgent has rank 0" "$(jf "$D" rank job.queued)" 0

# --quick is not a queued job: its own record only
fresh quick
lim "$BIN" --quick 5 true; check "a quick run" $? 0
check "a quick run writes job.quick and none of the queue's events" "$(evs "$D")" "job.quick"

# --- no command text anywhere --------------------------------------------------------------------------------------------------------
fresh leak
export HEAVY_UNITS=1
lim "$BIN" -w 1 20 sh -c 'sleep 3 # LEAKMARK_hold' >/dev/null 2>&1 &
H1=$!
perl -e 'select(undef,undef,undef,0.6)'
lim "$BIN" -w 1 20 sh -c 'sleep 1 # LEAKMARK_second' >/dev/null 2>&1 &
H2=$!
perl -e 'select(undef,undef,undef,0.6)'
lim "$BIN" -w 1 20 sh -c 'true # LEAKMARK_third' >/dev/null 2>&1 &
H3=$!
wait $H1 $H2 $H3
export HEAVY_UNITS=4
check "three jobs on one unit all ended" "$(nrec "$D" job.end)" 3
check "a waiter's reason is logged" "$([ "$(nrec "$D" job.wait)" -ge 2 ] && echo yes)" yes
check "nothing of any command's text is in the log" "$(grep -c LEAKMARK "$D")" 0
check "... and no record has a cmd field" "$(grep -c '"cmd"' "$D")" 0
unset H1 H2 H3

# --- waiting: one record per change of the reason, not per poll ------------------------------------------------------------------
fresh wait
export HEAVY_UNITS=1
HEAVY_PROBE_FILE=$SNAP lim "$BIN" -w 1 20 sleep 3 >/dev/null 2>&1 &
H1=$!
perl -e 'select(undef,undef,undef,0.6)'
HEAVY_PROBE_FILE=$SNAP lim "$BIN" -w 1 20 sleep 2 >/dev/null 2>&1 &
H2=$!
perl -e 'select(undef,undef,undef,0.4)'
HEAVY_PROBE_FILE=$SNAP lim "$BIN" -w 1 20 true >/dev/null 2>&1 &
H3=$!
wait $H1 $H2 $H3
export HEAVY_UNITS=4
# the third job (the one with the last job.queued) waited behind the second, then for the unit
C=$(perl -MJSON::PP -e 'my @q; open my $h, "<", $ARGV[0]; while (<$h>) { my $r = decode_json($_); push @q, $r->{job} if $r->{ev} eq "job.queued" } print $q[-1]' "$D")
waits() { perl -MJSON::PP -e 'my ($f, $job) = @ARGV; my @w; open my $h, "<", $f; while (<$h>) { my $r = decode_json($_); push @w, $r->{why} if $r->{ev} eq "job.wait" && $r->{job} eq $job } print join("|", @w), "\n"' "$D" "$1"; }
check "job.wait: for the line the reason and how long; for the units also the power state" "$(perl -MJSON::PP -e 'my %k; open my $h, "<", $ARGV[0]; while (<$h>) { my $r = decode_json($_); next unless $r->{ev} eq "job.wait"; $k{ $r->{why} =~ /ahead in line/ ? "line" : "units" } //= join " ", sort keys %$r } print "$k{line} | $k{units}\n"' "$D")" "$(sorted $COMMON why waited) | $(sorted $COMMON why waited power battery_pct low_power)"
check "a job that waits through two reasons logs two job.wait records (about 35 polls pass)" "$(waits "$C" | tr '|' '\n' | wc -l | tr -d ' ')" 2
has "the first reason is the line ahead of it" "$(waits "$C")" "1 job ahead in line"
has "the second is the units" "$(waits "$C")" "this job needs 1 unit and 0 of 1 are free"
check "the first job never waited, the second waited on one reason, the third on two" "$(perl -MJSON::PP -e 'my (@q, %n); open my $h, "<", $ARGV[0]; while (<$h>) { my $r = decode_json($_); push @q, $r->{job} if $r->{ev} eq "job.queued"; $n{$r->{job}}++ if $r->{ev} eq "job.wait" } print join(" ", map { $n{$_} // 0 } @q), "\n"' "$D")" "0 1 2"
check "job.start of a job that waited says for how long" "$([ "$(jf "$D" waited job.start)" -ge 1 ] && echo yes)" yes
check "every record is intact" "$(bad_lines "$D")" 0

# a note every minute while it waits: the clock is shortened for the test
fresh waitbeat
export HEAVY_UNITS=1
lim "$BIN" -w 1 20 sleep 5 >/dev/null 2>&1 &
H1=$!
perl -e 'select(undef,undef,undef,0.5)'
HEAVY_TEST_NOTE_EVERY=1 lim "$BIN" -w 1 20 true >/dev/null 2>&1
wait $H1
export HEAVY_UNITS=4
n=$(nrec "$D" job.wait)
check "a waiter that has waited on one reason logs again every note interval (here 1 s; 60 s by default)" "$([ "$n" -ge 3 ] && [ "$n" -le 6 ] && echo yes || echo "$n")" yes

# the seconds between the notes (and job.wait beats) of a waiter: 60, or HEAVY_TEST_NOTE_EVERY, never below a second, so that a stray
# setting cannot make a waiter run `top` at every poll
ni() { perl -I"$ROOT/lib" -MHeavy::Fs -e 'my $v = Heavy::Fs::note_interval(@ARGV); print "$v\n"' -- "$@"; }
check "the note interval is 60 s by default" "$(ni)" 60
check "... a setting is taken" "$(ni 5)" 5
check "... a fraction above a second too" "$(ni 1.5)" 1.5
check "... below a second it is a second" "$(ni 0.001) $(ni 0.5)" "1 1"
check "... nothing, zero or text is the default" "$(ni '') $(ni 0) $(ni abc) $(ni -3)" "60 60 60 60"

# the beat moves on after each record: with a 2 s interval a 6 s wait writes about three beats, not one at every poll
fresh beatadv
export HEAVY_UNITS=1
lim "$BIN" -w 1 20 sleep 6 >/dev/null 2>&1 &
H1=$!
perl -e 'select(undef,undef,undef,0.4)'
HEAVY_TEST_NOTE_EVERY=2 lim "$BIN" -w 1 20 true >/dev/null 2>&1
wait $H1
export HEAVY_UNITS=4
n=$(nrec "$D" job.wait)
check "a note interval of 2 s over a wait of about 6 s: a few job.wait records" "$([ "$n" -ge 3 ] && [ "$n" -le 6 ] && echo yes || echo "$n")" yes

# --- giving up ---------------------------------------------------------------------------------------------------------------------------
fresh giveup
export HEAVY_UNITS=1
lim "$BIN" -w 1 20 sleep 4 >/dev/null 2>&1 &
H1=$!
perl -e 'select(undef,undef,undef,0.5)'
HEAVY_MAX_WAIT=1 lim "$BIN" -w 1 20 true >/dev/null 2>&1; check "a job that waits too long gives up with 75" $? 75
wait $H1
export HEAVY_UNITS=4
check "the one that gave up wrote job.queued, job.wait and job.giveup, and never started" "$(jobevs "$D" "$(jf "$D" job job.giveup)")" "job.queued job.wait job.giveup"
check "job.giveup: the common fields, how long, how often passed and why" "$(ks "$D" job.giveup)" "$(sorted $COMMON waited passed why)"
has "job.giveup: the reason" "$(jf "$D" why job.giveup)" "0 of 1 are free"
check "job.giveup: waited" "$(jf "$D" waited job.giveup)" 1

# --- the end: a signal, the time limit, an overrun killed -------------------------------------------------------------------------
fresh sig
lim "$BIN" 5 sh -c 'kill -KILL $$' 2>/dev/null; check "a job killed by a signal: heavy's status" $? 137
check "job.end: the status and the signal's name" "$(jf "$D" rc job.end) $(jf "$D" signal job.end)" "137 KILL"
check "a job killed by a signal other than its time limit's has no job.timeout" "$(nrec "$D" job.timeout)" 0
fresh sigterm
lim "$BIN" 5 sh -c 'kill -TERM $$' 2>/dev/null
check "... nor does one that was ended by TERM" "$(jf "$D" signal job.end) $(nrec "$D" job.timeout)" "TERM 0"
fresh exit3
lim "$BIN" 5 sh -c 'exit 3'; check "an exit status is passed on" $? 3
check "job.end: the status and no signal field" "$(jf "$D" rc job.end) $(ks "$D" job.end | grep -c signal)" "3 0"
fresh timeout
HEAVY_GRACE=1 lim "$BIN" 1 sleep 5 2>/dev/null; check "a job over its limit: 142" $? 142
check "job.timeout comes before job.end" "$(evs "$D")" "job.queued job.start job.timeout job.end"
check "job.timeout: the common fields, the limit and the seconds it ran throttled" "$(ks "$D" job.timeout)" "$(sorted $COMMON limit throttled_s)"
check "job.timeout: limit and throttled time" "$(jf "$D" limit job.timeout) $(jf "$D" throttled_s job.timeout)" "1 0"
check "job.end: 142 and the signal" "$(jf "$D" rc job.end) $(jf "$D" signal job.end)" "142 ALRM"

fresh killmode
HEAVY_ENFORCE=kill HEAVY_GRACE=1 lim "$BIN" -w 1 30 sh "$T/burn.sh" 3 20 2>/dev/null; check "HEAVY_ENFORCE=kill ends an overrunning job with 76" $? 76
check "the overrun and the end are logged" "$(evs "$D")" "job.queued job.start job.overrun job.end"
check "job.overrun: the common fields, the cores, the width, the action" "$(ks "$D" job.overrun)" "$(sorted $COMMON cores width action)"
check "job.overrun: kill, at the width the job declared" "$(jf "$D" action job.overrun) $(jf "$D" width job.overrun)" "kill 1"
check "job.overrun: more cores than the width" "$(perl -e 'print $ARGV[0] > 1.5 ? "yes" : "no"' "$(jf "$D" cores job.overrun)")" yes
check "job.end: 76 and why" "$(jf "$D" rc job.end) $(jf "$D" why job.end)" "76 width"
check "job.end: it was measured" "$(jf "$D" measured job.end)" true
check "job.end: the measured cores are there, the tree's cpu is not zero" "$(ks "$D" job.end)" "$(sorted $COMMON $CMD rc wall cpu cores_avg cores_p90 throttled_s leftovers measured why)"

# --- what a measured job reports ----------------------------------------------------------------------------------------------------
fresh cpu
lim "$BIN" -w 1 10 sh "$T/burn.sh" 1 3; check "a job that keeps one core busy for 3 s" $? 0
check "job.end: wall, cpu and cores_avg agree with it" "$(perl -MJSON::PP -e 'open my $h, "<", $ARGV[0]; while (<$h>) { my $r = decode_json($_); next unless $r->{ev} eq "job.end"; print $r->{wall} >= 3 && $r->{wall} < 4.5 ? "wall" : "wall?$r->{wall}", " ", $r->{cpu} >= 2.5 && $r->{cpu} < 4 ? "cpu" : "cpu?$r->{cpu}", " ", $r->{cores_avg} > 0.6 && $r->{cores_avg} < 1.3 ? "cores" : "cores?$r->{cores_avg}", " ", $r->{cores_p90} > 0.5 && $r->{cores_p90} < 1.5 ? "p90" : "p90?$r->{cores_p90}", "\n" }' "$D")" "wall cpu cores p90"

# --- the job's CPU is the job's, not that of what heavy ran while it waited ------------------------------------------------------------
# A job that waits runs `top` and the probes (children of heavy that it reaps): their CPU is not the job's.
fresh cpuwait
export HEAVY_UNITS=1
lim "$BIN" -w 1 20 sleep 3 >/dev/null 2>&1 &
H1=$!
perl -e 'select(undef,undef,undef,0.5)'
lim "$BIN" -w 1 20 true >/dev/null 2>&1
wait $H1
export HEAVY_UNITS=4
check "job.end's wall is the job's run time, not the time since its ticket (it waited for 2 s)" "$(perl -MJSON::PP -e 'open my $h, "<", $ARGV[0]; while (<$h>) { my $r = decode_json($_); next unless $r->{ev} eq "job.end" && $r->{prog} eq "true"; print $r->{wall} < 0.5 ? "ok" : "wall $r->{wall}", "\n" }' "$D")" ok
check "a job that waited for 2 s ends with the CPU of the job, not of heavy's notes and probes" "$(perl -MJSON::PP -e 'open my $h, "<", $ARGV[0]; while (<$h>) { my $r = decode_json($_); next unless $r->{ev} eq "job.end" && $r->{prog} eq "true"; print $r->{cpu} < 0.25 ? "ok" : "cpu $r->{cpu}", "\n" }' "$D")" ok

# --- warn only, and the throttle ---------------------------------------------------------------------------------------------------
fresh warn
HEAVY_ENFORCE=warn lim "$BIN" -w 1 30 sh "$T/burn.sh" 3 4 2>/dev/null; check "warn only keeps the status" $? 0
check "warn only: one job.overrun, action warn, no throttle" "$(nrec "$D" job.overrun) $(jf "$D" action job.overrun) $(nrec "$D" job.throttle)" "1 warn 0"

fresh throttle
lim "$BIN" -w 1 30 sh -c 'sh "$0" 3 3; sleep 4' "$T/burn.sh" 2>/dev/null; check "a throttled job keeps its status" $? 0
check "an overrun, a throttle that starts and one that ends, in order" "$(evs "$D")" "job.queued job.start job.overrun job.throttle job.throttle job.end"
check "job.overrun: throttle" "$(jf "$D" action job.overrun)" throttle
check "job.throttle: the common fields, the state, the duty, the cores" "$(ks "$D" job.throttle)" "$(sorted $COMMON state duty cores)"
check "job.throttle: first on, then off" "$(perl -MJSON::PP -e 'my @s; open my $h, "<", $ARGV[0]; while (<$h>) { my $r = decode_json($_); push @s, $r->{state} if $r->{ev} eq "job.throttle" } print "@s\n"' "$D")" "on off"
check "job.throttle on: the duty is a fraction of the time" "$(perl -MJSON::PP -e 'open my $h, "<", $ARGV[0]; while (<$h>) { my $r = decode_json($_); if ($r->{ev} eq "job.throttle") { print $r->{duty} > 0 && $r->{duty} < 1 ? "yes" : "no:$r->{duty}\n"; last } }' "$D")" yes
check "job.end: the seconds it was throttled, and the measured cores, p90 included" "$(perl -e 'print $ARGV[0] >= 1 ? "yes" : "no"' "$(jf "$D" throttled_s job.end)") $(jf "$D" measured job.end) $(perl -e 'print $ARGV[0] > 0 ? "p90" : "none"' "$(jf "$D" cores_p90 job.end)")" "yes true p90"

fresh nohelper
HEAVY_TEST_NO_HELPER=1 lim "$BIN" -w 1 30 sh "$T/burn.sh" 3 4 2>"$T/nh.err"; check "a job whose helper cannot be forked keeps its status" $? 0
check "the missing helper is on stderr and in the log: warn-nohelper, once" "$(grep -c 'cannot fork the helper' "$T/nh.err") $(jf "$D" action job.overrun) $(nrec "$D" job.overrun)" "1 warn-nohelper 1"
check "... and the job was not throttled" "$(nrec "$D" job.throttle) $(jf "$D" throttled_s job.end)" "0 0"
check "... job.start still says what was asked" "$(jf "$D" enforce job.start)" throttle

# --- measuring that fails ----------------------------------------------------------------------------------------------------------
fresh noenforce
HEAVY_ENFORCE=off lim "$BIN" 5 sleep 1; check "HEAVY_ENFORCE=off" $? 0
check "an unmeasured job: measured false, enforce off in job.start" "$(jf "$D" measured job.end) $(jf "$D" enforce job.start)" "false off"
fresh measured
lim "$BIN" -w 1 10 sleep 2; check "a job that lived through samples" $? 0
check "job.end: measured, with its measured cores and their p90" "$(jf "$D" measured job.end) $(ks "$D" job.end | grep -c cores_p90)" "true 1"
check "no probe.error when the sampler works" "$(grep -c probe.error "$D")" 0

fresh sampler
cat > "$T/ps-broken" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$T/ps-broken"
HEAVY_PS="$T/ps-broken" lim "$BIN" -w 1 10 sleep 2 2>"$T/sp.err"; check "a job whose sampler's ps fails runs and keeps its status" $? 0
check "probe.error: source sampler, once for the job however many samples failed" "$(jf "$D" source probe.error) $(nrec "$D" probe.error)" "sampler 1"
check "probe.error: the common fields, the source and the error" "$(ks "$D" probe.error)" "$(sorted $COMMON source error)"
check "job.end: not measured" "$(jf "$D" measured job.end)" false
check "the test knob is not passed on to the job" "$(HEAVY_PS="$T/ps-broken" lim "$BIN" 5 sh -c 'echo ${HEAVY_PS:-unset}')" unset

fresh nooutput
printf '#!/bin/sh\nexit 0\n' > "$T/ps-silent"; chmod +x "$T/ps-silent"
HEAVY_PS="$T/ps-silent" lim "$BIN" -w 1 10 sleep 2 2>/dev/null
check "a ps that prints nothing is a failure as well" "$(jf "$D" source probe.error) $(jf "$D" measured job.end)" "sampler false"

# --- leftovers and the end sweep ----------------------------------------------------------------------------------------------------
fresh leftover
HEAVY_GRACE=1 lim "$BIN" 30 sh -c 'perl -e "use POSIX; POSIX::setsid(); exec q(sleep), q(30)" & echo $! >"$1"; sleep 1.5' sh "$T/lo.pid" 2>/dev/null
check "job.end counts what the sweep stopped" "$(jf "$D" leftovers job.end)" 1
kill -KILL "$(cat "$T/lo.pid")" 2>/dev/null

# --- a log that cannot be written ---------------------------------------------------------------------------------------------------
fresh failopen
touch "$T/notadir"
HEAVY_STATE_DIR="$T/notadir/state" lim "$BIN" 5 sh -c 'echo ran' >"$T/fo.out" 2>"$T/fo.err"; check "a log that cannot be written does not change the job's status" $? 0
check "... nor its output" "$(cat "$T/fo.out")" ran
check "... and says so once on stderr, not for each record" "$(grep -c '^heavy: log:' "$T/fo.err")" 1
HEAVY_STATE_DIR="$T/notadir/state" lim "$BIN" 5 sh -c 'exit 7' 2>/dev/null; check "... and not the exit status of a failing job" $? 7

# --- a log that cannot even be loaded: one stderr line per process --------------------------------------------------------------------
# heavy finds lib/ beside bin/, so a copy of the tree with a Heavy::Log that does not compile is a log that cannot be loaded.
mkdir -p "$T/brk"
cp -R "$ROOT/bin" "$ROOT/lib" "$T/brk/"
printf '\nthis is not perl;\n1;\n' >>"$T/brk/lib/Heavy/Log.pm"
fresh brokenlog
lim "$T/brk/bin/heavy" 5 sh -c 'echo ran' >"$T/bl.out" 2>"$T/bl.err"; check "a log that does not compile: the job runs and keeps its status" $? 0
check "... and its output" "$(cat "$T/bl.out")" ran
check "... with exactly one line on stderr, though a job writes three records" "$(wc -l <"$T/bl.err" | tr -d ' ') $(grep -c '^heavy: log:' "$T/bl.err")" "1 1"
export HEAVY_UNITS=1
lim "$BIN" -w 1 20 sleep 3 >/dev/null 2>&1 &
H1=$!
perl -e 'select(undef,undef,undef,0.5)'
HEAVY_TEST_NOTE_EVERY=1 lim "$T/brk/bin/heavy" -w 1 20 true >/dev/null 2>"$T/bl2.err"; check "a job that waits through several beats with that log" $? 0
wait $H1
export HEAVY_UNITS=4
check "... still one 'heavy: log:' line (the waiting notes are another matter)" "$(grep -c '^heavy: log:' "$T/bl2.err")" 1

# --- the nested calls ---------------------------------------------------------------------------------------------------------------------
fresh nested
lim "$BIN" -w 2 20 "$BIN" -w 1 10 true; check "a nested call inside a job" $? 0
L=$(jf "$D" job job.queued)
check "the outer job has its events, the nested call one of its own" "$(evs "$D")" "job.queued job.start held.nested job.end"
check "held.nested: the common fields, the lease, the pool, the width, the wait" "$(ks "$D" held.nested)" "$(sorted $COMMON lease pool width waited)"
check "held.nested: the outer job's lease, its width, the nested width" "$(jf "$D" lease held.nested) $(jf "$D" pool held.nested) $(jf "$D" width held.nested)" "$L 2 1"
check "held.nested: how long it waited for the units" "$(jf "$D" waited held.nested)" 0

fresh forged
HEAVY_HELD=1 HEAVY_LEASE=99999.1 lim "$BIN" 5 true 2>"$T/forged.err"; check "a forged mark queues like any job and runs" $? 0
check "held.forged, then the job's own events" "$(evs "$D")" "held.forged job.queued job.start job.end"
check "held.forged: the common fields, the outer pid, the reason" "$(ks "$D" held.forged)" "$(sorted $COMMON outer reason)"
check "held.forged: the pid it claimed, and why it was not believed" "$(jf "$D" outer held.forged) '$(jf "$D" reason held.forged)'" "1 'no live lease'"
check "one line on stderr" "$(grep -c 'queueing like any other job' "$T/forged.err")" 1

fresh borrowed
lim "$BIN" -w 1 60 sleep 4 >/dev/null 2>&1 &
H1=$!
perl -e 'select(undef,undef,undef,0.7)'
lease=$(ls "$HEAVY_DIR/lease" | grep -E '^[0-9]+\.[0-9]+$')
HEAVY_HELD=$H1 HEAVY_LEASE=$lease lim "$BIN" -w 1 10 true 2>/dev/null; check "another job's live lease, from outside that job, queues and runs" $? 0
check "held.forged: the reason is that this process is not in the job" "$(jf "$D" reason held.forged)" "not in the job"
check "held.forged: the pid claimed" "$(jf "$D" outer held.forged)" "$H1"
wait $H1

fresh legacy
HEAVY_MAX_WAIT=1 lim "$BIN" -w 1 20 sh -c 'env -u HEAVY_LEASE "$1" -w 1 10 true' sh "$BIN" 2>"$T/legacy.err"; check "a nested call under an older heavy runs" $? 0
check "held.legacy: the common fields, the outer pid, the reason" "$(ks "$D" held.legacy)" "$(sorted $COMMON outer reason)"
check "held.legacy: the outer heavy's pid and why the lease did not do" "$(jf "$D" outer held.legacy) '$(jf "$D" reason held.legacy)'" "$(jf "$D" pid job.queued) 'no live lease'"
check "a legacy call writes no job events of its own" "$(evs "$D")" "job.queued job.start held.legacy job.end"

fresh heldgiveup
HEAVY_MAX_WAIT=1 lim "$BIN" -w 1 20 sh -c '"$1" -w 1 15 sleep 3 & sleep 0.5; "$1" -w 1 15 true; echo $? >"$2"; wait' sh "$BIN" "$T/hg.rc" 2>/dev/null
check "a nested call that finds the lease's units taken gives up with 75" "$(cat "$T/hg.rc")" 75
check "held.giveup: the common fields, the lease, the pool, the wait" "$(ks "$D" held.giveup)" "$(sorted $COMMON lease pool waited)"
check "held.giveup: the outer lease, the one unit, the seconds" "$(jf "$D" lease held.giveup) $(jf "$D" pool held.giveup) $(jf "$D" waited held.giveup)" "$(jf "$D" job job.queued) 1 1"

# --- the estimate a throttled sample counts for ---------------------------------------------------------------------------------------
unth() { perl -I"$ROOT/lib" -MHeavy::Job -e 'printf "%.2f\n", Heavy::Job::unthrottled(@ARGV)' -- "$@"; }
check "a sample of an unthrottled job counts as measured" "$(unth 1.4 ok 1)" 1.40
check "a sample of a throttled job counts as what it would have used unthrottled: the cores over the share of time it ran" "$(unth 1 throttled 0.25)" 4.00

# --- the p90 of the samples ---------------------------------------------------------------------------------------------------------
p90() { perl -I"$ROOT/lib" -MHeavy::Job -e 'my $v = Heavy::Job::p90(@ARGV); print defined $v ? $v : "none", "\n"' "$@"; }
check "p90 of one sample is the sample" "$(p90 5)" 5
check "p90 of ten is the ninth, whatever the order" "$(p90 3 1 2 10 9 8 7 6 5 4)" 9
check "p90 of eleven is the tenth" "$(p90 1 2 3 4 5 6 7 8 9 10 11)" 10
check "p90 of twenty is the eighteenth" "$(p90 $(seq 20 -1 1))" 18
check "p90 of none is none" "$(p90)" none

# --- a signal to heavy from the job's first instruction ------------------------------------------------------------------------------
# The records written when a job starts must not open a window in which heavy has no handler: a TERM that arrives at once must still end
# the job's whole tree. The marker in the sleep's arguments is unique to this run, so what survives can be found and removed.
# SlowLog makes every log write take half a second, which is the window in which the records of a start are written
mkdir -p "$T/slow"
cat >"$T/slow/SlowLog.pm" <<'PM'
package SlowLog;
use lib $ENV{SLOWLOG_LIB};
my $f = "$ENV{SLOWLOG_LIB}/Heavy/Log.pm";
open(my $h, '<', $f) or die "$f: $!";
my $src = do { local $/; <$h> };
$src =~ s/\n1;\s*\z/\n/;
$src .= "{ no warnings 'redefine'; my \$o = \\&event; *event = sub { select(undef, undef, undef, 0.5); goto &\$o }; }\n1;\n";
eval "#line 1 \"$f\"\n$src" or die $@;
$INC{'Heavy/Log.pm'} = $f;
1;
PM
export SLOWLOG_LIB=$ROOT/lib
survivors() { ps -Ao pid=,command= | awk -v c="sleep $1" '{ pid = $1; $1 = ""; sub(/^ /, ""); if ($0 == c) print pid }'; }
reap() { for p in $(survivors "$1"); do kill -KILL "$p" 2>/dev/null; done; }
fresh sigfirst
M=7$RANDOM.31
PERL5OPT="-I$T/slow -MSlowLog" lim "$BIN" 20 sh -c 'kill -TERM $HEAVY_HELD; exec sleep "$0"' "$M" >/dev/null 2>&1; rc=$?
perl -e 'select(undef,undef,undef,0.4)'
check "a TERM sent to heavy by its job at its first instruction ends the job (143)" "$rc" 143
check "... and nothing of the job survives" "$(survivors "$M" | wc -l | tr -d ' ')" 0
reap "$M"
fresh sigfirstn
M=7$RANDOM.32
# the job's own end sweep would find an orphan, so it is looked for while the outer job still runs
PERL5OPT="-I$T/slow -MSlowLog" HEAVY_GRACE=1 lim "$BIN" -w 2 30 sh -c '"$0" -w 1 20 sh -c "kill -TERM \$PPID; exec sleep $1" sh "$1"; perl -e "select(undef,undef,undef,0.8)"; ps -Ao pid=,command= | awk -v c="sleep $1" "{ pid = \$1; \$1 = \"\"; sub(/^ /, \"\"); if (\$0 == c) n++ } END { print n + 0 }" >"$2"' "$BIN" "$M" "$T/sigfirstn.out" >/dev/null 2>&1
check "a TERM sent to a nested heavy by its job at its first instruction: nothing of the job survives" "$(cat "$T/sigfirstn.out")" 0
reap "$M"

# --- ending the tree: what must never be left stopped, or running -------------------------------------------------------------------

# a signal to heavy while its tree is held stopped: the tree is continued so that it can take the signal. The test holds the group
# stopped by hand (heavy's throttle is not involved: the job uses no CPU, so heavy never continues it by itself), the leader traps TERM
# and writes a file, which a stopped process cannot do until it is continued: the file is there only if the handler sent CONT. Without
# the CONT heavy would wait for its job for ever, so the wait is bounded and the case then cleans up by hand.
fresh stopsig
M=8$RANDOM.41; reg "$M"
rm -f "$T/stopsig.trap"
HEAVY_GRACE=1 perl -e 'alarm shift; exec @ARGV' 60 "$BIN" 30 sh -c 'trap "echo trapped >\"\$2\"; exit 0" TERM; perl -e "select(undef, undef, undef, 40)" "$1" & wait' sh "$M" "$T/stopsig.trap" >/dev/null 2>&1 &
HP=$!; HPS="$HPS $HP"    # heavy itself: a function run in the background would be a subshell, and $! its pid
for i in $(seq 1 100); do [ -n "$(mprocs "$M")" ] && break; sleepf 0.1; done
G=$(ps -o pgid= -p "$(mprocs "$M" | awk '{print $1; exit}')" | tr -d ' ')
sleepf 0.3
[ -n "$G" ] && [ "$G" != "$(ps -o pgid= -p $$ | tr -d ' ')" ] && kill -STOP -- "-$G"    # never the test's own group
wait_stopped "$M"; check "the group is held stopped (the leader and its worker)" "$(ps -Ao pgid=,stat= | awk -v g="$G" '$1 == g && $2 ~ /^T/' | wc -l | tr -d ' ')" 2
t0=$(now); kill -TERM $HP
for i in $(seq 1 40); do kill -0 $HP 2>/dev/null || break; sleepf 0.1; done
t1=$(now)
if kill -0 $HP 2>/dev/null; then ended=hung; kill -CONT -- "-$G" 2>/dev/null; kill -KILL -- "-$G" 2>/dev/null; kill -KILL $HP 2>/dev/null; else ended=ended; fi
wait $HP 2>/dev/null
check "a TERM to heavy while its tree is stopped ends it within 4 s (heavy continued the tree)" "$ended" ended
check "... the leader that traps TERM ran its trap: only a continued process can" "$(cat "$T/stopsig.trap" 2>/dev/null)" trapped
sleepf 0.3
check "... and nothing of the tree is left" "$(mprocs "$M" | wc -l | tr -d ' ')" 0
reap_m "$M"

# heavy's own end continues what is stopped, also with the sweep off: when the job's leader dies while the tree is held stopped
fresh stopend
M=8$RANDOM.42; reg "$M"
HEAVY_SWEEP=off HEAVY_THROTTLE_PERIOD=6 perl -e 'alarm shift; exec @ARGV' 60 "$BIN" -w 1 60 sh -c 'echo $$ >"$3"; for i in 1 2; do perl -e "$1" "$2" & done; perl -e "use POSIX; POSIX::setsid(); $1" "$2" & wait' sh "$BURN" "$M" "$T/stopend.pid" >/dev/null 2>&1 &
HP=$!; HPS="$HPS $HP"
wait_stopped "$M"
kill -KILL "$(cat "$T/stopend.pid")"
wait $HP 2>/dev/null
sleepf 0.3
check "when the leader of a stopped tree dies, heavy continues the tree (the sweep is off, so nothing else would)" "$(stopped_n "$M")" 0
reap_m "$M"

# a signal to heavy reaches the whole group, not only its leader: a leader that ignores TERM waits for its worker, which takes it
fresh groupsig
M=8$RANDOM.43; reg "$M"
HEAVY_GRACE=1 perl -e 'alarm shift; exec @ARGV' 60 "$BIN" 30 sh -c 'trap "" TERM; (trap - TERM; exec perl -e "\$e = time + 40; 1 while time < \$e" "$1") & wait' sh "$M" >/dev/null 2>&1 &
HP=$!; HPS="$HPS $HP"
sleepf 1.0
t0=$(now); kill -TERM $HP; wait $HP 2>/dev/null; t1=$(now)
check "a TERM to heavy reaches a worker of the group when the leader ignores it: the job ends within 3 s" "$(perl -e 'print $ARGV[1] - $ARGV[0] < 3 ? "fast" : "slow ".($ARGV[1] - $ARGV[0]), "\n"' "$t0" "$t1")" fast
reap_m "$M"

# heavy signalled: what in the group ignores TERM is killed after the grace, and the group is ended even though the leader went at once
fresh stoppinggrp
M=8$RANDOM.44; reg "$M"
HEAVY_GRACE=1 perl -e 'alarm shift; exec @ARGV' 60 "$BIN" 30 sh -c 'trap "exit 0" TERM; (trap "" TERM; exec perl -e "select(undef, undef, undef, 40)" "$1") & wait' sh "$M" >/dev/null 2>&1 &
HP=$!; HPS="$HPS $HP"
sleepf 0.3
kill -TERM $HP; wait $HP 2>/dev/null
sleepf 0.3
K=$(mprocs "$M" | awk '{print $1}')
check "heavy signalled: a worker that ignores TERM does not outlive it (KILL after the grace)" "$(printf '%s' "$K" | wc -w | tr -d ' ')" 0
check "... the group was ended by the signal's own kill, so the end sweep found nothing left" "$(jf "$D" leftovers job.end)" 0
for p in $K; do kill -KILL $p 2>/dev/null; done

# the end sweep: a leftover that ignores TERM is killed after the grace; a stopped one is continued so that TERM reaches it
fresh sweepkill
M=8$RANDOM.45; reg "$M"
HEAVY_GRACE=1 lim "$BIN" 30 sh -c 'perl -e "use POSIX; POSIX::setsid(); \$SIG{TERM} = q(IGNORE); \$e = time + 40; 1 while time < \$e" "$1" & perl -e "select(undef, undef, undef, 1.3)"' sh "$M" >/dev/null 2>&1
sleepf 0.3
check "a leftover that ignores TERM does not outlive the job (KILL after the grace)" "$(mprocs "$M" | wc -l | tr -d ' ')" 0
reap_m "$M"
# a leftover that left the group, stopped itself and traps TERM: the trap runs only once it is continued, so the sweep continues it
# (without that heavy would wait out the grace, 5 s, and kill it). The marker is found in the environment of a process that is not
# a system binary, hence a re-signed copy of perl.
cp /usr/bin/perl "$T/mperl" && codesign -s - -f "$T/mperl" 2>/dev/null
if "$T/mperl" -e 'exit 0' 2>/dev/null; then
  fresh sweepcont
  M=8$RANDOM.46; reg "$M"
  t0=$(now)
  HEAVY_GRACE=5 HEAVY_SAMPLE=30 lim "$BIN" 30 sh -c 'perl -e "use POSIX; POSIX::setsid(); exec @ARGV" "$2" -e "\$SIG{TERM} = sub { exit 0 }; kill q(STOP), \$\$; select(undef, undef, undef, 40)" "$1" & perl -e "select(undef, undef, undef, 1.2)"' sh "$M" "$T/mperl" >/dev/null 2>&1
  t1=$(now)
  check "a stopped leftover that traps TERM is gone when heavy returns" "$(ps -Ao command= | grep -c "^$T/mperl -e .* $M\$")" 0
  check "... and heavy continued it so that the trap ran: it did not wait out the grace (5 s) to kill it" "$(perl -e 'print $ARGV[1] - $ARGV[0] < 4 ? "fast" : "slow ".($ARGV[1] - $ARGV[0]), "\n"' "$t0" "$t1")" fast
  for p in $(ps -Ao pid=,command= | grep "^ *[0-9]* $T/mperl -e" | awk '{print $1}'); do kill -CONT $p 2>/dev/null; kill -KILL $p 2>/dev/null; done
else
  echo "SKIP a stopped leftover that traps TERM (2 cases): a re-signed copy of perl cannot run here, and the marker is not visible in the environment of a system binary"
fi

# what only the sampler saw: a process that outlived the job's leader, outside the group, was killed by the sweep and never waited for
fresh cpuseen
M=8$RANDOM.47; reg "$M"
lim "$BIN" -w 1 20 sh -c 'perl -e "use POSIX; POSIX::setsid(); \$e = time + 40; 1 while time < \$e" "$1" & perl -e "select(undef, undef, undef, 2.2)"' sh "$M" >/dev/null 2>&1
check "job.end's cpu has what the sampler saw of a process outside the group that nobody waited for (about 2 s of it)" "$(perl -e 'print $ARGV[0] >= 1.2 ? "ok" : "cpu $ARGV[0]", "\n"' "$(jf "$D" cpu job.end)")" ok
reap_m "$M"

# --- the module is loaded only when a job starts ------------------------------------------------------------------------------------
mkdir -p "$T/probe"
cat >"$T/probe/Probe.pm" <<'PM'
package Probe;
END { open my $f, '>>', $ENV{PROBE_OUT} or exit; print $f join(',', sort grep { m{^Heavy/} } keys %INC), "\n"; close $f }
1;
PM
fresh load
export HEAVY_UNITS=1
lim "$BIN" -w 1 20 sleep 4 >/dev/null 2>&1 &
H1=$!
perl -e 'select(undef,undef,undef,0.6)'
PROBE_OUT="$T/probe.giveup" PERL5OPT="-I$T/probe -MProbe" HEAVY_MAX_WAIT=1 lim "$BIN" -w 1 20 true >/dev/null 2>&1; check "a heavy that gives up" $? 75
wait $H1
export HEAVY_UNITS=4
hasnt "a heavy that only waits and gives up does not load the job side" "$(cat "$T/probe.giveup")" "Heavy/Job.pm"

# --- several heavies appending at once ----------------------------------------------------------------------------------------------
fresh crowd
export HEAVY_UNITS=12
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do lim "$BIN" -w 1 20 sh -c 'sleep 0.3' >/dev/null 2>&1 & done
wait
export HEAVY_UNITS=4
check "twelve heavies at once: every record is one intact line" "$(bad_lines "$D")" 0
check "... each wrote its three records" "$(nrec "$D" job.queued) $(nrec "$D" job.start) $(nrec "$D" job.end)" "12 12 12"
check "... and each job's records are in order (a job.wait may sit between: they arrive in a line)" "$(perl -MJSON::PP -e 'my %j; open my $h, "<", $ARGV[0]; while (<$h>) { my $r = decode_json($_); push @{$j{$r->{job}}}, $r->{ev} if $r->{ev} =~ /^job\./ && $r->{ev} ne "job.wait" } my $bad = grep { "@{$j{$_}}" ne "job.queued job.start job.end" } keys %j; print scalar(keys %j), " $bad\n"' "$D")" "12 0"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
