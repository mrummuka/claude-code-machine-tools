# Fixture.pm: logs for the guard report's tests, made without a clock or a random number: the same bytes every time.
#   Fixture::make($state_dir, $kind, $now)   kind: ready (every item of the checklist met), young (three days of data, little of it),
#                                            ready-fp (ready, but 15% false positives), ready-overrun (ready, but a quarter of the jobs overran)
package Fixture;
use strict;
use warnings;
use JSON::PP ();
use Heavy::Log;

sub rec {
    my ($t, $ev, %f) = @_;
    return Heavy::Log::encode({ t => $t, ev => $ev, v => 2, pid => 1, %f }) . "\n";
}

sub make {
    my ($dir, $kind, $now) = @_;
    mkdir $dir;
    my (@dec, @calls);
    my $day = 86400;
    my $n = 0;
    my @sess = map { "claude:s$_" } 1 .. 3;
    # one call: a start record, an end record, and the decision
    my $call = sub {
        my ($t, $sess, $cwd, $dur, $ev, %f) = @_;
        my $id = sprintf 'toolu_%04d', ++$n;
        push @calls, rec($t, 'call.start', sess => $sess, cwd => $cwd, tool_use_id => $id, pre => $ev ? 1 : 0, prog => $f{prog} // 'ls');
        push @calls, rec($t + $dur, 'call.end', sess => $sess, cwd => $cwd, tool_use_id => $id, dur => $dur);
        push @dec, rec($t, $ev, sess => $sess, cwd => $cwd, tool_use_id => $id, dur_ms => 6 + $n % 20, %f) if $ev;
        return $id;
    };
    # ready-fp: 6 would-denies of 40 finished in 3 s (15%); ready-overrun: 5 of the 20 jobs overran their width (25%)
    my $ready = $kind =~ /^ready/ ? 1 : 0;
    my %fp = map { $_ => 1 } $kind eq 'ready-fp' ? (5, 13, 21, 25, 29, 33) : $ready ? (5, 13) : ();
    my $days = $ready ? 10 : 3;
    my $passes = $ready ? 240 : 6;
    my $denies = $ready ? 40 : 4;
    my @shapes = (['mvn', 'test', 'b:mvn', 'mvn test <0>', 3, 1800, 60], ['pytest', undef, 'b:pytest', 'pytest <1>', 1, 900, 45],
                  ['npm', 'ci', 'b:npm-install', 'npm ci <0>', 1, 600, 80], ['cargo', 'build', 'b:cargo', 'cargo build <0>', 3, 1800, 120]);
    for my $i (0 .. $passes - 1) {
        my $t = $now - ($days * $day) + ($i * (($days * $day - 3600) / $passes));
        my $class = $i % 5 == 0 ? 'unknown' : $i % 7 == 0 ? 'wrapped' : 'light';
        $call->($t, $sess[$i % 3], '~/work/app' . ($i % 2), $i % 4, 'guard.pass', prog => 'git', shape => 'git status <0>', class => $class, rule => $class eq 'light' ? 'b:basics' : $class eq 'unknown' ? 'x:none' : 'b:mvn', ncmd => 1, bg => JSON::PP::false());
    }
    for my $i (0 .. $denies - 1) {
        my $s = $shapes[$i % @shapes];
        my $t = $now - ($days * $day) + 7200 + ($i * (($days * $day - 14400) / $denies));
        my $sess = $sess[$i % 3];
        my $dur = $fp{$i} ? 3 : $s->[6];
        my $h = sprintf '%016x', 0x1000 + $i;
        my %cmd = (prog => $s->[0], (defined $s->[1] ? (sub => $s->[1]) : ()), shape => $s->[3], class => 'heavy', rule => $s->[2], ncmd => 1, h => $h);
        $call->($t, $sess, '~/work/app' . ($i % 2), $dur, 'guard.would_deny', %cmd, reason => 'heavy', width => $s->[4], limit => $s->[5],
                suggestion_shape => "heavy -w $s->[4] $s->[5] $s->[3]", bg => JSON::PP::false());
        # the agent ran the wrapped form 2 minutes later, as suggested, but for two of them with a smaller width
        if ($ready && $i < 36) {
            my $w = $i == 3 || $i == 9 ? 1 : $s->[4];
            $call->($t + 120, $sess, '~/work/app' . ($i % 2), $dur, 'guard.pass', %cmd, class => 'wrapped', width => $w, limit => $s->[5], bg => JSON::PP::false());
        }
    }
    if ($ready) {
        push @dec, rec($now - 5 * $day, 'guard.error', sess => 'claude:s1', stage => 'classify', error => 'fault injected');
        push @dec, rec($now - 2 * $day + $_, 'job.end', sess => 'claude:s1', rc => 0, wall => 60) for 1 .. 20;
        push @dec, rec($now - 2 * $day + 100 + $_, 'job.overrun', sess => 'claude:s1', cores => 4.5, width => 3, action => 'throttle') for 1 .. ($kind eq 'ready-overrun' ? 5 : 1);
        # calls that ran long and were called light, and one that ran long and was heavy-wrapped
        my $t = $now - 3 * $day;
        for my $k (1 .. 3) { push @calls, rec($t + $k, 'call.end', sess => 'claude:s2', cwd => '~/work/app1', tool_use_id => "toolu_fn$k", dur => 40 + $k, prog => 'make', sub => 'slow-target', shape => 'make slow-target <0>', ncmd => 1, class => 'unknown', rule => 'x:none', h => 'aaaabbbbccccdddd') }
        push @calls, rec($t + 9, 'call.end', sess => 'claude:s2', tool_use_id => 'toolu_fn9', dur => 300, prog => 'bash', shape => 'bash <1>', ncmd => 1, class => 'light', rule => 'x:script', h => 'eeeeffff00001111');
        push @calls, rec($t + 10, 'call.end', sess => 'claude:s2', tool_use_id => 'toolu_fn10', dur => 500, prog => 'mvn', sub => 'test', shape => 'mvn test <0>', ncmd => 1, class => 'wrapped', rule => 'b:mvn', h => '1111222233334444');
    }
    my %out = (decisions => \@dec, calls => \@calls);
    for my $f (keys %out) {
        my @sorted = sort { ($a =~ /^\{"t":([\d.]+)/)[0] <=> ($b =~ /^\{"t":([\d.]+)/)[0] } @{ $out{$f} };
        open my $h, '>', "$dir/$f.jsonl" or die "$dir/$f.jsonl: $!";
        print $h @sorted;
        close $h;
    }
}

1;
