# Heavy::Fs: what every piece of heavy's state shares: it is for its owner only (tighten), text in it is one line (one_line),
# and where it lives (state_dir, config_dir, token_like, prog_name). Loaded by bin/heavy on every start (the queue's files) and by
# Heavy::Log and Heavy::Redact (the decisions log), so it stays this small. The guard's fast path loads, besides this, only Heavy::Guard,
# Heavy::GuardConf, Heavy::Log and Heavy::Prefilter (and strict, warnings, Fcntl). Core Perl only.
package Heavy::Fs;
use strict;
use warnings;
use Fcntl ();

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

# Text from a record or a transcript is one printable line on the terminal: control characters through one_line, and every other
# character that is not printable ASCII (a C1 control such as CSI is one, too) as \uXXXX.
sub printable {
    my ($s) = @_;
    $s = one_line($s);
    $s =~ s/([^\x20-\x7e])/sprintf('\\u%04x', ord $1)/ge;
    return $s;
}

# A file of ours or somebody else's opened for reading so that it can never block: a FIFO where a settings file should be would hang
# a plain open. Returns the handle, or undef and why.
sub open_regular {
    my ($path) = @_;
    sysopen(my $h, $path, Fcntl::O_RDONLY() | Fcntl::O_NONBLOCK()) or return (undef, $!{ENOENT} ? 'it is not there' : "cannot read it: $!");
    return (undef, 'it is not a regular file') unless -f $h;
    return $h;
}

# The text of a regular file, at most $max bytes + 1 (so that a caller can tell it is longer), or undef and why.
sub slurp {
    my ($path, $max) = @_;
    my ($h, $why) = open_regular($path);
    return (undef, $why) unless $h;
    my $n = read($h, my $text, $max + 1);
    close $h;
    return defined $n ? ($text, undef) : (undef, "cannot read it: $!");
}

# A state file of ours (the probe cache, the gate state) read back: its text, or undef when it is not a regular file of ours (a link,
# someone else's, writable by others), larger than $max bytes, or empty. Never believed on sight: the caller still checks the form.
sub read_private {
    my ($path, $max) = @_;
    my @st = lstat $path or return undef;
    return undef unless -f _ && !-l _ && $st[4] == $< && !($st[2] & 022) && $st[7] <= $max;
    my ($text) = slurp($path, $max);
    return defined $text && length $text && length $text <= $max ? $text : undef;
}

# A state file written whole: to a temporary file of its own (0600, never through a link), then renamed into place, so that a reader
# sees the old text or the new and two writers leave one of the two. Nothing when the directory is not there (it is not made).
sub write_private {
    my ($path, $text) = @_;
    return 0 unless -d ($path =~ s{/[^/]*\z}{}r);
    my $tmp = "$path.new.$$";
    sysopen(my $h, $tmp, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL() | Fcntl::O_NOFOLLOW(), 0600) or return 0;
    my $ok = print {$h} $text;
    $ok = close($h) && $ok;
    return 1 if $ok && rename $tmp, $path;
    unlink $tmp;
    return 0;
}

# The clock a test sets (HEAVY_TEST=1 and HEAVY_TEST_NOW=EPOCH), so that fixture logs and probe sequences have the times the test
# wants; undef otherwise.
sub test_now { return $ENV{HEAVY_TEST} && ($ENV{HEAVY_TEST_NOW} // '') =~ /^\d+(?:\.\d+)?\z/ ? $ENV{HEAVY_TEST_NOW} : undef }

# The seconds between the notes a waiting job prints (and the beats of its job.wait records): 60, or HEAVY_TEST_NOTE_EVERY (a test
# knob) when it is a number, and never below a second: each note runs `top`, which must not happen at every poll.
sub note_interval {
    my ($v) = @_;
    return 60 unless defined $v && $v =~ /^\d+(?:\.\d+)?\z/ && $v > 0;
    return $v < 1 ? 1 : $v;
}

# What a locked file's holder wrote in it, or undef when nobody holds it.
sub holder_of {
    open(my $h, '<', $_[0]) or return undef;
    if (flock($h, Fcntl::LOCK_SH() | Fcntl::LOCK_NB())) { close $h; return undef }    # free
    local $/;
    my $who = <$h> // '';
    close $h;
    $who =~ s/\s+\z//;
    return $who eq '' ? '(no holder info)' : $who;
}

# Where the queue's state lives (the units, the line, the leases, the probe snapshot and the gate state): HEAVY_DIR, else
# ~/.cache/heavy-slots.
sub queue_dir {
    my ($env) = @_;
    $env ||= \%ENV;
    return $env->{HEAVY_DIR} if defined $env->{HEAVY_DIR};
    return ($env->{HOME} // '') . '/.cache/heavy-slots';
}

# Where the decisions and calls logs live: HEAVY_STATE_DIR, else $XDG_STATE_HOME/heavy, else ~/.local/state/heavy.
sub state_dir {
    my ($env) = @_;
    $env ||= \%ENV;
    return $env->{HEAVY_STATE_DIR} if defined $env->{HEAVY_STATE_DIR} && length $env->{HEAVY_STATE_DIR};
    my $base = defined $env->{XDG_STATE_HOME} && length $env->{XDG_STATE_HOME} ? $env->{XDG_STATE_HOME} : ($env->{HOME} // '') . '/.local/state';
    return "$base/heavy";
}

# Where the user's rules, the trusted list and the guard's settings live (guard.conf): HEAVY_CONFIG_DIR, else
# $XDG_CONFIG_HOME/heavy, else ~/.config/heavy.
sub config_dir {
    my ($env) = @_;
    $env ||= \%ENV;
    return $env->{HEAVY_CONFIG_DIR} if defined $env->{HEAVY_CONFIG_DIR} && length $env->{HEAVY_CONFIG_DIR};
    return "$env->{XDG_CONFIG_HOME}/heavy" if defined $env->{XDG_CONFIG_HOME} && length $env->{XDG_CONFIG_HOME};
    return ($env->{HOME} // '') . '/.config/heavy';
}

# A word that looks like a token or a key: a run of 16 hex characters, or of 16 letters and digits in a word that has both.
sub token_like {
    my ($w) = @_;
    return 1 if $w =~ /[0-9a-fA-F]{16}/;
    return 1 if $w =~ /[A-Za-z0-9]{16}/ && $w =~ /\d/ && $w =~ /[A-Za-z]/;
    return 0;
}

# A program name fit for a record: its basename, 1 to 64 characters of [A-Za-z0-9._+-] starting with a letter or digit, and
# not token-like; else undef.
sub prog_name {
    my ($w) = @_;
    return undef unless defined $w;
    $w =~ s{.*/}{};
    return $w =~ /^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}\z/ && !token_like($w) ? $w : undef;
}

1;
