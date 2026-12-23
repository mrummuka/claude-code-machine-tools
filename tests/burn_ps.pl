#!/usr/bin/perl
# burn_ps.pl PS-ARGUMENTS: /bin/ps for heavy's sampler (HEAVY_PS), except that the busy loops of a test (burn.go is in their command
# line) have used the CPU time they would on an idle machine: a core each, times the share of the time the throttle lets them run (the duty in
# heavy's own measure file). On a busy machine three loops at nice 10 get less than one core between them, and no job overruns its width.
use strict;
use warnings;
use Time::HiRes ();
sub line { open(my $h, '<', $_[0] // '') or return; my $l = <$h>; return split ' ', $l // '' }
my ($file, $now) = ("$ENV{HEAVY_DIR}/burn_cpu", Time::HiRes::time());
my ($then, $cpu) = (line($file), $now, 0);
my $duty = (line(glob "$ENV{HEAVY_DIR}/measure/[0-9]*"))[3] // 100;
$cpu += ($now - $then) * $duty / 100;
open my $o, '>', $file or die "$file: $!";
print $o "$now $cpu\n";
close $o;
my %loop = map { /^\s*(\d+) .*burn.go/i ? ($1 => 1) : () } `/bin/ps -Aww -o pid=,command=`;
for (`/bin/ps @ARGV`) {
    s/^(\s*(\d+)\s+\d+\s+\d+\s+)\S+/$loop{$2} ? $1 . sprintf('%d:%05.2f', int($cpu \/ 60), $cpu - 60 * int($cpu \/ 60)) : $&/e;
    print;
}
