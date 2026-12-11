# Heavy::Fs: what every piece of heavy's state shares: it is for its owner only (tighten), and text in it is one line
# (one_line). Loaded by bin/heavy on every start (the queue's files) and by Heavy::Log and Heavy::Redact (the decisions log),
# so it stays this small. Core Perl only.
package Heavy::Fs;
use strict;
use warnings;

# What an older version created is tightened on first use, what is ours only: a path someone else owns stays as it is.
sub tighten {
    my ($path, $mode) = @_;
    my @st = lstat $path or return;
    chmod $mode, $path if $st[4] == $< && ($st[2] & 07777) != $mode && (-d _ || -f _);
}

# Text for a unit file, a ticket, --status or a log record, which are read line by line: control characters in it (a newline
# in a `sh -c` script, an escape sequence) shown as \n, \t, \r, \xNN.
sub one_line {
    my $s = shift;
    $s =~ s/([\x00-\x1f\x7f])/{ "\n" => '\n', "\t" => '\t', "\r" => '\r' }->{$1} \/\/ sprintf('\x%02x', ord $1)/ge;
    return $s;
}

1;
