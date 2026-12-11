# Heavy::GuardConf: the guard's settings file, $HEAVY_CONFIG_DIR/guard.conf (docs/design/guard-hook.md section 2), lines of
# `key = value`; `#` starts a comment. Read by the guard on every call and written by `heavy guard enforce|observe|off`.
#
#   mode          observe (the default) | enforce | off
#   observe_hint yes: in observe mode the guard adds its suggestion to the call as a note (additionalContext) instead of staying silent
#   log_commands  redacted: the log also stores the command with its secrets cut out (Heavy::Log)
#
# `problem` is set (to what is wrong) when the file is there and the guard cannot use all of it: the doctor shows it.
# file_only => 1 leaves the override out (what `heavy guard` changes is the file). A file that is missing, cannot be read, is not text, or says anything else for `mode` is observe: a damaged settings file can
# never turn enforcement on. HEAVY_GUARD_MODE overrides the file for one process (the tests). Core Perl only, loaded by the guard's
# fast path: nothing but strict and Heavy::Fs (which the guard loads anyway) here.
package Heavy::GuardConf;
use strict;
use warnings;
use Heavy::Fs;

our %MODE = (observe => 1, enforce => 1, off => 1);

# The settings as a hash: { mode, observe_hint, log_commands, ... } with `mode` always one of the three.
sub load {
    my ($config, %o) = @_;
    my %c = (mode => 'observe');
    my ($text, $why) = Heavy::Fs::slurp("$config/guard.conf", 65536);
    if (defined $text) {
        if (length $text <= 65536 && $text !~ /[\x00-\x08\x0e-\x1f]/) {
            my %seen;
            for my $line (split /\n/, $text) {
                $line =~ s/\r\z//;
                unless ($line =~ /^\s*([a-z_]+)\s*=\s*([^\s#]*)\s*(?:#.*)?\z/) { $c{problem} //= 'unreadable mode line' if $line =~ /^\s*mode\b/; next }
                $c{$1} = $2 unless $seen{$1}++;
            }
        }
        else { $c{problem} = 'not a small text file' }
    }
    elsif (-e "$config/guard.conf") { $c{problem} = 'cannot be read' }
    if (!$c{problem} && defined $c{mode} && !$MODE{ $c{mode} }) { $c{problem} = "unknown mode word"; $c{bad_mode} = $c{mode} }
    $c{mode} = 'observe' unless defined $c{mode} && $MODE{ $c{mode} };
    my $env = $ENV{HEAVY_GUARD_MODE};
    $c{mode} = $env if !$o{file_only} && defined $env && $MODE{$env};
    return \%c;
}

# Writes $key = $value into guard.conf (the other lines stay as they are), atomically: a guard that runs meanwhile reads the old
# file or the new one. Returns 1, or dies with the reason.
sub set {
    my ($config, $key, $value) = @_;
    die "bad setting\n" unless $key =~ /^[a-z_]+\z/ && $value =~ /^[A-Za-z0-9_.-]+\z/;
    my $path = "$config/guard.conf";
    my @lines;
    if (open(my $h, '<', $path)) { local $/; my $t = <$h>; close $h; @lines = split /\n/, $t if defined $t && $t !~ /[\x00-\x08\x0e-\x1f]/ && length $t < 65536 }
    my $done;
    for (@lines) { if (!$done && /^\s*\Q$key\E\s*=/) { $_ = "$key = $value"; $done = 1 } }
    @lines = grep { !/^\s*\Q$key\E\s*=/ || $_ eq "$key = $value" } @lines if $done;    # a second line of the same key never wins
    push @lines, "$key = $value" unless $done;
    unless (-d $config) {
        my $old = umask 077;
        my $ok = mkdir($config, 0700) || -d $config;
        umask $old;
        die "cannot create $config: $!\n" unless $ok;
    }
    my $tmp = "$path.$$";
    my $old = umask 077;
    my $ok = open(my $w, '>', $tmp);
    umask $old;
    die "cannot write $tmp: $!\n" unless $ok;
    print $w join("\n", @lines), "\n";
    close($w) or do { unlink $tmp; die "cannot write $tmp: $!\n" };
    rename $tmp, $path or do { my $e = "$!"; unlink $tmp; die "cannot replace $path: $e\n" };
    return 1;
}

1;
