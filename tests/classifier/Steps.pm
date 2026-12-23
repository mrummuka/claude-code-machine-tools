# Steps.pm: how much work a piece of Perl does, as a number that is the same on an idle and on a busy machine: the statements it
# executes, counted with the debugger's hook. Load it before the modules to be measured (the hook is compiled into them).
#
#   use Steps;  my ($n, @result) = steps(sub { ... });        the statements executed by the sub, and what it returned
#   PERL5OPT="-I<this directory> -MSteps=FILE" perl-program   the statements of the whole run, written to FILE at its end
#
# The debugger does not count inside one statement: a copy of a long string or a regex that backtracks is one step.
package Steps;
use strict;
use warnings;
BEGIN { $^P |= 0x02 }    # compile every statement from here on with a call to DB::DB, made while $DB::single is set
my $file;
sub import {
    my ($class, $to) = @_;
    no strict 'refs';
    if (defined $to) { $file = $to; $DB::single = 1 } else { *{ caller() . '::steps' } = \&steps }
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
