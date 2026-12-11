# unit_report.pl: golden tests for `heavy guard report`, `heavy guard report --fp`, `--json`, `heavy report fn` and the evidence
# checklist, run on logs made by Fixture.pm at a fixed time in UTC. GOLDEN=update rewrites the golden files (review the diff).
# Run by tests/test_guard.sh.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib", "$FindBin::Bin/../classifier", $FindBin::Bin;
use File::Temp qw(tempdir);
BEGIN { $ENV{TZ} = 'UTC'; $ENV{HOME} = tempdir(CLEANUP => 1); require POSIX; POSIX::tzset() }
use T;
use JSON::PP;
use Fixture;
use Heavy::GuardReport;
use Heavy::GuardCli;

my $T = tempdir(CLEANUP => 1);
my $NOW = 1796900000;    # 2026-12-10 10:13:20 UTC
delete $ENV{$_} for qw(HEAVY_GUARD_MODE HEAVY_LOG_MAX HEAVY_LOG);
$ENV{HEAVY_CONFIG_DIR} = "$T/cfg";
mkdir "$T/cfg";
my $update = ($ENV{GOLDEN} // '') eq 'update';

sub golden {
    my ($name, $got, $label) = @_;
    my $path = "$FindBin::Bin/golden/$name";
    if ($update) { mkdir "$FindBin::Bin/golden"; open my $h, '>', $path or die "$path: $!"; print $h $got; close $h; ok(1, "$label (golden written)"); return }
    open my $h, '<', $path or do { ok(0, "$label (no golden file $name)"); return };
    local $/;
    my $want = <$h>;
    close $h;
    my $same = $got eq $want;
    ok($same, $label);
    unless ($same) { open my $o, '>', "$T/$name.got"; print $o $got; close $o; print "  got file: $T/$name.got\n"; system('diff', '-u', $path, "$T/$name.got") }
}
sub run {
    my ($sub, @args) = @_;
    my ($out, $err) = ('', '');
    open my $o, '>', \$out; open my $e, '>', \$err;
    my $rc = $sub->(\@args, out => $o, err => $e, now => $NOW, config => "$T/cfg");
    close $o; close $e;
    return ($rc, $out, $err);
}

for my $kind (qw(ready young)) {
    $ENV{HEAVY_STATE_DIR} = "$T/state.$kind";
    Heavy::Log::reset();
    Fixture::make($ENV{HEAVY_STATE_DIR}, $kind, $NOW);
    my ($rc, $out, $err) = run(\&Heavy::GuardReport::report, '--since', '30d');
    is($rc, 0, "$kind: report exits 0");
    is($err, '', "$kind: ... and says nothing on stderr");
    golden("report_$kind.txt", $out, "$kind: the report");
    ($rc, $out) = run(\&Heavy::GuardReport::report, '--since', '30d', '--fp');
    golden("report_${kind}_fp.txt", $out, "$kind: the report with --fp");
    ($rc, $out) = run(\&Heavy::GuardReport::report, '--since', '30d', '--by', 'session');
    golden("report_${kind}_session.txt", $out, "$kind: the report by session");
    ($rc, $out) = run(\&Heavy::GuardReport::report, '--since', '30d', '--json', '--fp');
    my $j = eval { JSON::PP->new->decode($out) };
    ok($j && ref $j eq 'HASH', "$kind: --json is JSON");
    golden("report_$kind.json", JSON::PP->new->canonical->pretty->encode($j // {}), "$kind: the JSON report");
    ($rc, $out) = run(\&Heavy::GuardReport::report_fn, '--since', '30d');
    golden("fn_$kind.txt", $out, "$kind: heavy report fn");
    ($rc, $out) = run(\&Heavy::GuardReport::report_fn, '--since', '30d', '--json');
    golden("fn_$kind.json", JSON::PP->new->canonical->pretty->encode(JSON::PP->new->decode($out)), "$kind: heavy report fn --json");
}

# the checklist, item by item, on the ready fixture
{
    $ENV{HEAVY_STATE_DIR} = "$T/state.ready";
    my $d = Heavy::GuardReport::collect(since => $NOW - 30 * 86400, now => $NOW);
    my $r = Heavy::GuardReport::readiness($d);
    is(join('', map { $_->{met} ? 1 : 0 } @$r), '11111', 'ready: every item of the checklist is met');
    $d = Heavy::GuardReport::collect(since => $NOW - 4 * 86400, now => $NOW);
    $r = Heavy::GuardReport::readiness($d);
    is(join('', map { $_->{met} ? 1 : 0 } @$r), '00111', 'ready, but only 4 days: the first two items fail, the others hold on what there is');
    $ENV{HEAVY_STATE_DIR} = "$T/state.young";
    $d = Heavy::GuardReport::collect(since => $NOW - 30 * 86400, now => $NOW);
    $r = Heavy::GuardReport::readiness($d);
    is(join('', map { $_->{met} ? 1 : 0 } @$r), '00110', 'young: the first two items and item 5 fail (a few days of little data); the others hold vacuously');
    like((grep { $_->{n} == 5 } @$r)[0]{detail}, qr/not measurable/, '... and item 5 says it cannot be measured');
}
# a checklist item fails on its own when its figure is off
{
    for my $c (['ready-fp', '11011', 'ready, but 6 of 40 would-denies finished in under 10 s: only item 3 fails'], ['ready-overrun', '11110', 'ready, but 5 of 20 jobs overran: only item 5 fails']) {
        $ENV{HEAVY_STATE_DIR} = "$T/state.$c->[0]"; Heavy::Log::reset();
        Fixture::make($ENV{HEAVY_STATE_DIR}, $c->[0], $NOW);
        my $r = Heavy::GuardReport::readiness(Heavy::GuardReport::collect(since => $NOW - 30 * 86400, now => $NOW));
        is(join('', map { $_->{met} ? 1 : 0 } @$r), $c->[1], $c->[2]);
    }
}
# a log with a damaged line, a wrong-shaped record and records out of time order
{
    $ENV{HEAVY_STATE_DIR} = "$T/state.dmg"; Heavy::Log::reset();
    mkdir $ENV{HEAVY_STATE_DIR};
    open my $h, '>', "$ENV{HEAVY_STATE_DIR}/decisions.jsonl" or die;
    print $h qq({"t":1,"ev":"guard.pass","v":2}\n), qq({"t":$NOW,"ev":"guard.would_deny","v":2,"sess":"claude:a","class":"heavy","rule":"b:mvn","shape":"mvn test <0>","reason":"heavy"}\n), "{not json\n", qq({"t":$NOW,"ev":"guard.pass","v":2,"sess":"claude:a","class":["x"]}\n), "\n";
    close $h;
    my ($rc, $out, $err) = run(\&Heavy::GuardReport::report, '--since', '30d');
    is($rc, 0, 'a log with damaged lines: the report still exits 0');
    like($out, qr/1 damaged line skipped/, '... and says how many lines it skipped');
}
# one record out of time order (a clock set back) does not end the scan; a record from the future is clamped to now
{
    $ENV{HEAVY_STATE_DIR} = "$T/state.ooo"; Heavy::Log::reset();
    mkdir $ENV{HEAVY_STATE_DIR};
    my @l;
    for my $i (0 .. 49) {
        push @l, Fixture::rec($NOW - 5 * 86400 + $i * 3600, 'guard.would_deny', sess => 'claude:a', class => 'heavy', rule => 'b:mvn', shape => 'mvn test <0>', reason => 'heavy', tool_use_id => "toolu_o$i");
        push @l, Fixture::rec($NOW - 100 * 86400, 'guard.pass', sess => 'claude:a', class => 'light') if $i == 25;    # an old record in the middle
    }
    open my $h, '>', "$ENV{HEAVY_STATE_DIR}/decisions.jsonl" or die;
    print $h @l;
    close $h;
    my $d = Heavy::GuardReport::collect(since => $NOW - 30 * 86400, now => $NOW);
    is(scalar @{ $d->{denials} }, 50, 'an old record in the middle of the log: all 50 would-denies before it are read, not the 24 after it');
    # the scan, newest first, ends after a long run of old records (200), not after a few runs that add up to it
    $ENV{HEAVY_STATE_DIR} = "$T/state.runs"; Heavy::Log::reset();
    mkdir $ENV{HEAVY_STATE_DIR};
    @l = ();
    my $k = 0;
    for my $block ([ 5, 100 ], [ 150, 0 ], [ 20, 100 ], [ 150, 0 ], [ 5, 100 ]) {    # oldest first: a few new, 150 old, 20 new, 150 old, 5 new
        my ($n, $new) = @$block;
        push @l, Fixture::rec($new ? $NOW - 86400 + $k++ : $NOW - 100 * 86400, 'guard.would_deny', sess => 'claude:a', class => 'heavy', rule => 'b:mvn', shape => 'mvn test <0>', reason => 'heavy') for 1 .. $n;
    }
    open $h, '>', "$ENV{HEAVY_STATE_DIR}/decisions.jsonl" or die;
    print $h @l;
    close $h;
    $d = Heavy::GuardReport::collect(since => $NOW - 30 * 86400, now => $NOW);
    is(scalar @{ $d->{denials} }, 30, 'two runs of 150 old records between new ones (300 old in all) do not end the scan: 30 read');
    # a future-dated record must not make a young log look 7 days long
    $ENV{HEAVY_STATE_DIR} = "$T/state.fut"; Heavy::Log::reset();
    mkdir $ENV{HEAVY_STATE_DIR};
    open $h, '>', "$ENV{HEAVY_STATE_DIR}/decisions.jsonl" or die;
    print $h Fixture::rec($NOW - 3600, 'guard.would_deny', sess => 'claude:a', class => 'heavy', rule => 'b:mvn', shape => 'mvn test <0>', reason => 'heavy'),
             Fixture::rec($NOW + 30 * 86400, 'guard.would_deny', sess => 'claude:a', class => 'heavy', rule => 'b:mvn', shape => 'mvn test <0>', reason => 'heavy');
    close $h;
    $d = Heavy::GuardReport::collect(since => $NOW - 30 * 86400, now => $NOW);
    ok($d->{last} <= $NOW, 'a record dated in the future counts as now');
    my $r = Heavy::GuardReport::readiness($d);
    is($r->[0]{met} ? 1 : 0, 0, '... so it does not make a young log meet the 7-day span');
    like($r->[0]{detail}, qr/^0\.0 days of records/, '... the span is what the log has');
}
# no logs at all
{
    $ENV{HEAVY_STATE_DIR} = "$T/state.none"; Heavy::Log::reset();
    my ($rc, $out, $err) = run(\&Heavy::GuardReport::report, '--since', '30d');
    is($rc, 0, 'no logs: exit 0');
    like($out, qr/no records yet/, '... and says so');
    ($rc, $out, $err) = run(\&Heavy::GuardReport::report, '--since', 'yesterday');
    is($rc, 2, 'a bad --since: exit 2');
    like($err, qr/not a time/, '... with the reason');
    ($rc, $out, $err) = run(\&Heavy::GuardReport::report, '--by', 'nothing');
    is($rc, 2, 'a bad --by: exit 2');
    ($rc, $out, $err) = run(\&Heavy::GuardReport::report, '--bogus');
    is($rc, 2, 'an unknown option: exit 2');
}
done();
