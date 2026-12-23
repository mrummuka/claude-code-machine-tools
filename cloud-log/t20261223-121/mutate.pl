# mutate.pl NAME: apply the product mutant NAME to the tree in the current directory; dies if its text is not there
use strict; use warnings;
my %m = (
  npoll3       => ['bin/heavy', 'my $npoll = $poll < 0.1 ? $poll : 0.1;', 'my $npoll = 3;'],
  npoll3sel    => ['bin/heavy', 'Time::HiRes::sleep($npoll);', 'select(undef, undef, undef, 3);'],
  deadman6     => ['lib/Heavy/Job.pm', "        kill 'CONT', job_scan(\$job_id, \$pid);", "        sleep 6;\n        kill 'CONT', job_scan(\$job_id, \$pid);"],
  deadman6hr   => ['lib/Heavy/Job.pm', "        kill 'CONT', job_scan(\$job_id, \$pid);", "        Time::HiRes::sleep(6);\n        kill 'CONT', job_scan(\$job_id, \$pid);"],
  deadman6sel  => ['lib/Heavy/Job.pm', "        kill 'CONT', job_scan(\$job_id, \$pid);", "        select(undef, undef, undef, 6);\n        kill 'CONT', job_scan(\$job_id, \$pid);"],
  sweepgrace   => ['lib/Heavy/Job.pm', 'while (@alive = still_running(@alive)) { last if Time::HiRes::time() >= $deadline; Time::HiRes::sleep(0.1) }', 'Time::HiRes::sleep(0.1) while Time::HiRes::time() < $deadline; @alive = still_running(@alive);'],
  beat3        => ['bin/heavy', '$next_beat = $waited + $note_every if $beat;', '$next_beat = $waited + 3 * $note_every if $beat;'],
  limit3x      => ['bin/repo-sync', 'alarm $t; waitpid $pid, 0;', 'alarm 3*$t; waitpid $pid, 0;'],
  quadratic    => ['lib/Heavy/Shell.pm', "    my (\$nl) = \@_;\n    while (1) {", "    my (\$nl) = \@_;\n    my \$rest = substr(\$s, pos(\$s) // 0);\n    while (1) {"],
  clswait      => ['lib/Heavy/Classify.pm', "    require POSIX;\n", "    require POSIX;\n    select(undef, undef, undef, 0.06);\n"],
  clswaithr    => ['lib/Heavy/Classify.pm', "    require POSIX;\n", "    require POSIX;\n    require Time::HiRes; Time::HiRes::sleep(0.06);\n"],
  wide4        => ['bin/heavy', "    \$width = \$w;\n    \$explicit_width = 1;", "    \$width = \$w == 4 ? 3 : \$w;\n    \$explicit_width = 1;"],
  defless      => ['bin/heavy', 'my $width = $default_width;', 'my $width = $default_width > 1 ? $default_width - 1 : 1;'],
);
my ($file, $old, $new) = @{ $m{ $ARGV[0] } or die "no mutant $ARGV[0]\n" };
open my $h, '<', $file or die; local $/; my $t = <$h>; close $h;
my $n = () = $t =~ /\Q$old\E/g;
die "$ARGV[0]: '$old' found $n times in $file\n" unless $n == 1;
$t =~ s/\Q$old\E/$new/;
open $h, '>', $file or die; print $h $t; close $h;
