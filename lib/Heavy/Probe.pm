# Heavy::Probe: what the machine says about itself, read once and shared (docs/design/machine-probes.md sections 1 to 5).
# Load, memory pressure, memory in use, swap and its swap-out counter, thermal pressure, the power source, the battery's charge and
# low power mode: one `snapshot` per poll, kept in HEAVY_DIR/probe so that the next reader (a waiting job, `heavy --status`, `heavy
# doctor`) reuses it while it is young. Core Perl only. bin/heavy loads it for the queue (its gates need it), `heavy doctor` for the
# probes line; the guard's fast path never does.
#
#   Heavy::Probe::snapshot(dir => HEAVY_DIR, [now => [epoch, monotonic], force => 1, write => 0, cold_wait => SECONDS, file => PATH])
#       a hashref of figures (undef where a probe failed), `errors` (the probes that failed: load pressure memory swap thermal power
#       lowpower), and `from` (cache, live or file). The 5-second figures (load, pressure, memory, swap, swapouts, thermal) and the
#       60-second ones (power, battery_pct, low_power) are read when the cache is older than that. The swap-out RATE comes from two
#       readings of the counter (swap_rate): the one in the cache and this one. With none to compare to, `cold_wait` takes a second
#       reading that long after the first (0 = at once); without it there is no rate yet, and that is not a failure.
#   Heavy::Probe::configure(sysctl => PATH, vm_stat => ..., notifyutil => ..., pmset => ..., osascript => ..., timeout => S, ttl => S, file => PATH)
#       the stubs of the tests; take_env(\%ENV) reads them from HEAVY_SYSCTL, HEAVY_VM_STAT, HEAVY_NOTIFYUTIL, HEAVY_PMSET,
#       HEAVY_OSASCRIPT, HEAVY_PROBE_FILE, HEAVY_PROBE_TTL and HEAVY_PROBE_TIMEOUT, takes them out of the environment (a job does not
#       inherit them) and returns their names. A stubbed command is never served from the cache unless HEAVY_PROBE_TTL says so: the
#       tests change what a stub prints between two runs.
#   The parse_* functions turn the text of one command into a figure, or undef; a text that is not the expected form is never taken
#   for a number (a decimal comma is not read as its integer part, a vm_stat without a field the formula needs is not read as 0).
#
# Every command runs with LC_ALL=C, under a time limit (2 s; HEAVY_PROBE_TIMEOUT), with its output capped at 1 MiB, in a process group
# of its own that is killed when the limit fires. A probe that fails leaves its figures undef and names itself in `errors`: its gate is
# off, the others still work (heavy-v2.md 5.1). The cache is 0600, written to a temporary file and renamed; one that is not ours, not a
# regular file, too big, or not the expected form is ignored, never believed.
package Heavy::Probe;
use strict;
use warnings;
use POSIX ();
use Time::HiRes ();
use Heavy::Fs;

my $MAX_OUTPUT = 1048576;
my $MIN_DT = 0.4;      # the shortest interval a swap-out rate is divided over (the second reading of a cold start is 0.5 s later)
my $MAX_DT = 120;      # a baseline older than this says nothing about now
my $CACHE_MAX = 4096;
my @SYSCTL_KEYS = qw(vm.loadavg kern.memorystatus_vm_pressure_level vm.swapusage vm.compressor.swapper.swapouts_total hw.memsize kern.memorystatus_level);
my $NOTIFY_NAME = 'com.apple.system.thermalpressurelevel';
my @NAMES = qw(load pressure memory swap thermal power lowpower);    # the probes, in the order they are reported
my @THERMAL = qw(nominal moderate heavy trapping sleeping);

my (%BIN, %CFG, $stubbed);
sub configure {
    my (%o) = @_;
    %BIN = (sysctl => '/usr/sbin/sysctl', vm_stat => '/usr/bin/vm_stat', notifyutil => '/usr/bin/notifyutil', pmset => '/usr/bin/pmset', osascript => '/usr/bin/osascript');
    $stubbed = 0;
    for my $k (keys %BIN) {
        next unless defined $o{$k};
        $BIN{$k} = $o{$k};
        $stubbed = 1 unless $k eq 'osascript';
    }
    %CFG = (timeout => $o{timeout} // 2, ttl => $o{ttl}, file => $o{file});
}
configure();

sub take_env {
    my ($env, $sysctl) = @_;    # $sysctl: HEAVY_SYSCTL, when the caller took it out of the environment already
    my %map = (HEAVY_SYSCTL => 'sysctl', HEAVY_VM_STAT => 'vm_stat', HEAVY_NOTIFYUTIL => 'notifyutil', HEAVY_PMSET => 'pmset', HEAVY_OSASCRIPT => 'osascript');
    my %o;
    my @taken;
    if (defined $sysctl) { $o{sysctl} = $sysctl; push @taken, 'HEAVY_SYSCTL' }
    for my $name (sort keys %map) {
        next unless exists $env->{$name};
        $o{ $map{$name} } = delete $env->{$name};
        push @taken, $name;
    }
    for my $name (qw(HEAVY_PROBE_FILE HEAVY_PROBE_TTL HEAVY_PROBE_TIMEOUT)) {
        next unless exists $env->{$name};
        my $v = delete $env->{$name};
        push @taken, $name;
        if ($name eq 'HEAVY_PROBE_FILE') { $o{file} = $v; next }
        die "heavy: $name must be a number of seconds\n" unless defined $v && $v =~ /^\d+(?:\.\d+)?\z/;
        $o{ $name eq 'HEAVY_PROBE_TTL' ? 'ttl' : 'timeout' } = $v;
    }
    configure(%o);
    return @taken;
}

sub ttl { return defined $CFG{ttl} ? $CFG{ttl} : $stubbed ? 0 : 5 }
sub power_ttl { return defined $CFG{ttl} ? 12 * $CFG{ttl} : $stubbed ? 0 : 60 }
sub stubbed { return $stubbed }
sub binary { return $BIN{ $_[0] } }

# The clocks: wall time and the monotonic clock (every process since boot shares it; a reboot starts it again), or the test's.
sub clock {
    my $t = Heavy::Fs::test_now();
    return ($t, $t) if defined $t;
    return (Time::HiRes::time(), Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()));
}

# --- running a command -----------------------------------------------------------------------------------------------------------------
# (output, exit status), or (undef, why) when it could not run, did not finish in time, or printed too much.
sub capture {
    my ($cmd, @args) = @_;
    pipe(my $r, my $w) or return (undef, "pipe: $!");
    my $pid = fork;
    return (undef, "fork: $!") unless defined $pid;
    if (!$pid) {
        close $r;
        setpgrp(0, 0);
        open STDIN, '<', '/dev/null';
        open STDERR, '>', '/dev/null';
        open STDOUT, '>&', $w or POSIX::_exit(126);
        $ENV{LC_ALL} = 'C';
        { no warnings 'exec'; exec { $cmd } $cmd, @args; }
        POSIX::_exit(127);
    }
    close $w;
    my $deadline = Time::HiRes::time() + $CFG{timeout};
    my ($out, $why) = ('', undef);
    my $rin = '';
    vec($rin, fileno($r), 1) = 1;
    while (1) {
        my $left = $deadline - Time::HiRes::time();
        if ($left <= 0) { $why = 'timed out'; last }
        my $n = select(my $rout = $rin, undef, undef, $left);
        if ($n < 0) { next if $!{EINTR}; $why = "select: $!"; last }
        if ($n == 0) { $why = 'timed out'; last }
        my $got = sysread($r, my $buf, 65536);
        if (!defined $got) { next if $!{EINTR} || $!{EAGAIN}; $why = "read: $!"; last }
        last if $got == 0;
        $out .= $buf;
        if (length $out > $MAX_OUTPUT) { $why = 'printed too much'; last }
    }
    # EOF is not the end of the command (it may have closed its output and carried on): wait for it, but only until the deadline
    my ($status, $done);
    my $nap = 0.0005;
    while (!defined $why) {
        my $w = waitpid($pid, POSIX::WNOHANG());
        if ($w == $pid) { ($status, $done) = ($?, 1); last }
        if ($w == -1 && !$!{EINTR}) { $why = "waitpid: $!"; last }
        if (Time::HiRes::time() >= $deadline) { $why = 'timed out'; last }
        Time::HiRes::sleep($nap);
        $nap = 0.02 if ($nap *= 2) > 0.02;
    }
    if (defined $why) { kill 'KILL', -$pid; kill 'KILL', $pid }
    close $r;
    if (!$done) { 1 while waitpid($pid, 0) == -1 && $!{EINTR} }
    return (undef, $why) if defined $why;
    return ($out, $status >> 8) if !($status & 127);
    return (undef, 'killed by a signal');
}
# The output of a command that exited 0, else undef.
sub run {
    my ($name, @args) = @_;
    my ($out, $rc) = capture($BIN{$name}, @args);
    return defined $out && $rc == 0 ? $out : undef;
}

# --- parsing: the text of one command to a figure ----------------------------------------------------------------------------------------
# `sysctl KEY...`: key => value. A key the machine does not have is simply missing (sysctl prints an error for it and exits 1, and
# still prints the others).
sub parse_sysctl {
    my ($text) = @_;
    my %v;
    for (split /\n/, $text // '') { $v{$1} = $2 if /^([\w.]+): (.*?)\s*\z/ }
    return \%v;
}
# The load averages of 1, 5 and 15 minutes, all three or none ("{ 4.60 4.79 4.42 }").
sub loadavg { return ($_[0]{'vm.loadavg'} // '') =~ /^\{\s*(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s*\}\z/ }
sub load1 { my ($l) = loadavg($_[0]); return $l }
sub pressure_level { my $p = $_[0]{'kern.memorystatus_vm_pressure_level'}; return defined $p && $p =~ /^\d{1,3}\z/ ? $p + 0 : undef }
sub swap_used_mb { my ($u) = ($_[0]{'vm.swapusage'} // '') =~ /\bused = (\d+(?:\.\d+)?)M(?:\s|\z)/; return $u }
sub swapouts { my $n = $_[0]{'vm.compressor.swapper.swapouts_total'}; return defined $n && $n =~ /^\d{1,19}\z/ ? $n + 0 : undef }
# The counter's other source, for a machine whose sysctl does not have the key: the "Swapouts" line of vm_stat is the same counter.
sub vm_swapouts { my $vm = $_[0]; my $n = $vm && $vm->{n}{Swapouts}; return defined $n && $n =~ /^\d{1,19}\z/ ? $n + 0 : undef }
sub memsize { my $n = $_[0]{'hw.memsize'}; return defined $n && $n =~ /^[1-9]\d{0,18}\z/ ? $n + 0 : undef }
sub mem_level { my $n = $_[0]{'kern.memorystatus_level'}; return defined $n && $n =~ /^\d{1,3}\z/ && $n <= 100 ? $n + 0 : undef }
# The kernel's own judgement: 1 normal, 2 warn, 4 critical.
sub pressure_name { return { 1 => 'normal', 2 => 'warn', 4 => 'critical' }->{ $_[0] } // "level $_[0]" }
sub thermal_name { return $THERMAL[ $_[0] ] // "level $_[0]" }

# `vm_stat`: { page => bytes, n => { 'Pages free' => count, ... } }, or undef.
sub parse_vm_stat {
    my ($t) = @_;
    return undef unless defined $t;
    my ($page) = $t =~ /page size of (\d+) bytes/ or return undef;
    return undef unless $page >= 512 && $page <= 1048576;
    my %n;
    $n{$1} = $2 while $t =~ /^"?([^:"\n]+)"?:\s+(\d+)\.[ \t]*$/mg;
    return %n ? { page => $page, n => \%n } : undef;
}
# Memory as Activity Monitor counts it, from vm_stat and the memory size:
#   used      = (anonymous - purgeable) + wired + occupied by the compressor
#   available = total - used
#   free      = free + speculative pages: near zero on macOS by design, a figure that means nothing
#   cached    = file-backed + purgeable (reclaimable, so NOT used)
# memory_pressure's "free %" (kern.memorystatus_level) counts the cache as free and reads far rosier. A field the sum needs and the
# output lacks makes the whole figure unknown: a missing "wired" must not read as a machine with 7 GB more room. Purgeable is 0 when
# the machine does not report it (nothing to subtract). A figure of more than twice the memory is a misread, not a figure.
sub memory {
    my ($vm, $total) = @_;
    return undef unless $vm && defined $total && $total =~ /^[1-9]\d*\z/;
    my $n = $vm->{n};
    return undef if grep { !exists $n->{$_} } 'Anonymous pages', 'Pages wired down', 'Pages occupied by compressor';
    my $p = sub { ($n->{ $_[0] } // 0) * $vm->{page} };
    my $used = $p->('Anonymous pages') - $p->('Pages purgeable') + $p->('Pages wired down') + $p->('Pages occupied by compressor');
    return undef if $used < 0 || $used > 2 * $total;
    return {
        used => $used, total => $total, pct => 100 * $used / $total, available => $used >= $total ? 0 : $total - $used,
        free => $p->('Pages free') + $p->('Pages speculative'), cached => $p->('File-backed pages') + $p->('Pages purgeable'),
    };
}

# `notifyutil -g com.apple.system.thermalpressurelevel`: 0 nominal, 1 moderate, 2 heavy, 3 trapping, 4 sleeping (OSThermalNotification.h).
sub parse_notify {
    my ($t) = @_;
    my ($n) = ($t // '') =~ /^\Q$NOTIFY_NAME\E (\d+)[ \t]*$/m;
    return defined $n && $n <= 4 ? $n + 0 : undef;
}
# `pmset -g batt`: { power => battery | ac | charging, pct => 0..100 or undef (no battery, or no figure) }, or undef. The source line
# says which power the machine draws; a UPS counts as AC. The battery's line gives the charge and whether AC is charging it.
sub parse_batt {
    my ($t) = @_;
    my ($src) = ($t // '') =~ /^Now drawing from '([^'\n]*)'/m or return undef;
    my $power = $src eq 'Battery Power' ? 'battery' : $src eq 'AC Power' || $src eq 'UPS Power' ? 'ac' : return undef;
    my ($pct, $state);
    if ($t =~ /^[ \t]*-[^\n]*?\b(\d{1,3})%;[ \t]*([^\n]*)/m) { ($pct, $state) = ($1, $2) }
    $pct = undef if defined $pct && $pct > 100;
    $power = 'charging' if $power eq 'ac' && defined $state && $state =~ /^(?:charging|finishing charge)\b/;
    return { power => $power, pct => $pct };
}
# `pmset -g`: { low_power => 0 or 1 }, or undef when it is not a settings table. A machine without the setting prints no line: off.
sub parse_pmset_g {
    my ($t) = @_;
    return undef unless defined $t && $t =~ /^Currently in use:/m;
    my ($v) = $t =~ /^[ \t]*lowpowermode[ \t]+(\S+)/m;
    return undef if defined $v && $v !~ /^[01]\z/;    # a value heavy does not know is not guessed at
    return { low_power => $v ? 1 : 0 };
}
# `pmset -g therm`: what the machine has recorded, for `heavy doctor` (Apple Silicon records nothing).
sub parse_therm {
    my ($t) = @_;
    return { recorded => 0 } if defined $t && $t =~ /No thermal warning level has been recorded/;
    my %v;
    $v{ { CPU_Speed_Limit => 'speed_limit', CPU_Scheduler_Limit => 'scheduler_limit', CPU_Available_CPUs => 'available_cpus' }->{$1} } = $2
        while defined $t && $t =~ /^(CPU_Speed_Limit|CPU_Scheduler_Limit|CPU_Available_CPUs)[ \t]*=[ \t]*(\d+)/mg;
    return %v ? { recorded => 1, %v } : undef;
}

# --- the swap-out rate ----------------------------------------------------------------------------------------------------------------------
# Swap-outs per second between two readings of the counter, or undef when they cannot be compared: an interval under 0.4 s or over
# 120 s (equal or reversed times too: a reboot, a clock step), a counter that went down (a reset or a wrap), a reading missing. The
# counter's unit (pages or compressor segments) is not documented, so it is only ever used as a rate.
sub swap_rate {
    my ($n0, $m0, $n1, $m1) = @_;
    return undef unless defined $n0 && defined $m0 && defined $n1 && defined $m1;
    my $dt = $m1 - $m0;
    return undef if $dt < $MIN_DT || $dt > $MAX_DT || $n1 < $n0;
    return ($n1 - $n0) / $dt;
}

# --- the snapshot --------------------------------------------------------------------------------------------------------------------------------
my @FAST = qw(load1 load5 load15 pressure swap_used swapouts memsize mem_level mem_used mem_cached mem_free mem_pct mem_available thermal);
my @POWER = qw(power battery_pct low_power);
my %NUM = map { $_ => 1 } qw(ts mono pts pmono load1 load5 load15 pressure swap_used swapouts memsize mem_level mem_used mem_cached mem_free mem_pct mem_available swap_rate rb_n rb_mono);

sub read_fast {
    my %s;
    my ($txt) = capture($BIN{sysctl}, @SYSCTL_KEYS);    # exit status 1 when a key is unknown, and the others are printed all the same
    my $v = parse_sysctl($txt);
    @s{qw(load1 load5 load15)} = loadavg($v);
    @s{qw(pressure swap_used swapouts memsize mem_level)} = (pressure_level($v), swap_used_mb($v), swapouts($v), memsize($v), mem_level($v));
    my $vm = parse_vm_stat(run('vm_stat'));
    $s{swapouts} //= vm_swapouts($vm);
    my $m = memory($vm, $s{memsize});
    @s{qw(mem_used mem_cached mem_free mem_pct mem_available)} = $m ? @$m{qw(used cached free pct available)} : ();
    $s{thermal} = parse_notify(run('notifyutil', '-g', $NOTIFY_NAME));
    my %bad = (load => !defined $s{load1}, pressure => !defined $s{pressure}, memory => !defined $s{mem_pct},
        swap => !defined $s{swap_used} || !defined $s{swapouts}, thermal => !defined $s{thermal});
    $s{swapouts} = undef if $bad{swap};    # a failed probe leaves no figure behind, not even the half that did read
    return (\%s, [grep { $bad{$_} } @NAMES]);
}
sub read_power {
    my %s;
    my $b = parse_batt(run('pmset', '-g', 'batt'));
    @s{qw(power battery_pct)} = ($b->{power}, $b->{pct}) if $b;
    my $g = parse_pmset_g(run('pmset', '-g'));
    $s{low_power} = $g->{low_power} if $g;
    return (\%s, [grep { $_ eq 'power' ? !defined $s{power} : !defined $s{low_power} } qw(power lowpower)]);
}

sub snapshot {
    my (%o) = @_;
    my $file = exists $o{file} ? $o{file} : $CFG{file};
    return file_snapshot($file) if defined $file;
    my ($ts, $mono) = $o{now} ? @{ $o{now} } : clock();
    my $path = defined $o{dir} ? "$o{dir}/probe" : undef;
    my $old = defined $path ? read_cache($path) : undef;
    my $ttl = exists $o{ttl} ? $o{ttl} : ttl();
    my $pttl = power_ttl();
    my $fast_ok = !$o{force} && $old && $old->{mono} <= $mono && $mono - $old->{mono} < $ttl;
    my $power_ok = $old && defined $old->{pmono} && $old->{pmono} <= $mono && $mono - $old->{pmono} < $pttl;
    my (%s, @ferr, @perr);
    my $reboot = $old && $old->{mono} > $mono;    # the clock is behind the cache's: not the same boot, nothing in it is comparable
    $old = undef if $reboot;
    if ($fast_ok) {
        @s{@FAST, qw(ts mono swap_rate rb_n rb_mono)} = @$old{@FAST, qw(ts mono swap_rate rb_n rb_mono)};
        @ferr = @{ $old->{ferr} };
        $s{from} = 'cache';
    } else {
        my ($f, $e) = read_fast();
        %s = (%$f, ts => $ts, mono => $mono);
        @ferr = @$e;
        $s{from} = 'live';
        # the rate: this reading of the counter against the baseline the cache holds
        my ($n, $m) = ($s{swapouts}, $mono);
        my ($rate, $rb_n, $rb_mono) = (undef, $n, $m);
        if (defined $n) {
            if ($old && defined $old->{rb_n} && defined $old->{rb_mono}) {
                my $dt = $m - $old->{rb_mono};
                if ($dt >= 0 && $dt < $MIN_DT) { ($rate, $rb_n, $rb_mono) = ($old->{swap_rate}, $old->{rb_n}, $old->{rb_mono}) }    # too short to divide by: keep the older baseline and what it said
                else { $rate = swap_rate($old->{rb_n}, $old->{rb_mono}, $n, $m) }
            }
        } elsif ($old) { ($rb_n, $rb_mono) = ($old->{rb_n}, $old->{rb_mono}) }
        @s{qw(swap_rate rb_n rb_mono)} = ($rate, $rb_n, $rb_mono);
    }
    if ($power_ok) {
        @s{@POWER, qw(pts pmono)} = @$old{@POWER, qw(pts pmono)};
        @perr = @{ $old->{perr} };
    } else {
        my ($p, $e) = read_power();
        @s{@POWER} = @$p{@POWER};
        @s{qw(pts pmono)} = ($ts, $mono);
        @perr = @$e;
    }
    # nothing to compare the counter to: a second reading a moment later (the one sleep of a cold start, paid once, not per poll)
    if (!$fast_ok && defined $o{cold_wait} && defined $s{swapouts} && !defined $s{swap_rate} && $s{rb_n} == $s{swapouts} && $s{rb_mono} == $mono) {
        my $test_clock = $o{now};    # a clock given by the caller (a test's) does not run while we sleep
        Time::HiRes::sleep($o{cold_wait}) if $o{cold_wait} > 0 && !$test_clock;
        my $m2 = $test_clock ? $mono + $o{cold_wait} : (clock())[1];
        my $n2 = swapouts(parse_sysctl((capture($BIN{sysctl}, 'vm.compressor.swapper.swapouts_total'))[0])) // vm_swapouts(parse_vm_stat(run('vm_stat')));
        $s{swap_rate} = swap_rate($s{swapouts}, $mono, $n2, $m2);
    }
    $s{swap_rate} = 0 + sprintf('%.1f', $s{swap_rate}) if defined $s{swap_rate};
    $s{errors} = [grep { my $e = $_; grep { $_ eq $e } @ferr, @perr } @NAMES];
    $s{ferr} = \@ferr;
    $s{perr} = \@perr;
    my $write = exists $o{write} ? $o{write} : 1;
    write_cache($path, \%s) if $write && defined $path && (!$fast_ok || !$power_ok);
    return \%s;
}

sub file_snapshot {
    my ($file) = @_;
    my $s = read_cache($file, 1);
    return { errors => [@NAMES], ferr => [@NAMES], perr => [], from => 'file' } unless $s;
    $s->{from} = 'file';
    $s->{errors} = [grep { my $e = $_; grep { $_ eq $e } @{ $s->{ferr} }, @{ $s->{perr} } } @NAMES];
    return $s;
}

# --- the cache file: key=value lines, 0600, replaced by rename ----------------------------------------------------------------------------------
my %ENUM = (power => { map { $_ => 1 } qw(ac battery charging) });
sub valid {
    my ($k, $v) = @_;
    return 1 if $v eq '?';
    return $v =~ /^\d+(?:\.\d+)?\z/ && $v <= 1e18 if $NUM{$k};
    return $v =~ /^[0-4]\z/ if $k eq 'thermal';
    return $v =~ /^[01]\z/ if $k eq 'low_power';
    return $v =~ /^(?:\d|[1-9]\d|100)\z/ if $k eq 'battery_pct';
    return $ENUM{power}{$v} if $k eq 'power';
    return $v =~ /^(?:-|(?:load|pressure|memory|swap|thermal|power|lowpower)(?:,(?:load|pressure|memory|swap|thermal|power|lowpower))*)\z/ if $k eq 'ferr' || $k eq 'perr';
    return 0;
}
# The record of the file, or undef: not a regular file of ours (a link, someone else's, writable by others), too big, not the
# expected form, or without its time. With $any the time is not required (a snapshot made by hand for a test).
sub read_cache {
    my ($path, $any) = @_;
    my $text = Heavy::Fs::read_private($path, $CACHE_MAX);
    return undef unless defined $text;
    my %r;
    for my $line (split /\n/, $text) {
        my ($k, $v) = $line =~ /^([a-z_0-9]+)=(\S{1,64})\z/ or return undef;
        return undef unless valid($k, $v);
        $r{$k} = $v eq '?' ? undef : $v;
    }
    return undef unless $any || (defined $r{mono} && defined $r{ts});
    for my $k (qw(ferr perr)) { $r{$k} = !defined $r{$k} || $r{$k} eq '-' ? [] : [split /,/, $r{$k}] }
    return \%r;
}
sub write_cache {
    my ($path, $s) = @_;
    my $text = '';
    $text .= sprintf "%s=%s\n", $_, defined $s->{$_} ? $s->{$_} : '?' for @FAST, @POWER, qw(ts mono pts pmono swap_rate rb_n rb_mono);
    $text .= 'ferr=' . (@{ $s->{ferr} } ? join(',', @{ $s->{ferr} }) : '-') . "\n";
    $text .= 'perr=' . (@{ $s->{perr} } ? join(',', @{ $s->{perr} }) : '-') . "\n";
    Heavy::Fs::write_private($path, $text);
}

1;
