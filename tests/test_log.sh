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
export HEAVY_MAX_LOAD=1000 HEAVY_MAX_MEM=101 HEAVY_POLL=0.1 HEAVY_SWAP_SAMPLE=0 HEAVY_MAX_WAIT=30 HEAVY_UNITS=6
unset HEAVY_HELD HEAVY_LEASE HEAVY_JOB HEAVY_DEFAULT_WIDTH CLAUDE_CODE_SESSION_ID HEAVY_LOG HEAVY_LOG_MAX HEAVY_ENFORCE HEAVY_QUICK_MAX HEAVY_QUICK_PER_HOUR
export HEAVY_CONFIG_DIR="$T/cfg" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_STATE_HOME="$T/xdg-must-stay-empty"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
lt() { perl -e 'exit($ARGV[0] < $ARGV[1] ? 0 : 1)' "$1" "$2"; }
fresh() { export HEAVY_DIR="$T/dir.$1" HEAVY_STATE_DIR="$T/state.$1"; S=$HEAVY_STATE_DIR; D=$S/decisions.jsonl; }
# jf FILE FIELD [EVENT]: the FIELD of the last record (of EVENT) in FILE, "-" when it has none
jf() {
  perl -MJSON::PP -e '
    my ($file, $field, $ev) = @ARGV; my $v;
    open my $h, "<", $file or do { print "-\n"; exit };
    while (<$h>) { my $r = eval { decode_json($_) } or next; next if defined $ev && ($r->{ev} // "") ne $ev; $v = $r->{$field} if exists $r->{$field} }
    print defined $v ? (ref $v ? join(",", @$v) : $v) : "-", "\n";' "$1" "$2" "${3:-}"
}
nrec() { perl -MJSON::PP -e 'my ($f, $ev) = @ARGV; my $n = 0; open my $h, "<", $f or do { print "0\n"; exit }; while (<$h>) { my $r = eval { decode_json($_) } or next; $n++ if !defined $ev || ($r->{ev} // "") eq $ev } print "$n\n"' "$1" "${2:-}"; }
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

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
