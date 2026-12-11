# Fixture.pm: logs for the guard report's tests, made by running the real guard (Heavy::Guard::run, in this process) on hook payloads
# at times the test chooses (HEAVY_TEST=1 and HEAVY_TEST_NOW make the log's clock the test's), so that the records are the ones the
# guard writes: the hash of a wrapped call and of the call it wraps are what the classifier makes of them, not what a test gave them.
# What the guard does not write yet (job.end, job.overrun) and a fault (guard.error) are written by hand. The guard's own time
# (dur_ms) is replaced by a fixed figure, so the report's numbers are the same every time.
#   Fixture::make($state_dir, $kind, $now)   kind: ready (every item of the checklist met), young (three days of data, little of it),
#                                            ready-fp (ready, but 15% false positives), ready-overrun (ready, but a quarter of the jobs overran)
package Fixture;
use strict;
use warnings;
use JSON::PP ();
use File::Temp ();
use Heavy::Log;
use Heavy::Guard;
use Heavy::Classify;
use Heavy::GuardCall;
use Heavy::Suggest;

my $ROOT = do { require Cwd; Cwd::abs_path(__FILE__ . '/../../..') };

sub rec {
    my ($t, $ev, %f) = @_;
    return Heavy::Log::encode({ t => $t, ev => $ev, v => 2, pid => 1, %f }) . "\n";
}

# The command the guard would suggest for $cmd, from the guard's own code (the report's tests need the exact line).
sub suggestion {
    my ($cmd, $cwd) = @_;
    my $r = Heavy::Classify::classify($cmd, cwd => $cwd, config_dir => Heavy::Fs::config_dir(), units => 4, heavy_path => "$ROOT/bin/heavy");
    my $d = Heavy::GuardCall::decide($r, bg => 0, session => 'fixture', cwd => $cwd, root => $ROOT);
    die "fixture: '$cmd' is not denied (" . ($d->{action}) . ")\n" unless $d->{action} eq 'deny';
    my $m = Heavy::Suggest::message({ code => $d->{code}, offs => $d->{offs}, text => $cmd, sum => $r, bg => 0, timeout_ms => 120000, overrides => $d->{overrides} });
    return $m->{command};
}

# One hook call, run through the guard at time $t: the payload goes to its stdin.
sub guard {
    my ($t, $post, $cmd, %o) = @_;
    my %in = (command => $cmd, description => 'a fixture call');
    my %p = (session_id => $o{sess}, tool_name => 'Bash', tool_use_id => $o{id}, cwd => $o{cwd}, tool_input => \%in,
             hook_event_name => $post ? 'PostToolUse' : 'PreToolUse');
    $p{tool_response} = { stdout => '', stderr => '', interrupted => JSON::PP::false } if $post;
    my $tmp = File::Temp->new;
    print $tmp JSON::PP->new->canonical->encode(\%p);
    close $tmp;
    local $ENV{HEAVY_TEST_NOW} = $t;
    local *STDIN;
    open STDIN, '<', $tmp->filename or die "fixture: $!";
    my $out = '';
    open my $cap, '>', \$out or die;
    my $old = select $cap;
    Heavy::Guard::run($ROOT, '--agent', 'claude', $post ? '--post' : ());
    select $old;
    close STDIN;
    die "fixture: the guard answered: $out\n" if length $out;
}

sub make {
    my ($dir, $kind, $now) = @_;
    mkdir $dir;
    local $ENV{HEAVY_STATE_DIR} = $dir;
    local $ENV{HEAVY_TEST} = 1;
    Heavy::Log::reset();
    my $home = $ENV{HOME};
    my $day = 86400;
    my $n = 0;
    my @sess = map { "s$_" } 1 .. 3;
    my @plan;    # [time, sub]: the calls, run in the order of their times
    my $call = sub {    # one call: its start at $t, its end $dur later
        my ($t, $sess, $cwd, $dur, $cmd) = @_;
        my $id = sprintf 'toolu_%04d', ++$n;
        push @plan, [ $t, sub { guard($t, 0, $cmd, sess => $sess, id => $id, cwd => $cwd) } ];
        push @plan, [ $t + $dur, sub { guard($t + $dur, 1, $cmd, sess => $sess, id => $id, cwd => $cwd) } ];
        return $id;
    };
    my @dirs = map { "$home/work/app$_" } 0, 1;
    system('mkdir', '-p', @dirs);
    # ready-fp: 6 would-denies of 40 finished in 3 s (15%); ready-overrun: 5 of the 20 jobs overran their width (25%)
    my $ready = $kind =~ /^ready/ ? 1 : 0;
    my %fp = map { $_ => 1 } $kind eq 'ready-fp' ? (5, 13, 21, 25, 29, 33) : $ready ? (5, 13) : ();
    my $days = $ready ? 10 : 3;
    my $passes = $ready ? 240 : 6;
    my $denies = $ready ? 40 : 4;
    my @cmds = ('mvn test', 'pytest tests', 'npm ci', 'cargo build');    # the long they ran for, in seconds
    my @took = (60, 45, 80, 120);
    my %want;    # the suggestion for each command: what a person who takes it runs
    $want{$_} = suggestion($_, $dirs[0]) for @cmds;
    for my $i (0 .. $passes - 1) {
        my $t = $now - ($days * $day) + ($i * (($days * $day - 3600) / $passes));
        my $cmd = $i % 5 == 0 ? 'bash deploy.sh' : $i % 7 == 0 ? 'heavy -w 2 900 gradle build' : 'git status';
        $call->($t, $sess[$i % 3], $dirs[$i % 2], $i % 4, $cmd);
    }
    for my $i (0 .. $denies - 1) {
        my $k = $i % @cmds;
        my $t = $now - ($days * $day) + 7200 + ($i * (($days * $day - 14400) / $denies));
        my $sess = $sess[$i % 3];
        my $dur = $fp{$i} ? 3 : $took[$k];
        $call->($t, $sess, $dirs[$i % 2], $dur, $cmds[$k]);
        # the agent ran the wrapped form 2 minutes later, as suggested, but for two of them with a smaller width
        if ($ready && $i < 36) {
            my $w = $want{ $cmds[$k] };
            $w =~ s/^heavy -w \d+ /heavy -w 1 / if $i == 3 || $i == 9;
            $call->($t + 120, $sess, $dirs[$i % 2], $dur, $w);
        }
    }
    if ($ready) {
        # calls that ran long and were called light or unknown, and one that ran long and was heavy-wrapped
        my $t = $now - 3 * $day;
        $call->($t + $_ * 100, 's2', $dirs[1], 40 + $_, 'bash deploy.sh') for 1 .. 3;
        $call->($t + 900, 's2', $dirs[1], 300, 'git log --stat');
        $call->($t + 1200, 's2', $dirs[1], 500, $want{'mvn test'});
    }
    $_->[1]->() for sort { $a->[0] <=> $b->[0] } @plan;
    # the pieces the guard does not write yet or only writes when it fails
    my @extra;
    if ($ready) {
        push @extra, rec($now - 5 * $day, 'guard.error', sess => 'claude:s1', stage => 'classify', error => 'fault injected');
        push @extra, rec($now - 2 * $day + $_, 'job.end', sess => 'claude:s1', rc => 0, wall => 60) for 1 .. 20;
        push @extra, rec($now - 2 * $day + 100 + $_, 'job.overrun', sess => 'claude:s1', cores => 4.5, width => 3, action => 'throttle') for 1 .. ($kind eq 'ready-overrun' ? 5 : 1);
    }
    # the guard's own time is a figure of the machine: a fixed one, so the report is the same on every run
    my $file = "$dir/decisions.jsonl";
    open my $in, '<', $file or die "$file: $!";
    my @lines = <$in>;
    close $in;
    my $k = 0;
    for (@lines) { $k++; s/"dur_ms":(?:"[\d.]+"|[\d.]+)/'"dur_ms":' . (6 + $k % 20)/e }
    my @all = sort { ($a =~ /^\{"t":([\d.]+)/)[0] <=> ($b =~ /^\{"t":([\d.]+)/)[0] } @lines, @extra;
    open my $out, '>', $file or die "$file: $!";
    print $out @all;
    close $out;
    Heavy::Log::reset();
}

1;
