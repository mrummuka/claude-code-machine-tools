# Heavy::GuardReport: what the guard's logs say about the guard (docs/design/guard-hook.md section 2): `heavy guard report`, the
# evidence checklist that decides whether `heavy guard enforce` is ready, and `heavy report fn` (calls that ran long but were
# classified light). Read-only: it reads decisions.jsonl and calls.jsonl, newest records first, and makes no state. Everything it
# prints comes from the records, which hold shapes and codes only, never a value of a command. Loaded only by `heavy guard` and
# `heavy report`; core Perl only.
package Heavy::GuardReport;
use strict;
use warnings;
use Heavy::GuardConf;
use Heavy::Fs;
use Heavy::Log;
use Heavy::LogRead;

my $SLACK = 3600;       # a record may be this much out of order with its file
my $RUN = 200;          # the scan, newest first, ends after this many records in a row older than the window (one stray old record is not the end)
my $WINDOW = 3600;      # a wrapped call within this long of a would-deny is "the agent ran the wrapped form"
our %BUDGET = (p95_ms => 40);    # section 4: heavy-looking calls p95 40 ms (60 with a package.json resolution)

# The records of one log since $since (epoch seconds), whose lines hold one of @needles, decoded, newest first.
sub scan {
    my ($which, $since, $needles, $cb, $damaged) = @_;
    require JSON::PP;
    my $js = JSON::PP->new->utf8;
    my $unreadable = '';
    my $old_run = 0;
    for my $file (reverse grep { -e $_ || -l $_ } Heavy::Log::generation_paths($which)) {
        last if $since && ((stat $file)[9] // 0) < $since;
        Heavy::LogRead::each_line_reverse($file, \$unreadable, sub {
            my ($line) = @_;
            unless ($line =~ /^\{"t":(\d+(?:\.\d+)?),"ev":"([^"]*)"/) { $$damaged++ if $damaged && $line =~ /\S/; return 1 }
            my ($t, $ev) = ($1, $2);
            if ($since && $t < $since - $SLACK) { return $old_run++ >= $RUN ? 0 : 1 }
            $old_run = 0;
            return 1 if $since && $t < $since;
            my $hit = 0;
            for my $n (@$needles) { if (index($line, $n) >= 0) { $hit = 1; last } }
            return 1 unless $hit;
            my $r = eval { $js->decode($line) };
            if (ref $r eq 'HASH') { $cb->($r) } elsif ($damaged) { $$damaged++ }
            return 1;
        });
    }
}

# collect(since => epoch, now => epoch): everything the report needs, as a hash.
sub collect {
    my (%o) = @_;
    my $now = $o{now} // time;
    my $since = $o{since} // 0;
    my %d = (now => $now, since => $since, damaged => 0, passes => [], denials => [], errors => [], modes => [], lat => [], ends => {}, long => [],
             self => {}, starts => 0, matched_starts => 0, job_end => 0, job_overrun => 0, first => undef, last => undef, days => {}, wrapped => {});
    my $damaged = 0;
    scan('decisions', $since, ['"ev":"guard.', '"ev":"job.overrun"', '"ev":"job.end"'], sub {
        my ($r) = @_;
        $r->{t} = $now if defined $r->{t} && $r->{t} > $now;    # a record from the future (a clock set ahead) is of now: it must not stretch the span
        my $ev = $r->{ev};
        if ($ev eq 'job.end') { $d{job_end}++; return }
        if ($ev eq 'job.overrun') { $d{job_overrun}++; return }
        note_time(\%d, $r->{t});
        push @{ $d{lat} }, $r->{dur_ms} if defined $r->{dur_ms} && $ev ne 'guard.mode' && $ev ne 'guard.error';
        if ($ev eq 'guard.pass') {
            push @{ $d{passes} }, $r;
            push @{ $d{wrapped}{ ($r->{sess} // '') . "\0" . ($r->{hi} // '') } }, $r if ($r->{class} // '') eq 'wrapped' && defined $r->{hi};
        }
        elsif (($r->{reason} // '') =~ /^self-/) { $d{self}{ $r->{reason} }++ }    # a person's own commands refused in every mode: real denials, but not what the checklist is about
        elsif ($ev eq 'guard.would_deny' || $ev eq 'guard.deny') { push @{ $d{denials} }, $r }
        elsif ($ev eq 'guard.error') { push @{ $d{errors} }, $r }
        elsif ($ev eq 'guard.mode') { push @{ $d{modes} }, $r }
    }, \$damaged);
    scan('calls', $since, ['"ev":"call.start"', '"ev":"call.end"'], sub {
        my ($r) = @_;
        $r->{t} = $now if defined $r->{t} && $r->{t} > $now;
        if ($r->{ev} eq 'call.start') { $d{starts}++; $d{matched_starts}++ if $r->{pre}; note_time(\%d, $r->{t}); return }
        $d{ends}{ $r->{tool_use_id} } = $r->{dur} if defined $r->{tool_use_id} && defined $r->{dur};
        push @{ $d{long} }, $r if defined $r->{dur} && $r->{dur} >= 30 && defined $r->{class};
    }, \$damaged);
    $d{damaged} = $damaged;
    return \%d;
}

sub note_time {
    my ($d, $t) = @_;
    return unless defined $t;
    $d->{first} = $t if !defined $d->{first} || $t < $d->{first};
    $d->{last} = $t if !defined $d->{last} || $t > $d->{last};
    require POSIX;
    $d->{days}{ POSIX::strftime('%Y-%m-%d', localtime int $t) }++;
}

sub median {
    my (@v) = sort { $a <=> $b } @_;
    return undef unless @v;
    return @v % 2 ? $v[$#v / 2] : ($v[@v / 2 - 1] + $v[@v / 2]) / 2;
}
sub percentile {
    my ($p, @v) = @_;
    @v = sort { $a <=> $b } @v;
    return undef unless @v;
    my $i = int($p * @v);
    $i = $#v if $i > $#v;
    return $v[$i];
}

# The would-denies, each with what happened to it: its duration (from the calls log), and whether the same session ran the wrapped
# form within an hour (and whether its width and limit are the ones suggested). Returns the list of records, extended in place.
sub annotate {
    my ($d) = @_;
    for my $r (@{ $d->{denials} }) {
        $r->{_dur} = $d->{ends}{ $r->{tool_use_id} // '' };
        my $later = $d->{wrapped}{ ($r->{sess} // '') . "\0" . ($r->{hi} // '') } // [];
        my ($w) = sort { $a->{t} <=> $b->{t} } grep { $_->{t} >= $r->{t} && $_->{t} <= $r->{t} + $WINDOW } @$later;
        next unless $w;
        $r->{_wrapped} = 1;
        $r->{_accepted} = (($w->{width} // -1) == ($r->{width} // -2) && ($w->{limit} // -1) == ($r->{limit} // -2)) ? 1 : 0;
    }
}

# The evidence checklist (guard-hook.md section 2, "When to switch to enforce"): a list of { n, title, met, detail }. A figure that
# cannot be measured (no data for it yet) is not met and says so.
sub readiness {
    my ($d) = @_;
    annotate($d);
    my @dn = @{ $d->{denials} };
    my @item;
    require JSON::PP;
    my $add = sub { my ($n, $title, $met, $detail) = @_; push @item, { n => $n, title => $title, met => $met ? JSON::PP::true() : JSON::PP::false(), detail => $detail } };
    my $days = scalar keys %{ $d->{days} };
    my $span = defined $d->{first} ? ($d->{last} - $d->{first}) / 86400 : 0;
    $add->(1, 'at least 7 days of data, on at least 3 different days', $span >= 7 && $days >= 3, sprintf('%.1f days of records, on %d different days', $span, $days));

    my $matched = @{ $d->{passes} } + @dn;
    $add->(2, 'at least 200 matching calls and 30 would-denies', $matched >= 200 && @dn >= 30, sprintf('%d matching calls, %d would-denies', $matched, scalar @dn));

    my @known = grep { defined $_->{_dur} } @dn;
    my $fp = grep { $_->{_dur} < 10 } @known;
    my ($met3, $det3);
    if (!@dn) { ($met3, $det3) = (0, 'no would-denies yet') }
    elsif (@known < 0.8 * @dn) { ($met3, $det3) = (0, sprintf('not measurable: %d of %d would-denies have an end record (the post hook)', scalar @known, scalar @dn)) }
    else { ($met3, $det3) = ($fp <= 0.05 * @dn, sprintf('%d of %d would-denies (%.1f%%) finished in under 10 s (the limit is 5%%)', $fp, scalar @dn, 100 * $fp / @dn)) }
    $add->(3, 'false-positive share at most 5%', $met3, $det3);

    my $recent = grep { $_->{t} >= $d->{now} - 3 * 86400 } @{ $d->{errors} };
    my $p95 = percentile(0.95, @{ $d->{lat} });
    my $lat_ok = defined $p95 && $p95 <= $BUDGET{p95_ms};
    $add->(4, 'no guard.error in the last 3 days, guard latency within budget at p95', !$recent && $lat_ok,
           sprintf('%d guard.error in the last 3 days; p95 of the guard\'s own work %s (the budget is %d ms; Perl\'s start-up is not in it)', $recent, defined $p95 ? sprintf('%.1f ms', $p95) : 'not measured', $BUDGET{p95_ms}));

    my @wrapped = grep { $_->{_wrapped} } @dn;
    my $acc = grep { $_->{_accepted} } @wrapped;
    my ($met5, $det5);
    if (!@wrapped) { ($met5, $det5) = (0, 'not measurable: no would-denied command was later run wrapped in the same session') }
    else {
        my $a_ok = $acc >= 0.9 * @wrapped;
        my $jobs = $d->{job_end};
        my $b = $jobs ? sprintf('%d of %d jobs overran their width', $d->{job_overrun}, $jobs) : 'not measurable: heavy does not record job.overrun / job.end yet';
        my $b_ok = $jobs && $d->{job_overrun} <= 0.1 * $jobs;
        ($met5, $det5) = ($a_ok && $b_ok, sprintf('%d of %d would-denies later run wrapped took the suggestion as it was; %s', $acc, scalar @wrapped, $b));
    }
    $add->(5, 'the suggestions were valid: 90% taken as given, at most 10% of the jobs overran', $met5, $det5);
    return \@item;
}

sub when { my ($t) = @_; require POSIX; return POSIX::strftime('%Y-%m-%d %H:%M', localtime int $t) }
sub p { return Heavy::Fs::printable(defined $_[0] ? $_[0] : '') }
sub secs { my ($s) = @_; return defined $s ? sprintf('%d s', $s) : '-' }

# Counts by a key of the would-denies: rows of { key, n, median, last }, the most first.
sub group {
    my ($d, $keyf) = @_;
    my %g;
    for my $r (@{ $d->{denials} }) {
        my $k = $keyf->($r);
        my $g = $g{$k} ||= { key => $k, n => 0, durs => [], last => 0 };
        $g->{n}++;
        push @{ $g->{durs} }, $r->{_dur} if defined $r->{_dur};
        $g->{last} = $r->{t} if $r->{t} > $g->{last};
    }
    return [ map { { key => $_->{key}, n => $_->{n}, median_s => median(@{ $_->{durs} }), last => $_->{last} } } sort { $b->{n} <=> $a->{n} || $a->{key} cmp $b->{key} } values %g ];
}

# The would-denies that finished in under 10 s, by shape, each with the rule line to paste after review.
sub false_positives {
    my ($d) = @_;
    my %g;
    for my $r (grep { defined $_->{_dur} && $_->{_dur} < 10 } @{ $d->{denials} }) {
        my $g = $g{ $r->{shape} // '?' } ||= { shape => $r->{shape} // '?', n => 0, max_s => 0, rule => $r->{rule}, prog => $r->{prog}, sub => $r->{sub} };
        $g->{n}++;
        $g->{max_s} = $r->{_dur} if $r->{_dur} > $g->{max_s};
    }
    my @rows = sort { $b->{n} <=> $a->{n} || $a->{shape} cmp $b->{shape} } values %g;
    $_->{proposal} = proposal('quick', $_) for @rows;
    return \@rows;
}

sub proposal {
    my ($verdict, $g) = @_;
    return undef unless defined $g->{prog} && $g->{prog} =~ /^[A-Za-z0-9][A-Za-z0-9._+-]*\z/;
    return join ' ', $verdict, ($verdict eq 'heavy' ? ('-w 1 -t 900') : ()), $g->{prog}, (defined $g->{sub} && $g->{sub} =~ /^[\w:.-]+(?: [\w:.-]+)?\z/ ? $g->{sub} : ()), '*';
}

# The calls that ran 30 s or more and were classified light or unknown (false-negative candidates), by shape.
sub false_negatives {
    my ($d) = @_;
    my %g;
    for my $r (grep { ($_->{class} // '') =~ /^(?:light|unknown)\z/ } @{ $d->{long} }) {
        my $g = $g{ $r->{shape} // '?' } ||= { shape => $r->{shape} // '?', n => 0, max_s => 0, class => $r->{class}, rule => $r->{rule}, prog => $r->{prog}, sub => $r->{sub}, last => 0 };
        $g->{n}++;
        $g->{max_s} = $r->{dur} if $r->{dur} > $g->{max_s};
        $g->{last} = $r->{t} if $r->{t} > $g->{last};
    }
    my @rows = sort { $b->{max_s} <=> $a->{max_s} || $a->{shape} cmp $b->{shape} } values %g;
    for my $g (@rows) {
        $g->{proposal} = proposal('heavy', $g);
        $g->{corpus} = defined $g->{prog} && $g->{prog} =~ /^[A-Za-z0-9][A-Za-z0-9._+-]*\z/ ? join("\t", 'heavy', '-', '-', join(' ', $g->{prog}, defined $g->{sub} && $g->{sub} =~ /^[\w:.-]+(?: [\w:.-]+)?\z/ ? $g->{sub} : ())) : undef;
    }
    return \@rows;
}

# `heavy guard report [--since T] [--by rule|session|class|head] [--fp] [--json]`
sub report {
    my ($args, %o) = @_;
    my $out = $o{out} // \*STDOUT;
    my $err = $o{err} // \*STDERR;
    my $now = $o{now} // time;
    my ($since_s, $by, $fp, $json) = ('30d', 'rule');
    my @a = @$args;
    while (@a) {
        my $s = shift @a;
        my $v;
        ($s, $v) = ($1, $2) if $s =~ /^(--(?:since|by))=(.*)\z/s;
        if ($s eq '--since' || $s eq '--by') {
            $v = shift @a unless defined $v;
            unless (defined $v && length $v) { print $err "heavy guard report: $s takes a value\n"; return 2 }
            if ($s eq '--since') { $since_s = $v } else { $by = $v }
        }
        elsif ($s eq '--fp') { $fp = 1 }
        elsif ($s eq '--json') { $json = 1 }
        else { print $err "heavy guard report: unknown argument $s\nusage: heavy guard report [--since 30d] [--by rule|session|class|head] [--fp] [--json]\n"; return 2 }
    }
    unless ($by =~ /^(?:rule|session|class|head)\z/) { print $err "heavy guard report: --by takes rule, session, class or head\n"; return 2 }
    my $since = Heavy::LogRead::since_time($since_s, $now);
    unless (defined $since) { print $err "heavy guard report: --since $since_s: not a time (90s, 30m, 2h, 7d, a plain number of minutes, or a date, 2026-12-10)\n"; return 2 }
    my $d = collect(since => $since, now => $now);
    my $ready = readiness($d);
    my %key = (rule => sub { $_[0]{rule} // '?' }, session => sub { ($_[0]{sess} // '?') . '  ' . ($_[0]{cwd} // '?') }, class => sub { $_[0]{class} // '?' },
               head => sub { join ' ', grep { defined } @{ $_[0] }{qw(prog sub)} });
    my $rows = group($d, $key{$by});
    my @dn = @{ $d->{denials} };
    my %by_class;
    $by_class{ $_->{class} // '?' }++ for @{ $d->{passes} };
    my $wrapped_later = grep { $_->{_wrapped} } @dn;
    my %sum = (since => $since, now => $now, first => $d->{first}, last => $d->{last}, calls => $d->{starts}, matched => $d->{matched_starts},
               passes => scalar @{ $d->{passes} }, passes_by_class => \%by_class, would_deny => scalar(grep { $_->{ev} eq 'guard.would_deny' } @dn),
               deny => scalar(grep { $_->{ev} eq 'guard.deny' } @dn), would_deny_wrapped_later => $wrapped_later, errors => scalar @{ $d->{errors} },
               damaged => $d->{damaged}, self_trust => $d->{self}{'self-trust'} // 0, self_guard => $d->{self}{'self-guard'} // 0);
    my $fps = $fp ? false_positives($d) : undef;
    my $fns = $fp ? false_negatives($d) : undef;
    if ($json) {
        require JSON::PP;
        print $out JSON::PP->new->canonical->encode({ summary => \%sum, by => $by, groups => $rows, ($fp ? (false_positives => $fps, false_negatives => $fns) : ()), readiness => $ready }), "\n";
        return 0;
    }
    my $mode = Heavy::GuardConf::load($o{config})->{mode};
    print $out "heavy guard report: since " . when($since) . ", mode $mode\n";
    unless (defined $d->{first}) { print $out "  no records yet: the guard has not run, or its mode is off\n" }
    else {
        print $out "  records from " . when($d->{first}) . " to " . when($d->{last}) . " (" . scalar(keys %{ $d->{days} }) . " days)\n";
        print $out "  $d->{damaged} damaged line" . ($d->{damaged} == 1 ? '' : 's') . " skipped\n" if $d->{damaged};
        print $out "\nSummary\n";
        printf $out "  %-34s %d\n", 'Bash calls seen', $sum{calls};
        printf $out "  %-34s %d\n", 'matched by the prefilter', $sum{matched};
        printf $out "  %-34s %d%s\n", 'passed', $sum{passes}, %by_class ? ' (' . join(', ', map { "$_ $by_class{$_}" } sort keys %by_class) . ')' : '';
        printf $out "  %-34s %d\n", 'would-denies (observe)', $sum{would_deny};
        printf $out "  %-34s %d\n", 'denies (enforce)', $sum{deny};
        printf $out "  %-34s %d (self-trust %d, self-guard %d)\n", 'refused (only a person)', $sum{self_trust} + $sum{self_guard}, $sum{self_trust}, $sum{self_guard} if $sum{self_trust} + $sum{self_guard};
        printf $out "  %-34s %d of %d\n", 'ran the wrapped form later', $wrapped_later, scalar @dn if @dn;
        printf $out "  %-34s %d\n", 'guard errors', $sum{errors};
        if (@$rows) {
            my %title = (rule => 'rule', session => 'session and directory', class => 'class', head => 'command');
            print $out "\nWould-denies by $title{$by}\n";
            printf $out "  %-40s %5s  %10s  %s\n", $title{$by}, 'count', 'median wall', 'last';
            my @r = @$rows;
            splice @r, 15 if @r > 15;
            printf $out "  %-40s %5d  %10s  %s\n", p($_->{key}), $_->{n}, secs($_->{median_s}), when($_->{last}) for @r;
            print $out "  ... and " . (@$rows - 15) . " more (--json lists all)\n" if @$rows > 15;
        }
    }
    if ($fp) {
        print $out "\nFalse-positive review: would-denied commands that finished in under 10 s\n";
        if (@$fps) { for my $g (@$fps) { printf $out "  %3d x %-36s longest %s\n", $g->{n}, p($g->{shape}), secs($g->{max_s}); print $out "        rule to consider: " . p($g->{proposal}) . "\n" if $g->{proposal} } }
        else { print $out "  none\n" }
        print $out "\nFalse-negative candidates: calls that ran 30 s or more and were classified light or unknown (heavy report fn)\n";
        if (@$fns) { for my $g (@$fns) { printf $out "  %3d x %-36s longest %s (%s, %s)\n", $g->{n}, p($g->{shape}), secs($g->{max_s}), p($g->{class}), p($g->{rule}); print $out "        rule to consider: " . p($g->{proposal}) . "\n" if $g->{proposal} } }
        else { print $out "  none\n" }
    }
    print $out "\nReadiness for `heavy guard enforce`\n";
    for my $i (@$ready) { printf $out "  [%s] %d. %s\n        %s\n", $i->{met} ? 'x' : ' ', $i->{n}, $i->{title}, $i->{detail} }
    my $n = grep { !$_->{met} } @$ready;
    print $out "  " . ($n ? "$n of " . @$ready . " items are not met. The checklist advises; the person decides (`heavy guard enforce --force`)." : "All items are met.") . "\n";
    return 0;
}

# `heavy report fn [--since T] [--json]`: the calls that ran long but were classified light or unknown.
sub report_fn {
    my ($args, %o) = @_;
    my $out = $o{out} // \*STDOUT;
    my $err = $o{err} // \*STDERR;
    my $now = $o{now} // time;
    my ($since_s, $json) = ('30d');
    my @a = @$args;
    while (@a) {
        my $s = shift @a;
        my $v;
        ($s, $v) = ($1, $2) if $s =~ /^(--since)=(.*)\z/s;
        if ($s eq '--since') { $v = shift @a unless defined $v; unless (defined $v && length $v) { print $err "heavy report fn: --since takes a value\n"; return 2 } $since_s = $v }
        elsif ($s eq '--json') { $json = 1 }
        else { print $err "heavy report fn: unknown argument $s\nusage: heavy report fn [--since 30d] [--json]\n"; return 2 }
    }
    my $since = Heavy::LogRead::since_time($since_s, $now);
    unless (defined $since) { print $err "heavy report fn: --since $since_s: not a time (90s, 30m, 2h, 7d, a plain number of minutes, or a date, 2026-12-10)\n"; return 2 }
    my $d = { long => [], ends => {} };
    scan('calls', $since, ['"ev":"call.end"'], sub { my ($r) = @_; push @{ $d->{long} }, $r if defined $r->{dur} && $r->{dur} >= 30 && defined $r->{class} });
    my $fns = false_negatives($d);
    if ($json) { require JSON::PP; print $out JSON::PP->new->canonical->encode({ since => $since, false_negatives => $fns }), "\n"; return 0 }
    print $out "heavy report fn: calls of 30 s or more that were classified light or unknown, since " . when($since) . "\n";
    unless (@$fns) { print $out "  none\n"; return 0 }
    for my $g (@$fns) {
        printf $out "  %3d x %-36s longest %s (%s, %s)\n", $g->{n}, p($g->{shape}), secs($g->{max_s}), p($g->{class}), p($g->{rule});
        print $out "        rule to consider:  " . p($g->{proposal}) . "\n" if $g->{proposal};
        print $out "        corpus candidate:  " . p($g->{corpus}) . "\n" if $g->{corpus};
    }
    return 0;
}

1;
