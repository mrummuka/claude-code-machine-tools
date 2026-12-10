# Heavy::Rules: the rules files of the classifier (docs/design/classifier.md section 6): the line format, glob matching,
# the three layers (built-in, user, repository) and trust of a repository's rules by content hash.
#
#   verdict   options        pattern (a glob over the normalised command; * any text, ? one character, the rest literal)
#   heavy     -w 3 -m 4G -t 1800   mvn *
#
# Options: -w N (units), -m SIZE (bytes, K/M/G/T), -t SECONDS, -n NAME (the name of a built-in rule, shown as b:NAME).
# Verdicts: heavy install quick service light. Blank lines and lines starting with # are ignored. A bad line is an error
# of that line only; the others still apply. Core Perl only; Digest::SHA is loaded only to hash a repository's file.
package Heavy::Rules;
use strict;
use warnings;
use Fcntl ();

my $CAP = 65536;
our $WORK = 0;    # rules examined by find() and find_all(), for the caller to pay for
my %VERDICT = map { $_ => 1 } qw(heavy install quick service light);
my %SIZE = (K => 1024, M => 1024**2, G => 1024**3, T => 1024**4);
my (%parsed, $builtin);    # parse results by file text; the built-in set

# The directory of the user's rules, the trusted list and the guard's settings.
sub config_dir {
    my ($env) = @_;
    $env ||= \%ENV;
    return $env->{HEAVY_CONFIG_DIR} if defined $env->{HEAVY_CONFIG_DIR} && length $env->{HEAVY_CONFIG_DIR};
    return "$env->{XDG_CONFIG_HOME}/heavy" if defined $env->{XDG_CONFIG_HOME} && length $env->{XDG_CONFIG_HOME};
    return ($env->{HOME} // '') . '/.config/heavy';
}

# parse_text($text, $source) -> { rules => [...], errors => ["line N: ..."], warnings => [...] }. $source is the id letter
# (b built-in, u user, r repository): a rule's id is "u:<line>", or "b:<name>" for a named built-in rule.
sub parse_text {
    my ($text, $source) = @_;
    my $key = "$source\0$text";
    return $parsed{$key} if $parsed{$key};
    my (@rules, @errors, @warnings);
    my $n = 0;
  LINE:
    for my $raw (split /\n/, $text) {
        $n++;
        $raw =~ s/\r\z//;    # a file with Windows line endings
        next if $raw =~ /^\s*(?:#|$)/;
        my $bad = sub { push @errors, "line $n: $_[0]" };
        if ($raw =~ /[^\x09\x20-\x7e]/) { $bad->('a control character or non-ASCII text'); next }
        my @tok = split ' ', $raw;
        my $verdict = shift @tok;
        unless ($VERDICT{$verdict}) { $bad->("'$verdict' is not a verdict (heavy, install, quick, service, light)"); next }
        my %o = (verdict => $verdict, line => $n);
        while (@tok && $tok[0] =~ /^-/) {
            my $opt = shift @tok;
            unless ($opt =~ /^-([wmtn])(.*)\z/s) { $bad->("unknown option $opt"); next LINE }
            my ($k, $v) = ($1, $2);
            $v = shift @tok if $v eq '' && @tok;
            if (!defined $v || $v eq '') { $bad->("option -$k needs a value"); next LINE }
            if ($k eq 'w') {
                unless ($v =~ /^[1-9]\d*\z/ && $v <= 64) { $bad->("-w takes a whole number of units from 1 to 64, not '$v'"); next LINE }
                $o{w} = $v + 0;
            } elsif ($k eq 't') {
                unless ($v =~ /^[1-9]\d*\z/ && $v <= 86400) { $bad->("-t takes seconds from 1 to 86400, not '$v'"); next LINE }
                $o{t} = $v + 0;
            } elsif ($k eq 'm') {
                unless ($v =~ /^([1-9]\d*)([KMGT]?)B?\z/i) { $bad->("-m takes a size such as 512M or 4G, not '$v'"); next LINE }
                $o{m} = $1 * ($2 ? $SIZE{uc $2} : 1);
            } else {
                unless ($v =~ /^[\w.-]+\z/) { $bad->("-n takes a name of letters, digits, _ . -, not '$v'"); next LINE }
                $o{name} = $v;
            }
        }
        my $pattern = join ' ', @tok;
        unless (length $pattern) { $bad->('no pattern'); next }
        if (length $pattern > 1000) { $bad->('the pattern is longer than 1000 characters'); next }
        push @warnings, "line $n: the pattern matches every command" if $pattern =~ /^\*+\z/;
        $o{pattern} = $pattern;
        $o{loosening} = $verdict eq 'light' || $verdict eq 'quick' ? 1 : 0;
        $o{id} = $source eq 'b' && defined $o{name} ? "b:$o{name}" : "$source:$n";
        $o{order} = @rules;
        $o{segs} = compile($pattern);
        push @rules, \%o;
    }
    return $parsed{$key} = { rules => \@rules, errors => \@errors, warnings => \@warnings };
}

# A glob as its pieces between the stars. A piece is [text, regex]: the regex only where the piece has a ? in it.
sub compile {
    my ($pat) = @_;
    return [ map { my $p = $_; my $re; if ($p =~ /\?/) { (my $r = quotemeta $p) =~ s/\\\?/./g; $re = qr/(?s:$r)/ } [$p, $re] } split /\*/, $pat, -1 ];
}

sub seg_at {    # does the piece match $text at $pos (as far as its length goes)?
    my ($seg, $text, $pos) = @_;
    my ($p, $re) = @$seg;
    return 0 if $pos < 0 || $pos + length $p > length $text;
    if ($re) { pos($text) = $pos; return $text =~ /\G$re/gc ? 1 : 0 }
    return substr($text, $pos, length $p) eq $p ? 1 : 0;
}

sub glob_match { my ($pat, $text) = @_; return match_segs(compile($pat), $text) }

# Anchored glob match without backtracking: the first piece at the start, the last at the end, the others at their first
# place after the one before (leftmost is enough, with a * between the pieces).
sub match_segs {
    my ($segs, $text) = @_;
    my @s = @$segs;
    return seg_at($s[0], $text, 0) && length $s[0][0] == length $text ? 1 : 0 if @s == 1;
    my $first = shift @s;
    my $last = pop @s;
    return 0 unless seg_at($first, $text, 0);
    my $pos = length $first->[0];
    for my $m (@s) {
        my ($p, $re) = @$m;
        if ($re) {
            pos($text) = $pos;
            return 0 unless $text =~ /$re/g;
            $pos = $+[0];
        } else {
            my $i = index($text, $p, $pos);
            return 0 if $i < 0;
            $pos = $i + length $p;
        }
    }
    my $at = length($text) - length $last->[0];
    return $at >= $pos && seg_at($last, $text, $at) ? 1 : 0;
}

# An index over a list of rules: by the first word of the pattern when it has no wildcard, else in a list of its own.
sub index_rules {
    my ($rules) = @_;
    my %by;
    my @wild;
    for my $r (@$rules) {
        my ($head) = $r->{pattern} =~ /^(\S+)/;
        if ($head =~ /[*?]/) { push @wild, $r } else { push @{$by{$head}}, $r }
    }
    return { rules => $rules, by => \%by, wild => \@wild };
}

# The first rule, in file order, that matches the normalised command.
sub find {
    my ($idx, $cmd) = @_;
    my ($head) = $cmd =~ /^(\S+)/;
    my $best;
    for my $list ($idx->{by}{$head // ''}, $idx->{wild}) {
        next unless $list;
        for my $r (@$list) {
            last if $best && $r->{order} > $best->{order};
            $WORK++;
            if (match_segs($r->{segs}, $cmd)) { $best = $r; last }
        }
    }
    return $best;
}

# Every rule that matches, in file order (what the untrusted layer needs: which of its lines loosen, which tighten).
sub find_all {
    my ($idx, $cmd) = @_;
    my ($head) = $cmd =~ /^(\S+)/;
    my @cand = (@{$idx->{by}{$head // ''} || []}, @{$idx->{wild}});
    $WORK += @cand;
    return sort { $a->{order} <=> $b->{order} } grep { match_segs($_->{segs}, $cmd) } @cand;
}

# The text of a file of at most $cap bytes (default 64 KiB), or undef. Only a regular file is read, and it is opened without
# waiting (a FIFO, a device, a symlink to /dev/zero is refused, never read). In list context the second value says why:
# missing, cannot read, not a regular file, too large.
sub slurp {
    my ($path, $cap) = @_;
    $cap //= $CAP;
    my $fail = sub { return wantarray ? (undef, $_[0]) : undef };
    sysopen(my $h, $path, Fcntl::O_RDONLY() | Fcntl::O_NONBLOCK()) or return $fail->($!{ENOENT} || $!{ENOTDIR} ? 'missing' : 'cannot read');
    my @st = stat $h;
    return $fail->('not a regular file') unless @st && -f _;
    return $fail->('too large') if $st[7] > $cap;
    binmode $h;
    my $n = read($h, my $t, $cap + 1);
    return $fail->('cannot read') unless defined $n;
    return $fail->('too large') if $n > $cap;
    return wantarray ? ($t, '') : $t;
}

# A file the person wrote (a rules file) that cannot be used: the error line for it, or undef when it is just not there.
sub unusable { my ($path, $why) = @_; return undef if !defined $why || $why eq '' || $why eq 'missing'; return "$path: " . ($why eq 'too large' ? 'the file is too large (over 64 KiB) and is ignored' : $why eq 'not a regular file' ? 'not a regular file; ignored' : 'cannot read the file') }

# The built-in rules, parsed once per process.
sub builtin {
    return $builtin if $builtin;
    my ($dir) = __FILE__ =~ m{^(.*?)/?lib/Heavy/Rules\.pm\z};    # a relative @INC entry gives a relative __FILE__
    $dir = '.' unless length $dir;
    my $path = "$dir/share/heavy/rules.default";
    my $text = slurp($path, 1 << 20);
    my $p = parse_text(defined $text ? $text : '', 'b');
    $_->{file} = $path for @{$p->{rules}};
    return $builtin = { %{index_rules($p->{rules})}, file => $path, errors => [ map { "$path: $_" } @{$p->{errors}}, defined $text ? () : ('cannot read the file') ] };
}

# The nearest ancestor of $dir (itself included) that has a .git, a directory or a file (a worktree). While $ROOTS is a hash
# (the classifier sets one per call) each directory is looked at once, so a chain of directories is one stat per step.
our $ROOTS;
sub repo_root {
    my ($dir) = @_;
    my ($d, @seen, $r) = ($dir);
    while (length $d) {
        if ($ROOTS && exists $ROOTS->{$d}) { $r = $ROOTS->{$d}; last }
        push @seen, $d;
        if (-e "$d/.git") { $r = $d; last }
        last unless $d =~ s{/[^/]*\z}{};
    }
    if ($ROOTS) { $ROOTS->{$_} = $r for @seen }    # every directory passed has the same root
    return $r;
}

sub sha256 { require Digest::SHA; return Digest::SHA::sha256_hex($_[0]) }

# The recorded trust: { path => hash } from $cfg/trusted (lines "<absolute path> <sha256>").
sub trusted_list {
    my ($cfg) = @_;
    my $t = slurp("$cfg/trusted");
    my %h;
    for (split /\n/, $t // '') { $h{$1} = $2 if /^(.*) ([0-9a-f]{64})\z/ }
    return \%h;
}

# Everything the classifier needs for a directory: the layers as indexes, and what is known about the repository's file.
#   builtin, user, repo_trusted, repo_untrusted: indexes (see index_rules)
#   repo: undef, or { root, file, state => untrusted|trusted|changed, hash, loosening => N }
#   errors: ["<file>: line N: ..."] for the user's and the repository's files (the built-in file is checked by builtin()).
sub layers {
    my ($dir, $cfg) = @_;
    my %L = (builtin => builtin(), errors => []);
    my $upath = "$cfg/rules";
    my ($utext, $uwhy) = slurp($upath);
    my $up = parse_text($utext // '', 'u');
    $L{user} = index_rules($up->{rules});
    push @{$L{errors}}, map { "$upath: $_" } @{$up->{errors}};
    push @{$L{errors}}, grep { defined } unusable($upath, $uwhy);
    $L{repo_trusted} = $L{repo_untrusted} = index_rules([]);
    my $root = repo_root($dir);
    my $rpath = defined $root ? "$root/.heavy/rules" : undef;
    my ($rtext, $rwhy) = defined $rpath ? slurp($rpath) : ();
    push @{$L{errors}}, grep { defined } unusable($rpath, $rwhy);
    return \%L unless defined $rtext;
    my $rp = parse_text($rtext, 'r');
    push @{$L{errors}}, map { "$rpath: $_" } @{$rp->{errors}};
    my $entry = trusted_list($cfg)->{$rpath};
    my $hash = defined $entry ? sha256($rtext) : undef;    # only hashed when there is an entry to compare with
    my $state = !defined $entry ? 'untrusted' : $entry eq $hash ? 'trusted' : 'changed';
    my $idx = index_rules($rp->{rules});
    if ($state eq 'trusted') { $L{repo_trusted} = $idx } else { $L{repo_untrusted} = $idx }
    $L{repo} = { root => $root, file => $rpath, state => $state, hash => $hash, rules => $rp->{rules}, loosening => scalar grep { $_->{loosening} } @{$rp->{rules}} };
    return \%L;
}

# Record that the person trusts this exact content of a rules file: $cfg/trusted gets "<path> <sha256>", replacing
# an older entry for the same path. Returns { hash, errors, warnings, rules, text } (what was trusted, as parsed).
sub trust {
    my ($path, $cfg) = @_;
    my $text = slurp($path);
    die "cannot read $path\n" unless defined $text;
    my $hash = sha256($text);
    my $list = trusted_list($cfg);
    $list->{$path} = $hash;
    unless (-d $cfg) { require File::Path; File::Path::make_path($cfg, { mode => 0700 }) }
    my $tmp = "$cfg/trusted.new.$$";
    my $old = umask 077;
    open my $h, '>', $tmp or do { umask $old; die "cannot write $tmp: $!\n" };
    print $h "$_ $list->{$_}\n" for sort keys %$list;
    close $h or do { umask $old; die "cannot write $tmp: $!\n" };
    umask $old;
    rename $tmp, "$cfg/trusted" or die "cannot write $cfg/trusted: $!\n";
    my $p = parse_text($text, 'r');
    return { hash => $hash, errors => $p->{errors}, warnings => $p->{warnings}, rules => $p->{rules}, text => $text };
}

1;
