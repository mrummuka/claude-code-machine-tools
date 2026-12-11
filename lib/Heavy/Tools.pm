# Heavy::Tools: what a glob cannot say about a built-in rule (docs/design/classifier.md section 4). After a line of
# share/heavy/rules.default has matched, refine() reads the command's arguments and may change the verdict and the hints
# of the finding: the worker count from the runner's flags, a single named test (quick), watch mode (service), the flags
# that make a tool do nothing (--version, --collect-only, --dry-run), and Maven's goals and Gradle's tasks.
# It is pure: arguments in (plain strings), the finding changed in place. Core Perl only.
package Heavy::Tools;
use strict;
use warnings;

my ($UNITS, $HEAD);    # set by refine(), for the helpers
my $GIB = 1024**3;

# The value of the first of these options in @$args: `-j 4`, `-j4`, `--jobs 4`, `--jobs=4`. '' when the option is there
# without a value (`make -j`), undef when it is not there. A glued short value must look like a count (4, 1C, auto), so
# that `-parallel` is not `-p`.
sub opt {
    my ($args, @names) = @_;
    for my $i (0 .. $#$args) {
        my $a = $args->[$i];
        for my $n (@names) {
            if ($a eq $n) { return $i < $#$args && $args->[$i + 1] !~ /^-/ ? $args->[$i + 1] : '' }
            if ($n =~ /^--/) { return substr($a, length($n) + 1) if index($a, "$n=") == 0 }
            elsif ($a !~ /^--/ && index($a, $n) == 0 && substr($a, length $n) =~ /^(?:\d+C?|auto|logical)\z/) { return substr($a, length $n) }
        }
    }
    return undef;
}
sub has { my ($args, $re) = @_; return scalar grep { /$re/ } @$args }

# A worker count: a number; `auto`, `0`, `1C` and a bare flag mean every unit.
sub workers { my ($v) = @_; return defined $v ? ($v =~ /^[1-9]\d*\z/ ? $v : $UNITS) : undef }

sub width { my ($f, $w) = @_; $f->{width} = $w > $UNITS ? $UNITS : $w if defined $w }

sub set {    # set($f, verdict, width, mem, limit): the verdict is now this code's, not the rule's
    my ($f, $verdict, $w, $m, $t) = @_;
    @$f{qw(verdict width mem limit reason)} = ($verdict, $w > $UNITS ? $UNITS : $w, $m, $t, "x:$HEAD");
    delete $f->{mem} unless defined $m;
}
sub to_light { my $f = shift; $f->{verdict} = 'light'; $f->{reason} = "x:$HEAD"; delete @$f{qw(width mem limit advice)} }

# The non-option arguments, skipping the values of the options that take one.
sub targets {
    my ($args, $takes) = @_;
    my (@t, $skip);
    for my $a (@$args) {
        if ($skip) { $skip = 0; next }
        if ($a =~ $takes) { $skip = 1; next }
        push @t, $a unless $a =~ /^-/;
    }
    return @t;
}

# normalise($head, @args) -> ($head, @args): the command in the form the rules are written in. cargo without its +toolchain
# and global flags, with its one-letter aliases; go without -C DIR; java without the JVM options before -jar; node with
# --test first; docker-compose as `docker compose`; docker and compose without their global options.
my %CARGO_ALIAS = (b => 'build', t => 'test', c => 'check', r => 'run', d => 'doc');
sub normalise {
    my ($head, @a) = @_;
    if ($head eq 'cargo') {
        while (@a) {
            if ($a[0] =~ /^(?:\+.+|-q|--quiet|-v|-vv|--verbose|--locked|--frozen|--offline|--color=.*|--config=.*|-Z.+)\z/) { shift @a }
            elsif ($a[0] =~ /^(?:--color|--config|-Z|-C)\z/ && @a > 1) { splice @a, 0, 2 }
            else { last }
        }
        $a[0] = $CARGO_ALIAS{$a[0]} if @a && $CARGO_ALIAS{$a[0]};
    } elsif ($head eq 'go') {
        splice @a, 0, ($a[0] eq '-C' ? 2 : 1) if @a && $a[0] =~ /^-C(?:=.*)?\z/ && ($a[0] ne '-C' || @a > 1);
    } elsif ($head eq 'java') {    # JVM options before -jar are not part of the command
        my $i = 0;
        while ($i < @a && $a[$i] ne '-jar') {
            if ($a[$i] =~ /^(?:-cp|-classpath|--class-path|--add-opens|--add-modules|--add-exports|--module-path|-p)\z/) { $i += 2 }
            elsif ($a[$i] =~ /^(?:-X.*|-D.*|-ea|-da|-esa|-server|-client|-verbose(?::.*)?|-agentlib:.*|-javaagent:.*|--enable-preview|--illegal-access=.*)\z/) { $i++ }
            else { $i = -1; last }
        }
        splice @a, 0, $i if $i > 0 && $i < @a && $a[$i] eq '-jar';
    } elsif ($head eq 'node') {    # `node --import tsx --test` is `node --test --import tsx`
        my $j = 0;
        my $at;
        while ($j < @a && $a[$j] =~ /^-/) {
            if ($a[$j] eq '--test') { $at = $j; last }
            $j += $a[$j] =~ /^(?:--import|--require|-r|--loader|--experimental-loader|--conditions|-C|--env-file|--eval|-e|-p|--print)\z/ ? 2 : 1;
        }
        unshift @a, splice(@a, $at, 1) if defined $at && $at > 0;
    } elsif ($head eq 'docker-compose' || $head eq 'podman-compose') {
        ($head = substr($head, 0, -8)) =~ s/-\z//;
        unshift @a, 'compose';
    }
    if (($head eq 'docker' || $head eq 'podman') && @a) {
        while (@a && $a[0] =~ /^(?:-H|--host|--context|-c|--config|-l|--log-level)\z/ && @a > 1) { splice @a, 0, 2 }
        shift @a while @a && $a[0] =~ /^(?:--debug|-D|--tls|--tlsverify|--remote)\z/;
        if (@a && $a[0] eq 'compose') {
            my $c = shift @a;
            while (@a && $a[0] =~ /^-/) {
                if ($a[0] =~ /^(?:-f|--file|-p|--project-name|--profile|--project-directory|--env-file|--ansi|--parallel)\z/ && @a > 1) { splice @a, 0, 2 }
                elsif ($a[0] =~ /^(?:--file|--project-name|--profile|--project-directory|--env-file|--ansi|--parallel)=/ || $a[0] =~ /^(?:--compatibility|--verbose)\z/) { shift @a }
                else { last }
            }
            unshift @a, $c;
        }
    }
    return ($head, @a);
}

my %LIGHT_FLAGS = (
    pytest => qr/^(?:--collect-only|--co|--version|-h|--help|--fixtures|--markers)$/,
    eslint => qr/^(?:--version|-v|-h|--help|--print-config)$/,
    mypy => qr/^(?:--version|-V|-h|--help)$/,
    pyright => qr/^(?:--version|-h|--help)$/,
    tsc => qr/^(?:--version|-v|-h|--help|--init|--showConfig)$/,
    xcodebuild => qr/^(?:-list|-version|-showsdks|-showBuildSettings|-usage|-help|-h)$/,
    make => qr/^(?:-n|--dry-run|--just-print|-q|--question|-p|--print-data-base|--version|-v)$/,
    ninja => qr/^(?:-n|--version|--help)$/,
    cmake => qr/^(?:--version|--help)$/,
    cargo => qr/^(?:--version|-V|--help)$/,
    ffmpeg => qr/^(?:-version|-h|-help|-formats|-codecs|-encoders)$/,
    vitest => qr/^(?:--version|-v|-h|--help)$/,
    jest => qr/^(?:--version|-v|-h|--help|--listTests|--showConfig)$/,
    playwright => qr/^(?:--version|-V|-h|--help|--list)$/,
    webpack => qr/^(?:--version|-v|-h|--help)$/,
);
my $INSTALL_LIGHT = qr/^(?:--dry-run|--dryrun|--help|-h|--version)$/;
my $OFFLINE = qr/^(?:--offline|--prefer-offline|--frozen-lockfile|--frozen|--locked)$/;
my $TESTFILE = qr/\.(?:[cm]?[jt]sx?|py)$|::/;

# The worker flag each tool is advised to add when the command has none (the `advice` of its finding, which the guard suggests).
my %ADVICE = (mvn => '-T 3', gradle => '--no-daemon', vitest => '--maxWorkers=3', playwright => '--workers=2', cargo => '-j 3');

# The words of a command without the worker flags advised above (and the `--` an npm script's flag came after, when nothing follows it):
# the command as it was before the flag was added, so that a call and the wrapped, flagged call that took its suggestion are the
# same command to the report.
sub without_advice {
    my @w = @_;
    my %seen;
    for my $adv (grep { !$seen{$_}++ } values %ADVICE) {
        my ($name, $val) = $adv =~ /^(\S+?)(?:=(\S+)|\s+(\S+))?\z/ ? ($1, $2 // $3) : ($adv, undef);
        my @o;
        while (@w) {
            my $x = shift @w;
            if ($x eq $name) { shift @w if defined $val && @w && $w[0] =~ /^\d+\z/; next }
            next if $x =~ /^\Q$name\E=/ || (length $name == 2 && $x =~ /^\Q$name\E\d+\z/);
            push @o, $x;
        }
        @w = @o;
    }
    pop @w if @w && $w[-1] eq '--';
    return @w;
}

my %REFINE;
# The programs this file refines or normalises: the words the classifier does something with beyond the rules table.
sub heads { return (keys %REFINE, qw(cargo go java node docker podman docker-compose podman-compose)) }

# refine($f, $head, \@args, $units): $f is the finding the rule gave; $head the normalised head.
sub refine {
    my ($f, $head, $args, $units) = @_;
    ($UNITS, $HEAD) = ($units, $head);
    if ($f->{verdict} eq 'install') {
        if (has($args, $INSTALL_LIGHT)) { to_light($f) }
        elsif (has($args, $OFFLINE)) { $f->{limit} = 300 }
        return;
    }
    return if $f->{verdict} eq 'light';
    if ($LIGHT_FLAGS{$head} && has($args, $LIGHT_FLAGS{$head})) { to_light($f); return }
    $REFINE{$head}->($f, $args) if $REFINE{$head};
}

$REFINE{mvn} = sub {
    my ($f, $a) = @_;
    my @goals = targets([ grep { !/^-D/ } @$a ], qr/^(?:-pl|--projects|-rf|--resume-from|-f|--file|-s|--settings|-gs|--global-settings|-P|--activate-profiles|-T|--threads|-l|--log-file|-b|--builder|-t|--toolchains)$/);
    my @phases = grep { /^(?:validate|initialize|generate-.*|process-.*|compile|test-compile|prepare-package|package|pre-integration-test|integration-test|post-integration-test|verify|install|deploy|test|site)$/ } @goals;
    return set($f, 'service', 1, undef, 3600) if grep { /:(?:run|dev|start|serve|watch)$/ } @goals;
    if (!@phases) {
        return to_light($f) if !grep { !/^(?:clean|help:.*|dependency:(?:tree|list|analyze.*|build-classpath)|versions:display-.*)$/ } @goals;
        return set($f, 'install', 1, undef, 600) unless grep { !/^dependency:/ } @goals;
        return;    # another plugin goal: the rule's heavy stands
    }
    my ($dtest) = map { /^-Dtest=(.*)/ ? $1 : () } @$a;
    return set($f, 'quick', 1, 2 * $GIB, 300) if @phases == 1 && $phases[0] eq 'test' && defined $dtest && $dtest =~ /^[\w.\$#-]+\z/;
    my $t = opt($a, '-T', '--threads');
    width($f, workers($t));
    $f->{advice} = $ADVICE{mvn} unless defined $t;
};

$REFINE{gradle} = sub {
    my ($f, $a) = @_;
    return to_light($f) if has($a, qr/^(?:--version|-v|--help|-h)$/);
    my @tasks = map { (split /:/)[-1] // '' } targets($a, qr/^(?:--max-workers|-p|--project-dir|-c|--settings-file|-b|--build-file|-g|--gradle-user-home|-I|--init-script|--console|--include-build|-x|--exclude-task)$/);
    return set($f, 'service', 1, undef, 3600) if grep { /^(?:bootRun|run|appRun)$/ } @tasks;
    my @work = grep { !/^(?:tasks|help|projects|properties|dependencies|dependencyInsight|clean|wrapper|components|model|outgoingVariants|buildEnvironment|javaToolchains)$/ } @tasks;
    if (!@work) { return has($a, qr/^--refresh-dependencies$/) ? set($f, 'install', 1, undef, 600) : to_light($f) }
    width($f, workers(opt($a, '--max-workers')));
    $f->{advice} = $ADVICE{gradle};
};

$REFINE{node} = sub {
    my ($f, $a) = @_;
    return unless has($a, qr/^--test$/);
    width($f, workers(opt($a, '--test-concurrency')));
    my @t = targets($a, qr/^--(?:import|require|loader)$/);
    set($f, 'quick', 1, $GIB, 120) if @t == 1 && $t[0] =~ /\.[cm]?[jt]s$/;
};

$REFINE{vitest} = sub {
    my ($f, $a) = @_;
    return set($f, 'service', 1, $GIB, 3600) if has($a, qr/^(?:watch|dev|--watch|-w|--ui)$/);    # a bare `vitest` without a TTY runs once and exits
    my $w = opt($a, '--maxWorkers', '--max-workers');
    width($f, workers($w));
    $f->{advice} = $ADVICE{vitest} unless defined $w;
    my @t = grep { $_ ne 'run' } targets($a, qr/^(?:--reporter|--config|-c|--root|-r|--project|--outputFile|-t|--testNamePattern|--pool)$/);
    set($f, 'quick', 1, $GIB, 120) if @t == 1 && $t[0] =~ $TESTFILE;
};

$REFINE{jest} = sub {
    my ($f, $a) = @_;
    return set($f, 'service', 1, $GIB, 3600) if has($a, qr/^--watch(?:All)?$/);
    width($f, has($a, qr/^(?:--runInBand|-i)$/) ? 1 : workers(opt($a, '-w', '--maxWorkers', '--max-workers')));
    my @t = targets($a, qr/^(?:--config|-c|--testPathPattern|-t|--testNamePattern|--reporters|--env|--maxWorkers|-w)$/);
    set($f, 'quick', 1, $GIB, 120) if @t == 1 && $t[0] =~ $TESTFILE;
};

$REFINE{tsc} = sub { set($_[0], 'service', 1, $GIB, 3600) if has($_[1], qr/^(?:--watch|-w)$/) };
$REFINE{webpack} = sub { set($_[0], 'service', 1, $GIB, 3600) if has($_[1], qr/^(?:serve|server|watch|--watch|-w)$/) };

$REFINE{playwright} = sub {
    my ($f, $a) = @_;
    my $w = opt($a, '--workers', '-j');
    width($f, $w + 1) if defined $w && $w =~ /^[1-9]\d*\z/;    # the browser is a unit besides the workers
    $f->{advice} = $ADVICE{playwright} unless defined $w;
};

$REFINE{pytest} = sub {
    my ($f, $a) = @_;
    my $n = workers(opt($a, '-n', '--numprocesses'));
    width($f, $n);
    return if defined $n && $n > 1;
    my @t = targets($a, qr/^(?:-k|-m|-p|-c|-o|-W|-n|--rootdir|--confcutdir|--ignore|--deselect|--durations|--numprocesses|--maxfail|--junitxml|--basetemp|--cov|--tb)$/);
    return set($f, 'quick', 1, 512 * 1024**2, 120) if has($a, qr/^--lf$/) && has($a, qr/^(?:-x|--maxfail=1)$/);
    set($f, 'quick', 1, 512 * 1024**2, 120) if @t == 1 && $t[0] =~ /\.py(?:::|\z)|::/;
};

$REFINE{unittest} = sub {
    my ($f, $a) = @_;
    my @t = targets($a, qr/^(?:-k|-s|-t|-p)$/);
    set($f, 'quick', 1, $GIB, 120) if @t == 1 && $t[0] ne 'discover';
};

$REFINE{ctest} = sub { my ($f, $a) = @_; width($f, workers(opt($a, '-j', '--parallel'))) };
$REFINE{make} = sub { my ($f, $a) = @_; width($f, workers(opt($a, '-j', '--jobs', '--parallel'))) };
$REFINE{ninja} = $REFINE{cmake} = $REFINE{make};
$REFINE{cargo} = sub { my ($f, $a) = @_; my $j = opt($a, '-j', '--jobs'); width($f, workers($j)); $f->{advice} = $ADVICE{cargo} unless defined $j };
$REFINE{go} = sub { my ($f, $a) = @_; width($f, workers(opt($a, '-p'))) };

1;
