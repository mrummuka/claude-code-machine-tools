# Heavy::GuardCall: the guard's decision about one Bash call, for the calls the prefilter did not clear (docs/design/guard-hook.md
# section 3): the classifier's findings, the decision table, the record, and what is said to the agent. Loaded by Heavy::Guard only
# when the prefilter matched; this is where the JSON parser, the classifier and the shape code load. Core Perl only.
#
# decide() is the table and nothing else (no I/O but the quick-run count), so the tests can drive it with fixture results; call()
# is the whole of one call: parse, classify, decide, log, answer.
package Heavy::GuardCall;
use strict;
use warnings;
use Heavy::Fs;
use Heavy::Log;

# The order codes are reported in when a line has more than one reason: the one that decides is the first.
my @PRIORITY = qw(self-trust self-guard quick-rate override quick-width service-foreground service install heavy quick-nolimit);
my %RANK = map { $PRIORITY[$_] => $_ } 0 .. $#PRIORITY;
my %HEAVY_KINDS = map { $_ => 1 } qw(heavy install service);

# The table. $r: the classifier's result; %c: bg (the call runs in the background), session (the key `--quick` runs are counted for),
# cwd and root (where relative command names resolve; the checkout whose bin/heavy is the one to protect).
# Returns { action => pass|deny, code, offs => [{ code, f }], advice_fs => [findings that pass with a note], overrides => [...] }.
sub decide {
    my ($r, %c) = @_;
    my @offs;
    my @adv;
    for my $f (@{ $r->{findings} || [] }) {
        my $v = $f->{verdict} // 'unknown';
        if (my $self = self_protection($f, $c{cwd}, $c{root})) { push @offs, { code => $self, f => $f }; next }
        if ($v eq 'wrapped') {
            if (($f->{inner} // '') eq 'service' && !$c{bg}) { push @offs, { code => 'service-foreground', f => $f }; next }
            if ($f->{quick}) {
                my ($ok, $why) = Heavy::Log::quick_allowed($c{session});
                if (!$ok) { push @offs, { code => 'quick-rate', f => $f, extra => $why }; next }
            }
            push @adv, $f if !$f->{quick} && (defined $f->{width_advice} || (defined $f->{advice} && length $f->{advice}));
            next;
        }
        if ($f->{forged} && $HEAVY_KINDS{$v}) { push @offs, { code => 'override', f => $f }; next }
        if (($f->{note} // '') =~ /--quick is not accepted/ && $v ne 'light' && $v ne 'unknown') { push @offs, { code => 'quick-width', f => $f }; next }
        if ($HEAVY_KINDS{$v}) { push @offs, { code => $v, f => $f }; next }
        if ($v eq 'quick' && !$f->{has_limit}) { push @offs, { code => 'quick-nolimit', f => $f }; next }
    }
    my ($top) = sort { $RANK{$a->{code}} <=> $RANK{$b->{code}} } @offs;
    my %ov = map { $_ => 1 } map { @{ $_->{overrides} || [] } } @{ $r->{findings} || [] };    # the result's own list has only the unwrapped ones
    return { action => @offs ? 'deny' : 'pass', code => $top ? $top->{code} : undef, offs => \@offs, advice_fs => \@adv,
             overrides => [ sort keys %ov ] };
}

# `heavy trust` and `heavy guard enforce|observe|off` anywhere in a command (an agent does not change its own guard, or decide
# which rules count). A speed bump, not a security boundary (heavy-v2.md 5.2). Returns the code or undef. The rule: a word of a
# finding that is followed by `trust`, or by `guard` and a mode switch, and names this checkout's heavy or heavy-guard (by its
# basename, by a path that resolves to the file, relative paths from the call's directory included, or by a name found on the PATH
# that is a link to it; the file is looked up only for a word that is followed so). The first word of the finding is the command
# or a wrapper (`env`, `sudo`, `timeout` ... , also by a path: its basename counts, so `/usr/bin/env` and `./sudo` are wrappers);
# after a wrapper any word may be the head, after another command none is: words a command is called with, such as
# `echo heavy trust`, are not heads.
sub self_protection {
    my ($f, $cwd, $root) = @_;
    my @w = ref $f->{words} eq 'ARRAY' ? @{ $f->{words} } : ();
    require Heavy::Classify;
    my $wrapped = @w && Heavy::Classify::is_wrapper(($w[0] =~ m{([^/]*)\z})[0]);
    for my $i (0 .. $#w - 1) {
        last if $i && !$wrapped;
        my $code = $w[ $i + 1 ] eq 'trust' ? 'self-trust'
                 : $w[ $i + 1 ] eq 'guard' && $i + 2 <= $#w && $w[ $i + 2 ] =~ /^(?:enforce|observe|off)\z/ ? 'self-guard' : next;
        return $code if $w[$i] =~ m{(?:^|/)heavy\z} || is_heavy_path($w[$i], $cwd, $root);
    }
    return undef;
}

# Is this word a name for this checkout's bin/heavy (or bin/heavy-guard)? Looked up only for a word that is followed by trust or guard.
sub is_heavy_path {
    my ($w, $cwd, $root) = @_;
    return 0 unless defined $root && length $w && $w !~ /[\0\n]/;
    require Cwd;
    my %want = map { (Cwd::abs_path("$root/bin/$_") // '') => 1 } qw(heavy heavy-guard);
    delete $want{''};
    my @cand = $w =~ m{/} ? ($w =~ m{^/} ? $w : (defined $cwd ? "$cwd/$w" : ())) : map { "$_/$w" } grep { length } split /:/, $ENV{PATH} // '';
    for my $c (@cand) { my $r = Cwd::abs_path($c); return 1 if defined $r && $want{$r} }
    return 0;
}

# The first line of an error, as a short code a record may hold: no paths, no quoted text, no numbers.
sub error_code {
    my ($e) = @_;
    $e = "$e";
    $e =~ s/\n.*//s;
    $e =~ s/ at \S+ line \d+.*//;
    $e =~ s/\(before "[^"]*"\)//g;
    $e =~ s/"[^"]*"/"..."/g;
    $e =~ s/'[^']*'/'...'/g;
    $e =~ s{\S*/\S*}{<path>}g;
    $e =~ s/\d+/N/g;
    $e =~ s/\s+/ /g;
    return length $e > 120 ? substr($e, 0, 120) : $e;
}

# The whole of one call. $ctx: { raw, conf, config, root, id, sess, cwd, fault => sub { } }. Returns the JSON text for stdout, or
# undef (a pass without a word).
sub call {
    my ($ctx) = @_;
    require Time::HiRes;
    my $t0 = Time::HiRes::time();
    my $fault = $ctx->{fault};
    $Heavy::Guard::STAGE = 'json';
    $fault->('json');
    require JSON::PP;
    my $p = eval { JSON::PP->new->utf8->decode($ctx->{raw}) };
    unless (ref $p eq 'HASH') { Heavy::Log::event('guard.error', stage => 'json', error => 'bad json', tool_use_id => $ctx->{id}, sess => $ctx->{sess}, cwd => $ctx->{cwd}); return undef }
    my $in = $p->{tool_input};
    my $text = ref $in eq 'HASH' ? $in->{command} : undef;
    return undef unless defined $text && !ref $text && length $text;
    my $bg = ref $in eq 'HASH' && $in->{run_in_background} ? 1 : 0;
    my $timeout = ref $in eq 'HASH' && defined $in->{timeout} && $in->{timeout} =~ /^[1-9]\d*\z/ ? $in->{timeout} : 120000;
    my $cwd = defined $p->{cwd} && !ref $p->{cwd} && $p->{cwd} =~ m{^/} ? $p->{cwd} : $ctx->{cwd};

    $Heavy::Guard::STAGE = 'classify';
    $fault->('classify');
    require Heavy::Classify;
    require Heavy::Shape;
    my $r = Heavy::Classify::classify($text, cwd => $cwd, config_dir => $ctx->{config}, units => $ENV{HEAVY_UNITS}, heavy_path => $ctx->{root} . '/bin/heavy');

    $Heavy::Guard::STAGE = 'decide';
    $fault->('decide');
    my $d = decide($r, bg => $bg, session => $ctx->{sess}, cwd => $cwd, root => $ctx->{root});
    my $mode = $ctx->{conf}{mode};
    my ($msg, @advice);
    $Heavy::Guard::STAGE = 'suggest';
    $fault->('suggest');
    require Heavy::Suggest;
    if ($d->{action} eq 'deny') {
        my ($top) = grep { $_->{code} eq $d->{code} } @{ $d->{offs} };
        $msg = Heavy::Suggest::message({ code => $d->{code}, offs => $d->{offs}, text => $text, sum => $r, bg => $bg, timeout_ms => $timeout,
                                         extra => $top->{extra}, overrides => $d->{overrides} });
        if (defined $msg->{command} && $Heavy::Suggest::WRAP{ $d->{code} }) {
            # A suggestion that is itself a call the guard would deny as an override (a `export HEAVY_UNITS=2` earlier in the line,
            # which the edit cannot take out): say what to remove instead of a command that fails on retry.
            my $again = Heavy::Classify::classify($msg->{command}, cwd => $cwd, config_dir => $ctx->{config}, units => $ENV{HEAVY_UNITS}, heavy_path => $ctx->{root} . '/bin/heavy');
            my %ov = map { $_ => 1 } map { @{ $_->{overrides} || [] } } grep { $_->{forged} } @{ $again->{findings} || [] };
            if (%ov) {
                $msg = Heavy::Suggest::message({ code => 'override', offs => $d->{offs}, text => $text, sum => $r, bg => $bg, timeout_ms => $timeout, overrides => [ sort keys %ov ] });
            }
        }
        @advice = ('workers') if $msg->{flags} && @{ $msg->{flags} };
    } else {
        (my $note, @advice) = Heavy::Suggest::advice($d->{advice_fs});
        $msg = { message => $note } if defined $note;
    }

    $Heavy::Guard::STAGE = 'log';
    $fault->('log');
    my $own = $d->{action} eq 'deny' && $d->{code} =~ /^self-/;    # the two refusals hold in every mode
    my $ev = $d->{action} eq 'pass' ? 'guard.pass' : $mode eq 'enforce' || $own ? 'guard.deny' : 'guard.would_deny';
    my $f = Heavy::Shape::fields($text, result => $r, cwd => $cwd, config_dir => $ctx->{config}, units => $ENV{HEAVY_UNITS}, heavy_path => $ctx->{root} . '/bin/heavy');
    my ($top) = $d->{action} eq 'deny' ? grep({ $_->{code} eq $d->{code} } @{ $d->{offs} }) : ();
    my ($w, $l) = $top ? @{ $top->{f} }{qw(width limit)} : (undef, undef);
    unless ($d->{action} eq 'deny') {
        my ($wf) = grep { $_->{verdict} eq 'wrapped' } @{ $r->{findings} || [] };
        ($w, $l) = ($wf->{declared_width}, $wf->{declared_limit}) if $wf;
    }
    Heavy::Log::event($ev, %$f, sess => $ctx->{sess}, cwd => $cwd, tool_use_id => $ctx->{id}, agent_type => $ctx->{agent_type}, reason => $d->{code}, advice => @advice ? \@advice : undef,
                      overrides => @{ $d->{overrides} } ? $d->{overrides} : undef, width => $w, limit => $l, bg => $bg, suggestion_shape => $msg ? $msg->{shape} : undef,
                      dur_ms => sprintf('%.1f', (Time::HiRes::time() - $t0) * 1000));

    my ($hint) = $ctx->{conf}{observe_hint} // '';
    return undef unless $msg && defined $msg->{message};
    if ($d->{action} eq 'deny') {
        return undef unless $mode eq 'enforce' || $own || $hint eq 'yes';
        return answer($mode eq 'enforce' || $own ? (deny => $msg->{message}) : (context => $msg->{message}));
    }
    return answer(context => $msg->{message}) if $mode eq 'enforce' || $hint eq 'yes';
    return undef;
}

# The command fields (shape, class, rule, hash) of the command in a PostToolUse payload, for a call that ran long. Empty when the
# payload has no command to read.
sub command_fields_of {
    my ($raw, $root, $cwd) = @_;
    require JSON::PP;
    my $p = eval { JSON::PP->new->utf8->decode($raw) };
    my $in = ref $p eq 'HASH' ? $p->{tool_input} : undef;
    my $text = ref $in eq 'HASH' ? $in->{command} : undef;
    return () unless defined $text && !ref $text && length $text;
    require Heavy::Shape;
    my $f = Heavy::Shape::fields($text, cwd => $cwd, config_dir => Heavy::Fs::config_dir(), units => $ENV{HEAVY_UNITS}, heavy_path => "$root/bin/heavy");
    return %$f;
}

# The text the hook writes to stdout: a deny, or a note with no decision (the agent's own permission rules still decide).
sub answer {
    my ($kind, $text) = @_;
    my %h = (hookEventName => 'PreToolUse');
    if ($kind eq 'deny') { @h{qw(permissionDecision permissionDecisionReason)} = ('deny', $text) }
    else { $h{additionalContext} = $text }
    return JSON::PP->new->canonical->utf8->encode({ hookSpecificOutput => \%h });
}

1;
