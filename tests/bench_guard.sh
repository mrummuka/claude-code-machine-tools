#!/bin/bash
# bench_guard.sh — the guard's latency (docs/design/guard-hook.md section 4): the median and p95 of N runs (default 40) of
# bin/heavy-guard on a call the prefilter clears, on one it matches (a heavy command), and on one in a repository with a
# package.json, next to the same number of runs of a bare `perl -e1`. Not part of the test run (it measures, it does not
# assert; the load of the machine changes the figures): `tests/bench_guard.sh [N]`.
# Every run uses a state directory, a config directory and a home of its own in a temporary directory.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
GUARD=${HEAVY_GUARD_BIN:-$ROOT/bin/heavy-guard}
N=${1:-40}
T=$(mktemp -d "${TMPDIR:-/tmp}/heavy-bench.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" HEAVY_STATE_DIR="$T/state" HEAVY_CONFIG_DIR="$T/cfg" HEAVY_UNITS=4 XDG_STATE_HOME="$T/x" XDG_CONFIG_HOME="$T/x"
unset HEAVY_TEST HEAVY_TRACE HEAVY_GUARD_MODE HEAVY_GUARD_FAULT HEAVY_LIB CLAUDE_CODE_SESSION_ID
mkdir -p "$HOME" "$T/cfg" "$T/proj"
printf '{"name":"x","scripts":{"test":"vitest run","lint":"eslint ."}}\n' >"$T/proj/package.json"
pay() { perl "$ROOT/tests/guard/mkpayload.pl" "$1" cwd="$T/proj" >"$T/$2"; }
pay 'cat README.md | grep -n foo | wc -l' light
pay 'mvn test' heavy
pay 'npm test' npm
pay 'heavy -w 3 1800 mvn -T 3 test' wrapped
perl -e 'alarm shift; exec @ARGV' 60 "$GUARD" --agent claude <"$T/heavy" >/dev/null 2>&1    # makes the prefilter
perl - "$GUARD" "$N" "$T" <<'PL'
use strict; use warnings; use Time::HiRes qw(gettimeofday tv_interval);
my ($guard, $n, $t) = @ARGV;
sub run_ms {
    my ($cmd, $stdin) = @_;
    my @ms;
    for (1 .. $n) {
        my $t0 = [gettimeofday];
        my $pid = fork() // die;
        if (!$pid) { open STDIN, '<', $stdin or die if defined $stdin; open STDOUT, '>', '/dev/null'; open STDERR, '>', '/dev/null'; exec @$cmd or exit 127 }
        waitpid $pid, 0;
        push @ms, tv_interval($t0) * 1000;
    }
    @ms = sort { $a <=> $b } @ms;
    return ($ms[int($n / 2)], $ms[int(0.95 * $n) >= $n ? $n - 1 : int(0.95 * $n)]);
}
run_ms([$^X, '-e1']) for 1;    # warm up
my ($bm, $bp) = run_ms([$^X, '-e1']);
printf "%-52s %8s %8s %9s\n", "N=$n runs each", 'p50 ms', 'p95 ms', 'p50 - perl';
printf "%-52s %8.1f %8.1f\n", 'perl -e1 (the floor)', $bm, $bp;
for my $c (['a call the prefilter clears (light pipeline)', 'light'], ['a heavy command (classified, decided, logged)', 'heavy'], ['npm test in a package.json project', 'npm'], ['a queued command (classified, passed)', 'wrapped']) {
    my ($m, $p) = run_ms([$guard, '--agent', 'claude'], "$t/$c->[1]");
    printf "%-52s %8.1f %8.1f %9.1f\n", $c->[0], $m, $p, $m - $bm;
}
PL
