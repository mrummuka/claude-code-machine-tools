# Heavy::Job: what `heavy` does while a job runs, and after: the process tree and what it has used (one `ps` per sample), the
# sampler that measures it against its declared width, the throttle that stops and continues an overrunning tree, the end-of-job
# sweep, the leases a nested `heavy` draws its units from, and the check that a nested call really runs inside the job whose lease it
# names (docs/design/heavy-v2.md 5.3). Moved out of bin/heavy unchanged; loaded only when a job starts or a nested call is made, so a
# `heavy` that only waits for room, or gives up, does not compile it.
package Heavy::Job;
use strict;
use warnings;
use Fcntl qw(:flock);
use POSIX ();
use Time::HiRes ();
use Heavy::Fs;

# The settings bin/heavy validated, and the directories it made.
my ($ncpu, $enforce, $sample_dt, $o_factor, $o_window, $slice, $keep_marker, $keep_out, $grace, $no_helper, $sweep_on, $lease_dir, $measure_dir);
my ($log, $sampler_ps);    # the caller's way to write a log record; the sampler's own `ps` (HEAVY_PS, for the tests)
sub configure {
    my (%c) = @_;
    ($ncpu, $enforce, $sample_dt, $o_factor, $o_window, $slice, $keep_marker, $keep_out, $grace, $no_helper, $sweep_on, $lease_dir, $measure_dir)
        = @c{qw(ncpu enforce sample_dt o_factor o_window slice keep_marker keep_out grace no_helper sweep_on lease_dir measure_dir)};
    ($log, $sampler_ps) = ($c{log} || sub { }, $c{ps} // '/bin/ps');
}

# --- the job's process tree: who belongs to it, and what it has used ----------------------------
# ps TIME is [[DD-]HH:]MM:SS[.cc]; the CPU seconds it stands for.
sub cpu_secs {
    my $t = shift;
    my $days = $t =~ s/^(\d+)-// ? $1 : 0;
    my $s = 0;
    $s = $s * 60 + $_ for split /:/, $t;
    return $days * 86400 + $s;
}
# Every process: pid => [ppid, pgid, CPU seconds, start time]. One plain ps (about 13 ms), cheap enough
# for each sample. The start time tells a pid from a later process that was given the same number.
# The table of every process: pid => [ppid, pgid, CPU seconds, start time]. In list context also whether `ps` worked: a `ps` that
# fails or prints nothing is not a machine with no processes (it always lists itself). The sampler's own table (sampler => 1) is read
# with $sampler_ps, which the tests replace.
sub proc_table {
    my (%o) = @_;
    my %t;
    my $ps = $o{sampler} ? $sampler_ps : '/bin/ps';
    local $ENV{LC_ALL} = 'C';    # lstart follows the locale
    for (`$ps -Ao pid=,ppid=,pgid=,time=,lstart= 2>/dev/null`) {
        my ($p, $pp, $pg, $tm, $ls) = split ' ', $_, 5;    # split is several times cheaper than a regex over 800 rows
        next unless defined $ls && $p =~ /^\d+\z/;
        chomp $ls;
        $t{$p} = [$pp, $pg, cpu_secs($tm), $ls];
    }
    return wantarray ? (\%t, $? == 0 && %t ? 1 : 0) : \%t;
}
# The job's tree: its process group, everything below its first process $root (0 once that has been
# waited for and its number may belong to someone else), and everything below a
# process $known (pid => start time) saw in the tree before it left the group or lost its parent.
sub tree_pids {
    my ($tab, $root, $pgid, $known) = @_;
    my (%kids, %in);
    push @{ $kids{ $tab->{$_}[0] } }, $_ for keys %$tab;
    my @todo = ($root ? $root : (), grep { exists $tab->{$_} && $tab->{$_}[3] eq $known->{$_} } keys %$known);
    while (defined(my $p = shift @todo)) { next if $in{$p}++; push @todo, @{ $kids{$p} // [] } }
    $in{$_} = 1 for grep { $tab->{$_}[1] == $pgid } keys %$tab;
    return grep { exists $tab->{$_} } keys %in;
}
# Live processes of job $id wherever they went: those still in its process group, and those carrying
# its HEAVY_JOB marker (inherited through fork and exec, so also a child that left the group or whose
# parent died and left it with PPID 1). `ps -E` reads every environment: about 54 ms, so it runs at
# the end of a job and now and then, not at every sample. macOS shows no environment for Apple's own
# binaries (sleep, perl, zsh), so for those the sampler's memory of the tree (see tree_pids) is what
# finds a process that left the group; a process that clears its environment escapes the marker; one
# whose command line merely contains the marker text is taken for a member.
sub job_scan {
    my ($id, $pgid) = @_;
    my (@p, @marked);
    my $mark = " HEAVY_JOB=$id";
    for (`/bin/ps -Aww -E -o pid=,pgid=,stat=,command= 2>/dev/null`) {
        my ($p, $g, $st) = split ' ', $_, 4;    # the lines are long (the environment follows the command)
        next if $p == $$ || $st =~ /^Z/;
        if ($g == $pgid) { push @p, $p; next }
        my $i = index $_, $mark;                 # the marker is a whole word: followed by a space or the end
        push @marked, $p if $i >= 0 && substr($_, $i + length $mark, 1) =~ /^[\s]?\z/;
    }
    # an app the job opened inherits the marker; not a leftover
    my $cmd = commands_of(@marked);
    push @p, grep { !($cmd->{$_} =~ $keep_marker) } grep { defined $cmd->{$_} } @marked;
    return @p;
}
# pid => command line (without the environment) of these processes.
sub commands_of {
    my %c;
    return \%c unless @_;
    for (`/bin/ps -ww -o pid=,command= -p @{[join ',', @_]} 2>/dev/null`) { $c{$1} = $2 if /^\s*(\d+)\s+(.*)$/ }
    return \%c;
}
# Take out of $set (pid => anything) what is not the job's to stop or to count: the members outside its process group
# $pgid whose command line matches $keep_out, and what runs below them. A daemon the job started
# or reused (a Gradle daemon, an ssh master, a VM) serves whoever else uses it. Asked once per process (a start time
# tells it from a later one with the same pid); the one `ps` runs only for members not seen before.
my %keep_seen;
sub drop_kept {
    my ($set, $tab, $pgid) = @_;
    my @out = grep { exists $tab->{$_} && $tab->{$_}[1] != $pgid } keys %$set;
    my @ask = grep { !exists $keep_seen{"$_|$tab->{$_}[3]"} } @out;
    if (@ask) {
        $keep_seen{"$_|$tab->{$_}[3]"} = 0 for @ask;    # a process ps can no longer show is not kept
        my $cmd = commands_of(@ask);
        $keep_seen{"$_|$tab->{$_}[3]"} = $cmd->{$_} =~ $keep_out ? 1 : 0 for grep { defined $cmd->{$_} } @ask;
    }
    my @todo = grep { $keep_seen{"$_|$tab->{$_}[3]"} } @out;
    return unless @todo;
    my (%kids, %drop);
    push @{ $kids{ $tab->{$_}[0] } }, $_ for keys %$tab;
    while (defined(my $p = shift @todo)) {
        next if $drop{$p}++;
        push @todo, grep { $tab->{$_}[1] != $pgid } @{ $kids{$p} // [] };
    }
    delete $set->{$_} for keys %drop;
}
# Which of these pids are still running (a zombie is gone as far as anyone can tell).
sub still_running {
    return () unless @_;
    my @live;
    for (`/bin/ps -o pid=,stat= -p @{[join ',', @_]} 2>/dev/null`) {
        my ($p, $st) = /^\s*(\d+)\s+(\S+)/ or next;
        push @live, $p unless $st =~ /^Z/;
    }
    return @live;
}

# --- leases: what a nested heavy draws its units from ------------------------------------------
# A running job holds lease/<id>, locked for its life and saying its width; the units a nested heavy
# may use are the files lease/<id>.s1 .. .s<width>, locked like the machine's units. The kernel drops
# the lock when the job dies; a lease nobody holds is removed, with its unit files, by the next heavy.
# What a live lease says: { pid => the job's wrapper, width => its units, pgid => its process group (not in a lease of
# an older heavy) }, or undef when there is no such lease or nobody holds it.
sub lease_info {
    my $id = shift // '';
    return undef unless $id =~ /^[\w.-]+\z/ && $id !~ /^\./;
    my ($pid, $w, $pg) = (Heavy::Fs::holder_of("$lease_dir/$id") // '') =~ /^pid (\d+), width (\d+)(?:, pgid (\d+))?/ or return undef;
    return { pid => $pid, width => $w, pgid => $pg };
}
sub make_lease {
    my ($id, $w, $pgid) = @_;
    my $tmp = "$lease_dir/.new-$$-$w";    # written and locked under a temporary name, as the ticket is
    open(my $h, '+>', $tmp) or die "heavy: $tmp: $!\n";
    flock($h, LOCK_EX) or die "heavy: $tmp: $!\n";
    printf $h "pid %d, width %d, pgid %d\n", $$, $w, $pgid;
    $h->flush;
    rename $tmp, "$lease_dir/$id" or die "heavy: $lease_dir/$id: $!\n";
    return $h;
}
sub lease_files {
    opendir(my $dh, $lease_dir) or return ();
    my @n = grep { /^[\w][\w.-]*\z/ } readdir $dh;
    closedir $dh;
    return @n;
}
sub drop_lease {
    my ($id, $h) = @_;
    unlink "$lease_dir/$id";
    unlink "$lease_dir/$_" for grep { /^\Q$id\E\.(?:s\d+|q)\z/ } lease_files();
    close $h;
}
sub clear_stale_leases {
    my @n = lease_files();
    my %have = map { $_ => 1 } @n;
    for my $n (@n) {
        my $owner = $n =~ /^(.*)\.(?:s\d+|q)\z/ ? $1 : undef;
        next if defined $owner && $have{$owner};    # an owner exists: its unit files go with it
        open(my $h, '<', "$lease_dir/$n") or next;
        if (flock($h, LOCK_SH | LOCK_NB)) {    # nobody holds it
            unlink "$lease_dir/$n";
            unlink "$lease_dir/$_" for grep { /^\Q$n\E\.(?:s\d+|q)\z/ } @n;
        }
        close $h;
    }
    # What a heavy killed with -9 leaves behind: its measure file, and temporary files it had not yet renamed.
    if (opendir(my $dh, $measure_dir)) {
        for my $f (readdir $dh) { unlink "$measure_dir/$f" if $f =~ /^\d+\z/ && !kill(0, $f) && !$!{EPERM} }
        closedir $dh;
    }
    for my $d ($lease_dir, $measure_dir) {
        next unless opendir(my $dh, $d);
        for my $f (grep { /^\.new-/ } readdir $dh) { my $m = (stat "$d/$f")[9]; unlink "$d/$f" if $m && $m < time - 3600 }
        closedir $dh;
    }
}


# --- nested calls: is this process in the job its lease names? ------------------------------------------------
sub ancestors {    # the pids above this process, nearest first
    my (%ppid, @up);
    for (`/bin/ps -Ao pid=,ppid= 2>/dev/null`) { my ($p, $pp) = /^\s*(\d+)\s+(\d+)/ or next; $ppid{$p} = $pp }
    my $p = $$;
    while (defined($p = $ppid{$p}) && $p > 1 && @up < 200) { push @up, $p }
    return @up;
}
# 'nested' (and the lease's width) when the lease is live and this process is in its job: in the job's process group, or
# below its wrapper; 'legacy' when there is no live lease but HEAVY_HELD names a running ancestor that is a heavy of
# a version that made no leases (an upgrade in progress); otherwise '' and why.
sub nested_job {
    my $info = lease_info($ENV{HEAVY_LEASE});
    if (!$info) {
        my ($held) = ($ENV{HEAVY_HELD} // '') =~ /^([1-9]\d*)\z/;
        if (defined $held && grep { $_ == $held } ancestors()) {
            my $cmd = `/bin/ps -o command= -p $held 2>/dev/null`;
            # the command STARTS with perl running a script called heavy (as the shebang starts it); a shell that only
            # mentions heavy in its command line is not one. A heavy under another name is not recognised: it queues.
            return ('legacy') if $cmd =~ m{^\S*perl\S*\s+(?:-\S+\s+)*(?:\S*/)?heavy(?:\s|$)};
        }
        return ('', 'HEAVY_LEASE names no live lease');
    }
    return ('nested', $info->{width}) if defined $info->{pgid} && getpgrp() == $info->{pgid};
    return ('nested', $info->{width}) if grep { $_ == $info->{pid} } ancestors();
    return ('', 'this process is not in the job its lease names');
}

# --- the sampler and the throttle ------------------------------------------------------------------------------
# The sampler's state, for the one job this process runs.
my ($pid, $job_id, $width, $units_held, $lease_fh);          # the job: its process group leader, id, width, the units it holds, its lease
my ($capped, $factor);                                       # did the battery or low power mode cap its width; over $factor x width is an overrun
my ($stopping, $status, $overran) = (0);
my ($wake_r, $wake_w);
my $poke = sub { };
my (%prev, @win, %outside, %known);   # CPU seen per pid at the last sample; the sample window; tree pids outside the group; every tree pid seen (pid => start time)
my ($state, $duty, $phase, $phase_until, $warned, $kill_at) = ('ok', 1, 'run', 0, 0, 0);
my ($t_last, $n_sample, $t_start, $next_sample) = (0, 0, 0, 0);
my ($deadman, $deadman_w);
my $throttled_s = 0;     # seconds the job ran throttled, for the note at its end
my $cpu_total = 0;       # the CPU seconds the sampler has seen the tree use, for a quick run's record
my (@est, $ps_failed, $fell_back);    # the unthrottled estimate of each sample; whether a `ps` failed; no helper to throttle with

# The members outside the job's group that are still the processes the sampler saw: a pid can go to another process in
# the seconds since the sample, and that one must not be stopped. One ps for all of them.
sub live_outside {
    return () unless %outside;
    local $ENV{LC_ALL} = 'C';    # lstart follows the locale
    my @live;
    for (`/bin/ps -o pid=,lstart= -p @{[join ',', keys %outside]} 2>/dev/null`) {
        my ($p, $start) = /^\s*(\d+)\s+(.*?)\s*$/ or next;
        next unless defined $known{$p};
        my $then = $known{$p};    # as proc_table kept it, padding included
        s/\s+/ /g, s/^ | $//g for $start, $then;
        push @live, $p if $start eq $then;
    }
    return @live;
}
# Stop or continue the whole tree: its process group, and the members that left it. Everything but CONT checks the start
# times first (one ps: a STOP per throttle cycle, not two); CONT goes to what the last signal reached and to the current
# members unchecked, since a CONT to a pid given to another process since does nothing to a running one, and a member must
# never stay stopped because it dropped out of the list meanwhile.
my @reached;
sub signal_tree {
    my $sig = shift;
    kill $sig, -$pid;
    if ($sig eq 'CONT') { kill $sig, keys %outside, @reached }
    else { @reached = live_outside(); kill $sig, @reached }
}
# While the tree is throttled, a helper waits on a pipe; if heavy dies (even with kill -9) with the tree
# stopped, the pipe closes and the helper continues it. heavy ends it with "done" in the normal case.
# Returns false when the helper cannot be had: a stopped tree with nobody to continue it is worse than an overrun.
sub start_deadman {
    pipe(my $r, my $w) or return 0;
    my $d = $no_helper ? undef : fork;    # $no_helper: for the tests
    return 0 unless defined $d;
    if ($d == 0) {
        $SIG{$_} = 'DEFAULT' for qw(INT TERM HUP CHLD);
        POSIX::setsid();    # a group kill aimed at heavy must not take the helper with it
        close $w;
        close $_ for @$units_held, $lease_fh;    # not a holder of anything
        my %out;            # the tree's members outside the job's group, as the last sample saw them (pid => start time)
        while (defined(my $line = <$r>)) {
            POSIX::_exit(0) if $line =~ /^done/;
            %out = map { split /=/, $_, 2 } grep { length } split /;/, $1 if $line =~ /^set (.*)$/;
        }
        # The pipe closed without "done": heavy is gone with the tree stopped. Continue everything it can still name.
        kill 'CONT', job_scan($job_id, $pid);
        kill 'CONT', -$pid;
        my $tab = proc_table();
        kill 'CONT', grep { exists $tab->{$_} && $tab->{$_}[3] eq $out{$_} } keys %out;
        POSIX::_exit(0);
    }
    close $r;
    ($deadman, $deadman_w) = ($d, $w);
    return 1;
}
sub tell_deadman {
    return unless $deadman_w;
    syswrite $deadman_w, 'set ' . join(';', map { "$_=$known{$_}" } grep { exists $known{$_} } keys %outside) . "\n";
}
sub write_measure {
    my ($cores) = @_;
    my $tmp = "$measure_dir/.new-$$";
    open(my $h, '>', $tmp) or return;
    printf $h "%d %.2f %d %d %s %.2f\n", time, $cores, $width, int($duty * 100 + 0.5), $state, $factor;
    close $h;
    rename $tmp, "$measure_dir/$$";
}
sub report_overrun {
    my ($cores) = @_;
    my $what = $enforce eq 'throttle' ? sprintf('throttling it to fit (about %d%% of the time)', 100 * ($width / $cores < 0.05 ? 0.05 : $width / $cores))
             : $enforce eq 'kill'     ? 'stopping it (HEAVY_ENFORCE=kill)'
             :                          'HEAVY_ENFORCE=warn only reports it';
    my ($over, $fix) = $capped
        ? ("the $width unit" . ($width == 1 ? '' : 's') . ' it got on battery or in low power mode', 'Give the runner $HEAVY_WIDTH workers.')
        : ("its width of $width", "-w is how many cores the job keeps busy: declare that, and set the runner's worker count to match.");
    printf STDERR "heavy: this job uses %.1f cores, over %s (for %g s); %s. %s\n", $cores, $over, $o_window, $what, $fix;
    $log->('job.overrun', cores => sprintf('%.2f', $cores), width => $width, action => $fell_back ? 'warn-nohelper' : $enforce);
}
sub take_sample {
    my $now = Time::HiRes::time();
    my $dt = $now - $t_last;
    return if $dt <= 0;
    $throttled_s += $dt if $state eq 'throttled';
    my ($tab, $read) = proc_table(sampler => 1);
    if (!$read && !$ps_failed++) { $log->('probe.error', source => 'sampler', error => 'the sampler cannot read the process table; this job is not measured') }
    my %in = map { $_ => 1 } tree_pids($tab, $pid, $pid, \%known);
    if ($n_sample++ % 5 == 0) { $in{$_} = 1 for grep { exists $tab->{$_} } job_scan($job_id, $pid) }
    drop_kept(\%in, $tab, $pid);
    %outside = map { $_ => 1 } grep { $tab->{$_}[1] != $pid } keys %in;
    %known = map { $_ => $tab->{$_}[3] } keys %in;    # what has ended is forgotten, so this stays as small as the tree
    my ($cpu, %seen) = (0);
    for my $p (keys %in) {
        my $t = $tab->{$p}[2];
        # A process met for the first time has run for at most this interval, on every core.
        my $d = exists $prev{$p} ? $t - $prev{$p} : ($t < $dt * $ncpu ? $t : $dt * $ncpu);
        $cpu += $d > 0 ? $d : 0;
        $seen{$p} = $t;
    }
    %prev = %seen;
    $t_last = $now;
    $cpu_total += $cpu;
    my $cores = $cpu / $dt;
    push @est, unthrottled($cores, $state, $duty);
    push @win, [$dt, $cpu];
    my ($wt, $wc) = (0, 0);
    $wt += $_->[0], $wc += $_->[1] for @win;
    while (@win > 1 && $wt - $win[0][0] >= $o_window) { $wt -= $win[0][0]; $wc -= $win[0][1]; shift @win }
    my $avg = $wt > 0 ? $wc / $wt : 0;
    if ($state eq 'ok') {
        if ($wt >= $o_window && $avg > $factor * $width) {
            if ($enforce eq 'throttle' && !$deadman && !start_deadman()) {
                print STDERR "heavy: cannot fork the helper that would continue a throttled job if heavy died; not throttling this one (as with HEAVY_ENFORCE=warn)\n";
                $enforce = 'warn';
                $fell_back = 1;
            }
            unless ($warned) { report_overrun($avg); $warned = 1 }
            if ($enforce eq 'throttle') {
                $state = 'throttled';
                $duty = $width / $avg;
                $duty = 0.05 if $duty < 0.05;
                ($phase, $phase_until) = ('run', $now + $duty * $slice);
                $log->('job.throttle', state => 'on', duty => sprintf('%.2f', $duty), cores => sprintf('%.2f', $avg));
            } elsif ($enforce eq 'kill' && !$overran) {
                $overran = 1;
                $kill_at = $now + $grace;
                signal_tree('TERM');
            }
        } elsif ($avg <= 1.1 * $width) { $warned = 0 }
    } elsif ($state eq 'throttled') {
        # What the tree would use unthrottled is what it used divided by the share of time it ran.
        my $free = $cores / $duty;
        if ($free <= 1.1 * $width) {
            signal_tree('CONT') if $phase eq 'stop';
            ($state, $duty, $phase, $warned, @win) = ('ok', 1, 'run', 0);
            print STDERR "heavy: the job is back within its width of $width; no longer throttled.\n";
            $log->('job.throttle', state => 'off', duty => 1, cores => sprintf('%.2f', $free));
        } else {
            $duty = $width / $free;
            $duty = 0.05 if $duty < 0.05;
            $duty = 1 if $duty > 1;
        }
    }
    write_measure($cores);
    tell_deadman();
}
sub step_throttle {
    my $now = shift;
    return unless $state eq 'throttled' && $now >= $phase_until;
    if ($phase eq 'run') {
        signal_tree('STOP');
        ($phase, $phase_until) = ('stop', $now + (1 - $duty) * $slice);
    } else {
        signal_tree('CONT');
        ($phase, $phase_until) = ('run', $now + $duty * $slice);
    }
}


# Above how many times its width a job is overrunning. A job the battery or low power mode capped gets half the headroom (1.25 by
# default): at 1.5 a 3-worker job on 2 units kept all three cores, and halving the units never reached the CPU. Never under 1.1,
# where a throttled job is let go (between the two it would be let go and caught again), and never more than an uncapped job.
sub overrun_factor {
    my ($o, $was_capped) = @_;
    return $o unless $was_capped;
    my $half = 1 + ($o - 1) / 2;
    $half = 1.1 if $half < 1.1;
    return $half < $o ? $half : $o;
}

# Take charge of a job: called once its process group $pid exists and its lease is made, and BEFORE the job is let go (before the
# byte that releases it to run), so that a signal to heavy from the job's first instruction already finds the handlers that end
# its whole tree. Whatever heavy does between letting the job go and supervise() (log records) must not open a window without them.
#   pid, job_id, width, held (the unit handles), lease_fh
sub arm {
    my (%a) = @_;
    ($pid, $job_id, $width, $units_held, $lease_fh, $capped) = @a{qw(pid job_id width held lease_fh capped)};
    $factor = overrun_factor($o_factor, $capped);
    $stopping = 0;
    $status = $overran = undef;
    $t_last = Time::HiRes::time();
    $n_sample = 0;
    $t_start = $t_last;
    $next_sample = $t_last + $sample_dt;
    $throttled_s = 0;
    $cpu_total = 0;
    (@est, $ps_failed, $fell_back) = ();

    # Watch the job while it runs: every $sample_dt seconds, the CPU its whole tree used since the last
    # sample, in cores. Over $factor x its width for $o_window seconds is an overrun: it is reported once, and
    # (HEAVY_ENFORCE) the tree is throttled by stopping and continuing it in cycles of $slice seconds, so that
    # it runs the fraction of the time that fits its width (macOS has no cgroups), or ended with exit 76.
    # The estimate is cheap (one plain ps per sample) and loses the CPU of processes that start and end
    # between two samples. HEAVY_ENFORCE=off skips all of this and just waits.
    if ($enforce ne 'off') {
        pipe($wake_r, $wake_w) or die "heavy: pipe: $!\n";
        for ($wake_r, $wake_w) { fcntl($_, Fcntl::F_SETFL(), Fcntl::O_NONBLOCK()) }
        $poke = sub { syswrite $wake_w, 'x' };    # wakes the loop below from a signal handler
    }
    $SIG{CHLD} = $poke if $enforce ne 'off';
    $SIG{$_} = do { my $s = $_; sub { $stopping = 1; kill $s, -$pid; kill 'CONT', -$pid; $poke->() } } for qw(INT TERM HUP);
}

# Watch the job while it runs, then end what it left (after arm).
#   tty_back (called when the job has ended, to take the terminal back)
# Returns { status, overran, left, throttled_s, cpu_total, times (the job tree's CPU, as `times` gave it), enforce, t_start }.
sub supervise {
    my (%a) = @_;
    my $tty_back = $a{tty_back} || sub { };

    if ($enforce eq 'off') {
        1 while waitpid($pid, 0) == -1 && $!{EINTR};
        $status = $?;
    } else {
        while (1) {
            my $r = waitpid($pid, POSIX::WNOHANG());
            if ($r == $pid || ($r == -1 && !$!{EINTR})) { $status = $?; last }
            my $now = Time::HiRes::time();
            if ($now >= $next_sample) {
                take_sample();
                $next_sample = $now + $sample_dt;
            }
            step_throttle($now);
            if ($overran && $kill_at && $now >= $kill_at) { signal_tree('KILL'); $kill_at = 0 }
            my $next = $next_sample;
            $next = $phase_until if $state eq 'throttled' && $phase_until < $next;
            $next = $kill_at if $kill_at && $kill_at < $next;
            my $wait = $next - Time::HiRes::time();
            $wait = 0.01 if $wait < 0.01;
            $wait = 1 if $wait > 1;    # a signal that lands between the check and the select is picked up by the next round
            my $rin = '';
            vec($rin, fileno($wake_r), 1) = 1;
            select(my $rout = $rin, undef, undef, $wait);
            sysread($wake_r, my $junk, 4096);
        }
    }
    my @tm = times;    # the CPU of everything this heavy has waited for, the job's tree: read before the sweep's own `ps` runs
    $tty_back->();
    unlink "$measure_dir/$$";
    # Whatever the tree was holding stopped must run again to be ended, and the helper has nothing left to do.
    signal_tree('CONT');
    if ($deadman) { syswrite $deadman_w, "done\n"; close $deadman_w; waitpid($deadman, 0) }
    # The limit fired (the job died of SIGALRM), heavy was signalled, or the job overran under
    # HEAVY_ENFORCE=kill: stop whatever the job left running. TERM first, so a wrapper that leads its own
    # group (a timeout wrapper) can pass it on; KILL after HEAVY_GRACE seconds for whatever ignored it.
    # Not covered: heavy itself killed with -9; the job's own alarm still stops the command heavy ran, but
    # not what it started (a throttled tree is continued by the helper, see start_deadman).
    if ($stopping || $overran || ($status & 127) == POSIX::SIGALRM()) {
        kill 'TERM', -$pid;
        my $deadline = Time::HiRes::time() + $grace;
        Time::HiRes::sleep(0.1) while kill(0, -$pid) && Time::HiRes::time() < $deadline;
        kill 'KILL', -$pid;
    }
    # What is left of the job in any case, also a normal end: members that left the process group (found by
    # the marker the job's environment carries) and background work its command did not wait for. They go
    # the same way: TERM, then KILL after HEAVY_GRACE seconds. HEAVY_SWEEP=off leaves them alone.
    my $left_n = 0;
    if ($sweep_on eq 'on') {
        my %left = map { $_ => 1 } job_scan($job_id, $pid);
        my $tab = proc_table();
        $left{$_} = 1 for tree_pids($tab, 0, $pid, \%known);
        delete $left{$$};
        drop_kept(\%left, $tab, $pid);
        my @left = keys %left;
        if (@left) {
            kill 'CONT', @left;
            kill 'TERM', @left;
            my $deadline = Time::HiRes::time() + $grace;
            my @alive = @left;
            while (@alive = still_running(@alive)) { last if Time::HiRes::time() >= $deadline; Time::HiRes::sleep(0.1) }
            kill 'KILL', @alive;
            $left_n = @left;
            printf STDERR "heavy: %d leftover process%s stopped\n", scalar @left, @left == 1 ? '' : 'es';
        }
    }
    printf STDERR "heavy: the job ran throttled for %d s of %d s: it used more cores than its width of %d. A slow or timed-out run may be this.\n",
        $throttled_s + 0.5, Time::HiRes::time() - $t_start + 0.5, $width if $throttled_s >= 1;
    # a job that ended before its first sample, ran with HEAVY_ENFORCE=off, or whose `ps` failed is not measured
    my $measured = $enforce ne 'off' && !$ps_failed && @est ? 1 : 0;
    return { status => $status, overran => $overran, left => $left_n, throttled_s => $throttled_s, cpu_total => $cpu_total, times => \@tm,
        enforce => $enforce, t_start => $t_start, measured => $measured, cores_p90 => $measured ? p90(@est) : undef };
}
# What a sample counts for in the p90: the cores the tree used, or, while it is throttled, what it would have used unthrottled (the
# share of time it ran is the duty), as the throttle itself reckons.
sub unthrottled {
    my ($cores, $state, $duty) = @_;
    return $state eq 'throttled' ? $cores / $duty : $cores;
}

# The 90th percentile by nearest rank: the smallest value that at least 90% of the values do not exceed. undef for none.
sub p90 {
    my @s = sort { $a <=> $b } @_;
    return undef unless @s;
    return $s[int(0.9 * @s + 0.999999) - 1];
}

1;
