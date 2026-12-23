# mutate.pl NAME: apply the product mutant NAME to the tree in the current directory; dies unless its text is there once
use strict; use warnings;
my $CONT = "        kill 'CONT', job_scan(\$job_id, \$pid);";
my $NAP  = 'Time::HiRes::sleep($npoll);';
my $SW   = 'while (@alive = still_running(@alive)) { last if Time::HiRes::time() >= $deadline; Time::HiRes::sleep(0.1) }';
my $POLL = "        Time::HiRes::sleep(\$poll);\n    }\n    # The units are ours";
my $AL   = 'alarm $t; waitpid $pid, 0;';
my $REQ  = "    require POSIX;\n    my \$here";
my %m = (
  # round 1's defects
  npoll3      => ['bin/heavy', 'my $npoll = $poll < 0.1 ? $poll : 0.1;', 'my $npoll = 3;'],
  npoll3sel   => ['bin/heavy', $NAP, 'select(undef, undef, undef, 3);'],
  deadman6    => ['lib/Heavy/Job.pm', $CONT, "        sleep 6;\n$CONT"],
  deadman6hr  => ['lib/Heavy/Job.pm', $CONT, "        Time::HiRes::sleep(6);\n$CONT"],
  deadman6sel => ['lib/Heavy/Job.pm', $CONT, "        select(undef, undef, undef, 6);\n$CONT"],
  sweepgrace  => ['lib/Heavy/Job.pm', $SW, 'Time::HiRes::sleep(0.1) while Time::HiRes::time() < $deadline; @alive = still_running(@alive);'],
  beat3       => ['bin/heavy', '$next_beat = $waited + $note_every if $beat;', '$next_beat = $waited + 3 * $note_every if $beat;'],
  limit3x     => ['bin/repo-sync', $AL, 'alarm 3*$t; waitpid $pid, 0;'],
  quadratic   => ['lib/Heavy/Shell.pm', "    my (\$nl) = \@_;\n    while (1) {", "    my (\$nl) = \@_;\n    my \$rest = substr(\$s, pos(\$s) // 0);\n    my \@rest = split ' ', \$rest;\n    while (1) {"],
  clswait     => ['lib/Heavy/Classify.pm', $REQ, "    require POSIX;\n    select(undef, undef, undef, 0.06);\n    my \$here"],
  clswaithr   => ['lib/Heavy/Classify.pm', $REQ, "    require POSIX;\n    require Time::HiRes; Time::HiRes::sleep(0.06);\n    my \$here"],
  wide4       => ['bin/heavy', "    \$width = \$w;\n    \$explicit_width = 1;", "    \$width = \$w == 4 ? 3 : \$w;\n    \$explicit_width = 1;"],
  defless     => ['bin/heavy', 'my $width = $default_width;', 'my $width = $default_width > 1 ? $default_width - 1 : 1;'],
  # variants that dodge the new checks: a delay by another primitive, or a late action that is recorded as it should be
  v_np_loop    => ['bin/heavy', $NAP, 'Time::HiRes::sleep($npoll) for 1 .. 30;'],
  v_np_extra   => ['bin/heavy', $NAP, "$NAP select(undef, undef, undef, 3);"],
  v_dm_busy    => ['lib/Heavy/Job.pm', $CONT, "        my \$late = Time::HiRes::time() + 6; 1 while Time::HiRes::time() < \$late;\n$CONT"],
  v_dm_iosel   => ['lib/Heavy/Job.pm', $CONT, "        require IO::Select; pipe(my \$x, my \$y); IO::Select->new(\$x)->can_read(6);\n$CONT"],
  v_dm_helper  => ['lib/Heavy/Job.pm', $CONT, "        _settle();\n$CONT", "sub _settle { select(undef, undef, undef, 6) }\nsub start_deadman {", 'sub start_deadman {'],
  v_sw_25      => ['lib/Heavy/Job.pm', $SW, "select(undef, undef, undef, 25); $SW"],
  v_sw_cap30   => ['lib/Heavy/Job.pm', $SW, 'my $min = Time::HiRes::time() + ($grace > 30 ? 30 : 0); Time::HiRes::sleep(0.1) while Time::HiRes::time() < $min; ' . $SW],
  v_beat_extra => ['bin/heavy', $POLL, "        Time::HiRes::sleep(\$poll); select(undef, undef, undef, 1);\n    }\n    # The units are ours"],
  v_al_core    => ['bin/repo-sync', $AL, 'alarm $t; CORE::alarm(3*$t); waitpid $pid, 0;'],
  v_al_late    => ['bin/repo-sync', '$SIG{ALRM} = sub { kill "TERM", -$pid;', '$SIG{ALRM} = sub { select(undef, undef, undef, 15); kill "TERM", -$pid;'],
  v_cls_iosel  => ['lib/Heavy/Classify.pm', $REQ, "    require POSIX;\n    require IO::Select; pipe(my \$x, my \$y); IO::Select->new(\$x)->can_read(0.06);\n    my \$here"],
  v_cls_selmy  => ['lib/Heavy/Classify.pm', $REQ, "    require POSIX;\n    select(my \$none, undef, undef, 0.06);\n    my \$here"],
  v_cls_child  => ['lib/Heavy/Classify.pm', $REQ, "    require POSIX;\n    system('sleep', '0.06');\n    my \$here"],
  v_cls_quad   => ['lib/Heavy/Classify.pm', "        push \@r, \$r;\n        \$run += \$r->{w};", "        push \@r, \$r;\n        my \@copy = (\@r) x 40;\n        \$run += \$r->{w};"],
  v_al_late8   => ['bin/repo-sync', '$SIG{ALRM} = sub { kill "TERM", -$pid;', '$SIG{ALRM} = sub { select(undef, undef, undef, 8); kill "TERM", -$pid;'],
  v_cls_child2 => ['lib/Heavy/Classify.pm', $REQ, "    require POSIX;\n    system('sleep', '0.02');\n    my \$here"],
  v_quad_copy  => ['lib/Heavy/Shell.pm', "    my (\$nl) = \@_;\n    while (1) {", "    my (\$nl) = \@_;\n    my \$rest = substr(\$s, pos(\$s) // 0);\n    while (1) {"],
);
my @e = @{ $m{ $ARGV[0] } or die "no mutant $ARGV[0]\n" };
my $file = shift @e;
open my $h, '<', $file or die "$file: $!"; local $/; my $t = <$h>; close $h;
# pairs of (old, new); the extra pair of v_dm_helper is (new, old) order-free: it is written (replacement, text)
my @pairs = ([ $e[0], $e[1] ]);
push @pairs, [ $e[3], $e[2] ] if @e > 2;
for my $p (@pairs) {
    my ($old, $new) = @$p;
    my $n = () = $t =~ /\Q$old\E/g;
    die "$ARGV[0]: '$old' found $n times in $file\n" unless $n == 1;
    my $at = index $t, $old; substr($t, $at, length $old) = $new;
}
open $h, '>', $file or die; print $h $t; close $h;
