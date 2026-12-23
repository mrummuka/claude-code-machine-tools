#!/bin/bash
# test_probe.sh — the machine probes and the gates built on them, as bin/heavy uses them (lib/Heavy/{Probe,Gate}.pm,
# docs/design/machine-probes.md sections 1 to 5), and the probes line of `heavy doctor`.
#
#   test_probe.sh               test $HEAVY_BIN (default: bin/heavy of this repo)
#
# The Perl unit tests run first (tests/probe/unit_*.pl). The rest runs bin/heavy against stubs that print the recorded fixtures
# (tests/probe/fixtures) and count their calls, or against a whole snapshot injected from a file (HEAVY_PROBE_FILE): nothing here reads
# the real machine's battery, thermal state or memory, and a job start is judged by the calls the stubs counted, not by a clock.
# Every case uses its own HEAVY_DIR and HEAVY_STATE_DIR in a temporary directory; every heavy call carries its own limit.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=${HEAVY_BIN:-$ROOT/bin/heavy}
FX=$ROOT/tests/probe/fixtures
T=$(mktemp -d "${TMPDIR:-/tmp}/heavy-probe.XXXXXX" | sed "s#//*#/#g")
T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
export HEAVY_MAX_LOAD=1000 HEAVY_MAX_MEM=101 HEAVY_POLL=0.1 HEAVY_MAX_WAIT=30 HEAVY_UNITS=4
unset HEAVY_HELD HEAVY_LEASE HEAVY_JOB HEAVY_DEFAULT_WIDTH CLAUDE_CODE_SESSION_ID HEAVY_LOG HEAVY_LOG_MAX HEAVY_ENFORCE HEAVY_SWAP_SAMPLE \
      HEAVY_ON_BATTERY HEAVY_MIN_BATTERY HEAVY_MAX_SWAPOUT HEAVY_MAX_THERMAL HEAVY_THERMAL_CALM HEAVY_PROBE_FILE HEAVY_PROBE_TTL HEAVY_PROBE_TIMEOUT \
      HEAVY_SYSCTL HEAVY_VM_STAT HEAVY_NOTIFYUTIL HEAVY_PMSET HEAVY_TEST HEAVY_TEST_NOW HEAVY_PS HEAVY_SAMPLE HEAVY_OVERRUN_FACTOR HEAVY_OVERRUN_WINDOW HEAVY_WIDTH
export HEAVY_PROBE_TIMEOUT=50    # a hang guard: a stub that waits for the CPU is not a failed probe (one case below lets a real probe hang)
export HEAVY_CONFIG_DIR="$T/cfg" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_STATE_HOME="$T/xdg-must-stay-empty"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
has() { case $2 in *"$3"*) ok "$1" ;; *) bad "$1 (no '$3' in: $(printf '%s' "$2" | head -c 400))" ;; esac; }
hasnt() { case $2 in *"$3"*) bad "$1 (found '$3' in: $(printf '%s' "$2" | head -c 400))" ;; *) ok "$1" ;; esac; }
lim() { perl -e 'alarm shift; exec @ARGV' 60 "$@"; }
fresh() { export HEAVY_DIR="$T/dir.$1" HEAVY_STATE_DIR="$T/state.$1"; ERR=$T/err.$1; S=$HEAVY_STATE_DIR; D=$S/decisions.jsonl; rm -rf "$HEAVY_DIR" "$S"; }
jf() {
  perl -MJSON::PP -e '
    my ($file, $field, $ev) = @ARGV; my $v;
    open my $h, "<", $file or do { print "-\n"; exit };
    while (<$h>) { my $r = eval { decode_json($_) } or next; next if defined $ev && ($r->{ev} // "") ne $ev; $v = $r->{$field} if exists $r->{$field} }
    print defined $v ? (ref $v eq "ARRAY" ? join(",", @$v) : "$v") : "-", "\n";' "$1" "$2" "${3:-}"
}
nrec() { perl -MJSON::PP -e 'my ($f, $ev) = @ARGV; $ev = undef unless defined $ev && length $ev; my $n = 0; open my $h, "<", $f or do { print "0\n"; exit }; while (<$h>) { my $r = eval { decode_json($_) } or next; $n++ if !defined $ev || ($r->{ev} // "") eq $ev } print "$n\n"' "$1" "${2:-}"; }
# until CMD...: wait until CMD succeeds (25 s at most: then a failure, never a pass)
until_() { local i; for i in $(seq 250); do "$@" && return 0; sleep 0.1; done; bad "never came: $*"; return 1; }
line_is() { [ "$(ls "$HEAVY_DIR/line" 2>/dev/null | grep -c '^[01]-')" = "$1" ]; }
leased() { ls "$HEAVY_DIR"/lease/* >/dev/null 2>&1; }
# Cases that only wait run side by side: `side NAME...` starts the functions c_NAME, each in a subshell (its own HEAVY_DIR, log and stubs),
# waits for all of them, then prints and counts their lines. One that did not reach its end is a failure.
side() {
  local c
  for c in "$@"; do ( "c_$c"; : >"$T/side.$c.end" ) >"$T/side.$c" 2>&1 & done
  wait
  for c in "$@"; do
    cat "$T/side.$c"
    pass=$((pass + $(grep -c '^ok ' "$T/side.$c"))) fail=$((fail + $(grep -c '^FAIL' "$T/side.$c")))
    [ -e "$T/side.$c.end" ] || bad "the case $c did not reach its end"
  done
}
mode() { perl -e 'printf "%04o\n", (lstat shift)[2] & 07777' "$1"; }

# --- the Perl unit tests --------------------------------------------------------------------------------------------------
for t in unit_probe unit_gate; do
  out=$(lim perl "$ROOT/tests/probe/$t.pl" 2>&1); rc=$?
  echo "$out" | grep -E '^(FAIL|Can.t|syntax error)'
  check "$t.pl: $(echo "$out" | tail -1)" "$rc" 0
done

# --- the stubs: the real commands' recorded output, and a count of their calls -------------------------------------------------------
STUBLOG=$T/stub.log
mkdir -p "$T/stubs"
cat > "$T/stubs/sysctl" <<'EOF'
#!/bin/sh
echo "sysctl $*" >>"$STUB_LOG"
if [ "$1" = -n ]; then exec /usr/sbin/sysctl "$@"; fi
pat=$(printf '%s\n' "$@" | sed 's/\./\\./g' | paste -sd'|' -)
grep -E "^($pat):" "$STUB_SYSCTL"
exit 0
EOF
cat > "$T/stubs/vm_stat" <<'EOF'
#!/bin/sh
echo "vm_stat $*" >>"$STUB_LOG"
cat "$STUB_VM_STAT"
EOF
cat > "$T/stubs/notifyutil" <<'EOF'
#!/bin/sh
echo "notifyutil $*" >>"$STUB_LOG"
cat "$STUB_NOTIFYUTIL"
EOF
cat > "$T/stubs/pmset" <<'EOF'
#!/bin/sh
echo "pmset $*" >>"$STUB_LOG"
case "$2" in batt) cat "$STUB_PMSET_BATT" ;; *) cat "$STUB_PMSET_G" ;; esac
EOF
chmod +x "$T"/stubs/*
export STUB_LOG=$STUBLOG
real() { export STUB_SYSCTL=$FX/real_sysctl_batch.txt STUB_VM_STAT=$FX/real_vm_stat.txt STUB_NOTIFYUTIL=$FX/real_notifyutil_0.txt STUB_PMSET_BATT=$FX/real_pmset_batt_ac.txt STUB_PMSET_G=$FX/real_pmset_g.txt; }
stubs() { export HEAVY_SYSCTL=$T/stubs/sysctl HEAVY_VM_STAT=$T/stubs/vm_stat HEAVY_NOTIFYUTIL=$T/stubs/notifyutil HEAVY_PMSET=$T/stubs/pmset; }
nostubs() { unset HEAVY_SYSCTL HEAVY_VM_STAT HEAVY_NOTIFYUTIL HEAVY_PMSET HEAVY_PROBE_FILE; }
calls() { grep -c "^$1" "$STUBLOG" 2>/dev/null || true; }
sctl() { sed "s/swapouts_total: [0-9]*/swapouts_total: $1/" "$FX/real_sysctl_batch.txt" > "$T/sysctl.$1"; echo "$T/sysctl.$1"; }
# pf [key=value ...]: a snapshot of a calm machine on AC, with the changes, for HEAVY_PROBE_FILE
pf() {
  local f; f=$(mktemp "$T/snap.XXXXXX")
  perl -e '
    my %v = (ts => 1, mono => 1, load1 => "1.0", pressure => 1, swap_used => 10, swapouts => 5, memsize => 34359738368, mem_level => 50,
        mem_used => 1000, mem_cached => 1000, mem_free => 1000, mem_pct => 50, mem_available => 1000, thermal => 0, swap_rate => 0,
        load5 => "1.0", load15 => "1.0", rb_n => 5, rb_mono => 1, power => "ac", battery_pct => 80, low_power => 0, pts => 1, pmono => 1, ferr => "-", perr => "-");
    for (@ARGV[1 .. $#ARGV]) { my ($k, $x) = split /=/, $_, 2; $v{$k} = $x }
    open my $h, ">", $ARGV[0] or die; print $h map { "$_=$v{$_}\n" } sort keys %v' "$f" "$@"
  echo "$f"
}

# --- a job start: how many commands it runs, and no sleep ------------------------------------------------------------------------------------
nostubs; real; stubs
fresh cold
: >"$STUBLOG"
lim "$BIN" 5 true; check "a job starts with the stubs" $? 0
check "a cold start: sysctl for the cpu count, the batch, and one more reading of the swap-out counter (the stubs do not cache)" "$(calls sysctl)" 3
check "... vm_stat once" "$(calls vm_stat)" 1
check "... notifyutil once" "$(calls notifyutil)" 1
check "... pmset twice (the battery and the settings)" "$(calls pmset)" 2
check "the batch is one sysctl call with every key" "$(grep -c '^sysctl vm.loadavg kern.memorystatus_vm_pressure_level vm.swapusage vm.compressor.swapper.swapouts_total hw.memsize kern.memorystatus_level$' "$STUBLOG")" 1
check "the second reading asks for the counter alone" "$(grep -c '^sysctl vm.compressor.swapper.swapouts_total$' "$STUBLOG")" 1
check "the snapshot cache is 0600" "$(mode "$HEAVY_DIR/probe")" 0600
check "the state directory is 0700" "$(mode "$HEAVY_DIR")" 0700
check "a calm start writes no gate or probe record, only the job's own three" "$(grep -c '"ev":"\(gate\|probe\)\.' "$S/decisions.jsonl") $(nrec "$S/decisions.jsonl")" "0 3"

# Naps.pm notes every sleep heavy takes (and takes it)
mkdir -p "$T/naps"
cat > "$T/naps/Naps.pm" <<'PM'
package Naps;
use Time::HiRes ();
my $sleep = \&Time::HiRes::sleep;
no warnings 'redefine';
*Time::HiRes::sleep = sub { if (open my $h, '>>', $ENV{NAPS}) { print $h "$_[0]\n"; close $h } $sleep->($_[0]) };
1;
PM
naps() { : >"$T/naps/log"; HEAVY_SWAP_SAMPLE=$1 NAPS=$T/naps/log PERL5OPT="-I$T/naps -MNaps" lim "$BIN" 5 true; awk '$1 >= 0.1' "$T/naps/log" | tr '\n' ' '; }
fresh coldwait
check "a cold start waits HEAVY_SWAP_SAMPLE (1 s) between its two readings of the counter, and for nothing else" "$(naps 1)" "1 "
fresh nowait
check "... and HEAVY_SWAP_SAMPLE=0 does not" "$(naps 0)" ""

export HEAVY_PROBE_TTL=60    # the 5 s of the default are checked in unit_probe.pl
fresh warm
lim "$BIN" 5 true
: >"$STUBLOG"
lim "$BIN" 5 true; check "a start inside the cache's time" $? 0
check "... runs no probe at all: not the batch, not a second reading (sysctl only reads the cpu count)" "$(grep -c -v '^sysctl -n' "$STUBLOG")" 0
fresh warm2
HEAVY_SWAP_SAMPLE=0 lim "$BIN" 5 true
: >"$STUBLOG"
sleep 1.1
HEAVY_PROBE_TTL=1 HEAVY_SWAP_SAMPLE=7 lim "$BIN" 5 true
check "a start after it reads the batch again and, with a baseline in the cache, takes no second reading" "$(calls sysctl) $(grep -c '^sysctl vm.compressor.swapper.swapouts_total$' "$STUBLOG")" "2 0"
check "... and no pmset: the power state is good for 60 s" "$(calls pmset)" 0
unset HEAVY_PROBE_TTL

# --- the swap-out rate gate, over runs a clock apart ---------------------------------------------------------------------------------------------
c_rate() {
fresh rate
run_at() { # run_at EPOCH COUNTER: one heavy start at a fixed clock with the swap-out counter at COUNTER
  STUB_SYSCTL=$(sctl "$2") HEAVY_TEST=1 HEAVY_TEST_NOW=$1 HEAVY_MAX_WAIT=0 lim "$BIN" 5 true 2>"$ERR"
}
run_at 1000000 1000; check "the first start has no rate and runs" $? 0
run_at 1000010 1600; check "600 swap-outs in 10 s (60 a second) hold a job (75)" $? 75
has "... naming the rate" "$(cat "$ERR")" "swapping out 60 a second, above 50"
run_at 1000020 1700; check "10 a second is not yet calm (the gate lets go below 10): still held" $? 75
run_at 1000030 1705; check "half a swap-out a second: calm, the job runs" $? 0
run_at 1000040 1706; check "and stays calm" $? 0
HEAVY_MAX_SWAPOUT=5000 run_at 1000050 9000; check "HEAVY_MAX_SWAPOUT raises the limit" $? 0
}

# --- the thermal gate -----------------------------------------------------------------------------------------------------------------------
c_thermal() {
fresh thermal
tl() { # tl EPOCH LEVEL: a start at a fixed clock with the thermal level
  STUB_NOTIFYUTIL=$FX/notifyutil_$2.txt; [ "$2" = 0 ] && STUB_NOTIFYUTIL=$FX/real_notifyutil_0.txt
  STUB_NOTIFYUTIL=$STUB_NOTIFYUTIL HEAVY_TEST=1 HEAVY_TEST_NOW=$1 HEAVY_MAX_WAIT=0 lim "$BIN" 5 true 2>"$ERR"
}
tl 2000000 0; check "nominal: the job runs" $? 0
tl 2000010 1; check "moderate: the job runs" $? 0
tl 2000020 2; check "heavy: the job waits and gives up (75)" $? 75
has "... saying why" "$(cat "$ERR")" "thermal pressure is heavy (level 2)"
tl 2000030 1; check "back to moderate: still held, the calm period is counting" $? 75
has "... saying for how long" "$(cat "$ERR")" "holding new jobs for 120 s more"
tl 2000100 1; check "70 s later: still held" $? 75
tl 2000149 0; check "119 s after it came down: still held" $? 75
tl 2000151 0; check "121 s after: the job runs" $? 0
tl 2000160 4; check "level 4 holds again" $? 75
fresh thermal2
check "HEAVY_MAX_THERMAL=5 opens the gate" "$(HEAVY_MAX_THERMAL=5 tl 2000170 4; echo $?)" 0
fresh thermal3
check "HEAVY_MAX_THERMAL=4 holds at 4" "$(HEAVY_MAX_THERMAL=4 tl 2000171 4; echo $?)" 75
fresh thermal4
check "an urgent session does not pass the thermal gate" "$(CLAUDE_CODE_SESSION_ID=u1 lim "$BIN" --urgent 1h 2>/dev/null; STUB_NOTIFYUTIL=$FX/notifyutil_3.txt CLAUDE_CODE_SESSION_ID=u1 HEAVY_MAX_WAIT=0 lim "$BIN" 5 true 2>/dev/null; echo $?)" 75
}

# --- the battery policy ---------------------------------------------------------------------------------------------------------------------------
bat() { nostubs; HEAVY_PROBE_FILE=$(pf "$@"); export HEAVY_PROBE_FILE; }
width_of() { # the width a job's lease records
  lim "$BIN" "$@" sh -c 'cat "$HEAVY_DIR/lease/$HEAVY_LEASE"' 2>"$ERR" | sed -n 's/.*width \([0-9]*\).*/\1/p'
}
c_bat1() {
fresh bat1
bat power=ac
check "on AC a -w 4 job gets 4" "$(width_of -w 4 5)" 4
bat power=battery battery_pct=69
check "on battery (halve) a -w 4 job is capped to 2" "$(width_of -w 4 5)" 2
has "... and told so" "$(cat "$ERR")" "-w 4 is more than the 2 usable units"
check "on battery a -w 1 job keeps 1" "$(width_of -w 1 5)" 1
check "on battery a job without -w takes 2 (half of 4 is the default width already)" "$(width_of 5)" 2
bat power=ac low_power=1
check "low power mode on AC also halves: -w 4 gets 2" "$(width_of -w 4 5)" 2
bat power=battery battery_pct=15
HEAVY_MAX_WAIT=0 lim "$BIN" 5 true 2>"$ERR"; check "below 20% on battery no job starts (75)" $? 75
has "... the reason is the charge" "$(cat "$ERR")" "on battery at 15%: waiting for AC"
bat power=battery battery_pct=20; check "at 20% on battery a job runs" "$(lim "$BIN" 5 true 2>/dev/null; echo $?)" 0
bat power=charging battery_pct=15; check "charging at 15% is not on battery: the job runs, at full width" "$(width_of -w 4 5)" 4
check "HEAVY_ON_BATTERY=ignore runs at 5% on battery at full width" "$(bat power=battery battery_pct=5; HEAVY_ON_BATTERY=ignore width_of -w 4 5)" 4
bat power=battery battery_pct=69
HEAVY_ON_BATTERY=wait HEAVY_MAX_WAIT=0 lim "$BIN" 5 true 2>"$ERR"; check "HEAVY_ON_BATTERY=wait holds every job on battery, even at 69%" $? 75
has "... and says it is the policy" "$(cat "$ERR")" "on battery: waiting for AC (HEAVY_ON_BATTERY=wait)"
HEAVY_MIN_BATTERY=80 HEAVY_MAX_WAIT=0 lim "$BIN" 5 true 2>/dev/null; check "HEAVY_MIN_BATTERY=80 holds at 69%" $? 75
HEAVY_ON_BATTERY=sometimes lim "$BIN" 5 true 2>"$ERR"; check "a bad HEAVY_ON_BATTERY is refused" "$(grep -c 'HEAVY_ON_BATTERY must be ignore, halve or wait' "$ERR")" 1
}

# a job in the line starts as soon as AC returns, and a running job is never touched
c_bat2() {
fresh bat2
nostubs
SNAP=$(pf power=battery battery_pct=10)
HEAVY_PROBE_FILE=$SNAP lim "$BIN" 50 sh -c 'echo started >"$0"' "$T/started" 2>"$ERR" &
BG=$!
until_ grep -q "^heavy: waiting" "$ERR"
check "while on battery at 10% the queued job has not started" "$([ -e "$T/started" ] && echo yes || echo no)" no
mv "$(pf power=ac)" "$SNAP"
wait $BG; check "the queued job ends 0 once AC is back" $? 0
check "... and started" "$(cat "$T/started" 2>/dev/null)" started
has "... after saying it waited for the battery" "$(cat "$ERR")" "on battery at 10%: waiting for AC"
}
c_bat3() {
fresh bat3
nostubs
SNAP=$(pf power=ac)
HEAVY_PROBE_FILE=$SNAP lim "$BIN" 50 sh -c ': >"$0.up"; until [ -e "$0.go" ]; do sleep 0.05; done; echo done >"$0"' "$T/ran" 2>/dev/null &
BG=$!
until_ [ -e "$T/ran.up" ]
mv "$(pf power=battery battery_pct=3)" "$SNAP"; sleep 1; : >"$T/ran.go"
wait $BG; check "a job already running is not stopped when the battery runs down" "$(cat "$T/ran" 2>/dev/null)" done
}

# the order of the line on a capped machine: 2 of 4 units usable and free, a -w 4 job waits for them with a slow poll and would take 2, so a
# -w 1 job does not pass it
c_batline() {
fresh batline
bat power=ac low_power=1
lim "$BIN" -w 2 30 sh -c 'until [ -e "$0" ]; do sleep 0.1; done' "$T/batline.go" 2>/dev/null & A=$!
until_ leased
HEAVY_POLL=3 lim "$BIN" -w 4 30 sh -c 'echo wide >>"$0"' "$T/batline" 2>/dev/null & until_ line_is 1
touch "$T/batline.go"; wait $A
lim "$BIN" -w 1 30 sh -c 'echo narrow >>"$0"' "$T/batline" 2>/dev/null; wait
check "on a capped machine a job that would start is not passed" "$(tr '\n' ' ' <"$T/batline")" "wide narrow "
}

# on battery the slots above the usable count stay free: two 2-unit jobs run one after the other, not together
c_bat4() {
fresh bat4
bat power=battery battery_pct=69
ov() { perl -e 'my (@e, $cur, $max); while (<>) { my ($n, $k, $t) = split; push @e, [$t, $k eq "start" ? 1 : -1] } for (sort { $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] } @e) { $cur += $_->[1]; $max = $cur if $cur > ($max // 0) } print "$max\n"' "$1"; }
job() { lim "$BIN" -w 2 50 perl -MTime::HiRes=time,sleep -e 'my ($f, $n, $go) = @ARGV; open my $h, ">>", $f; printf $h "%s start %.3f\n", $n, time; close $h; sleep 0.05 until -e $go; open $h, ">>", $f; printf $h "%s end %.3f\n", $n, time; close $h' "$T/ov.$2" "$1" "$T/ov.$2.go" 2>/dev/null; }
runs() { [ "$(grep -c start "$T/ov.$1" 2>/dev/null)" = "$2" ]; }
job A bat & until_ runs bat 1; job B bat & until_ line_is 1; sleep 1; touch "$T/ov.bat.go"; wait
check "on battery two 2-unit jobs do not overlap" "$(ov "$T/ov.bat")" 1
bat power=ac
job A ac & job B ac & until_ runs ac 2; touch "$T/ov.ac.go"; wait
check "on AC two 2-unit jobs run together" "$(ov "$T/ov.ac")" 2
}

# --- the records -------------------------------------------------------------------------------------------------------------------------------------
c_log1() {
fresh log1
bat thermal=3 power=battery battery_pct=61 low_power=1 swap_rate=3 mem_pct=61.26
HEAVY_MAX_WAIT=0 lim "$BIN" 5 true 2>/dev/null; check "a held job gives up (75)" $? 75
check "the first hold is one gate.busy record" "$(nrec "$D" gate.busy)" 1
check "... naming the gate" "$(jf "$D" gate gate.busy)" thermal
check "... and the reason" "$(jf "$D" why gate.busy)" "thermal pressure is trapping (level 3)"
check "... with the thermal state" "$(jf "$D" thermal gate.busy)" trapping
check "... the power state" "$(jf "$D" power gate.busy) $(jf "$D" battery_pct gate.busy) $(jf "$D" low_power gate.busy)" "battery 61 1"
check "... the other probe values" "$(jf "$D" mem_used gate.busy) $(jf "$D" swapout_rate gate.busy) $(jf "$D" pressure gate.busy) $(jf "$D" load gate.busy)" "61.3 3 normal 1"
check "... and the units a job may take (half of 4 on battery)" "$(jf "$D" units gate.busy)" 2
check "nothing else is written but the job's own records (queued, wait, giveup)" "$(nrec "$D")" 4
HEAVY_MAX_WAIT=0 lim "$BIN" 5 true 2>/dev/null
check "a second hold, with the machine still busy, adds no gate record: one per change (only the job's own)" "$(nrec "$D" gate.busy) $(nrec "$D")" "1 7"
bat power=ac
HEAVY_THERMAL_CALM=0 lim "$BIN" 5 true 2>/dev/null; check "the machine is calm again, a job runs" $? 0
check "... and the change is one gate.calm record" "$(nrec "$D" gate.calm)" 1
check "... carrying what held it" "$(jf "$D" why gate.calm)" "thermal pressure is trapping (level 3)"
check "... and the gate" "$(jf "$D" gate gate.calm)" thermal
check "... and the power state" "$(jf "$D" power gate.calm)" ac
check "the gate state file is 0600" "$(mode "$HEAVY_DIR/gate")" 0600
case $(grep '"ev":"\(gate\|probe\)\.' "$D") in *'"cmd"'*|*'"prog"'*|*'"shape"'*) bad "a record holds a command" ;; *) ok "no gate or probe record holds a command or its shape" ;; esac
case $(cat "$D") in *'"cmd"'*) bad "a record holds a command's text" ;; *) ok "no record holds a command's text" ;; esac
}

# a machine whose sysctl lacks the swap-out counter: vm_stat's Swapouts line is the same counter, and nothing is said
c_nokey() {
fresh nokey
nostubs; real; stubs
STUB_SYSCTL=$FX/sysctl_no_swapouts.txt lim "$BIN" 5 true 2>"$ERR"; check "a sysctl without the swap-out counter: the job runs" $? 0
check "... and says nothing" "$(cat "$ERR")" ""
check "... and no probe.error record" "$(nrec "$D" probe.error)" 0
STUB_SYSCTL=$FX/sysctl_no_swapouts.txt STUB_VM_STAT=$FX/vm_stat_no_swapouts.txt lim "$BIN" 5 true 2>"$ERR"
check "the counter missing from both: one line, the swap gate is off" "$(cat "$ERR")" "heavy: the swap probe failed; the swap gate is off for this run"
}

# a job that waits over many polls says a failing probe once, and logs it once
sed -e 's/^vm.loadavg: .*/vm.loadavg: { 99.00 90.00 80.00 }/' "$FX/real_sysctl_batch.txt" >"$T/sysctl.loaded"
c_waitwarn() {
fresh waitwarn
nostubs; real; stubs
STUB_SYSCTL=$T/sysctl.loaded STUB_NOTIFYUTIL=$FX/empty.txt HEAVY_MAX_LOAD=50 HEAVY_MAX_WAIT=2 lim "$BIN" 5 true 2>"$ERR"; check "a job held by the load for 2 s gives up (75)" $? 75
check "... the waiting line was printed on several polls" "$([ "$(grep -c '^heavy: waiting' "$ERR")" -ge 1 ] && echo yes || echo no)" yes
check "... but the failing thermal probe is said once" "$(grep -c 'thermal probe failed' "$ERR")" 1
check "... and logged once" "$(nrec "$D" probe.error)" 1
}

# a state file that cannot be written (here it is a directory): the machine's change is still logged once, not at every poll
c_nowrite() {
fresh nowrite
nostubs; real; stubs
mkdir -p -m 700 "$HEAVY_DIR"; mkdir "$HEAVY_DIR/gate"
STUB_SYSCTL=$T/sysctl.loaded HEAVY_MAX_LOAD=50 HEAVY_MAX_WAIT=2 lim "$BIN" 5 true 2>"$ERR"; check "a held job whose gate state cannot be written gives up (75)" $? 75
check "... and logs gate.busy once, not at every poll" "$(nrec "$D" gate.busy)" 1
}

# a probe that fails: one line on stderr, its gate off, the others still work, and one record an hour
c_fail1() {
fresh fail1
nostubs; real; stubs
STUB_NOTIFYUTIL=$FX/empty.txt lim "$BIN" 5 true 2>"$ERR"; check "a thermal probe that prints nothing: the job runs" $? 0
check "... one line says the gate is off" "$(cat "$ERR")" "heavy: the thermal probe failed; the thermal gate is off for this run"
check "... and one probe.error record" "$(nrec "$D" probe.error) $(jf "$D" source probe.error)" "1 thermal"
STUB_NOTIFYUTIL=$FX/empty.txt lim "$BIN" 5 true 2>/dev/null
check "the same failure again within the hour: no second record" "$(nrec "$D" probe.error)" 1
STUB_PMSET_BATT=$FX/pmset_batt_garbage.txt lim "$BIN" 5 true 2>"$ERR"; check "a battery probe that prints nonsense: the job runs" $? 0
check "... one line says so" "$(cat "$ERR")" "heavy: the power probe failed; the battery policy is off for this run"
STUB_PMSET_G=$FX/empty.txt lim "$BIN" 5 true 2>"$ERR"; check "a settings probe that prints nothing: the job runs" $? 0
check "... one line says so" "$(cat "$ERR")" "heavy: the lowpower probe failed; low power mode is ignored for this run"
}
cat > "$T/stubs/hang" <<'EOF'
#!/bin/sh
echo $$ >"$HANGPID"
sleep 30
echo "was waited for" >"$HANGPID.end"
EOF
chmod +x "$T/stubs/hang"
c_fail2() {
fresh fail2
nostubs; real; stubs
HANGPID=$T/hang.pid HEAVY_NOTIFYUTIL=$T/stubs/hang HEAVY_PROBE_TIMEOUT=3 lim "$BIN" 5 true 2>"$ERR"; check "a probe that hangs is cut off at its limit and the job runs" $? 0
has "... and reported" "$(cat "$ERR")" "heavy: the thermal probe failed; the thermal gate is off for this run"
check "... and not waited for" "$([ -e "$T/hang.pid" ] && ! [ -e "$T/hang.pid.end" ] && echo cut)" cut
check "... and the hung probe is not left running" "$(kill -0 "$(cat "$T/hang.pid")" 2>/dev/null && echo running || echo gone)" gone
HEAVY_PMSET=/nonexistent/pmset lim "$BIN" 5 true 2>"$ERR"; check "a probe binary that is not there: the job runs" $? 0
check "... both pmset probes are reported" "$(cat "$ERR")" "heavy: the power probe failed; the battery policy is off for this run
heavy: the lowpower probe failed; low power mode is ignored for this run"
# every probe that matters failing: the old rule, unchanged
HEAVY_SYSCTL=/nonexistent/sysctl HEAVY_MAX_WAIT=0 lim "$BIN" 5 true 2>"$ERR"; check "with no sysctl at all the job waits and gives up (75)" $? 75
has "... saying no probe works" "$(cat "$ERR")" "no machine probe works"
}

# --- --status -----------------------------------------------------------------------------------------------------------------------------------------
c_st1() {
fresh st1
bat thermal=2 power=battery battery_pct=25 low_power=1 swap_rate=60 mem_pct=61.5 mem_level=33 mem_free=2147483648 mem_available=4294967296 load1=2.5
ST=$(lim "$BIN" --status 2>&1)
has "--status shows the thermal state" "$ST" "thermal pressure heavy (level 2;"
has "... the power state" "$ST" "power battery 25%, low power mode on"
has "... the swap-out rate and its limit" "$ST" "swap-outs 60 a second (heavy holds new jobs from 50)"
has "... the three memory figures" "$ST" "memory in use 61.5% (Activity Monitor), free pages "
has "... with the kernel's own level" "$ST" "kernel free level 33%"
has "... and the room that is left" "$ST" "4.0 GB available"
has "... the gate that holds (the swap-outs are named before the thermal state)" "$ST" "heavy is holding new jobs: swapping out 60 a second, above 50"
has "... the usable units" "$ST" "2 of 4 units usable now"
bat
ST=$(lim "$BIN" --status 2>&1)
has "a calm machine: no gate holds" "$ST" "no gate is holding new jobs"
hasnt "... and no units note" "$ST" "usable now"
bat power=ac
st1=$(printf '%s\n' "$ST" | sed -n 1p)
has "the first line is still the load" "$st1" "load 1.0 1.0 1.0 on "
bat ferr=thermal,power
ST=$(lim "$BIN" --status 2>&1)
check "a failed probe is named in the first line" "$(printf '%s\n' "$ST" | head -1)" "heavy: probes failing: thermal, power; their gates are off"
}

# a waiting job wider than the usable units is not stuck: its line says what it would start with (#83)
until_status() { for _ in $(seq 100); do case $(lim "$BIN" --status 2>&1) in *"$1"*) return 0 ;; esac; sleep 0.1; done; return 1; }
c_st2() {
fresh st2
bat power=battery battery_pct=69
# st2.go ends the holder; the limits are hang guards under lim's 60 s, so that heavy's own fires first and leaves nothing running
export HEAVY_MAX_WAIT=50
lim "$BIN" -w 1 50 sh -c 'while [ ! -e "$1" ]; do sleep 0.1; done' sh "$T/st2.go" 2>/dev/null &
HOLD=$!
until_status "1 of 4 in use"; check "the holder has its unit" $? 0
lim "$BIN" -w 3 30 true 2>"$T/st2.wide" &
WIDE=$!
until_status ", 3 units"; check "the wide job is in the line" $? 0
lim "$BIN" -w 2 30 true 2>/dev/null &
FITS=$!
until_status ", 2 units"; check "the job behind it is in the line" $? 0
ST=$(lim "$BIN" --status 2>&1)
has "a waiting job wider than the usable units says what it would start with" "$ST" ", 3 units (would take 2), waiting since "
has "... one that fits has no note" "$ST" ", 2 units, waiting since "
has "... and on AC nothing is capped" "$(HEAVY_PROBE_FILE=$(pf power=ac) lim "$BIN" --status 2>&1)" ", 3 units, waiting since "
has "... nor while the battery holds every job" "$(HEAVY_PROBE_FILE=$(pf power=battery battery_pct=10) lim "$BIN" --status 2>&1)" ", 3 units, waiting since "
touch "$T/st2.go"
wait $HOLD
wait $WIDE; check "the wide job does start" $? 0
has "... with the units its line said" "$(cat "$T/st2.wide")" "got 2 units after"
wait $FITS; check "and the one behind it" $? 0
}

# --- a job capped by the battery: held to what it got, and told what that is (#84) ----------------------------------------------------------------
# The limit, as a multiple of the width, without a job: a capped one gets half the headroom, never under the release point (1.1)
# and never more than an uncapped one.
factor() { lim perl -I"$ROOT/lib" -MHeavy::Job -e 'printf "%.3f\n", Heavy::Job::overrun_factor(@ARGV)' "$1" "$2" 2>&1; }
check "an uncapped job is over above the factor itself" "$(factor 1.5 0)" 1.500
check "a capped job gets half the headroom" "$(factor 1.5 1)" 1.250
check "... and half of a wider one" "$(factor 3 1)" 2.000
check "... never under the point where a throttled job is let go" "$(factor 1.15 1)" 1.100
check "... and never more than an uncapped job" "$(factor 1.05 1)" 1.050
# --status judges a job by its own limit, which the measure file carries. Written by hand, so nothing depends on timing.
c_cap0() {
fresh cap0
bat power=ac
HEAVY_ENFORCE=off lim "$BIN" -w 2 50 sh -c 'while [ -d "$2" ] && [ ! -e "$1" ]; do sleep 0.1; done' sh "$T/cap0.go" "$T" 2>/dev/null &
HOLD=$!
until_status "2 of 4 in use"; check "the measured job holds its units" $? 0
HP=$(lim "$BIN" --status 2>/dev/null | sed -n 's/.*units: pid \([0-9]*\), since.*/\1/p')
measured() { printf '%s 2.80 2 100 ok %s\n' "$(date +%s)" "$1" >"$HEAVY_DIR/measure/$HP"; lim "$BIN" --status 2>&1; }
has "--status calls a capped job over its own limit" "$(measured 1.25)" "measured 2.8 cores of 2 declared; over its width"
ST=$(measured 1.50)
has "... shows an uncapped one at the same figure" "$ST" "measured 2.8 cores of 2 declared"
hasnt "... and does not call it over" "$ST" "over its width"
touch "$T/cap0.go"; wait $HOLD
}
# The wiring, end to end. The sampler reads a stub table in which the job's first process gains FAKE_CORES x HEAVY_SAMPLE seconds of
# CPU at each sample: samples are never closer than that, so a slow machine can only make a job read lighter, never heavier. With
# HEAVY_OVERRUN_FACTOR=5 the limits on 2 units are 6 cores capped and 10 uncapped, and both jobs read 9 or less: the uncapped one is never
# over, however many samples (5) it lives through, and the capped one runs until it is. The job keeps its own measure file for a check.
cat > "$T/stubs/fakeps" <<'EOF'
#!/usr/bin/perl
my $pid = '';
if (open my $h, '<', "$ENV{FAKE_DIR}/pid") { chomp($pid = <$h> // '') }
if ($pid) { open my $n, '>>', "$ENV{FAKE_DIR}/samples"; print $n "x\n"; close $n }
my $s = $ENV{FAKE_CORES} * $ENV{HEAVY_SAMPLE} * ((-s "$ENV{FAKE_DIR}/samples") // 0) / 2;
for (`/bin/ps @ARGV`) {
    my @f = split ' ', $_, 5;
    $f[3] = sprintf '%d:%05.2f', $s / 60, $s - 60 * int($s / 60) if $pid && $f[0] eq $pid;
    print join ' ', @f;
}
EOF
chmod +x "$T/stubs/fakeps"
# reads_as UNTIL [heavy options]: a job the sampler reads as 9 cores, ending when the shell command UNTIL succeeds; prints heavy's stderr
reads_as() {
  local end=$1; shift
  FAKE_DIR=$(mktemp -d "$T/fake.XXXXXX"); export FAKE_DIR; : >"$FAKE_DIR/samples"
  FAKE_CORES=9 HEAVY_PS="$T/stubs/fakeps" HEAVY_SAMPLE=0.5 HEAVY_OVERRUN_WINDOW=1 HEAVY_OVERRUN_FACTOR=5 lim "$BIN" "$@" 40 \
    sh -c 'echo $$ >"$FAKE_DIR/pid"; until eval "$0"; do sleep 0.1; done; cat "$HEAVY_DIR/measure/$PPID" >"$HEAVY_DIR.measured"' "$end" 2>&1
}
c_cap1() {
fresh cap1
bat power=battery battery_pct=69
OUT=$(reads_as 'grep -q job.overrun "$HEAVY_STATE_DIR/decisions.jsonl"' -w 3); check "a capped job that runs over ends with its own status" $? 0
has "a 3-wide job capped to 2 units is held to the 2" "$OUT" "over the 2 units it got"
has "... throttled, not only told" "$OUT" "throttling it to fit"
has "... and told how to fit" "$OUT" 'HEAVY_WIDTH'
check "... with the capped limit written for --status" "$(awk '{print $NF}' "$HEAVY_DIR.measured")" 3.00
}
c_cap2() {
fresh cap2
bat power=battery battery_pct=69
OUT=$(reads_as '[ "$(wc -l <"$FAKE_DIR/samples")" -ge 5 ]' -w 2); check "a job that got the 2 units it asked for runs" $? 0
hasnt "... and keeps the ordinary margin" "$OUT" "this job uses"
check "... written as such" "$(awk '{print $NF}' "$HEAVY_DIR.measured")" 5.00
told() { lim "$BIN" "$@" sh -c 'echo ${HEAVY_WIDTH:-unset}' 2>/dev/null; }
check "a capped job is told the width it got" "$(told -w 3 5)" 2
check "... a job nested in it its own share" "$(lim "$BIN" -w 3 10 "$BIN" -w 1 5 sh -c 'echo ${HEAVY_WIDTH:-unset}' 2>/dev/null)" 1
bat power=ac
check "an uncapped job is told its width too" "$(told -w 3 5)" 3
}
side rate thermal log1 waitwarn nowrite fail1 fail2 nokey
side bat1 bat2 bat3 batline bat4 st1 st2 cap0 cap1 cap2

# --- the stubs' names are not passed on, and are listed as overrides ---------------------------------------------------------------------------------------
fresh env1
real; stubs
export HEAVY_PROBE_TTL=5
check "a job does not inherit the probe stubs" "$(lim "$BIN" 5 sh -c 'echo "${HEAVY_PMSET:-}${HEAVY_VM_STAT:-}${HEAVY_NOTIFYUTIL:-}${HEAVY_PROBE_TTL:-}${HEAVY_SYSCTL:-}"' 2>/dev/null)" ""
lim "$BIN" --quick 5 true 2>/dev/null
OV=$(jf "$D" overrides job.quick)
for n in HEAVY_NOTIFYUTIL HEAVY_PMSET HEAVY_PROBE_TTL HEAVY_SYSCTL HEAVY_VM_STAT; do has "a --quick run lists $n as an override" "$OV" "$n"; done
hasnt "... names only, never a value" "$OV" "stubs"
unset HEAVY_PROBE_TTL
nostubs

# --- the real probes, read-only, on this machine: the parsers meet the live OS ---------------------------------------------------------------------------
fresh live
unset HEAVY_PROBE_FILE
LIVE=$(HEAVY_MAX_LOAD=1000 lim "$BIN" --status 2>&1)
hasnt "the live probes all work on this OS (no probe named as failing)" "$LIVE" "probes failing"
has "... thermal pressure is read" "$LIVE" "thermal pressure "
has "... the power source is read" "$LIVE" "power "
has "... memory is read" "$LIVE" "memory in use "

# --- heavy doctor's probes line ------------------------------------------------------------------------------------------------------------------------------
dr() { (cd "$T" && HOME=$T/home HEAVY_STATE_DIR=$T/dstate HEAVY_CONFIG_DIR=$T/dcfg CLAUDE_CONFIG_DIR=$T/dclaude lim "$BIN" doctor "$@" 2>&1); }
mkdir -p "$T/home" "$T/dstate" "$T/dcfg" "$T/dclaude"
cat > "$T/stubs/osascript" <<'EOF'
#!/bin/sh
echo "osascript $*" >>"$STUB_LOG"
echo "${STUB_THERMALSTATE:-0}"
EOF
chmod +x "$T/stubs/osascript"
nostubs; real; stubs
export HEAVY_OSASCRIPT=$T/stubs/osascript
export HEAVY_DIR=$T/ddir; mkdir -m 700 "$HEAVY_DIR"
OUT=$(dr)
has "doctor: a probes line with every probe available" "$OUT" "probes     load, memory pressure, memory, swap, thermal, power and low power mode all read; no gate is holding new jobs"
has "... the thermal level and the power state" "$OUT" "thermal nominal (0); power ac 80%, low power mode off"
has "... the cross-check against NSProcessInfo agrees" "$OUT" "thermal cross-check: NSProcessInfo says nominal, notifyutil says 0 (nominal)"
hasnt "... no probe failing" "$OUT" "failing"
check "doctor changes nothing: no probe snapshot, no gate state, no log" "$(ls -A "$HEAVY_DIR"; ls -A "$T/dstate")" ""
# the doctor reads through the same stubs as heavy (HEAVY_SYSCTL too), so what it says does not depend on the live machine
sed -e 's/^vm.loadavg: .*/vm.loadavg: { 99.00 90.00 80.00 }/' -e 's/^\(kern.memorystatus_vm_pressure_level:\) .*/\1 4/' "$FX/real_sysctl_batch.txt" >"$T/sysctl.busy"
OUT=$(HEAVY_MAX_LOAD=50 STUB_SYSCTL=$T/sysctl.busy dr)
has "doctor honours a sysctl stub: a load of 99 above HEAVY_MAX_LOAD=50 is held" "$OUT" "holding new jobs now: load 99.00 is above 50.0"
has "... and shows the stubbed load" "$OUT" "load 99.00 90.00 80.00"
OUT=$(HEAVY_MAX_LOAD=1000 STUB_SYSCTL=$T/sysctl.busy dr)
has "doctor: a stubbed memory pressure of 4 is held" "$OUT" "memory pressure is critical"
hasnt "... and a load of 99 under HEAVY_MAX_LOAD=1000 is not" "$OUT" "load 99.00 is above"
# the load limit is the one heavy uses: 46% of the cores unless HEAVY_MAX_LOAD
NCPU=$(/usr/sbin/sysctl -n hw.ncpu)
LIMIT=$(perl -e 'printf "%.1f", 0.46 * shift' "$NCPU")
OUT=$(unset HEAVY_MAX_LOAD; HEAVY_PROBE_FILE=$(pf load1=99.0) dr)
has "doctor's load limit without HEAVY_MAX_LOAD is 46% of the cores, as heavy's ($LIMIT)" "$OUT" "holding new jobs now: load 99.00 is above $LIMIT"
OUT=$(unset HEAVY_MAX_LOAD; HEAVY_PROBE_FILE=$(pf load1=0.5) dr)
has "... and a load under it holds nothing" "$OUT" "no gate is holding new jobs"
OUT=$(STUB_NOTIFYUTIL=$FX/empty.txt STUB_PMSET_G=$FX/empty.txt dr)
has "doctor: failing probes are named, with what is off" "$OUT" "failing: thermal (the thermal gate is off), lowpower (low power mode is ignored); read: load, memory pressure, memory, swap, power"
has "... a warning" "$OUT" "[warn]  probes"
check "... and exit status 1" "$(STUB_NOTIFYUTIL=$FX/empty.txt dr >/dev/null; echo $?)" 1
OUT=$(STUB_NOTIFYUTIL=$FX/notifyutil_2.txt dr)
has "doctor: the gates that hold now are listed" "$OUT" "holding new jobs now: thermal pressure is heavy (level 2)"
hasnt "... a gate that holds is not a fault" "$OUT" "[warn]  probes"
OUT=$(STUB_THERMALSTATE=2 dr)
has "doctor: serious thermal state in NSProcessInfo while notifyutil says nominal is a mismatch" "$OUT" "thermal MISMATCH: NSProcessInfo says serious and notifyutil says nominal"
has "... a warning" "$OUT" "[warn]  probes"
OUT=$(HEAVY_OSASCRIPT=/nonexistent/osascript dr)
has "doctor: no answer from osascript is said, and is not a fault" "$OUT" "NSProcessInfo gave no answer"
hasnt "... not a warning" "$OUT" "[warn]  probes"
OUT=$(HEAVY_PROBE_FILE=$(pf thermal=2 power=battery battery_pct=40) dr)
has "doctor with an injected snapshot: its values, and no cross-check (there is no machine behind it)" "$OUT" "thermal heavy (2); power battery 40%"
hasnt "... no cross-check" "$OUT" "cross-check"
OUT=$(dr --json)
has "doctor --json has the probes check" "$OUT" '"probes"'
has "... with the figures" "$OUT" '"thermal"'
unset HEAVY_OSASCRIPT
nostubs

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
