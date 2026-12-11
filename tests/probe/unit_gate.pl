# unit_gate.pl: tests for lib/Heavy/Gate.pm, the decisions of the gates: load, memory pressure, memory, the swap-out rate, thermal
# pressure and the battery (docs/design/machine-probes.md sections 2 to 4). Tables of snapshots and states in, decisions out; the
# clock is a number the test passes, so that a sequence of two minutes takes no time.
use strict;
use warnings;
$| = 1;
use FindBin;
use lib "$FindBin::Bin/../../lib", "$FindBin::Bin/../classifier";
use File::Temp qw(tempdir);
use T;

alarm 120;
my $T = tempdir(CLEANUP => 1);
delete @ENV{grep { /^HEAVY_/ } keys %ENV};
require Heavy::Gate;

sub slurp { my $f = shift; open my $h, '<', $f or return ''; local $/; my $t = <$h>; close $h; return $t }
sub mode { my @s = lstat shift or return 'none'; return sprintf '%04o', $s[2] & 07777 }
# A snapshot of a calm machine on AC, with what a case changes
sub snap { return { load1 => 1.0, pressure => 1, mem_pct => 50, swap_rate => 0, swap_used => 10, swapouts => 5, thermal => 0, power => 'ac', battery_pct => 80, low_power => 0, errors => [], ts => 1000, mono => 500, @_ } }
sub cfg { my (%env) = @_; return Heavy::Gate::config(units => 4, max_load => 4.6, max_mem => 85, env => \%env) }
# A state as the previous poll (the test's t=0) left it
sub st { return { at => 1000, at_mono => 500, @_ } }
sub decide { my ($s, $st, $c, $t) = @_; return Heavy::Gate::decide($s, $st // {}, $c // cfg(), [1000 + ($t // 0), 500 + ($t // 0)]) }

# --- the settings -----------------------------------------------------------------------------------------------------------------
{
    my $c = cfg();
    is("$c->{on_battery} $c->{min_battery} $c->{max_swapout} $c->{max_thermal} $c->{thermal_calm}", 'halve 20 50 2 120', 'the defaults: halve on battery, 20% minimum, 50 swap-outs a second, thermal level 2, 120 s of calm');
    is($c->{calm_swapout}, 10, '... calm below a fifth of the swap-out limit (10 a second)');
    $c = cfg(HEAVY_ON_BATTERY => 'wait', HEAVY_MIN_BATTERY => 35, HEAVY_MAX_SWAPOUT => 7.5, HEAVY_MAX_THERMAL => 3, HEAVY_THERMAL_CALM => 30);
    is("$c->{on_battery} $c->{min_battery} $c->{max_swapout} $c->{max_thermal} $c->{thermal_calm} $c->{calm_swapout}", 'wait 35 7.5 3 30 1.5', 'each setting from its variable');
    for my $bad ([HEAVY_ON_BATTERY => 'sometimes'], [HEAVY_ON_BATTERY => ''], [HEAVY_MIN_BATTERY => '101'], [HEAVY_MIN_BATTERY => 'low'], [HEAVY_MAX_SWAPOUT => '-1'], [HEAVY_MAX_SWAPOUT => 'lots'],
                 [HEAVY_MAX_THERMAL => '0'], [HEAVY_MAX_THERMAL => '6'], [HEAVY_THERMAL_CALM => '-5'], [HEAVY_THERMAL_CALM => 'soon']) {
        my $r = eval { cfg($bad->[0] => $bad->[1]); 1 };
        ok(!$r && $@ =~ /^heavy: \Q$bad->[0]\E must be/, "$bad->[0]=$bad->[1] is refused with a message naming it");
    }
}

# --- the gates that were always there ----------------------------------------------------------------------------------------------------
{
    my @t = (
        # name, snapshot changes, expected gate, expected why
        ['a calm machine', [], '', ''],
        ['load above the limit', [load1 => 4.95], 'load', 'load 4.95 is above 4.6'],
        ['load at the limit', [load1 => 4.6], '', ''],
        ['pressure warn', [pressure => 2], 'pressure', 'memory pressure is warn'],
        ['pressure critical', [pressure => 4], 'pressure', 'memory pressure is critical'],
        ['pressure of another level', [pressure => 3], 'pressure', 'memory pressure is level 3'],
        ['memory above the limit', [mem_pct => 86.4], 'memory', 'memory in use is 86%, above 85%'],
        ['memory at the limit', [mem_pct => 85], '', ''],
        ['load and memory: the load is said', [load1 => 9, mem_pct => 99], 'load', 'load 9.00 is above 4.6'],
        ['the load probe failed: its gate is off', [load1 => undef, errors => ['load']], '', ''],
        ['the pressure probe failed: its gate is off', [pressure => undef, errors => ['pressure']], '', ''],
        ['the memory probe failed: its gate is off', [mem_pct => undef, errors => ['memory']], '', ''],
        ['the swap probe failed: its gate is off', [swap_used => undef, swap_rate => 900, errors => ['swap']], '', ''],
        ['the thermal probe failed: its gate is off', [thermal => undef, errors => ['thermal']], '', ''],
        ['the power probe failed: the battery policy is off', [power => undef, battery_pct => undef, errors => ['power']], '', ''],
        ['load, pressure and memory all failed', [load1 => undef, pressure => undef, mem_pct => undef, errors => [qw(load pressure memory)]], 'probes',
            'no machine probe works (load, memory pressure and memory all failed); treating the machine as busy'],
        ['load and pressure failed, memory reads: it still gates, and a calm one lets the job through', [load1 => undef, pressure => undef, errors => [qw(load pressure)]], '', ''],
        ['load and pressure failed, memory is over', [load1 => undef, pressure => undef, mem_pct => 90, errors => [qw(load pressure)]], 'memory', 'memory in use is 90%, above 85%'],
        ['load and memory failed, the pressure reads: a calm one is not "no probe works"', [load1 => undef, mem_pct => undef, errors => [qw(load memory)]], '', ''],
        ['load and memory failed, the pressure is warn', [load1 => undef, mem_pct => undef, pressure => 2, errors => [qw(load memory)]], 'pressure', 'memory pressure is warn'],
        ['pressure and memory failed, the load reads: calm', [pressure => undef, mem_pct => undef, errors => [qw(pressure memory)]], '', ''],
        ['pressure and memory failed, the load is over', [pressure => undef, mem_pct => undef, load1 => 9, errors => [qw(pressure memory)]], 'load', 'load 9.00 is above 4.6'],
        ['only the load failed and the memory is over', [load1 => undef, mem_pct => 90, errors => ['load']], 'memory', 'memory in use is 90%, above 85%'],
    );
    for my $c (@t) {
        my $d = decide(snap(@{ $c->[1] }));
        is("$d->{gate}|$d->{why}", "$c->[2]|$c->[3]", "gate: $c->[0]");
        is($d->{busy} ? 1 : 0, $c->[2] ne '' ? 1 : 0, "... busy is $c->[2]");
    }
    my $o = Heavy::Gate::decide(snap(load1 => 7), {}, Heavy::Gate::config(units => 4, max_load => 8, max_mem => 85, env => {}), [1000, 500]);
    is($o->{why}, '', 'the load limit is the caller\'s (HEAVY_MAX_LOAD)');
    my $m = Heavy::Gate::decide(snap(mem_pct => 99), {}, Heavy::Gate::config(units => 4, max_load => 4.6, max_mem => 101, env => {}), [1000, 500]);
    is($m->{why}, '', 'a memory limit of 101 opens the memory gate');
}

# --- the swap-out rate gate, with its hysteresis -----------------------------------------------------------------------------------------------
{
    my $c = cfg();
    my @seq = ([0, 0], [49.9, 0], [50, 1], [49, 1], [30, 1], [10, 1], [9.9, 0], [30, 0], [49.9, 0], [50, 1], [12, 1], [undef, 0], [30, 1], [0, 0]);
    my $st = {};
    for my $i (0 .. $#seq) {
        my $d = decide(snap(swap_rate => $seq[$i][0]), $st, $c, $i);
        $st = $d->{state};
        is($d->{gate} eq 'swap' ? 1 : 0, $seq[$i][1], "step $i: " . ($seq[$i][0] // 'unknown') . ' swap-outs a second: ' . ($seq[$i][1] ? 'held' : 'open'));
    }
    my $d = decide(snap(swap_rate => 120), {}, $c);
    is($d->{why}, 'swapping out 120 a second, above 50', 'the reason names the rate');
    $d = decide(snap(swap_rate => undef), {}, $c);
    is($d->{gate}, '', 'no rate yet (the first reading): the swap gate does not hold');
    is(scalar @{ $d->{failed} }, 0, '... and that is not a probe failure');
    $d = decide(snap(swap_rate => 500), {}, cfg(HEAVY_MAX_SWAPOUT => 1000));
    is($d->{gate}, '', 'HEAVY_MAX_SWAPOUT raises the limit');
}

# --- the thermal gate, with its hysteresis -----------------------------------------------------------------------------------------------------
{
    my $c = cfg();
    # [seconds, level, held?, reason fragment]
    my @seq = ([0, 0, 0], [5, 1, 0], [10, 2, 1], [15, 3, 1], [20, 1, 1], [60, 0, 1], [139, 1, 1], [140, 1, 0], [145, 0, 0], [150, 4, 1], [155, 2, 1], [160, 0, 1], [170, 1, 1], [279, 0, 1], [280, 1, 0]);
    my $st = {};
    for my $s (@seq) {
        my $d = decide(snap(thermal => $s->[1]), $st, $c, $s->[0]);
        $st = $d->{state};
        is($d->{gate} eq 'thermal' ? 1 : 0, $s->[2], "thermal level $s->[1] at +$s->[0] s: " . ($s->[2] ? 'held' : 'open'));
    }
    # flapping: a level of 2 inside the calm period starts the 120 s again
    $st = {};
    my @flap = ([0, 2, 1], [10, 1, 1], [100, 2, 1], [110, 1, 1], [229, 1, 1], [230, 1, 0]);
    for my $s (@flap) {
        my $d = decide(snap(thermal => $s->[1]), $st, $c, $s->[0]);
        $st = $d->{state};
        is($d->{gate} eq 'thermal' ? 1 : 0, $s->[2], "flapping: level $s->[1] at +$s->[0] s: " . ($s->[2] ? 'held' : 'open'));
    }
    my $d = decide(snap(thermal => 2), {}, $c);
    is($d->{why}, 'thermal pressure is heavy (level 2)', 'the reason names the level');
    $d = decide(snap(thermal => 1), st(thermal => 'hold', thermal_low => 500), $c, 20);
    like($d->{why}, qr/^thermal pressure was heavy a moment ago: holding new jobs for 100 s more\z/, 'while it counts down the reason says how long');
    $d = decide(snap(thermal => 2), {}, cfg(HEAVY_MAX_THERMAL => 3));
    is($d->{gate}, '', 'HEAVY_MAX_THERMAL=3: level 2 does not hold');
    $d = decide(snap(thermal => 3), {}, cfg(HEAVY_MAX_THERMAL => 3));
    is($d->{gate}, 'thermal', '... level 3 does');
    $d = decide(snap(thermal => 4), {}, cfg(HEAVY_MAX_THERMAL => 5));
    is($d->{gate}, '', 'HEAVY_MAX_THERMAL=5 opens the gate: the levels go no higher than 4');
    $d = decide(snap(thermal => 1), st(thermal => 'hold', thermal_low => 400), cfg(HEAVY_THERMAL_CALM => 0), 20);
    is($d->{gate}, '', 'HEAVY_THERMAL_CALM=0: it lets go the moment the level is down');
    $d = decide(snap(thermal => undef, errors => ['thermal']), st(thermal => 'hold', thermal_low => 400), $c, 20);
    is($d->{gate} . '|' . $d->{state}{thermal}, '|hold', 'a failed thermal probe lets jobs through and does not change what the state says');
    $d = decide(snap(thermal => 1), st(thermal => 'hold', thermal_low => 99999), $c, 20);
    is($d->{why} =~ /holding new jobs for 120 s more/ ? 1 : 0, 1, 'a calm period that started in the future (a reboot) starts again now');
    $d = decide(snap(thermal => 0), st(thermal => 'sulking', thermal_low => 'x'), $c);
    is($d->{gate} . '|' . ($d->{state}{thermal} // ''), '|ok', 'a state that is not one of ours is read as open');
}

# --- state that is old says nothing about now ------------------------------------------------------------------------------------------------------
{
    my $c = cfg();
    my $d = decide(snap(thermal => 3), {}, $c, 0);
    is($d->{gate}, 'thermal', 'a level of 3 holds');
    my $st = $d->{state};
    $d = decide(snap(thermal => 0), $st, $c, 3 * 3600);
    is($d->{gate} . '|' . $d->{state}{thermal}, '|ok', 'a hold from three hours ago does not hold at level 0 now (no "a moment ago")');
    $d = decide(snap(thermal => 1), $st, $c, 100);
    is($d->{gate}, 'thermal', '... but one from 100 s ago still counts down');
    $d = decide(snap(thermal => 0), $st, $c, 125);
    like($d->{why}, qr/^thermal pressure was heavy a moment ago: holding new jobs for 120 s more\z/, '... the calm period starts when it was seen down');
    $d = decide(snap(thermal => 0), $st, $c, 131);
    is($d->{gate}, '', '... a state older than 130 s (the 120 s hold and 10 s of refresh) is not used');

    $d = decide(snap(swap_rate => 60), {}, $c, 0);
    $st = $d->{state};
    is($d->{gate}, 'swap', 'a swap rate of 60 holds');
    $d = decide(snap(swap_rate => 20), $st, $c, 3 * 3600);
    is($d->{gate}, '', 'a swap hold from three hours ago does not hold at 20 a second now');
    $d = decide(snap(swap_rate => 20), $st, $c, 5);
    is($d->{why}, 'swapping out 20 a second, not yet below 10', 'a fresh hold in the band says the truth: not yet below the release level');
    $d = decide(snap(swap_rate => 20), $st, $c, 131);
    is($d->{gate}, '', '... and a hold older than 130 s is dropped');

    $d = decide(snap(swap_rate => 50), {}, $c, 0);
    is($d->{why}, 'swapping out 50 a second, above 50', 'at exactly the limit the reason is the limit\'s, not the release level\'s');
    $d = decide(snap(thermal => 0), { thermal => 'hold', thermal_low => 500, swap => 'busy' }, $c, 0);
    is($d->{gate}, '', 'a state with no stamp (not written by this version) is not used');
    $d = decide(snap(thermal => 0, swap_rate => 20), st(at => 5000, at_mono => 400, thermal => 'hold', thermal_low => 400, swap => 'busy'), $c, 0);
    is($d->{gate}, '', 'a state stamped in the future (the wall clock went back) is not used');

    # a stale busy record: the calm that ends it carries no "waited", and a new busy is a new record
    $d = decide(snap(load1 => 9), {}, $c, 0);
    $st = $d->{state};
    $d = decide(snap(), $st, $c, 10800);
    is($d->{event}, 'gate.calm', 'calm after a busy record from three hours ago: gate.calm');
    is(exists $d->{fields}{waited} ? 'waited' : 'no waited', 'no waited', '... without how long it was busy (nobody saw the time between)');
    like($d->{fields}{why}, qr/^load 9\.00 is above 4\.6\z/, '... but with what had held it');
    $d = decide(snap(load1 => 9), $st, $c, 10800);
    is($d->{event}, 'gate.busy', 'busy again after a busy record from three hours ago: a new gate.busy');
    $d = decide(snap(), $st, $c, 100);
    is($d->{fields}{waited}, 100, 'a busy record from 100 s ago still gives its waited');

    # a reboot: the monotonic clock starts again, so the saved one is in the future
    $d = decide(snap(load1 => 9), {}, $c, 0);
    $st = $d->{state};
    my $r = Heavy::Gate::decide(snap(thermal => 0, swap_rate => 20), { %$st, thermal => 'hold', thermal_low => 400, swap => 'busy' }, $c, [1030, 20]);
    is($r->{gate}, '', 'a monotonic clock that went back (a reboot) drops the state: nothing is held');
    is(exists $r->{fields}{waited} ? 'waited' : 'no waited', 'no waited', '... and a calm after it has no waited');
    $r = Heavy::Gate::decide(snap(), {}, $c, [1030, 20]);
    is($r->{state}{at_mono}, 20, 'a state is stamped with the poll\'s clocks');

    # the stamp is kept for 10 s, so that a calm machine's state is not written at every poll
    $d = decide(snap(), {}, $c, 0);
    $st = $d->{state};
    $d = decide(snap(), $st, $c, 9);
    is($d->{state}{at}, 1000, 'the stamp is kept within 10 s');
    $d = decide(snap(), $st, $c, 10);
    is($d->{state}{at}, 1010, '... and renewed after');
}

# --- the battery policy ----------------------------------------------------------------------------------------------------------------------
{
    my @t = (
        # policy, power, pct, low power, units of 4 -> usable units, held (why)
        ['halve', 'ac', 80, 0, 4, ''],
        ['halve', 'battery', 69, 0, 2, ''],
        ['halve', 'battery', 20, 0, 2, ''],
        ['halve', 'battery', 19, 0, 0, 'on battery at 19%: waiting for AC'],
        ['halve', 'battery', 1, 0, 0, 'on battery at 1%: waiting for AC'],
        ['halve', 'battery', undef, 0, 2, ''],
        ['halve', 'charging', 15, 0, 4, ''],
        ['halve', 'ac', 5, 0, 4, ''],
        ['halve', 'ac', 80, 1, 2, ''],
        ['halve', 'battery', 69, 1, 2, ''],
        ['halve', 'battery', 15, 1, 0, 'on battery at 15%: waiting for AC'],
        ['halve', undef, undef, undef, 4, ''],
        ['wait', 'ac', 80, 0, 4, ''],
        ['wait', 'battery', 69, 0, 0, 'on battery: waiting for AC (HEAVY_ON_BATTERY=wait)'],
        ['wait', 'charging', 69, 0, 4, ''],
        ['wait', 'ac', 80, 1, 2, ''],
        ['ignore', 'ac', 80, 0, 4, ''],
        ['ignore', 'battery', 69, 0, 4, ''],
        ['ignore', 'battery', 5, 0, 4, ''],
        ['ignore', 'battery', 5, 1, 4, ''],
        ['ignore', 'ac', 80, 1, 4, ''],
    );
    for my $c (@t) {
        my ($policy, $power, $pct, $lpm, $units, $why) = @$c;
        my $d = decide(snap(power => $power, battery_pct => $pct, low_power => $lpm, errors => defined $power ? [] : ['power', 'lowpower']), {}, cfg(HEAVY_ON_BATTERY => $policy));
        my $label = "$policy, " . ($power // 'no power probe') . ' ' . ($pct // 'no') . '%' . ($lpm ? ', low power' : '');
        is("$d->{units}|$d->{why}", "$units|$why", "battery policy: $label");
        is($d->{gate}, $why ne '' ? 'battery' : '', "... the gate that holds is " . ($why ne '' ? 'battery' : 'none'));
    }
    is(decide(snap(power => 'battery', battery_pct => 40), {}, Heavy::Gate::config(units => 5, max_load => 4.6, max_mem => 85, env => {}))->{units}, 3, 'on battery 5 units become 3 (half, rounded up)');
    is(decide(snap(power => 'battery', battery_pct => 40), {}, Heavy::Gate::config(units => 1, max_load => 4.6, max_mem => 85, env => {}))->{units}, 1, '... and one stays one');
    is(decide(snap(power => 'battery', battery_pct => 49), {}, cfg(HEAVY_MIN_BATTERY => 50))->{gate}, 'battery', 'HEAVY_MIN_BATTERY=50 holds at 49%');
    is(decide(snap(power => 'battery', battery_pct => 50), {}, cfg(HEAVY_MIN_BATTERY => 50))->{gate}, '', '... and not at 50%');
    is(decide(snap(power => 'battery', battery_pct => 5), {}, cfg(HEAVY_MIN_BATTERY => 0))->{gate}, '', 'HEAVY_MIN_BATTERY=0 never holds on the charge');
    my $d = decide(snap(power => 'battery', battery_pct => 17, low_power => 1));
    is("$d->{power}{power} $d->{power}{battery_pct} $d->{power}{low_power}", 'battery 17 1', 'the decision carries the power state, for the records');
    $d = decide(snap(power => 'battery', battery_pct => 17, low_power => 1), {}, cfg(HEAVY_ON_BATTERY => 'ignore'));
    is("$d->{power}{power} $d->{power}{battery_pct} $d->{power}{low_power}", 'battery 17 1', '... under every policy (ignore too)');
    # a battery sequence: running down, plugging in, unplugging
    my $st = {};
    my @seq = (['battery', 40, 2, ''], ['battery', 21, 2, ''], ['battery', 19, 0, 'battery'], ['battery', 18, 0, 'battery'], ['charging', 18, 4, ''], ['ac', 30, 4, ''], ['battery', 29, 2, '']);
    for my $s (@seq) {
        $d = decide(snap(power => $s->[0], battery_pct => $s->[1]), $st);
        is("$d->{units}|$d->{gate}", "$s->[2]|$s->[3]", "sequence: $s->[0] at $s->[1]%: $s->[2] units" . ($s->[3] ? ', held' : ''));
    }
}

# --- which gate is named when several hold -----------------------------------------------------------------------------------------------------
{
    my $d = decide(snap(thermal => 3, swap_rate => 500, power => 'battery', battery_pct => 10, mem_pct => 99, pressure => 2, load1 => 9));
    is($d->{gate}, 'load', 'the load is named first');
    is(join(' ', map { $_->[0] } @{ $d->{holds} }), 'load pressure memory swap thermal battery', '... every gate that holds is listed, in that order');
    $d = decide(snap(thermal => 3, power => 'battery', battery_pct => 10));
    is($d->{gate}, 'thermal', 'thermal before battery');
}

# --- transitions: one record per change, machine-wide --------------------------------------------------------------------------------------------
{
    my $c = cfg();
    my $d = decide(snap(), {}, $c, 0);
    is($d->{event}, undef, 'calm after calm: no event');
    my $st = $d->{state};
    $d = decide(snap(load1 => 7, thermal => 0, power => 'battery', battery_pct => 61, low_power => 1, swap_rate => 3, mem_pct => 61.26, pressure => 1), $st, $c, 10);
    is($d->{event}, 'gate.busy', 'calm to busy: gate.busy');
    is(join('|', map { $_ . '=' . ($d->{fields}{$_} // 'undef') } qw(gate why load mem_used pressure swapout_rate thermal power battery_pct low_power units)),
        'gate=load|why=load 7.00 is above 4.6|load=7|mem_used=61.3|pressure=normal|swapout_rate=3|thermal=nominal|power=battery|battery_pct=61|low_power=1|units=2',
        '... with the probe values and the power state');
    $st = $d->{state};
    $d = decide(snap(load1 => 8), $st, $c, 20);
    is($d->{event}, undef, 'busy after busy: no event, even for another reason');
    $st = $d->{state};
    $d = decide(snap(load1 => 8, mem_pct => 99), $st, $c, 25);
    is($d->{event}, undef, '... or a second one');
    $st = $d->{state};
    $d = decide(snap(), $st, $c, 70);
    is($d->{event}, 'gate.calm', 'busy to calm: gate.calm');
    is($d->{fields}{waited}, 60, '... with how long the machine was busy (from the first poll that saw it)');
    like($d->{fields}{why}, qr/^load 8\.00 is above 4\.6\z/, '... and what had held it');
    $d = decide(snap(), $d->{state}, $c, 80);
    is($d->{event}, undef, 'calm after calm again: nothing');

    # probe errors are reported once an hour
    $st = {};
    $d = decide(snap(thermal => undef, errors => ['thermal']), $st, $c, 0);
    is(join(',', @{ $d->{probe_errors} }), 'thermal', 'a failing probe is to be reported the first time');
    $st = $d->{state};
    $d = decide(snap(thermal => undef, errors => ['thermal']), $st, $c, 3599);
    is(join(',', @{ $d->{probe_errors} }), '', '... not again within the hour');
    $st = $d->{state};
    $d = decide(snap(thermal => undef, errors => ['thermal']), $st, $c, 3601);
    is(join(',', @{ $d->{probe_errors} }), 'thermal', '... again after it');
    $d = decide(snap(thermal => undef, power => undef, errors => ['thermal', 'power']), $d->{state}, $c, 3602);
    is(join(',', @{ $d->{probe_errors} }), 'power', 'a second probe failing is reported at once, the first is not repeated');
    is(join(',', @{ $d->{failed} }), 'thermal,power', 'the decision lists every failed probe, for the warning on stderr');
}

# --- the state file -----------------------------------------------------------------------------------------------------------------------------
{
    my $dir = "$T/state";
    mkdir $dir, 0700;
    is_deeply_state(Heavy::Gate::read_state($dir), {}, 'no file: an empty state');
    my $st = st(thermal => 'hold', thermal_low => '512.5', swap => 'busy', busy => 1, busy_since => '990.25', busy_ts => 1000, busy_why => 'load 7.00 is above 4.6', busy_gate => 'load', err_thermal => 900);
    ok(Heavy::Gate::write_state($dir, $st), 'a state is written');
    is(mode("$dir/gate"), '0600', '... 0600');
    is(join(',', sort grep { !/^\.\.?\z/ } map { s{.*/}{}r } glob("$dir/*")), 'gate', '... with no temporary file left');
    my $back = Heavy::Gate::read_state($dir);
    is(join(' ', map { "$_=$back->{$_}" } sort keys %$back), join(' ', map { "$_=$st->{$_}" } sort keys %$st), '... and read back as it was');
    for my $case (['garbage', "hello\n"], ['huge', "thermal=ok\n" x 5000], ['a link', undef]) {
        unlink "$dir/gate";
        if (defined $case->[1]) { open my $h, '>', "$dir/gate" or die; print $h $case->[1]; close $h } else { symlink "$T/elsewhere", "$dir/gate" }
        is_deeply_state(Heavy::Gate::read_state($dir), {}, "a state file that is $case->[0] is an empty state");
    }
    unlink "$dir/gate";
    open my $h, '>', "$dir/gate" or die;
    print $h "thermal=hold\nswap=wibble\nbusy=7\nbusy_why=\x1b[31mred\nthermal_low=soon\nunknown=1\nerr_thermal=12\nerr_;rm=3\n";
    close $h;
    my $odd = Heavy::Gate::read_state($dir);
    is(join(' ', map { "$_=$odd->{$_}" } sort keys %$odd), 'err_thermal=12 thermal=hold', 'a line of a form we do not write is dropped, the valid ones are kept');
    ok(!Heavy::Gate::write_state("$T/no-such-dir", $st), 'a missing directory is not made');
}
sub is_deeply_state { my ($g, $w, $n) = @_; is(join(',', map { "$_=$g->{$_}" } sort keys %$g), join(',', map { "$_=$w->{$_}" } sort keys %$w), $n) }
done();
