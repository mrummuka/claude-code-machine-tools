# Heavy::Shape: what the log stores of a command (docs/design/decisions-log.md section 5): its SHAPE and a keyed hash, never its
# arguments. The words and the verdict come from Heavy::Classify (one owner of "what is this command": it reads the words with
# Heavy::Shell and keeps them, quoting and all, in `words` of every finding); this
# module only decides which words are safe to keep: the program (basename), a verb that passes a filter, option NAMES, and
# a count of everything else. A value, a path, a host, a branch name or free text never reaches a record.
#
#   my $f = Heavy::Shape::fields('cd x && mvn -T 2 test', cwd => $dir, units => 4);
#   # { prog => 'mvn', sub => 'test', flags => ['-T'], argc => 1, shape => 'mvn test -T <1>', ncmd => 3,
#   #   class => 'heavy', rule => 'b:mvn', h => '9f04c1e2a7b35d10' }          (and cmd, in redacted mode)
# Core Perl only.
package Heavy::Shape;
use strict;
use warnings;
use Heavy::Fs;
our $NO_WORDS = 0;    # how many times fields() had a finding without words (fail closed); the tests watch it

# Names that look like they hold a secret; a verb that matches is not kept, and Heavy::Redact replaces the values of such names.
my $SECRET = qr/(?:TOKEN|SECRET|PASS|PASSWORD|PWD|KEY|AUTH|COOKIE|CREDENTIAL|SESSION)/i;
sub secret_name { my ($n) = @_; return $n =~ $SECRET ? 1 : 0 }

# The programs whose first positional word is a verb, and which options come before it. `takes` options consume the next
# word; `bool` ones do not. Any other option before the verb: in a `strict` program the verb is then not recognised (the next
# word could be that option's value), in an `open` one (build tools put their flags first as a rule) the option is taken as
# a switch. `run` marks the programs of which `run X` names a script.
my $NPM = { mode => 'strict', run => 1, takes => qr/^(?:--prefix|-C|--workspace|-w|--registry|--userconfig|--cache)\z/,
            bool => qr/^(?:-s|--silent|-q|--quiet|-g|--global|--if-present|--ignore-scripts|--no-audit|--no-fund|--legacy-peer-deps|--verbose|--workspaces|-ws|-ws)\z/ };
my $DOCKER = { mode => 'strict', takes => qr/^(?:-H|--host|-c|--context|--config|-l|--log-level)\z/, bool => qr/^(?:-D|--debug|--tls|--tlsverify)\z/ };
my %PROG = (
    git => { mode => 'strict', takes => qr/^(?:-C|-c|--git-dir|--work-tree|--namespace|--exec-path)\z/,
             bool => qr/^(?:-p|-P|--paginate|--no-pager|--bare|--no-optional-locks|--no-replace-objects|--literal-pathspecs)\z/ },
    docker => $DOCKER, podman => $DOCKER,
    kubectl => { mode => 'strict', takes => qr/^(?:-n|--namespace|--context|--kubeconfig|-s|--server|--cluster|--user|--as|--as-group|--token|--request-timeout|-v)\z/,
                 bool => qr/^(?:--insecure-skip-tls-verify)\z/ },
    npm => $NPM,
    pnpm => { mode => 'open', run => 1, takes => qr/^(?:--filter|-F|-C|--dir|--workspace-root)\z/ },
    yarn => { mode => 'open', run => 1, takes => qr/^(?:--cwd|--cache-folder|--registry)\z/ },
    bun => { mode => 'open', run => 1, takes => qr/^(?:--cwd|--filter)\z/ },
    cargo => { mode => 'strict', takes => qr/^(?:-Z|--config|--color|--manifest-path)\z/, bool => qr/^(?:-q|-v|--quiet|--verbose|--locked|--offline|--frozen)\z/ },
    go => { mode => 'strict', takes => qr/^-C\z/, bool => qr/^-(?:run|race|count|short|json|cover|bench)\z/ },
    uv => { mode => 'strict', takes => qr/^(?:--directory|--project|-p|--python|--config-file|--cache-dir)\z/, bool => qr/^(?:-q|-v|--quiet|--verbose|--offline|--no-cache)\z/ },
    pip => { mode => 'strict', takes => qr/^(?:--proxy|--cache-dir|--log|--retries|--timeout)\z/, bool => qr/^(?:-q|-v|--quiet|--verbose|--disable-pip-version-check|--no-cache-dir)\z/ },
    bundle => { mode => 'strict', takes => qr/^$/, bool => qr/^(?:--verbose|--no-color)\z/ },
    brew => { mode => 'strict', takes => qr/^$/, bool => qr/^(?:-q|-v|-d|--quiet|--verbose|--debug)\z/ },
    mvn => { mode => 'open', takes => qr/^(?:-T|-pl|-P|-f|-s|-rf|-gs|-t|-l|-b|-D|--projects|--file|--settings|--resume-from|--threads|--define)\z/ },
    gradle => { mode => 'open', takes => qr/^(?:-p|--project-dir|-c|--settings-file|-b|--build-file|-g|--gradle-user-home|-I|--init-script|--max-workers|--include-build|-P|-D)\z/ },
    make => { mode => 'open', takes => qr/^(?:-C|--directory|-f|--file|-j|--jobs|-I|-o|-W|-l|--max-load)\z/ },
);
# Programs whose `-pSECRET` is an option with its value attached: such a word is an argument, never a flag.
my %ATTACHED_P = map { $_ => 1 } qw(mysql mysqldump mariadb psql pg_dump);

# The verb filter: 1 to 40 characters from [A-Za-z0-9:_.-], not a token (a run of 16 or more hex characters, or of 16 or more
# letters and digits that has both), and not matching the secret-name pattern.
sub verb_ok {
    my ($w) = @_;
    return 0 unless $w =~ /^[A-Za-z0-9:_.-]{1,40}\z/;
    return 0 if token_like($w);
    return 0 if $w =~ $SECRET;
    return 1;
}

sub token_like { return Heavy::Fs::token_like(@_) }

# The clusters of short flags that are kept whole (tar -xzvf, ls -la, rm -rf ...). Any other word of one dash and several letters
# may be a short option with its value attached (curl -uuser, sshpass -pSECRET) and is an argument, never a name.
my %CLUSTER = map { $_ => 1 } qw(-xzvf -xzf -xvf -xf -czvf -czf -cvf -cf -tf -tvf -tzf -la -al -lah -alh -ltr -lh -rf -fr -rn -ri -rl -rv
    -aux -ef -sS -sf -fsS -sSL -it);

# The option names of a word (the part that is a NAME, never a value), or undef when it is not an option name.
sub flag_name {
    my ($w, $prog) = @_;
    return undef unless $w =~ /^-./s;
    return $1 if $w =~ /^(--[A-Za-z0-9][A-Za-z0-9-]{0,30})(?:=.*)?\z/s;
    return undef if $w =~ /^--/;
    return undef if $ATTACHED_P{ $prog // '' } && $w =~ /^-p./;
    return "-$1" if $w =~ /^-([A-Z])./s;    # -Dkey=value, -DskipTests, -Pprofile: an upper-case letter takes its value attached
    return $w if $w =~ /^-[A-Za-z0-9]\z/;
    return $w if $CLUSTER{$w};
    my $p = $PROG{ $prog // '' };    # an option the program is known to have, even of several letters (mvn -pl, go -run)
    return $w if $p && (($p->{takes} && $w =~ $p->{takes}) || ($p->{bool} && $w =~ $p->{bool}));
    return undef;
}

# The shape of one simple command, given as its words (text without quotes): { prog sub flags argc shape }.
sub shape_of_words {
    my (@w) = @_;
    my $prog = Heavy::Fs::prog_name(@w ? $w[0] : '') // '?';
    my @args = @w[1 .. $#w];
    my %skip;    # the indexes in @args that are the verb
    my $sub;
    my $p = $PROG{$prog};
    if ($p) {
        my $i = 0;
        while ($i < @args) {
            my $a = $args[$i];
            last if $a eq '--';
            if ($a =~ /^-./) {
                if ($a =~ /=/) { $i++; next }
                if ($a =~ $p->{takes}) { $i += 2; next }
                if ($p->{bool} && $a =~ $p->{bool}) { $i++; next }
                if ($p->{mode} eq 'open') { $i++; next }
                last;
            }
            if ($prog eq 'cargo' && $a =~ /^\+/) { $i++; next }
            last unless verb_ok($a);
            $sub = $a;
            $skip{$i} = 1;
            if ($p->{run} && $a =~ /^(?:run|run-script)\z/ && $i + 1 < @args && verb_ok($args[$i + 1])) {
                $sub = "$a $args[$i + 1]";
                $skip{ $i + 1 } = 1;
            }
            last;
        }
    }
    my (@flags, %seen, $argc);
    $argc = 0;
    for my $i (0 .. $#args) {
        next if $skip{$i};
        my $n = flag_name($args[$i], $prog);
        if (defined $n) { push @flags, $n unless $seen{$n}++ }
        else { $argc++ }
    }
    splice @flags, 16 if @flags > 16;
    my %f = (prog => $prog, flags => \@flags, argc => $argc);
    $f{sub} = $sub if defined $sub;
    $f{shape} = join ' ', $prog, (defined $sub ? $sub : ()), @flags, "<$argc>";
    return \%f;
}

# A command given as words, as the text a shell would read back as the same words.
sub argv_text {
    my ($argv) = @_;
    return join ' ', map { my $w = $_; $w =~ /\A[\w@%+=:,.\/-]+\z/ ? $w : do { $w =~ s/'/'\\''/g; "'$w'" } } @$argv;
}

# What the classifier makes of a command: its result, and the normalised full command that is hashed (the findings' normal forms
# in order, or the text when it cannot be classified). A command given as words is read as the text a shell would read back.
sub norm {
    my ($command, %o) = @_;
    my $text = ref $command ? argv_text($command) : $command;
    my $r = $o{result} // eval { require Heavy::Classify; Heavy::Classify::classify($text, map { defined $o{$_} ? ($_ => $o{$_}) : () } qw(cwd config_dir units heavy_path)) };
    my @find = $r ? @{ $r->{findings} || [] } : ();
    return ($text, $r, @find ? join(' ; ', map { $_->{cmd} } @find) : $text);
}

# The keyed hash that `heavy log --cmd` looks for, or undef when the log has no key yet.
sub hash_of {
    my ($command, %o) = @_;
    require Heavy::Log;
    my (undef, undef, $norm) = norm($command, %o);
    return Heavy::Log::keyed_hash($norm, create => 0);
}

# The fields of a command for a record: shape, class and rule of the classifier, ncmd, h and, in redacted mode, cmd.
sub fields {
    my ($command, %o) = @_;
    require Heavy::Log;
    my ($text, $r, $norm) = norm($command, %o);
    my @find = $r ? @{ $r->{findings} || [] } : ();
    my $f;
    if ($r && $r->{words}) { $f = shape_of_words(@{ $r->{words} }) }
    else {
        # The classifier gave no words for this finding. The flat text it has lost the quoting, so nothing of it can be told
        # apart from a value: keep the program name (if it is one) and a count, nothing else.
        $NO_WORDS++ unless !@find || $r->{reason} =~ /^x:(?:shell|budget)\z/;    # a line that does not parse, or is too long, or says nothing, has no command to have words
        my @flat = split ' ', ($r && defined $r->{cmd} && length $r->{cmd} ? $r->{cmd} : $text);
        my $prog = Heavy::Fs::prog_name(@flat ? $flat[0] : '') // '?';
        my $argc = @flat ? @flat - 1 : 0;
        $f = { prog => $prog, flags => [], argc => $argc, shape => "$prog <$argc>" };
    }
    $f->{ncmd} = $r ? scalar @find : 1;
    $f->{class} = $r ? $r->{verdict} : 'unknown';
    $f->{rule} = $r ? $r->{reason} : 'x:log';
    require Heavy::Tools;
    my $h = Heavy::Log::keyed_hash($norm);
    $f->{h} = $h if defined $h;
    # The command without a wrapper's options and without the worker flag the guard suggests: the same for a call and for the
    # wrapped call that took the suggestion, so the guard report can join them (their `h` differ).
    my $hi = Heavy::Log::keyed_hash(join ' ; ', @find ? map { join ' ', Heavy::Tools::without_advice(ref $_->{words} eq 'ARRAY' && @{ $_->{words} } ? @{ $_->{words} } : split ' ', $_->{cmd} // '') } @find : $text);
    $f->{hi} = $hi if defined $hi;
    if (Heavy::Log::redacted_mode()) {
        require Heavy::Redact;
        @$f{qw(cmd redacted)} = (Heavy::Redact::redact($text), 1);
    }
    return $f;
}

1;
