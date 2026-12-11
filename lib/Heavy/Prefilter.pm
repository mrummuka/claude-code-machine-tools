# Heavy::Prefilter: the guard's fast path asks one question of the raw text of a hook payload: can this call possibly be one that
# the classifier would call anything but light? (docs/design/classifier.md section 6, "The prefilter"). The answer is one regex,
# made of every word that can begin a heavy, quick, install or service finding (the built-in heads, the resolvers' triggers and the
# first word of every user rule and trusted repository rule), and kept in `prefilter` in the config directory so that the fast path
# reads one small file. A call it does not match is never parsed: that is most of them.
#
# The file has three lines: `v2 REGEX` (an empty REGEX matches everything: a rule with a wildcard head), the files the regex was made
# from (with the size, mtime and inode each had, or `-` when it was not there), separated by tabs, and the lib directory of the code
# that made it. The regex is made again when any of those files is not as it was (a file that arrives with an old mtime by cp -p,
# rsync -t, mv, or a link moved to another file, changes its inode or size), or is as new as the cache (an edit in the second of the
# build), or when another tree's code (another lib directory) made it. One stat of each file, as before. Core Perl only; the classifier is loaded only to make the regex.
package Heavy::Prefilter;
use strict;
use warnings;

# What starts work and is not a word of the classifier's tables (those are Heavy::Classify::all_heads): the `heavy` wrapper itself, a
# script, a string run by a shell, a HEAVY_ setting.
my @TRIGGERS = ('heavy');
# `trust` and `guard` are here for the guard's own refusals: `heavy trust` can be spelled with any name of a link to heavy.
my @RAW = ('\./', '\.sh\b', '\.bash\b', '(?<![\w-])-c\b', 'HEAVY_', '(?<![\w-])(?:trust|guard)(?![\w-])');

# The regex of the prefilter, compiled, or undef when every call must go on (no file, or a file that is not ours, or nothing to say).
# $config: the config directory; $lib: the lib directory of this checkout (its parent has share/heavy/rules.default).
sub load {
    my ($config, $lib) = @_;
    my ($re, $srcs, $mtime, $made_by) = read_file("$config/prefilter");
    if (!defined $re || !defined $made_by || $made_by ne $lib || stale($srcs, $mtime)) {
        my $built = eval { build($config, $lib) };
        ($re, $srcs) = ($built->{regex}, $built->{sources}) if $built;
        return undef unless defined $re;
    }
    return undef unless length $re;    # match everything
    return eval { qr/$re/ };           # a regex that does not compile: match everything
}

# (regex source, [source files], mtime, lib directory) of the prefilter file, or nothing.
sub read_file {
    my ($path) = @_;
    open(my $h, '<', $path) or return;
    my $l1 = <$h>;
    my $l2 = <$h>;
    my $l3 = <$h>;
    my $mtime = (stat $h)[9];
    close $h;
    return unless defined $l1 && $l1 =~ /^v2 (.*)\n\z/s;
    my $re = $1;
    my @src = defined $l2 ? map { /^(\S+) (.*)\z/s ? [ $2, $1 ] : [ $_, '?' ] } split(/\t/, $l2 =~ s/\n\z//r) : ();    # [path, signature]
    my ($lib) = defined $l3 && $l3 =~ /^(.*)\n\z/s ? $1 : undef;
    return ($re, \@src, $mtime, $lib);
}

# What a file is, as far as the cache is concerned: size, mtime and inode (of what a link points to), or `-` when it is not there.
sub signature {
    my ($f) = @_;
    my @s = stat $f or return '-';
    return "$s[7]:$s[9]:$s[1]";
}

sub stale {
    my ($srcs, $mtime) = @_;
    return 1 unless defined $mtime;
    for my $s (@$srcs) {
        my ($f, $sig) = @$s;
        return 1 if signature($f) ne $sig;
        my $m = (stat $f)[9];
        return 1 if defined $m && $m >= $mtime;
    }
    return 0;
}

# Makes the regex and writes the file (atomically). Returns { regex, sources }.
sub build {
    my ($config, $lib) = @_;
    require Heavy::Rules;
    require Heavy::Classify;
    my @src = ("$config/rules", "$config/trusted", "$lib/../share/heavy/rules.default",
               map { "$lib/Heavy/$_" } qw(Classify.pm Classify/Commands.pm Tools.pm Rules.pm Prefilter.pm));
    my %sig = map { $_ => signature($_) } @src;    # before the files are read: a change meanwhile makes the next call build again
    my (%head, $all);
    my $take = sub {
        my ($idx) = @_;
        for my $h (keys %{ $idx->{by} }) { $head{$h} = 1 if grep { $_->{verdict} ne 'light' } @{ $idx->{by}{$h} } }    # a light head cannot start work
        $all = 1 if grep { $_->{verdict} ne 'light' } @{ $idx->{wild} };
    };
    my $builtin = Heavy::Rules::builtin();
    die "the built-in rules cannot be read\n" if @{ $builtin->{errors} };    # a prefilter made from nothing would clear every call
    $take->($builtin);
    my $user = Heavy::Rules::slurp("$config/rules");
    if (defined $user) { $take->(Heavy::Rules::index_rules(Heavy::Rules::parse_text($user, 'u')->{rules})) }
    my $trusted = Heavy::Rules::slurp("$config/trusted") // '';
    for my $line (split /\n/, $trusted) {
        my ($file) = $line =~ /^(\S+)\s/ or next;
        push @src, $file;
        $sig{$file} = signature($file);
        my $t = Heavy::Rules::slurp($file);
        $take->(Heavy::Rules::index_rules(Heavy::Rules::parse_text($t, 'r')->{rules})) if defined $t;
    }
    $head{$_} = 1 for Heavy::Classify::all_heads(), @TRIGGERS;
    my $re = '';
    unless ($all) {
        my @w = map { /^python\z/ ? 'python[\d.]*' : quotemeta } sort grep { length } keys %head;
        $re = '(?:(?<![\w.-])|(?<=\\\\[nrt]))(?:' . join('|', @w) . ')(?![\w-])|' . join('|', @RAW);
    }
    write_file("$config/prefilter", "v2 $re\n" . join("\t", map { "$sig{$_} $_" } @src) . "\n$lib\n");
    return { regex => $re, sources => \@src };
}

sub write_file {
    my ($path, $text) = @_;
    (my $dir = $path) =~ s{/[^/]*\z}{};
    unless (-d $dir) { my $old = umask 077; mkdir $dir, 0700; umask $old }
    my $tmp = "$path.$$";
    my $old = umask 077;
    my $ok = open(my $h, '>', $tmp);
    umask $old;
    return unless $ok;
    print $h $text;
    close($h) or return;
    rename $tmp, $path or unlink $tmp;
}

1;
