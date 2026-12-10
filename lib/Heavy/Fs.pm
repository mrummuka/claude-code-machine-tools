# Heavy::Fs: what every piece of heavy's state shares about files: it is for its owner only. Loaded by bin/heavy on every start
# (the queue's directories) and by Heavy::Log (the decisions log's), so it stays this small. Core Perl only.
package Heavy::Fs;
use strict;
use warnings;

# What an older version created is tightened on first use, what is ours only: a path someone else owns stays as it is.
sub tighten {
    my ($path, $mode) = @_;
    my @st = lstat $path or return;
    chmod $mode, $path if $st[4] == $< && ($st[2] & 07777) != $mode && (-d _ || -f _);
}

1;
