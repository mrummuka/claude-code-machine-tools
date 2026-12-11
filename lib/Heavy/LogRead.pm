# Heavy::LogRead: the queries behind `heavy log` (docs/design/decisions-log.md section 6): the records of the decisions log (or the
# calls log), newest first through the generations .3 .2 .1 and the current file, filtered, and shown as lines, as JSON or as
# counts. Read-only: a query makes no state, not even the key. Loaded only by `heavy log`; core Perl only.
#
#   heavy log [-n N|all] [--since TIME] [--ev EVENTS] [--class CLASS] [--mine | --session KEY] [--cmd COMMAND]
#             [--calls] [--json] [--summary]
#
# Fast on a log at its cap: the file is read from its end in blocks, and a line is tested with substring and regex checks on
# its text (event, session, class, hash, time) before anything is decoded; only the records that are shown are decoded, and a
# query for the last records, or the last hours, stops reading as soon as it has them.
package Heavy::LogRead;
use strict;
use warnings;
use Fcntl ();
use Heavy::Log;

my $BLOCK = 131072;
my $SLACK = 120;    # records are appended in the order they were stamped, give or take the writers that ran at the same moment

sub main {
    my ($args, %o) = @_;
    my $out = $o{out} // \*STDOUT;
    my $err = $o{err} // \*STDERR;
    my $now = $o{now} // time;
    my $q = parse($args, $now);
    unless (ref $q) { print $err "heavy log: $q\nusage: heavy log [-n N|all] [--since TIME] [--ev EVENTS] [--class CLASS] [--mine | --session KEY] [--cmd COMMAND] [--calls] [--json | --summary]\n"; return 2 }

    my $which = $q->{calls} ? 'calls' : 'decisions';
    my @gen = reverse grep { -e $_ || -l $_ } Heavy::Log::generation_paths($which);    # newest first; what is there but is not a file is said below
    unless (@gen) { print $err "heavy log: no $which log yet (" . Heavy::Log::state_dir() . ")\n"; return 0 }

    my @need;    # substrings a line must hold
    if (defined $q->{session}) { push @need, '"sess":' . Heavy::Log::str($q->{session}, 120) }
    push @need, '"class":' . Heavy::Log::str($q->{class}, 200) if defined $q->{class};
    if (defined $q->{cmd}) {
        require Heavy::Shape;
        my $h = Heavy::Shape::hash_of($q->{cmd}, units => $o{units}, heavy_path => $o{self});
        unless (defined $h) { print $err "heavy log: no key yet: nothing has been logged with a hash, so there is nothing to find by command\n"; return 0 }
        push @need, qq("h":"$h");
    }
    my $evs = $q->{ev};
    my $since = $q->{since};

    my (@keep, %by_ev, %by_class, %by_sess, $count, $first, $last, $damaged);
    $damaged = 0;
    my $unreadable = '';
    my $limit = $q->{summary} || $q->{n} eq 'all' ? undef : $q->{n};
    for my $file (@gen) {
        last if defined $since && ((stat $file)[9] // 0) < $since;    # an older file than the period: so are the rest
        my $done = each_line_reverse($file, \$unreadable, sub {
            my ($line) = @_;
            unless ($line =~ /^\{"t":(\d+(?:\.\d+)?),"ev":"([^"]*)".*\}\z/s) { $damaged++ if $line =~ /\S/; return 1 }
            my ($t, $ev) = ($1, $2);
            return 0 if defined $since && $t < $since - $SLACK;
            return 1 if defined $since && $t < $since;
            return 1 if $evs && !ev_wanted($evs, $ev);
            for my $n (@need) { return 1 if index($line, $n) < 0 }
            if ($q->{summary}) {
                $count++;
                $first = $t if !defined $first || $t < $first;
                $last = $t if !defined $last || $t > $last;
                $by_ev{$ev}++;
                $by_class{$1}++ if $line =~ /"class":"([^"]*)"/;
                $by_sess{$1}++ if $line =~ /"sess":"([^"]*)"/;
                return 1;
            }
            push @keep, [$t, $line];
            return !(defined $limit && @keep >= $limit);
        });
        last unless $done;
    }

    if ($q->{summary}) { summary($q, $out, $which, $count // 0, $first, $last, \%by_ev, \%by_class, \%by_sess, $damaged) }
    else {
        for my $r (reverse @keep) {
            if ($q->{json}) { print $out "$r->[1]\n"; next }
            my $line = format_line($r->[1]);
            if (defined $line) { print $out "$line\n" } else { $damaged++ }
        }
    }
    print $err "$damaged damaged line" . ($damaged == 1 ? '' : 's') . " skipped\n" if $damaged && !$q->{summary};
    print $err $unreadable if length $unreadable;
    return length $unreadable ? 1 : 0;
}

sub parse {
    my ($args, $now) = @_;
    my %q = (n => 20);
    my @a = @$args;
    my $need = sub { my ($opt) = @_; return @a ? shift @a : undef };
    while (@a) {
        my $s = shift @a;
        my $v;
        if ($s =~ /^(--(?:since|ev|session|cmd|class))=(.*)\z/s) { ($s, $v) = ($1, $2) }
        elsif ($s =~ /^-n(.+)\z/) { ($s, $v) = ('-n', $1) }
        if ($s eq '-n') {
            $v //= $need->();
            return '-n takes a number or all' unless defined $v && $v =~ /^(?:[1-9]\d*|all)\z/;
            $q{n} = $v;
        }
        elsif ($s eq '--since') {
            $v //= $need->();
            return '--since takes a time: 90s, 30m, 2h, 7d (a plain number is minutes) or a date, 2026-12-10' unless defined $v;
            my $t = since_time($v, $now);
            return "--since $v: not a time (90s, 30m, 2h, 7d, a plain number of minutes, or a date, 2026-12-10)" unless defined $t;
            $q{since} = $t;
        }
        elsif ($s eq '--ev') {
            $v //= $need->();
            return '--ev takes events, comma separated (job.quick, quick.*, would_deny)' unless defined $v && length $v;
            push @{ $q{ev} }, grep { length } split /,/, $v;
        }
        elsif ($s eq '--class') {
            $v //= $need->();
            return '--class takes a verdict (light, quick, heavy, install, service, unknown, wrapped)' unless defined $v && length $v;
            $q{class} = $v;
        }
        elsif ($s eq '--session') {
            $v //= $need->();
            return '--session takes a session key (claude:<id>)' unless defined $v && length $v;
            return '--mine and --session do not go together' if $q{mine};
            $q{session} = $v;
        }
        elsif ($s eq '--mine') {
            return '--mine and --session do not go together' if defined $q{session};
            $q{mine} = 1;
            $q{session} = Heavy::Log::session_key();
        }
        elsif ($s eq '--cmd') {
            $v //= $need->();
            return '--cmd takes a command line' unless defined $v && length $v;
            $q{cmd} = $v;
        }
        elsif ($s eq '--calls') { $q{calls} = 1 }
        elsif ($s eq '--json') { $q{json} = 1 }
        elsif ($s eq '--summary') { $q{summary} = 1 }
        elsif ($s =~ /^-/) { return "unknown option $s" }
        else { return "unexpected argument $s" }
    }
    return \%q;
}

# 90s, 30m, 2h, 7d (a plain number is minutes, as for --urgent), or a local date (2026-12-10, 2026-12-10T08:30, with seconds too).
sub since_time {
    my ($v, $now) = @_;
    return $now - $1 * { s => 1, m => 60, h => 3600, d => 86400, '' => 60 }->{$2} if $v =~ /^([1-9]\d*)([smhd]?)\z/;
    if (my ($y, $mo, $d, $h, $mi, $s) = $v =~ /^(\d{4})-(\d\d)-(\d\d)(?:[T ](\d\d):(\d\d)(?::(\d\d))?)?\z/) {
        require POSIX;
        return undef if $mo < 1 || $mo > 12 || $d < 1 || $d > 31 || ($h // 0) > 23 || ($mi // 0) > 59 || ($s // 0) > 59;
        my @t = ($s // 0, $mi // 0, $h // 0, $d, $mo - 1, $y - 1900);
        my $t = POSIX::mktime(@t);
        my @back = localtime $t;
        return undef unless $back[3] == $d && $back[4] == $mo - 1;    # the 30th of February comes back as the 2nd of March
        return $t;
    }
    return undef;
}

# An event wanted by --ev: its whole name, the part after its dot (would_deny), or a prefix with a star (quick.*, guard.*).
sub ev_wanted {
    my ($want, $ev) = @_;
    for my $w (@$want) {
        return 1 if $w eq $ev;
        return 1 if $w =~ /^(.*)\*\z/ && index($ev, $1) == 0;
        return 1 if $ev =~ /\.\Q$w\E\z/;
    }
    return 0;
}

# Calls $cb with the lines of a file, the last one first, until it returns false. Returns false when $cb stopped it. A file that
# is there but cannot be read is said so in $$unreadable (a file that is not there is no records, and no news).
sub each_line_reverse {
    my ($path, $unreadable, $cb) = @_;
    my $h;
    unless (sysopen($h, $path, Fcntl::O_RDONLY() | Fcntl::O_NONBLOCK())) {
        $$unreadable .= "heavy log: cannot read $path: $!\n" unless $!{ENOENT};
        return 1;
    }
    unless (-f $h) { $$unreadable .= "heavy log: cannot read $path: not a regular file\n"; return 1 }
    my $pos = -s $h;
    my $carry = '';
    while ($pos > 0) {
        my $n = $pos < $BLOCK ? $pos : $BLOCK;
        $pos -= $n;
        sysseek($h, $pos, 0);
        my ($buf, $got) = ('', 0);
        while ($got < $n) { my $r = sysread($h, $buf, $n - $got, $got); last unless $r; $got += $r }
        my @l = split /\n/, $buf . $carry, -1;
        $carry = $pos > 0 ? shift @l : '';
        for my $line (reverse @l) { next unless length $line; return 0 unless $cb->($line) }
    }
    return 0 if length $carry && !$cb->($carry);
    return 1;
}

# One record as a line: time, event, session, shape, class/rule, then the other fields in the table's order.
sub format_line {
    my ($line) = @_;
    require JSON::PP;
    my $r = eval { JSON::PP->new->utf8->decode($line) } or return undef;
    return undef unless ref $r eq 'HASH';
    require POSIX;
    my %skip = map { $_ => 1 } qw(t ev v sess pid job cwd prog sub flags argc shape ncmd class rule h);
    my @out = (POSIX::strftime('%Y-%m-%d %H:%M:%S', localtime int($r->{t} // 0)), $r->{ev} // '?');
    my $sess = $r->{sess} // 'none';
    $sess = substr($sess, 0, 18) . '..' if length $sess > 20;
    push @out, $sess;
    push @out, $r->{shape} if defined $r->{shape};
    push @out, "$r->{class}/" . ($r->{rule} // '') if defined $r->{class};
    my @kv;
    for my $k (Heavy::Log::field_order(), sort keys %$r) {
        next if $skip{$k} || !exists $r->{$k};
        my $v = delete $r->{$k};
        push @kv, "$k=" . (ref $v eq 'ARRAY' ? join(',', @$v) : ref $v ? '?' : JSON::PP::is_bool($v) ? ($v ? 'true' : 'false') : $v);
    }
    return printable(join('  ', @out) . (@kv ? '  ' . join(' ', @kv) : ''));
}

# Text from a record is one printable line on the terminal: control characters through the owner of that rule (Heavy::Fs::one_line),
# and every other character that is not printable ASCII (a C1 control such as CSI is one, too) as \uXXXX.
sub printable {
    my ($s) = @_;
    require Heavy::Fs;
    $s = Heavy::Fs::one_line($s);
    $s =~ s/([^\x20-\x7e])/sprintf('\\u%04x', ord $1)/ge;
    return $s;
}

sub summary {
    my ($q, $out, $which, $count, $first, $last, $by_ev, $by_class, $by_sess, $damaged) = @_;
    if ($q->{json}) {
        require JSON::PP;
        print $out JSON::PP->new->canonical->encode({ log => $which, records => $count + 0, first => $first, last => $last,
            by_ev => $by_ev, by_class => $by_class, by_sess => $by_sess, damaged => $damaged + 0 }), "\n";
        return;
    }
    require POSIX;
    my $when = sub { POSIX::strftime('%Y-%m-%d %H:%M', localtime int $_[0]) };
    print $out "$which: $count records" . (defined $first ? ', ' . $when->($first) . ' to ' . $when->($last) : '') . "\n";
    print $out "  $damaged damaged line" . ($damaged == 1 ? '' : 's') . " skipped\n" if $damaged;
    for my $part (['by event', $by_ev], ['by class', $by_class], ['by session', $by_sess]) {
        my ($title, $h) = @$part;
        next unless %$h;
        print $out "$title:\n";
        my @k = sort { $h->{$b} <=> $h->{$a} || $a cmp $b } keys %$h;
        splice @k, 10 if @k > 10;
        printf $out "  %-30s %d\n", printable($_), $h->{$_} for @k;
    }
}

1;
