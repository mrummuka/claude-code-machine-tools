# T.pm: the smallest test harness for the classifier's Perl tests. Prints "ok   name" / "FAIL name" lines (the
# format of tests/test_heavy.sh), counts them, and `done` exits non-zero when anything failed.
package T;
use strict;
use warnings;
use Exporter 'import';
our @EXPORT = qw(ok is isnt like done);
# The tests read no git configuration of the machine they run on (a global core.hooksPath would change a push's verdict).
BEGIN { $ENV{GIT_CONFIG_NOSYSTEM} = 1; $ENV{GIT_CONFIG_GLOBAL} = '/dev/null'; delete $ENV{GIT_CONFIG_SYSTEM} }
my ($pass, $fail) = (0, 0);
sub ok   { my ($c, $n) = @_; if ($c) { $pass++; print "ok   $n\n" } else { $fail++; print "FAIL $n\n" } $c }
sub is   { my ($g, $w, $n) = @_; my $c = (defined $g ? $g : '<undef>') eq (defined $w ? $w : '<undef>'); ok($c, $c ? $n : "$n (got '" . ($g // '<undef>') . "', want '" . ($w // '<undef>') . "')") }
sub isnt { my ($g, $w, $n) = @_; my $c = (defined $g ? $g : '<undef>') ne (defined $w ? $w : '<undef>'); ok($c, $c ? $n : "$n (got '" . ($g // '<undef>') . "', wanted anything else)") }
sub like { my ($g, $re, $n) = @_; my $c = defined $g && $g =~ $re; ok($c, $c ? $n : "$n (got '" . ($g // '<undef>') . "', want $re)") }
sub done { print "$pass passed, $fail failed\n"; exit($fail ? 1 : 0) }
1;
