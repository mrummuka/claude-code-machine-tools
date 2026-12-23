# Steps.pm: how much work a piece of Perl does, as a number that is the same on an idle and on a busy machine: the statements it
# executes, counted with the debugger's hook. Load it before the modules to be measured (the hook is compiled into them).
#
#   use Steps;  my ($n, @result) = steps(sub { ... });        the statements executed by the sub, and what it returned
#   PERL5OPT="-I<this directory> -MSteps=FILE" perl-program   the statements of the whole run, written to FILE at its end
#
# The debugger does not count inside one statement: a copy of a long string or a regex that backtracks is one step. Where
# that matters the same work is also run uncounted and given a generous limit of CPU time (cpu_seconds). A budget is
# within(COUNT, MOST): a count of next to nothing means that nothing was counted, not that the work was cheap.
package Steps;
use strict;
use warnings;
BEGIN { $^P |= 0x02 }    # compile every statement from here on with a call to DB::DB, made while $DB::single is set
my $file;
sub import {
    my ($class, $to) = @_;
    no strict 'refs';
    if (defined $to) { $file = $to; $DB::single = 1 } else { *{ caller() . "::$_" } = \&$_ for qw(steps within cpu_seconds) }
}
sub within { my ($n, $most) = @_; return $n >= 10 && $n < $most }
# The CPU time of this process (not the clock's: a busy machine does not add to it) that the sub takes, uncounted.
sub cpu_seconds {
    my ($code) = @_;
    my @a = times;
    $code->();
    my @b = times;
    return $b[0] + $b[1] - $a[0] - $a[1];
}
sub steps {
    my ($code) = @_;
    $DB::steps = 0;
    $DB::single = 1;
    my @r = $code->();
    $DB::single = 0;
    return ($DB::steps, @r);
}
END { if (defined $file) { $DB::single = 0; open my $h, '>', $file or die "$file: $!"; print $h "$DB::steps\n"; close $h } }
package DB;
our $steps = 0;
sub DB { $steps++ }
1;
