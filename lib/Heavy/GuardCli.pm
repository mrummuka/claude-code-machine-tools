# Heavy::GuardCli: the subcommands that read and change the guard, loaded by bin/heavy only when one is asked for, so the queue
# path pays nothing for them (docs/design/guard-hook.md section 2).
#
#   heavy guard [status]                       the mode the guard is in, and where it is set
#   heavy guard report [--since 30d] [--by rule|session|class|head] [--fp] [--json]
#                                              what the guard saw and decided, the false-positive review and the evidence checklist
#   heavy guard enforce [--force]              the guard denies unqueued heavy, install and service calls; refused, with the
#                                              checklist, unless it is met (--force overrides: the checklist advises, the person decides)
#   heavy guard observe                        the guard logs what it would deny and says nothing (the default)
#   heavy guard off                            the guard does nothing at all (the hook stays installed)
#   heavy report fn [--since 30d] [--json]     calls that ran 30 s or more and were classified light or unknown
#
# A mode change writes guard.conf (atomically) and logs guard.mode with the previous mode. Only a person runs these: the guard
# itself refuses a Bash call that contains `heavy guard enforce|observe|off`. Core Perl only.
package Heavy::GuardCli;
use strict;
use warnings;
use Heavy::Fs;
use Heavy::GuardConf;
use Heavy::Log;

my $USAGE = "usage: heavy guard [status | report [--since 30d] [--by rule|session|class|head] [--fp] [--json] | enforce [--force] | observe | off]\n" .
            "       heavy report fn [--since 30d] [--json]\n";

sub main {
    my ($cmd, $args, %o) = @_;
    my $out = $o{out} // \*STDOUT;
    my $err = $o{err} // \*STDERR;
    my %p = (%o, out => $out, err => $err, config => $o{config} // Heavy::Fs::config_dir());
    my @a = @$args;
    if ($cmd eq 'report') {
        my $sub = shift @a // '';
        unless ($sub eq 'fn') { print $err "heavy report: unknown report '$sub'\n$USAGE"; return 2 }
        require Heavy::GuardReport;
        return Heavy::GuardReport::report_fn(\@a, %p);
    }
    my $sub = @a ? shift @a : 'status';
    if ($sub eq 'report') { require Heavy::GuardReport; return Heavy::GuardReport::report(\@a, %p) }
    if ($sub eq 'status') { return status(%p) }
    if ($sub eq 'enforce') { return switch('enforce', \@a, %p) }
    if ($sub eq 'observe' || $sub eq 'off') { return switch($sub, \@a, %p) }
    print $err "heavy guard: unknown subcommand $sub\n$USAGE";
    return 2;
}

sub status {
    my (%p) = @_;
    my $out = $p{out};
    my $file = Heavy::GuardConf::load($p{config}, file_only => 1)->{mode};
    my $now = Heavy::GuardConf::load($p{config})->{mode};
    print $out "heavy guard: mode $now" . ($now ne $file ? " (HEAVY_GUARD_MODE overrides the file, which says $file)" : '') . "\n";
    print $out "  settings: $p{config}/guard.conf" . (-e "$p{config}/guard.conf" ? '' : ' (not there: the default, observe)') . "\n";
    return 0;
}

sub switch {
    my ($mode, $args, %p) = @_;
    my ($out, $err) = @p{qw(out err)};
    my $force = 0;
    for my $a (@$args) {
        if ($a eq '--force' && $mode eq 'enforce') { $force = 1 }
        else { print $err "heavy guard $mode: unexpected argument $a\n$USAGE"; return 2 }
    }
    my $prev = Heavy::GuardConf::load($p{config}, file_only => 1)->{mode};
    my $why;
    if ($mode eq 'enforce' && $prev ne 'enforce') {
        require Heavy::GuardReport;
        my $d = Heavy::GuardReport::collect(since => Heavy::LogRead::since_time('30d', $p{now} // time), now => $p{now} // time);
        my $ready = Heavy::GuardReport::readiness($d);
        my $n = grep { !$_->{met} } @$ready;
        if ($n && !$force) {
            print $err "heavy guard enforce: refused, $n of " . @$ready . " items of the evidence checklist are not met:\n";
            for my $i (@$ready) { printf $err "  [%s] %d. %s\n        %s\n", $i->{met} ? 'x' : ' ', $i->{n}, $i->{title}, $i->{detail} unless $i->{met} }
            print $err "The checklist advises, the person decides: `heavy guard enforce --force` switches anyway. `heavy guard report` shows the whole picture.\n";
            return 1;
        }
        $why = $n ? 'forced' : 'checklist met';
    }
    if ($prev eq $mode) { print $out "heavy guard: already in mode $mode\n"; return 0 }
    my $ok = eval { Heavy::GuardConf::set($p{config}, 'mode', $mode); 1 };
    unless ($ok) { (my $e = $@) =~ s/\n.*//s; print $err "heavy guard $mode: $e\n"; return 1 }
    Heavy::Log::event('guard.mode', mode => $mode, prev => $prev, why => $why);
    print $out "heavy guard: mode $prev -> $mode" . (defined $why && $why eq 'forced' ? ' (forced: the checklist is not met)' : '') . "\n";
    print $out "  takes effect at the next shell call; `heavy guard observe` switches back\n" if $mode eq 'enforce';
    return 0;
}

1;
