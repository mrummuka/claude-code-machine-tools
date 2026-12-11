# Heavy::Gate: the gates that decide whether the machine has room for one more heavy job, as plain functions of a probe snapshot, a
# state and a clock (docs/design/machine-probes.md sections 2 to 4). bin/heavy calls `decide` once per poll; nothing here reads the
# machine or the environment of the process (`config` takes the environment it is given), so the tables in
# tests/probe/unit_gate.pl run a sequence of two minutes in no time.
#
#   Heavy::Gate::config(units => N, max_load => X, max_mem => PERCENT, env => \%ENV)   the settings, or dies naming the bad variable
#   Heavy::Gate::decide($snapshot, $state, $config, [$epoch, $monotonic])               the decision (below); $state is not changed
#   Heavy::Gate::read_state($dir), write_state($dir, $state)                            HEAVY_DIR/gate: 0600, validated, replaced by rename
#
# The gates, first reason first: load (the 1-minute average above HEAVY_MAX_LOAD), memory pressure (not "normal"), memory in use
# (above HEAVY_MAX_MEM percent), the swap-out rate (HEAVY_MAX_SWAPOUT a second: busy from there, calm again below a fifth of it),
# thermal pressure (HEAVY_MAX_THERMAL, default level 2 "heavy": no new jobs until the level has been below it for HEAVY_THERMAL_CALM
# seconds, default 120) and the battery (HEAVY_ON_BATTERY: halve the units on battery, the default; wait for AC; ignore it. Below
# HEAVY_MIN_BATTERY percent, default 20, on battery, no new job starts under halve or wait. Low power mode halves the units too,
# unless the policy is ignore). A probe that failed (`errors` of the snapshot) switches off its own gate, nothing else; with the load,
# pressure and memory probes all failed the machine is treated as busy, as it always was.
# The decision: why (the first reason, or ''), gate (its name), holds ([gate, why] for each gate that holds), busy, units (the units a
# job may take now: all of them, half on battery, 0 while the battery holds), power (power, battery_pct, low_power: for the records),
# failed (the probes that failed), probe_errors (those not yet reported this hour), state (the new state), event (gate.busy,
# gate.calm or undef: a change of the machine-wide busy state) with its fields.
package Heavy::Gate;
use strict;
use warnings;
use Heavy::Fs;
use Heavy::Probe ();

my @PROBES = qw(load pressure memory swap thermal power lowpower);
my %PROBE = map { $_ => 1 } @PROBES;
my $ERR_EVERY = 3600;    # a failing probe is reported to the log once an hour
my $STATE_MAX = 4096;
my $STAMP_KEEP = 10;    # seconds a state's stamp is kept before it is renewed
my $MIN_FRESH = 120;    # a state is fresh for at least this long (plus the stamp's age), and for the thermal calm period if that is longer

sub config {
    my (%o) = @_;
    my $e = $o{env} // \%ENV;
    my %c = (units => $o{units}, max_load => $o{max_load}, max_mem => $o{max_mem});
    my $num = sub {
        my ($name, $default, $re, $what) = @_;
        my $v = exists $e->{$name} ? $e->{$name} : $default;
        die "heavy: $name must be $what\n" unless defined $v && $v =~ $re;
        return $v;
    };
    $c{on_battery}   = $num->('HEAVY_ON_BATTERY', 'halve', qr/^(?:ignore|halve|wait)\z/, 'ignore, halve or wait');
    $c{min_battery}  = $num->('HEAVY_MIN_BATTERY', 20, qr/^(?:\d|[1-9]\d|100)\z/, 'a percentage, 0 to 100');
    $c{max_swapout}  = $num->('HEAVY_MAX_SWAPOUT', 50, qr/^\d+(?:\.\d+)?\z/, 'a number of swap-outs a second');
    $c{max_thermal}  = $num->('HEAVY_MAX_THERMAL', 2, qr/^[1-5]\z/, 'a thermal pressure level, 1 to 4 (5 never holds)');
    $c{thermal_calm} = $num->('HEAVY_THERMAL_CALM', 120, qr/^\d+(?:\.\d+)?\z/, 'a number of seconds');
    $c{calm_swapout} = $c{max_swapout} / 5;
    return \%c;
}

sub decide {
    my ($snap, $state, $cfg, $now) = @_;
    my ($ts, $mono) = @$now;
    my %old = %{ $state // {} };
    my %st = map { /^err_/ ? ($_ => $old{$_}) : () } keys %old;
    # What the state remembers is only as good as it is young: a hold from hours ago, or from before a reboot, says nothing about now.
    # It is stamped with the poll's clocks (kept for $STAMP_KEEP s, so a calm machine's state is not written at every poll), and one whose
    # stamp is missing, older than the hold window (plus the stamp's age), in the future or from a longer monotonic clock is dropped, but for
    # the record of a busy spell, which then ends without a length.
    my $max_age = ($cfg->{thermal_calm} > $MIN_FRESH ? $cfg->{thermal_calm} : $MIN_FRESH) + $STAMP_KEEP;
    my $stale = !(defined $old{at} && defined $old{at_mono} && $ts >= $old{at} && $ts - $old{at} <= $max_age && $mono >= $old{at_mono});
    my %prev = %old;
    delete @old{qw(thermal thermal_low swap busy_since)} if $stale;
    @st{qw(at at_mono)} = !$stale && $ts - $old{at} < $STAMP_KEEP ? @old{qw(at at_mono)} : ($ts, $mono);
    my %failed = map { $_ => 1 } @{ $snap->{errors} // [] };
    my @holds;
    my ($load, $pressure, $mem) = map { defined $_ ? $_ : undef } @$snap{qw(load1 pressure mem_pct)};
    undef $load if $failed{load};
    undef $pressure if $failed{pressure};
    undef $mem if $failed{memory};

    push @holds, ['load', sprintf('load %.2f is above %.1f', $load, $cfg->{max_load})] if defined $load && $load > $cfg->{max_load};
    push @holds, ['pressure', 'memory pressure is ' . Heavy::Probe::pressure_name($pressure)] if defined $pressure && $pressure != 1;
    # With nothing to go on heavy cannot say the machine has room: it waits, and says why.
    push @holds, ['probes', 'no machine probe works (load, memory pressure and memory all failed); treating the machine as busy']
        unless defined $load || defined $pressure || defined $mem;
    push @holds, ['memory', sprintf('memory in use is %.0f%%, above %d%%', $mem, $cfg->{max_mem})] if defined $mem && $mem > $cfg->{max_mem};

    # the swap-out rate: busy from the limit up, calm only below a fifth of it; in between it stays what it was
    my $swap = ($old{swap} // '') eq 'busy' ? 'busy' : 'calm';
    my $rate = $failed{swap} ? undef : $snap->{swap_rate};
    if (defined $rate) {
        $swap = 'busy' if $rate >= $cfg->{max_swapout};
        $swap = 'calm' if $rate < $cfg->{calm_swapout};
        push @holds, ['swap', $rate >= $cfg->{max_swapout} ? sprintf('swapping out %g a second, above %g', $rate, $cfg->{max_swapout})
            : sprintf('swapping out %g a second, not yet below %g', $rate, $cfg->{calm_swapout})] if $swap eq 'busy';
    }
    $st{swap} = $swap;

    # thermal pressure: held from the limit up, and for the calm period after the level has come down; a level back up starts it again
    my $thermal = ($old{thermal} // '') eq 'hold' ? 'hold' : 'ok';
    my $low = defined $old{thermal_low} && $old{thermal_low} =~ /^\d+(?:\.\d+)?\z/ && $old{thermal_low} <= $mono ? $old{thermal_low} : undef;    # one from the future is a reboot's
    my $level = $failed{thermal} ? undef : $snap->{thermal};
    if (defined $level) {
        if ($level >= $cfg->{max_thermal}) {
            ($thermal, $low) = ('hold', undef);
            push @holds, ['thermal', sprintf('thermal pressure is %s (level %d)', Heavy::Probe::thermal_name($level), $level)];
        } elsif ($thermal eq 'hold') {
            $low //= $mono;
            if ($mono - $low >= $cfg->{thermal_calm}) { ($thermal, $low) = ('ok', undef) }
            else {
                my $left = $cfg->{thermal_calm} - ($mono - $low);
                my $n = int $left;
                $n++ if $n < $left;
                push @holds, ['thermal', sprintf('thermal pressure was %s a moment ago: holding new jobs for %d s more', Heavy::Probe::thermal_name($cfg->{max_thermal}), $n)];
            }
        } else { $low = undef }
    }
    $st{thermal} = $thermal;
    $st{thermal_low} = $low if defined $low;

    # the battery: fewer units on battery or in low power mode, none below the minimum charge
    my $power = $failed{power} ? undef : $snap->{power};
    my $lpm = $failed{lowpower} ? 0 : $snap->{low_power} // 0;
    my $pct = $failed{power} ? undef : $snap->{battery_pct};
    my $units = $cfg->{units};
    my $on_battery = defined $power && $power eq 'battery';
    my $policy = $cfg->{on_battery};
    if (($policy eq 'halve' && $on_battery) || ($policy ne 'ignore' && $lpm)) { $units = int(($units + 1) / 2) }
    if ($on_battery && $policy eq 'wait') {
        push @holds, ['battery', 'on battery: waiting for AC (HEAVY_ON_BATTERY=wait)'];
        $units = 0;
    } elsif ($on_battery && $policy eq 'halve' && defined $pct && $pct < $cfg->{min_battery}) {
        push @holds, ['battery', "on battery at $pct%: waiting for AC"];
        $units = 0;
    }

    # one record when the machine as a whole changes between calm and busy, not one for every poll
    my $busy = @holds ? 1 : 0;
    my ($event, %f);
    my $was = $old{busy} && !$stale ? 1 : 0;
    my $since = defined $old{busy_since} && $old{busy_since} =~ /^\d+(?:\.\d+)?\z/ && $old{busy_since} <= $mono ? $old{busy_since} : undef;
    my %values = (
        (defined $load ? (load => 0 + $load) : ()), (defined $mem ? (mem_used => sprintf('%.1f', $mem)) : ()),
        (defined $pressure ? (pressure => Heavy::Probe::pressure_name($pressure)) : ()),
        (defined $rate ? (swapout_rate => 0 + $rate) : ()), (defined $level ? (thermal => Heavy::Probe::thermal_name($level)) : ()),
        (defined $power ? (power => $power) : ()), (defined $pct ? (battery_pct => 0 + $pct) : ()), (defined $power || defined $snap->{low_power} ? (low_power => $lpm ? 1 : 0) : ()),
        units => $units,
    );
    if ($busy) {
        $st{busy} = 1;
        $st{busy_since} = $was && defined $since ? $since : $mono;
        $st{busy_ts} = $was && defined $old{busy_ts} && $old{busy_ts} =~ /^\d+(?:\.\d+)?\z/ ? $old{busy_ts} : $ts;
        @st{qw(busy_gate busy_why)} = @{ $holds[0] };
        ($event, %f) = ('gate.busy', gate => $holds[0][0], why => $holds[0][1], %values) unless $was;
    } else {
        $st{busy} = 0;
        if ($was || ($stale && $prev{busy})) {
            $event = 'gate.calm';
            %f = (gate => $prev{busy_gate} // '', why => $prev{busy_why} // '', %values);
            $f{waited} = int($mono - $since) if defined $since;
            delete $f{gate} unless length $f{gate};
            delete $f{why} unless length $f{why};
        }
    }

    # a probe that fails is said once an hour in the log (and once per run on stderr, by the caller)
    my @failed = grep { $failed{$_} } @PROBES;
    my @due;
    for my $n (@failed) {
        my $at = $old{"err_$n"};
        if (!defined $at || $at !~ /^\d+(?:\.\d+)?\z/ || $at > $ts || $ts - $at >= $ERR_EVERY) { push @due, $n; $st{"err_$n"} = $ts }
        else { $st{"err_$n"} = $at }
    }
    for my $k (grep { /^err_/ } keys %st) { delete $st{$k} if !defined $st{$k} || $st{$k} !~ /^\d+(?:\.\d+)?\z/ || $ts - $st{$k} > 86400 }

    return {
        why => @holds ? $holds[0][1] : '', gate => @holds ? $holds[0][0] : '', holds => \@holds, busy => $busy, units => $units,
        power => { power => $power, battery_pct => $pct, low_power => $lpm ? 1 : 0 }, failed => \@failed, probe_errors => \@due,
        state => \%st, event => $event, fields => \%f,
    };
}

# --- the state file: key=value lines, each checked on the way in -----------------------------------------------------------------------------
sub valid {
    my ($k, $v) = @_;
    return $v =~ /^(?:ok|hold)\z/ if $k eq 'thermal';
    return $v =~ /^(?:calm|busy)\z/ if $k eq 'swap';
    return $v =~ /^[01]\z/ if $k eq 'busy';
    return $v =~ /^\d+(?:\.\d+)?\z/ if $k =~ /^(?:thermal_low|busy_since|busy_ts|at|at_mono)\z/;
    return $v =~ /^[a-z]{1,16}\z/ if $k eq 'busy_gate';
    return $v =~ /^[\x20-\x7e]{1,200}\z/ if $k eq 'busy_why';
    return $v =~ /^\d+(?:\.\d+)?\z/ if $k =~ /^err_(\w+)\z/ && $PROBE{$1};
    return 0;
}
sub read_state {
    my ($dir) = @_;
    my $text = Heavy::Fs::read_private("$dir/gate", $STATE_MAX);
    return {} unless defined $text;
    my %s;
    for my $line (split /\n/, $text) {
        my ($k, $v) = $line =~ /^([a-z_]+)=(.*)\z/ or next;
        $s{$k} = $v if valid($k, $v);
    }
    return \%s;
}
sub write_state {
    my ($dir, $state) = @_;
    my $text = '';
    for my $k (sort keys %$state) {
        my $v = $state->{$k};
        next unless defined $v;
        $v =~ s/[^\x20-\x7e]/?/g;
        $v = substr $v, 0, 200;
        $text .= "$k=$v\n" if valid($k, $v);
    }
    return Heavy::Fs::write_private("$dir/gate", $text);
}

1;
