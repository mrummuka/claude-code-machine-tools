# unit_probe.pl: tests for lib/Heavy/Probe.pm (the machine probes: docs/design/machine-probes.md sections 1 to 5).
# Run by tests/test_probe.sh. Every command the probes read is a stub that prints a recorded fixture (tests/probe/fixtures), counts
# its calls into a file and can be told to fail, so that nothing here reads the real machine and nothing waits on the clock.
use strict;
use warnings;
$| = 1;
use FindBin;
use lib "$FindBin::Bin/../../lib", "$FindBin::Bin/../classifier";
use File::Temp qw(tempdir);
use POSIX ();
use T;

alarm 240;
my $FX = "$FindBin::Bin/fixtures";
my $T = tempdir(CLEANUP => 1);
delete @ENV{grep { /^HEAVY_/ } keys %ENV};
# The test's clock: Heavy::Probe reads it for its time limits. A stub that hangs says so (USR1), and an hour passes at once: its limit is up,
# however long the machine took to start it, and no other command is near its own.
my $ahead = 0;
{ require Time::HiRes; my $time = \&Time::HiRes::time; no warnings 'redefine'; *Time::HiRes::time = sub () { $time->() + $ahead } }
$SIG{USR1} = sub { $ahead += 3600 };
require Heavy::Probe;

sub slurp { my $f = shift; open my $h, '<', $f or return ''; local $/; my $t = <$h>; close $h; return $t }
sub fx { return slurp("$FX/$_[0]") }
sub mode { my @s = lstat shift or return 'none'; return sprintf '%04o', $s[2] & 07777 }

# --- the stubs: one script per command, each printing the file named by STUB_<NAME> and logging its call ------------------------
sub stub {
    my ($name, $body) = @_;
    my $f = "$T/stub/$name";
    mkdir "$T/stub";
    open my $h, '>', $f or die; print $h "#!/bin/sh\necho \"$name \$*\" >>\"\$STUB_LOG\"\n$body\n"; close $h; chmod 0755, $f;
    return $f;
}
my $serve = '[ -n "$STUB_HANG" ] && [ "$STUB_HANG" = "$0" ] && { kill -USR1 $PPID; sleep 30; echo x >"$STUB_LOG.end"; }
[ -n "$STUB_RC_%s" ] && { cat "$STUB_%s" 2>/dev/null; exit "$STUB_RC_%s"; }
cat "$STUB_%s"';
my %S = (
    sysctl     => stub('sysctl',     sprintf($serve, ('SYSCTL') x 4)),
    vm_stat    => stub('vm_stat',    sprintf($serve, ('VM_STAT') x 4)),
    notifyutil => stub('notifyutil', sprintf($serve, ('NOTIFYUTIL') x 4)),
    pmset      => stub('pmset', '[ -n "$STUB_HANG" ] && [ "$STUB_HANG" = "$0" ] && { kill -USR1 $PPID; sleep 30; echo x >"$STUB_LOG.end"; }
case "$2" in
  batt) [ -n "$STUB_RC_PMSET_BATT" ] && { cat "$STUB_PMSET_BATT"; exit "$STUB_RC_PMSET_BATT"; }; cat "$STUB_PMSET_BATT" ;;
  "")   [ -n "$STUB_RC_PMSET_G" ] && { cat "$STUB_PMSET_G"; exit "$STUB_RC_PMSET_G"; }; cat "$STUB_PMSET_G" ;;
  *)    exit 2 ;;
esac'),
);
$ENV{STUB_LOG} = "$T/calls.log";
sub calls { return grep { length } split /\n/, slurp("$T/calls.log") }
sub ncalls { my ($name) = @_; return scalar grep { /^\Q$name\E / } calls() }
sub reset_calls { unlink "$T/calls.log" }
sub serve {    # which fixture each stub prints
    my (%f) = @_;
    my %env = (SYSCTL => 'real_sysctl_batch.txt', VM_STAT => 'real_vm_stat.txt', NOTIFYUTIL => 'real_notifyutil_0.txt',
        PMSET_BATT => 'real_pmset_batt_ac.txt', PMSET_G => 'real_pmset_g.txt');
    %env = (%env, %f);
    for my $k (keys %env) { $ENV{"STUB_$k"} = $env{$k} =~ m{^/} ? $env{$k} : "$FX/$env{$k}" }
    delete $ENV{$_} for grep { /^STUB_RC_|^STUB_HANG\z/ } keys %ENV;
}
sub configure { Heavy::Probe::configure(%S, timeout => 60, @_) }

# --- parsing the real output of this machine ----------------------------------------------------------------------------------
{
    my $v = Heavy::Probe::parse_sysctl(fx('real_sysctl_batch.txt'));
    is(Heavy::Probe::load1($v), '4.60', 'real sysctl: the 1-minute load');
    is(join(' ', Heavy::Probe::loadavg($v)), '4.60 4.79 4.42', 'real sysctl: the three load averages');
    is(Heavy::Probe::pressure_level($v), 1, 'real sysctl: the memory pressure level');
    is(Heavy::Probe::swap_used_mb($v), '1219.44', 'real sysctl: swap in use, in MB');
    is(Heavy::Probe::swapouts($v), 13372566, 'real sysctl: the swap-out counter');
    is(Heavy::Probe::memsize($v), 34359738368, 'real sysctl: the memory size');
    is(Heavy::Probe::mem_level($v), 75, 'real sysctl: the kernel free-memory level');
    my $mp = fx('real_memory_pressure.txt');
    my ($pct) = $mp =~ /free percentage: (\d+)%/;
    is(Heavy::Probe::mem_level($v), $pct, 'kern.memorystatus_level is the free percentage that memory_pressure prints');

    my $d = Heavy::Probe::parse_sysctl(fx('sysctl_decimal_comma.txt'));
    is(Heavy::Probe::load1($d), undef, 'a decimal-comma load is not read as its integer part');
    is(scalar(() = Heavy::Probe::loadavg($d)), 0, '... nor are its averages');
    is(Heavy::Probe::swap_used_mb($d), undef, 'a decimal-comma swap figure is not read as its integer part');
    is(Heavy::Probe::pressure_level($d), 1, '... and the integer keys beside them still are');
    my $u = Heavy::Probe::parse_sysctl(fx('sysctl_unknown_key.txt'));
    is(Heavy::Probe::swapouts($u), undef, 'an unknown key is missing and the others still parse (the counter)');
    is(Heavy::Probe::load1($u), '4.60', '... (the load)');
    is(Heavy::Probe::memsize($u), 34359738368, '... (the memory size)');
    for my $junk ('', "nonsense\n", "vm.loadavg: nothing\nhw.memsize: lots\n", ("x" x 4000000) . "\n") {
        my $j = Heavy::Probe::parse_sysctl($junk);
        is(join(',', map { defined $_ ? $_ : 'u' } Heavy::Probe::load1($j), Heavy::Probe::pressure_level($j), Heavy::Probe::swap_used_mb($j), Heavy::Probe::swapouts($j), Heavy::Probe::memsize($j), Heavy::Probe::mem_level($j)),
            'u,u,u,u,u,u', 'unparsable sysctl output (' . (length $junk > 100 ? 'huge' : length $junk ? 'junk' : 'empty') . ') gives no value');
    }
    is(Heavy::Probe::pressure_name(1), 'normal', 'pressure level 1 is normal');
    is(Heavy::Probe::pressure_name(2), 'warn', 'pressure level 2 is warn');
    is(Heavy::Probe::pressure_name(4), 'critical', 'pressure level 4 is critical');
    is(Heavy::Probe::pressure_name(3), 'level 3', 'any other pressure level is named by its number');
}

# --- the memory formula (machine-probes.md section 5) ---------------------------------------------------------------------------
{
    my $page = 16384;
    my $total = 2097152 * $page;
    my $vm = Heavy::Probe::parse_vm_stat(fx('vm_stat_design_table.txt'));
    is($vm->{page}, 16384, 'the page size is read');
    my $m = Heavy::Probe::memory($vm, $total);
    is($m->{used}, (396400 - 2 + 514035 + 909671) * $page, 'used = (anonymous - purgeable) + wired + occupied by the compressor');
    is(sprintf('%.1f', $m->{pct}), '86.8', 'the design table gives 86.8% in use');
    is($m->{available}, $total - $m->{used}, 'available = total - used');
    is(sprintf('%.1f', $m->{available} / 2**30), '4.2', '... 4.2 GiB');
    is($m->{free}, (8727 + 202) * $page, 'free pages are free + speculative');
    is(sprintf('%.1f', 100 * $m->{free} / $total), '0.4', '... 0.4% of the memory: the figure that means nothing on macOS');
    is($m->{cached}, (214153 + 2) * $page, 'cached = file-backed + purgeable');
    is($m->{total}, $total, 'the total is the memory size');

    my $real = Heavy::Probe::memory(Heavy::Probe::parse_vm_stat(fx('real_vm_stat.txt')), 34359738368);
    is(sprintf('%.2f', $real->{pct}), sprintf('%.2f', 100 * (719493 - 1199 + 215228 + 282438) / 2097152), 'the real vm_stat of this machine gives the formula over its own numbers');

    my $np = Heavy::Probe::memory(Heavy::Probe::parse_vm_stat(fx('vm_stat_no_purgeable.txt')), $total);
    ok(defined $np, 'a vm_stat without "Pages purgeable" does not fail');
    is($np->{used}, (396400 + 514035 + 909671) * $page, '... purgeable counts as 0');
    my $k4 = Heavy::Probe::memory(Heavy::Probe::parse_vm_stat(fx('vm_stat_4k_intel.txt')), $total);
    is(sprintf('%.1f', $k4->{pct}), '86.8', 'a machine with 4 KiB pages gives the same percentage for the same memory');
    is(Heavy::Probe::parse_vm_stat(fx('vm_stat_4k_intel.txt'))->{page}, 4096, '... and reports its page size');
    is(Heavy::Probe::memory(Heavy::Probe::parse_vm_stat(fx('vm_stat_no_wired.txt')), $total), undef, 'without "Pages wired down" the memory is unknown, not understated');
    is(Heavy::Probe::memory(Heavy::Probe::parse_vm_stat(fx('vm_stat_no_anonymous.txt')), $total), undef, 'without "Anonymous pages" the memory is unknown');
    is(Heavy::Probe::parse_vm_stat(fx('vm_stat_page0.txt')), undef, 'a page size of 0 is not a vm_stat');
    is(Heavy::Probe::parse_vm_stat(fx('vm_stat_garbage.txt')), undef, 'text that is not vm_stat output is not');
    is(Heavy::Probe::parse_vm_stat(''), undef, 'empty output is not');
    is(Heavy::Probe::memory($vm, 0), undef, 'a memory size of 0 gives no figure');
    is(Heavy::Probe::memory($vm, undef), undef, 'a missing memory size gives no figure');
    is(Heavy::Probe::memory($vm, int($total / 100)), undef, 'more memory in use than 2 times the total is a misread, not a figure');
    ok(defined Heavy::Probe::memory($vm, int($m->{used} / 1.9)), '... and one under 2 times the total is a figure');
    is(Heavy::Probe::memory($vm, int($m->{used} / 1.9))->{available}, 0, '... with nothing available (never negative)');
    my $neg = Heavy::Probe::parse_vm_stat(fx('vm_stat_design_table.txt'));
    $neg->{n}{'Pages purgeable'} = 10_000_000;
    is(Heavy::Probe::memory($neg, $total), undef, 'a purgeable figure larger than the anonymous pages is a misread (used would be negative)');
    my $huge = Heavy::Probe::parse_vm_stat(("Pages free: 1.\n" x 100000) . fx('vm_stat_design_table.txt'));
    ok(defined $huge && $huge->{page} == 16384, 'a huge vm_stat output is still parsed');
}

# --- thermal pressure, battery and low power mode ---------------------------------------------------------------------------------
{
    is(Heavy::Probe::parse_notify(fx("real_notifyutil_0.txt")), 0, 'real notifyutil: nominal');
    is(Heavy::Probe::parse_notify(fx("notifyutil_$_.txt")), $_, "notifyutil level $_") for 1 .. 4;
    is(Heavy::Probe::parse_notify(fx('notifyutil_7.txt')), undef, 'a level above 4 is not one');
    is(Heavy::Probe::parse_notify(fx('notifyutil_garbage.txt')), undef, 'a word is not a level');
    is(Heavy::Probe::parse_notify(fx('real_notifyutil_0.txt') =~ s/0/2abc/r), undef, 'a level with text stuck to it is not a level');
    is(Heavy::Probe::parse_notify(fx('real_notifyutil_0.txt') =~ s/0/2  /r), 2, 'a level with trailing blanks is one');
    is(Heavy::Probe::parse_notify(''), undef, 'empty output is not a level');
    is(Heavy::Probe::parse_notify("some.other.name 2\n"), undef, 'a level of another name is not the thermal level');
    is(Heavy::Probe::thermal_name($_), (qw(nominal moderate heavy trapping sleeping))[$_], "level $_ has its name") for 0 .. 4;

    my %want = (
        'real_pmset_batt_ac.txt'              => ['ac', 80],
        'pmset_batt_battery_69.txt'           => ['battery', 69],
        'pmset_batt_battery_20.txt'           => ['battery', 20],
        'pmset_batt_battery_15.txt'           => ['battery', 15],
        'pmset_batt_battery_noestimate.txt'   => ['battery', 69],
        'pmset_batt_charging_69.txt'          => ['charging', 69],
        'pmset_batt_finishing_99.txt'         => ['charging', 99],
        'pmset_batt_charged_100.txt'          => ['ac', 100],
        'pmset_batt_ac_0.txt'                 => ['ac', 0],
        'pmset_batt_desktop.txt'              => ['ac', undef],
        'pmset_batt_ups.txt'                  => ['ac', 100],
        'pmset_batt_pct_150.txt'              => ['battery', undef],
        'pmset_batt_battery_absent.txt'       => ['battery', undef],
        'pmset_batt_battery_nobatteryline.txt' => ['battery', undef],
    );
    for my $f (sort keys %want) {
        my $b = Heavy::Probe::parse_batt(fx($f));
        is($b ? "$b->{power}/" . ($b->{pct} // 'none') : 'undef', "$want{$f}[0]/" . ($want{$f}[1] // 'none'), "pmset -g batt, $f");
    }
    is(Heavy::Probe::parse_batt(fx('pmset_batt_battery_69.txt') =~ s/discharging/charging/r)->{power}, 'battery', 'the source line decides: "Battery Power" with a charging battery line is still battery');
    for my $f ('pmset_batt_unknown_source.txt', 'pmset_batt_garbage.txt', 'empty.txt') {
        is(Heavy::Probe::parse_batt(fx($f)), undef, "pmset -g batt that says nothing usable ($f) is not a power state");
    }
    is(Heavy::Probe::parse_pmset_g(fx('real_pmset_g.txt'))->{low_power}, 0, 'real pmset -g: low power mode off');
    is(Heavy::Probe::parse_pmset_g(fx('pmset_g_lpm_on.txt'))->{low_power}, 1, 'pmset -g: low power mode on');
    is(Heavy::Probe::parse_pmset_g(fx('pmset_g_lpm_on.txt') =~ s/lowpowermode(\s+)1/lowpowermode${1}2/r), undef, 'pmset -g: a lowpowermode of 2 is not a state heavy knows (the probe fails, low power mode is ignored)');
    is(Heavy::Probe::parse_pmset_g(fx('pmset_g_lpm_on.txt') =~ s/lowpowermode(\s+)1/lowpowermode${1}on/r), undef, '... nor a word');
    is(Heavy::Probe::parse_pmset_g(fx('pmset_g_lpm_on.txt') =~ s/lowpowermode(\s+)1/lowpowermode${1}0/r)->{low_power}, 0, '... but a 0 is off');
    is(Heavy::Probe::parse_pmset_g(fx('pmset_g_no_lpm_line.txt'))->{low_power}, 0, 'pmset -g of a machine without the setting: off');
    is(Heavy::Probe::parse_pmset_g(fx('pmset_batt_garbage.txt')), undef, 'pmset -g that is not a settings table is not');
    is(Heavy::Probe::parse_pmset_g(''), undef, 'empty pmset -g is not');
    my $t = Heavy::Probe::parse_therm(fx('real_pmset_therm.txt'));
    is($t->{recorded}, 0, 'real pmset -g therm: nothing recorded (Apple Silicon)');
    $t = Heavy::Probe::parse_therm(fx('pmset_therm_recorded.txt'));
    is("$t->{recorded} $t->{speed_limit}", '1 75', 'pmset -g therm with a recorded limit: the speed limit');
    is(Heavy::Probe::parse_therm('nothing'), undef, 'pmset -g therm of a form nobody expected is not read');
}

# --- the swap-out rate from two readings -------------------------------------------------------------------------------------------
{
    my @t = (
        # base counter, base time, counter, time, rate
        [0, 100, 500, 105, 100], [1000, 100, 1000, 105, 0], [0, 100, 500, 100.5, 1000], [0, 100, 500, 100.4, 1250],
        [0, 0, 500, 0.4, 1250], [0, 100, 500, 100.39, undef], [0, 100, 500, 100, undef], [0, 100, 500, 99, undef], [0, 100, 12000, 220, 100], [0, 100, 500, 220.1, undef],
        [500, 100, 100, 105, undef], [4294967295, 100, 5, 105, undef], [undef, 100, 5, 105, undef], [0, undef, 5, 105, undef], [0, 100, undef, 105, undef],
    );
    for my $c (@t) {
        my ($n0, $m0, $n1, $m1, $want) = @$c;
        my $r = Heavy::Probe::swap_rate($n0, $m0, $n1, $m1);
        is(defined $r ? sprintf('%g', $r) : undef, defined $want ? sprintf('%g', $want) : undef,
            'swap-out rate from ' . join(' ', map { $_ // 'undef' } @$c[0 .. 3]));
    }
}

# --- a snapshot: one batch of probes, cached --------------------------------------------------------------------------------------
sub sysctl_with { my ($counter, $load) = @_; my $t = fx('real_sysctl_batch.txt'); $t =~ s/(swapouts_total: )\d+/$1$counter/; $t =~ s/\{ [\d.]+/{ $load/ if defined $load; my $f = "$T/sysctl.$counter"; open my $h, '>', $f or die; print $h $t; close $h; return $f }
{
    my $dir = "$T/cache";
    mkdir $dir, 0700;
    serve();
    configure(ttl => 5);
    reset_calls();
    my $s = Heavy::Probe::snapshot(dir => $dir, now => [1000, 500]);
    is(join(' ', map { ncalls($_) } qw(sysctl vm_stat notifyutil pmset)), '1 1 1 2', 'a cold snapshot runs each command once (pmset twice: batt and the settings)');
    is("$s->{load1} $s->{load5} $s->{load15}", '4.60 4.79 4.42', 'the snapshot has the load averages');
    is($s->{pressure}, 1, '... the pressure level');
    is($s->{swap_used}, '1219.44', '... the swap in use');
    is($s->{swapouts}, 13372566, '... the swap-out counter');
    is($s->{memsize}, 34359738368, '... the memory size');
    is($s->{mem_level}, 75, '... the kernel level');
    is(sprintf('%.1f', $s->{mem_pct}), sprintf('%.1f', 100 * (719493 - 1199 + 215228 + 282438) / 2097152), '... the memory in use');
    is($s->{thermal}, 0, '... the thermal level');
    is("$s->{power} $s->{battery_pct} $s->{low_power}", 'ac 80 0', '... the power state');
    is(scalar @{ $s->{errors} }, 0, '... and no failure');
    is($s->{swap_rate}, undef, 'the first snapshot has no swap-out rate (one reading, no cold wait asked for)');
    is(mode("$dir/probe"), '0600', 'the cache file is 0600');
    is(join(',', grep { !/^probe\z/ } map { s{.*/}{}r } glob("$dir/*")), '', 'no temporary file is left in the directory');

    reset_calls();
    my $s2 = Heavy::Probe::snapshot(dir => $dir, now => [1003, 503]);
    is(scalar(calls()), 0, 'a second snapshot 3 s later, inside the 5 s of the cache, runs no command');
    is($s2->{load1} . $s2->{thermal}, '4.600', '... and has the same figures');
    is($s2->{from}, 'cache', '... said to come from the cache');

    $ENV{STUB_SYSCTL} = sysctl_with(13372566 + 500);
    reset_calls();
    my $s3 = Heavy::Probe::snapshot(dir => $dir, now => [1006, 506]);
    is(join(' ', map { ncalls($_) } qw(sysctl vm_stat notifyutil pmset)), '1 1 1 0', 'after 6 s the 5-second probes run again and the 60-second ones do not');
    is($s3->{swap_rate}, 83.3, 'the rate is the difference of the counters over the time (500 in 6 s)');
    is("$s3->{power} $s3->{battery_pct}", 'ac 80', 'the power state is the cached one');

    $ENV{STUB_SYSCTL} = sysctl_with(13372566 + 500 + 2500);
    reset_calls();
    my $s4 = Heavy::Probe::snapshot(dir => $dir, now => [1066, 566]);
    is(join(' ', map { ncalls($_) } qw(sysctl vm_stat notifyutil pmset)), '1 1 1 2', 'after 60 s everything is read again');
    is($s4->{swap_rate}, 41.7, '... and the rate is over the interval since the last reading (2500 in 60 s)');

    reset_calls();
    Heavy::Probe::snapshot(dir => $dir, now => [1067, 567], force => 1);
    is(ncalls('sysctl'), 1, 'force reads again whatever the age of the cache');

    reset_calls();
    my $up = Heavy::Probe::snapshot(dir => $dir, now => [1070, 100]);
    is(ncalls('sysctl'), 1, 'a cache from a clock that is ahead (a reboot) is not trusted');
    is($up->{swap_rate}, undef, '... and gives no rate');

    # the cold second reading
    unlink "$dir/probe";
    $ENV{STUB_SYSCTL} = sysctl_with(1000);
    reset_calls();
    my $c0 = Heavy::Probe::snapshot(dir => $dir, now => [2000, 900], cold_wait => 0);
    is(join(' ', calls()), join(' ', 'sysctl vm.loadavg kern.memorystatus_vm_pressure_level vm.swapusage vm.compressor.swapper.swapouts_total hw.memsize kern.memorystatus_level', 'vm_stat ', 'notifyutil -g com.apple.system.thermalpressurelevel', 'pmset -g batt', 'pmset -g', 'sysctl vm.compressor.swapper.swapouts_total'),
        'with nothing to compare to, a second reading of the counter alone is made (cold_wait given)');
    is($c0->{swap_rate}, undef, '... and a reading taken at once gives no rate');
    unlink "$dir/probe";
    reset_calls();
    Heavy::Probe::snapshot(dir => $dir, now => [2000, 900]);
    is(ncalls('sysctl'), 1, 'without a cold_wait there is no second reading');

    # a rate needs a baseline no older than 120 s
    unlink "$dir/probe";
    Heavy::Probe::snapshot(dir => $dir, now => [3000, 1000]);
    $ENV{STUB_SYSCTL} = sysctl_with(1600);
    my $old = Heavy::Probe::snapshot(dir => $dir, now => [3200, 1200]);
    is($old->{swap_rate}, undef, 'a baseline 200 s old gives no rate');
    $ENV{STUB_SYSCTL} = sysctl_with(1700);
    my $new = Heavy::Probe::snapshot(dir => $dir, now => [3205, 1205]);
    is($new->{swap_rate}, 20, '... and the reading it made is the new baseline');

    # back to back refreshes keep the longer baseline
    configure(ttl => 0);
    $ENV{STUB_SYSCTL} = sysctl_with(1800);
    my $b1 = Heavy::Probe::snapshot(dir => $dir, now => [3210, 1210]);
    is($b1->{swap_rate}, 20, 'a refresh 5 s later: 100 in 5 s');
    $ENV{STUB_SYSCTL} = sysctl_with(1810);
    my $b2 = Heavy::Probe::snapshot(dir => $dir, now => [3210.2, 1210.2]);
    is($b2->{swap_rate}, 20, 'a refresh 0.2 s later keeps the rate it had (too short an interval to divide by)');
    $ENV{STUB_SYSCTL} = sysctl_with(1900);
    my $b3 = Heavy::Probe::snapshot(dir => $dir, now => [3215, 1215]);
    is($b3->{swap_rate}, 20, 'and the next one divides over the interval from the last baseline (100 in 5 s)');
    configure(ttl => 5);
}

# --- the cache is not trusted ----------------------------------------------------------------------------------------------------------
{
    my $dir = "$T/cache2";
    mkdir $dir, 0700;
    serve();
    configure(ttl => 5);
    Heavy::Probe::snapshot(dir => $dir, now => [1000, 500]);
    my $good = slurp("$dir/probe");
    for my $case (['garbage', "this is not a snapshot\n"], ['empty', ''], ['huge', "load1=1\n" x 100000], ['a number that is not one', $good =~ s/^load1=.*/load1=lots/mr],
                  ['a negative level', $good =~ s/^thermal=.*/thermal=-3/mr], ['a thermal level of 9', $good =~ s/^thermal=.*/thermal=9/mr],
                  ['a power word of its own', $good =~ s/^power=.*/power=asleep/mr], ['a percentage of 500', $good =~ s/^battery_pct=.*/battery_pct=500/mr],
                  ['control characters', "load1=1\x1b[31m\n"], ['no time', $good =~ s/^mono=.*\n//mr]) {
        open my $h, '>', "$dir/probe" or die; print $h $case->[1]; close $h;
        reset_calls();
        my $s = Heavy::Probe::snapshot(dir => $dir, now => [1001, 501]);
        is(ncalls('sysctl'), 1, "a cache that is $case->[0] is read again from the machine");
        is($s->{load1}, '4.60', "... and the figures are the machine's, not the file's ($case->[0])");
    }
    unlink "$dir/probe";
    symlink "$T/elsewhere", "$dir/probe";
    reset_calls();
    Heavy::Probe::snapshot(dir => $dir, now => [1002, 502]);
    ok(!-e "$T/elsewhere", 'a symbolic link where the cache goes is not written through');
    unlink "$dir/probe";
    Heavy::Probe::snapshot(dir => $dir, now => [1003, 503], write => 0);
    ok(!-e "$dir/probe", 'write => 0 (the doctor, which changes nothing) leaves no cache');
    Heavy::Probe::snapshot(dir => "$T/no-such-dir", now => [1003, 503]);
    ok(!-e "$T/no-such-dir", 'a missing directory is not made: no cache, and no failure');
    my $s = Heavy::Probe::snapshot(dir => $dir, now => [1004, 504]);
    is($s->{load1}, '4.60', 'a snapshot works with no cache at all');

    # many processes refreshing at once leave a file that parses
    unlink "$dir/probe";
    my @pid;
    for my $i (1 .. 8) {
        my $p = fork // die;
        if (!$p) { Heavy::Probe::snapshot(dir => $dir, now => [1010, 510], force => 1) for 1 .. 5; POSIX::_exit(0) }
        push @pid, $p;
    }
    waitpid $_, 0 for @pid;
    reset_calls();
    my $after = Heavy::Probe::snapshot(dir => $dir, now => [1011, 511]);
    is($after->{from}, 'cache', '8 processes refreshing at once leave a cache that is read');
    is(join(',', grep { !/^probe\z/ } map { s{.*/}{}r } glob("$dir/*")), '', '... and no temporary file');
}

# --- a probe that fails switches off its own gate and nothing else ------------------------------------------------------------------------
{
    # per source: the stub that serves it, what is then missing (figures), and the probes named as failed
    my %src = (
        SYSCTL     => ['sysctl',     'load1 pressure swap_used swapouts memsize mem_level mem_pct', 'load pressure memory swap'],
        VM_STAT    => ['vm_stat',    'mem_pct',                                                    'memory'],
        NOTIFYUTIL => ['notifyutil', 'thermal',                                                    'thermal'],
        PMSET_BATT => ['pmset',      'power battery_pct',                                          'power'],
        PMSET_G    => ['pmset',      'low_power',                                                  'lowpower'],
    );
    my @fig = qw(load1 pressure swap_used swapouts memsize mem_level mem_pct thermal power battery_pct low_power);
    for my $src (sort keys %src) {
        my ($stub, $gone, $errs) = @{ $src{$src} };
        for my $mode (qw(empty garbage rc hang missing)) {
            serve();
            my %bin;
            if ($mode eq 'empty') { serve($src => 'empty.txt') }
            elsif ($mode eq 'garbage') { serve($src => 'pmset_batt_garbage.txt') }
            elsif ($mode eq 'rc') { $ENV{"STUB_RC_$src"} = 1 }
            elsif ($mode eq 'hang') { $ENV{STUB_HANG} = $S{$stub} }
            elsif ($mode eq 'missing') { %bin = ($stub => "/nonexistent/$stub") }
            configure(ttl => 0, %bin);
            my ($g, $e) = ($gone, $errs);
            if ($stub eq 'pmset' && ($mode eq 'hang' || $mode eq 'missing')) { $g = 'power battery_pct low_power'; $e = 'power lowpower' }    # both calls are the one command
            ($g, $e) = ('', '') if $mode eq 'rc' && $src eq 'SYSCTL';    # sysctl exits 1 when a key is unknown and still prints the others
            my $s = Heavy::Probe::snapshot(dir => undef, now => [1000, 500]);
            my $label = "$src $mode";
            is(join(' ', @{ $s->{errors} }), $e, "$label: the probes named as failed");
            my %gone = map { $_ => 1 } split ' ', $g;
            is(join(',', grep { !$gone{$_} && !defined $s->{$_} } @fig), '', "$label: every other figure is still read");
            is(join(',', grep { $gone{$_} && defined $s->{$_} } @fig), '', "$label: and the figures of the failed probe are unknown, not zero");
            ok(!-e "$ENV{STUB_LOG}.end", "$label: and no hung command was waited for");
        }
    }
    serve();
    configure(ttl => 5);
    my $s = Heavy::Probe::snapshot(dir => undef, now => [1000, 500]);
    is(scalar @{ $s->{errors} }, 0, 'with every stub working again there is no failure');
}

# --- the whole snapshot from a file, for tests of the gates -------------------------------------------------------------------------------
{
    my $f = "$T/inject";
    open my $h, '>', $f or die;
    print $h "ts=1\nmono=1\nload1=7.5\npressure=1\nswap_used=10\nswapouts=5\nmemsize=100\nmem_level=50\nmem_pct=42.5\nmem_used=42\nmem_free=1\nmem_cached=2\nthermal=2\nswap_rate=80\npower=battery\nbattery_pct=17\nlow_power=1\nferr=-\nperr=-\n";
    close $h;
    reset_calls();
    my $s = Heavy::Probe::snapshot(file => $f, now => [9999, 9999]);
    is(scalar(calls()), 0, 'a snapshot injected from a file runs no command');
    is("$s->{load1} $s->{thermal} $s->{swap_rate} $s->{power} $s->{battery_pct} $s->{low_power}", '7.5 2 80 battery 17 1', '... and has the figures of the file');
    is($s->{from}, 'file', '... said to come from it');
    my $bad = Heavy::Probe::snapshot(file => "$T/nonexistent", now => [1, 1]);
    ok(scalar @{ $bad->{errors} } >= 1, 'a missing injected file is a failure of every probe, not a fall back to the machine');
}

# --- TTL: with a stub in use a snapshot is never reused unless the test says so ---------------------------------------------------------------
{
    Heavy::Probe::configure(%S, timeout => 60);
    is(Heavy::Probe::ttl(), 0, 'with stubbed commands the cache is not reused (a stub changes between runs)');
    Heavy::Probe::configure(%S, timeout => 60, ttl => 5);
    is(Heavy::Probe::ttl(), 5, '... unless a ttl is given');
    Heavy::Probe::configure();
    is(Heavy::Probe::ttl(), 5, 'with the real commands the cache lives 5 s');
    is(Heavy::Probe::power_ttl(), 60, '... and the power state 60 s');
}

# --- a machine without the swap-out counter in sysctl: the Swapouts line of vm_stat is the same counter -----------------------------------------------------
{
    is(Heavy::Probe::vm_swapouts(Heavy::Probe::parse_vm_stat(fx('real_vm_stat.txt'))), 13372566, 'vm_stat: the Swapouts line');
    is(Heavy::Probe::vm_swapouts(Heavy::Probe::parse_vm_stat(fx('vm_stat_no_swapouts.txt'))), undef, '... and none without it');
    is(Heavy::Probe::vm_swapouts(undef), undef, '... nor from output that is not vm_stat');
    serve(SYSCTL => 'sysctl_no_swapouts.txt');
    configure(ttl => 0);
    my $s = Heavy::Probe::snapshot(dir => undef, now => [1000, 500]);
    is($s->{swapouts}, 13372566, 'with the key missing from sysctl the counter is the one of vm_stat');
    is(join(' ', @{ $s->{errors} }), '', '... and that is no failure: the swap gate works');
    serve(SYSCTL => 'sysctl_no_swapouts.txt', VM_STAT => 'vm_stat_no_swapouts.txt');
    $s = Heavy::Probe::snapshot(dir => undef, now => [1000, 500]);
    is(join(' ', @{ $s->{errors} }), 'swap', 'with it missing from both, the swap probe fails');
    is($s->{swapouts}, undef, '... and has no counter');
    serve(SYSCTL => 'sysctl_no_swapouts.txt');
    my $dir = "$T/cache_vs";
    mkdir $dir, 0700;
    configure(ttl => 5);
    reset_calls();
    $s = Heavy::Probe::snapshot(dir => $dir, now => [1000, 500], cold_wait => 2);
    is(ncalls('vm_stat'), 2, 'the cold second reading comes from vm_stat when the key is missing');
    is($s->{swap_rate}, 0, '... and gives a rate');
    configure(ttl => 0);
    serve();
}

# --- a command that prints, closes its output and carries on; one that leaves a child holding the pipe ------------------------------------
{
    sub script { my ($name, $body) = @_; my $f = "$T/stub/$name"; mkdir "$T/stub"; open my $h, '>', $f or die; print $h "#!/bin/sh\n$body\n"; close $h; chmod 0755, $f; return $f }
    Heavy::Probe::configure(timeout => 1);
    my $closer = script('closer', "echo done; exec >&-; sleep 8; echo x >'$T/closer.end'");    # the real clock, a real second
    my ($o, $why) = Heavy::Probe::capture($closer);
    ok(!-e "$T/closer.end", 'a command that closes its output and runs on is cut off at the time limit');
    is($why, 'timed out', '... and said to have timed out, with no output taken for a figure');
    is($o, undef, '... (undef output)');

    my $pidfile = "$T/grandchild.pid";
    unlink $pidfile;
    my $leaver = script('leaver', "sleep 30 &\necho \$! >'$pidfile'\nkill -USR1 \$PPID\nexit 0");    # the stub ends at once; its child keeps the pipe open
    Heavy::Probe::configure(timeout => 60);
    ($o, $why) = Heavy::Probe::capture($leaver);
    is($why, 'timed out', 'a child that keeps the pipe open after the command ended does not hold it either: timed out');
    my ($gpid) = slurp($pidfile) =~ /(\d+)/;
    ok($gpid, '... the stub left a child');
    my $alive = 1;
    for (1 .. 20) { if (!kill 0, $gpid) { $alive = 0; last } Time::HiRes::sleep(0.1) }
    is($alive, 0, '... and the process group is killed: the child is gone');
    kill 'KILL', $gpid if $alive;

    my $fast = script('fast', 'echo ok');
    ($o, $why) = Heavy::Probe::capture($fast);
    is($o, "ok\n", 'a command that finishes is read as before');
    my $slowexit = script('slowexit', 'echo fine; exec >&-; sleep 0.3');
    ($o, $why) = Heavy::Probe::capture($slowexit);
    is($o, "fine\n", 'one that closes its output and ends within the limit is read in full');
    Heavy::Probe::configure();
}

# --- the stub variables --------------------------------------------------------------------------------------------------------------------------
{
    my %env = (HEAVY_SYSCTL => '/a', HEAVY_VM_STAT => '/b', HEAVY_NOTIFYUTIL => '/c', HEAVY_PMSET => '/d', HEAVY_PROBE_FILE => '/e', HEAVY_PROBE_TTL => '3', HEAVY_PROBE_TIMEOUT => '1.5', HEAVY_OSASCRIPT => '/f', HOME => '/h');
    my @names = Heavy::Probe::take_env(\%env);
    is(join(' ', sort @names), 'HEAVY_NOTIFYUTIL HEAVY_OSASCRIPT HEAVY_PMSET HEAVY_PROBE_FILE HEAVY_PROBE_TIMEOUT HEAVY_PROBE_TTL HEAVY_SYSCTL HEAVY_VM_STAT', 'take_env names the settings it took (for the log\'s overrides)');
    is(join(' ', sort keys %env), 'HOME', '... and takes them out of the environment (they are not passed on to a job)');
    is(Heavy::Probe::ttl(), 3, '... the ttl is the one given');
    Heavy::Probe::configure();
}
done();
