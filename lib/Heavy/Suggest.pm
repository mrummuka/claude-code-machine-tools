# Heavy::Suggest: what the guard tells an agent whose command should have gone through the queue (docs/design/guard-hook.md
# section 3): the command to run instead, and a short message with it. The suggestion keeps the agent's own text for everything
# else on the line: `cd app && mvn test | tee log` becomes `cd app && heavy -w 3 1800 mvn test -T 3 | tee log`: `heavy ...` goes in
# front of the first word of each segment that needs the queue, and the worker flag its tool lacks after the segment's last word
# (the offsets come from the classifier, which had them from the tokenizer). A command that is not in the line as given (it runs
# inside a script or a string handed to a shell) is suggested as its own words, or the whole line goes to `sh -c '...'`.
# This is a suggestion the agent executes, so a rare imperfect edit costs a retry, not a wrong execution. Core Perl only.
package Heavy::Suggest;
use strict;
use warnings;
use Heavy::Fs;
use Heavy::Shape;

# The codes (the `reason` of a guard record) that are cured by running the findings through `heavy`.
our %WRAP = map { $_ => 1 } qw(heavy install service quick-nolimit quick-width);

# The options `heavy` is given for a finding: `-w W T` for heavy, install and service, `--quick T` for a quick one with no limit.
sub opts {
    my ($f, $code) = @_;
    my $limit = defined $f->{limit} && $f->{limit} =~ /^[1-9]\d*\z/ ? $f->{limit} : 900;
    if ($code eq 'quick-nolimit') {
        my $max = ($ENV{HEAVY_QUICK_MAX} // '') =~ /^([1-9]\d*)\z/ ? $1 : 120;
        return '--quick ' . ($limit < $max ? $limit : $max);
    }
    my $w = defined $f->{width} && $f->{width} =~ /^[1-9]\d*\z/ ? $f->{width} : 1;
    return "-w $w $limit";
}

# A word of the line, quoted for a shell.
sub quote { my ($s) = @_; return $s =~ /\A[\w@%+=:,.\/-]+\z/ ? $s : do { (my $q = $s) =~ s/'/'\\''/g; "'$q'" } }

# The worker flag to add to a finding: its advice, when the line has no such flag, and the text to put in the line for it: (text, flag).
# A flag of a package script (`npm test`) is for the script, not for the package manager: npm takes an option for itself and does not
# pass it on unless it is after `--` (tried with npm 11; bun passes it on either way, pnpm and yarn pass on what follows the script's
# name), so for npm the text is `-- FLAG`, or just the flag when the line already has its `--`. For any other tool a `--` in the line
# means the flag would be an argument, and it is not added.
sub flag_for {
    my ($f, $head) = @_;    # $head: the word the command starts with in the text suggested (the line's own, or the words' first)
    my $adv = $f->{advice};
    return unless defined $adv && length $adv && ref $f->{words} eq 'ARRAY';
    my $dd = grep { $_ eq '--' } @{ $f->{words} };
    my $script = ($f->{reason} // '') eq 'x:npm-script';
    return if $dd && !$script;
    my ($first) = split ' ', $adv;
    return if grep { $_ eq $first || index($_, "$first=") == 0 } @{ $f->{words} };
    my $npm = $script && !$dd && (Heavy::Fs::prog_name($head // '') // '') eq 'npm';
    return ($npm ? "-- $adv" : $adv, $adv);
}

# The HEAVY_NAME=value settings of a command's own words: they are not carried into a suggestion (the retry would be a call that
# sets a queue variable, and the guard denies those: `override`). Returns the [offset, length] of each in $text from $from to $to,
# among the assignments just before $from and the words from $from to $to.
my $VALUE = qr/(?:'[^']*'|"[^"]*"|[^\s;&|()<>]*)/;
my $ASSIGN = qr/[A-Za-z_]\w*=$VALUE/;
sub heavy_settings {
    my ($text, $from, $to) = @_;
    my @r;
    my $before = substr($text, 0, $from);
    if ($before =~ /(?:\A|[;&|(\n]\s*)((?:$ASSIGN\s+)+)\z/) {
        my ($run, $base) = ($1, length($before) - length($1));
        while ($run =~ /(?<!\S)(HEAVY_\w*=$VALUE)\s+/g) { push @r, [ $base + $-[1], $+[0] - $-[1] ] }
    }
    my $in = substr($text, $from, $to - $from);
    while ($in =~ /(?<!\S)(HEAVY_\w*=$VALUE)(\s*)/g) { push @r, [ $from + $-[1], $+[0] - $-[1] ] }
    return @r;
}

# The command line to suggest for the offending findings @$offs ({ code, f } pairs) of $text. $sum: the summary of the result
# (its width and limit), for the fallback. Returns (command, flags added).
sub command {
    my ($text, $offs, $sum) = @_;
    my @edit = grep { !$_->{f}{forged} } @$offs;
    return undef unless @edit && @edit == @$offs;
    my $inplace = !grep { my $at = $_->{f}{at}; !(ref $at eq 'ARRAY' && defined $at->[2] && substr($text, $at->[0], length $at->[1]) eq $at->[1]) } @edit;
    if ($inplace) {
        my (@edits, @added);
        for my $o (@edit) {
            my ($f, $at) = ($o->{f}, $o->{f}{at});
            my $qa = $f->{quick_at};    # a `heavy --quick N` the call had: the suggestion takes its place
            if (ref $qa eq 'ARRAY' && defined $qa->[1] && $qa->[1] == $at->[0] && $qa->[0] < $at->[0] && substr($text, $qa->[0], $at->[0] - $qa->[0]) =~ /^\S*heavy\S*\s/) {
                push @edits, [ $qa->[0], $at->[0] - $qa->[0], 'heavy ' . opts($f, $o->{code}) . ' ' ];
            }
            else { push @edits, [ $at->[0], 0, 'heavy ' . opts($f, $o->{code}) . ' ' ] }
            push @edits, [ @$_, '' ] for heavy_settings($text, $at->[0], $at->[2]);
            my ($text_for, $flag) = $o->{code} eq 'quick-nolimit' ? () : flag_for($f, $at->[1]);
            if (defined $flag) { push @edits, [ $at->[2], 0, " $text_for" ]; push @added, $flag }
        }
        my $out = $text;
        substr($out, $_->[0], $_->[1]) = $_->[2] for sort { $b->[0] <=> $a->[0] } @edits;    # [offset, length replaced, text]: from the end, so the offsets hold
        return ($out, @added);
    }
    my $f = $edit[0]{f};
    if (@{ $sum->{findings} } == 1 && ref $f->{words} eq 'ARRAY' && @{ $f->{words} }) {
        my ($text_for, $flag) = flag_for($f, $f->{words}[0]);    # the words are what the suggestion runs: pnpm and yarn are npm there
        my $cmd = 'heavy ' . opts($f, $edit[0]{code}) . ' ' . Heavy::Shape::argv_text($f->{words});
        return defined $flag ? ("$cmd $text_for", $flag) : $cmd;
    }
    my $o = { %{ $edit[0]{f} }, width => $sum->{width}, limit => $sum->{limit} };
    return ('heavy ' . opts($o, $edit[0]{code}) . " sh -c " . quote($text));
}

# The shape the suggestion has, for the log: the offender's own shape behind the options (no values, no text of the line).
sub shape {
    my ($offs) = @_;
    my ($o) = grep { !$_->{f}{forged} && ref $_->{f}{words} eq 'ARRAY' } @$offs or return undef;
    return join ' ', 'heavy', opts($o->{f}, $o->{code}), Heavy::Shape::shape_of_words(@{ $o->{f}{words} })->{shape};
}

sub name_of {
    my ($f) = @_;
    return '?' unless ref $f->{words} eq 'ARRAY' && @{ $f->{words} };
    my $s = Heavy::Shape::shape_of_words(@{ $f->{words} });
    return join ' ', $s->{prog}, defined $s->{sub} ? $s->{sub} : ();
}

sub cores { my ($n) = @_; return $n == 1 ? '1 core' : "$n cores" }

# The deny message (and the command in it) for the decision $d: { code, offs => [{ code, f }], text, bg, timeout_ms, extra, sum }.
# Returns { message, command, shape, flags }. One line of why, then the command, then at most three lines of options.
sub message {
    my ($d) = @_;
    my ($code, $offs, $text, $sum) = @$d{qw(code offs text sum)};
    return { message => "heavy: only a person runs `heavy trust`: it decides which of a repository's rules count. Ask them to run it." } if $code eq 'self-trust';
    return { message => "heavy: only a person changes the guard's mode (`heavy guard enforce|observe|off`). Ask them to run it." } if $code eq 'self-guard';
    my ($top) = grep { $_->{code} eq $code } @$offs;
    $top ||= $offs->[0];
    my $f = $top->{f};
    my $name = '`' . name_of($f) . '`';
    my $width = defined $f->{width} && $f->{width} =~ /^\d+\z/ ? $f->{width} : 1;
    my $limit = defined $f->{limit} && $f->{limit} =~ /^\d+\z/ ? $f->{limit} : 900;
    my $max_wait = ($ENV{HEAVY_MAX_WAIT} // '') =~ /^([1-9]\d*)\z/ ? $1 : 900;
    my $watch = ref $f->{words} eq 'ARRAY' && grep({ /^--watch(?:All)?\z/ || $_ eq 'watch' } @{ $f->{words} }) ? 1 : 0;
    my ($why, $cmd, @flags, @opt, $bgline);
    if ($code eq 'quick-rate') {
        return { message => "heavy: this session has used `heavy --quick` too much: " . ($d->{extra} // 'use the queue') . "." };
    } elsif ($code eq 'override') {
        my %o = map { $_ => 1 } @{ $d->{overrides} || [] };
        return { message => "heavy: " . join(', ', map { "`$_`" } sort keys %o) . " on this line takes the call out of the queue's checks. Remove it and run the call through the queue: heavy -w $width $limit <command>." };
    } elsif ($code eq 'service-foreground') {
        return { message => "heavy: $name never ends by itself: a foreground call would block until the tool times out.\n\n  $text\n\nRun this call with run_in_background, and stop the service when you are done.", command => $text };
    }
    ($cmd, @flags) = command($text, [ grep { $WRAP{ $_->{code} } } @$offs ], $sum);
    if ($code eq 'quick-nolimit') { $why = "heavy: $name has no time limit. Add one:" }
    elsif ($code eq 'quick-width') { $why = "heavy: $name is not quick (about " . cores($width) . "): `heavy --quick` is for one core. Run it through the queue:" }
    elsif ($code eq 'install') { $why = "heavy: $name is a package install (a burst of CPU and disk). Run it through the machine's queue:" }
    elsif ($code eq 'service') {
        $why = $watch ? "heavy: $name is a watcher and never ends. Run it once instead (without --watch), or start it through the queue, in the background:"
                      : "heavy: $name keeps running until it is stopped. Start it through the machine's queue, in the background:";
        push @opt, "Run it with run_in_background, and stop it when you are done.";
    } else { $why = "heavy: $name is a heavy job (about " . cores($width) . "). Run it through the machine's queue:" }
    unless ($code eq 'quick-nolimit' || $code eq 'service') {
        my $timeout = $d->{timeout_ms} // 120000;
        push @opt, "Run it with run_in_background: the queue can wait up to " . int($max_wait / 60) . " min before the job starts, longer when other jobs pass it." if !$d->{bg} && ($max_wait + $limit) * 1000 > $timeout;
    }
    if ($code eq 'quick-nolimit') { push @opt, "A command that runs past its limit is stopped (exit 142)." }
    elsif (@flags) { push @opt, "heavy measures it: above " . cores($width) . " it is slowed down to fit" . flag_clause($cmd, @flags) }
    else { push @opt, "heavy measures it: above " . cores($width) . " it is slowed down to fit." }
    push @opt, "Exit 75 = the machine stayed busy (retry later), 142 = the $limit s limit fired (a hang)." unless $code eq 'quick-nolimit';
    splice @opt, 3 if @opt > 3;
    my $msg = $why . (defined $cmd ? "\n\n  $cmd\n" : '') . (@opt ? "\n" . join("\n", @opt) : '');
    return { message => $msg, command => $cmd, shape => shape([ grep { $WRAP{ $_->{code} } } @$offs ]), flags => \@flags };
}

# What to say of the worker flags @flags added to the command $cmd: a flag that sets the number of workers keeps the job to the
# cores it reserved; gradle's --no-daemon does not touch the workers (it ends the daemon with the job).
sub flag_clause {
    my ($cmd, @flags) = @_;
    my @w = grep { /^(?:-T|-j|--maxWorkers|--workers)\b/ } @flags;
    my @d = grep { /^--no-daemon\z/ } @flags;
    my @s;
    if (@w) {
        my $dd = grep { defined $cmd && index($cmd, " -- $_") >= 0 } @w;
        push @s, "so `" . join(' ', @w) . "` keeps it to the cores it reserved (slower, not lighter, without it)" . ($dd ? "; it goes after `--`, which hands it to the script, not to the package manager" : '');
    }
    push @s, "`--no-daemon` ends gradle's daemon with the job, so it does not stay running after it" if @d;
    return @s ? ', ' . join('; ', @s) . '.' : '.';
}

# The note for a call that passes but could be better: the width below the hint, a missing worker flag. Returns (text, codes).
sub advice {
    my ($fs) = @_;
    my (@t, @c);
    for my $f (@$fs) {
        next if $f->{forged};
        if (defined $f->{width_advice} && $f->{width_advice} =~ /^\d+\z/ && defined $f->{declared_width}) {
            push @t, "`" . name_of($f) . "` needs about " . cores($f->{width_advice}) . ", but `-w $f->{declared_width}` only reserves " . cores($f->{declared_width}) . ": heavy slows the job down above that. Use -w $f->{width_advice}.";
            push @c, 'width' unless grep { $_ eq 'width' } @c;
        }
        if (defined $f->{advice} && length $f->{advice}) {
            push @t, $f->{advice} =~ /^--no-daemon\z/ ? "`" . name_of($f) . "` leaves its daemon running after the job: add `--no-daemon`."
                                                     : "`" . name_of($f) . "` starts as many workers as the machine has cores unless it is told: add `$f->{advice}`, or heavy slows it down to its width (slower, not lighter).";
            push @c, 'workers' unless grep { $_ eq 'workers' } @c;
        }
    }
    return (@t ? 'heavy: ' . join(' ', @t) : undef, @c);
}

1;
