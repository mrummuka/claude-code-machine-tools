# Heavy::Cli: the subcommands of `heavy` that read rules and classify commands, loaded by bin/heavy only when one is
# asked for, so the queue path pays nothing for them.
#
#   heavy classify [--json] [--cwd DIR] [--] COMMAND   what the classifier says about COMMAND (docs/design/classifier.md)
#   heavy check-rules [FILE...]                        syntax-check rules files (the built-in, the user's and this
#                                                      repository's, or the files named); exit 1 on an error
#   heavy trust [FILE|DIR]                             trust this repository's .heavy/rules as it is now (the content
#                                                      hash is recorded; an edit makes it untrusted again)
# Core Perl only.
package Heavy::Cli;
use strict;
use warnings;
use Cwd ();
use Heavy::Rules;
use Heavy::Resolve;

sub main {
    my ($cmd, $args, %o) = @_;
    return classify($args, %o) if $cmd eq 'classify';
    return check_rules($args, %o) if $cmd eq 'check-rules';
    return trust($args, %o) if $cmd eq 'trust';
    print STDERR "heavy: unknown subcommand $cmd\n";
    return 2;
}

sub cfgdir { return Heavy::Rules::config_dir(\%ENV) }

sub bytes {
    my ($n) = @_;
    return $n % 1073741824 == 0 ? $n / 1073741824 . 'G' : $n % 1048576 == 0 ? $n / 1048576 . 'M' : $n . 'B';
}

sub classify {
    my ($a, %o) = @_;
    my @a = @$a;
    my ($json, $cwd);
    while (@a && $a[0] =~ /^-/) {
        my $s = shift @a;
        last if $s eq '--';
        if ($s eq '--json') { $json = 1 }
        elsif ($s eq '--cwd') { $cwd = shift @a; return usage('--cwd needs a directory') unless defined $cwd }
        elsif ($s =~ /^--cwd=(.*)\z/s) { $cwd = $1 }
        else { return usage("unknown option $s") }
    }
    return usage('no command to classify') unless @a;
    require Heavy::Classify;
    my $r = Heavy::Classify::classify(join(' ', @a), cwd => $cwd, config_dir => cfgdir(), units => $o{units}, heavy_path => $o{self});
    if ($json) {
        require JSON::PP;
        my %pub = (%$r, findings => [ map { my %f = %$_; delete @f{qw(words at declared_limit quick_at dir gh_repo)}; \%f } @{ $r->{findings} || [] } ]);    # words, at, quick_at, declared_limit, dir, gh_repo: for the log and the guards, not part of the output
        delete @pub{qw(words at)};
        print JSON::PP->new->canonical->pretty->encode(\%pub);
        return 0;
    }
    my @h = ($r->{verdict});
    push @h, "width $r->{width}" if defined $r->{width};
    push @h, 'mem ' . bytes($r->{mem}) if defined $r->{mem};
    push @h, "limit $r->{limit}s" if defined $r->{limit};
    print join('  ', @h), "  ($r->{reason})\n";
    print "  overrides: @{$r->{overrides}}\n" if $r->{overrides};
    print "  advice: $r->{advice}\n" if $r->{advice};
    for my $f (@{$r->{findings}}) {
        print "  $f->{verdict}" . (defined $f->{width} ? " $f->{width}" : '') . "  ($f->{reason})  $f->{cmd}\n" if @{$r->{findings}} > 1;
        print "    note: $f->{note}\n" if $f->{note};
        print "    ignored repo rules (untrusted, would loosen): @{$f->{ignored}}\n" if $f->{ignored};
    }
    return 0;
}

sub usage { print STDERR "heavy classify: $_[0]\nusage: heavy classify [--json] [--cwd DIR] [--] COMMAND\n"; return 2 }

# One file: its errors, as "path: line N: ...". Returns the number of errors.
sub check_text {
    my ($path, $text, $tag) = @_;
    my $p = Heavy::Rules::parse_text($text, $tag);
    print "$path: $_\n" for @{$p->{errors}};
    print "$path: warning: $_\n" for @{$p->{warnings} || []};
    print "ok   $path (" . scalar(@{$p->{rules}}) . " rules)\n" unless @{$p->{errors}};
    return scalar @{$p->{errors}};
}

sub check_rules {
    my ($a, %o) = @_;
    my $bad = 0;
    if (@$a) {
        for my $f (@$a) {
            my ($t, $why) = Heavy::Rules::slurp($f);
            unless (defined $t) { print Heavy::Rules::unusable($f, $why eq 'missing' ? 'cannot read' : $why), "\n"; $bad++; next }
            $bad += check_text($f, $t, 'r');
        }
        return $bad ? 1 : 0;
    }
    my $b = Heavy::Rules::builtin();
    if (@{$b->{errors}}) { print "$_\n" for @{$b->{errors}}; $bad += @{$b->{errors}} }
    else { print 'ok   ' . $b->{file} . ' (' . scalar(@{$b->{rules}}) . " rules)\n" }
    my $cfg = cfgdir();
    my ($ut, $uwhy) = Heavy::Rules::slurp("$cfg/rules");
    if (defined $ut) { $bad += check_text("$cfg/rules", $ut, 'u') }
    elsif (my $e = Heavy::Rules::unusable("$cfg/rules", $uwhy)) { print "$e\n"; $bad++ }
    else { print "none $cfg/rules (no user rules)\n" }
    require POSIX;
    my $root = Heavy::Rules::repo_root(POSIX::getcwd());
    my ($rt, $rwhy) = defined $root ? Heavy::Rules::slurp("$root/.heavy/rules") : ();
    if (my $e = defined $root ? Heavy::Rules::unusable("$root/.heavy/rules", $rwhy) : undef) { print "$e\n"; $bad++ }
    elsif (defined $rt) {
        $bad += check_text("$root/.heavy/rules", $rt, 'r');
        my $L = Heavy::Rules::layers($root, $cfg);
        my $s = $L->{repo}{state};
        print "     $root/.heavy/rules " . ($s eq 'trusted' ? 'is trusted' : $s eq 'changed' ? 'has changed since it was trusted' : 'is untrusted') . ($s eq 'trusted' ? '' : '; its rules that loosen are ignored (heavy trust)') . "\n";
    } else { print "none this repository has no .heavy/rules\n" }
    return $bad ? 1 : 0;
}

sub trust {
    my ($a, %o) = @_;
    return usage_trust() if @$a > 1 || (@$a && $a->[0] =~ /^-/);
    require POSIX;
    my $arg = @$a ? $a->[0] : POSIX::getcwd();
    my $abs = Cwd::abs_path($arg) // Heavy::Resolve::abspath(POSIX::getcwd(), $arg);    # the trust list holds real paths
    my $path = -d $abs ? (Heavy::Rules::repo_root($abs) // $abs) . '/.heavy/rules' : $abs;
    my $r = eval { Heavy::Rules::trust($path, cfgdir()) };
    unless ($r) { print STDERR "heavy trust: $@"; return 1 }
    print "trusted $path\n  sha256 $r->{hash}\n";
    my @lines = split /\n/, $r->{text};
    print "  the rules it now trusts (" . scalar(@{$r->{rules}}) . "):\n";
    print "    $_->{line}: " . join(' ', split ' ', $lines[$_->{line} - 1]) . "\n" for @{$r->{rules}};
    print "  $path: $_\n" for @{$r->{errors}};
    print "  $path: warning: $_\n" for @{$r->{warnings}};
    return @{$r->{errors}} ? 1 : 0;
}
sub usage_trust { print STDERR "usage: heavy trust [FILE|DIR]\n"; return 2 }

1;
