# Heavy::Classify: from a shell command line to verdicts (docs/design/classifier.md). It is the one owner of "what is this
# command": the parser (Heavy::Shell) says which simple commands there are, this module unwraps them (env, time, nice,
# sudo, runners such as npx, shells with -c, xargs, find -exec, the `heavy` wrapper itself), looks them up in the rules
# layers (Heavy::Rules) and the built-in table (share/heavy/rules.default, refined by Heavy::Tools), and reads the files
# that decide some of them (Heavy::Resolve). Core Perl only; nothing is executed.
#
#   my $r = Heavy::Classify::classify($command, cwd => $dir, config_dir => $dir, units => 4);
#   $r->{verdict}  light quick heavy install service unknown wrapped    the most severe finding (service > heavy > install >
#                                                                       quick > unknown > light); wrapped when everything is
#                                                                       under `heavy`
#   $r->{width} $r->{mem} $r->{limit} $r->{reason}                      hints of the verdict, the rule that decided it
#   $r->{findings}                                                      one per simple command, each with verdict, width, mem,
#                                                                       limit, reason, cmd (normalised) and, where they apply:
#                                                                       has_limit, overrides, advice, inner/declared_width/quick
#                                                                       (under heavy), ignored (untrusted rules that would loosen),
#                                                                       dir (where it runs, undef when not known; never logged),
#                                                                       gh_repo (the GH_REPO it runs with; never logged)
# The width of a list is the largest of its parts, a pipeline's is the sum (they run together), capped at the units.
package Heavy::Classify;
use strict;
use warnings;
use Cwd ();
use Heavy::Shell;
use Heavy::Rules;
use Heavy::Tools;
use Heavy::Resolve;

our $C;    # the state of one classify() call
our $AT;    # [offset of the first word, its text, offset after the last word] of the simple command being classified, when it is in
            # the line as given (not in a script, a function or a string passed to a shell): where the guard puts `heavy ...` in the
            # line it suggests, and a flag the tool lacks
our $WORDS;    # the words of the simple command being classified (simple() and leaf() set it): every finding of it keeps them, as its
               # `words`, which the log reads (Heavy::Shape). `cmd` is these words joined by blanks: the quoting is gone from it.
my %SEV = (light => 0, unknown => 1, quick => 2, install => 3, heavy => 4, service => 5);
my %DEF = (heavy => [2, undef, 900], install => [1, undef, 600], quick => [1, undef, 120], service => [1, undef, 3600]);
my $MAX_DEPTH = 6;
my $MAX_NEST = 30;      # simple commands inside simple commands (xargs xargs ..., find -exec ...)
my ($MAX_PATH, $MAX_COMP) = (1000, 100);    # a path of the call: bytes and components
my $MAX_WORK = 30000;   # the work one classify() call may do: about 100 ms. Spent by parsing, expanding and rule matching.

# Wrappers: they run what follows. arg = options that take a value, pos = positional words to skip, limit = sets a time limit.
my %WRAP = (
    env => { arg => qr/^(?:-u|-C|-S|--unset|--chdir|--split-string)$/, assign => 1 },
    command => {}, builtin => {}, exec => { arg => qr/^-a$/ }, nohup => {}, setsid => {}, chronic => {}, unbuffer => {},
    time => { arg => qr/^(?:-o|--output|-f|--format)$/ }, nice => { arg => qr/^(?:-n|--adjustment)$/ },
    caffeinate => { arg => qr/^-[tw]$/ }, taskpolicy => { arg => qr/^-[cdgl]$/ },
    sudo => { arg => qr/^-[ughprtCDTU]$/, assign => 1 }, doas => { arg => qr/^-[uC]$/ }, arch => { arg => qr/^-e$/ },
    xcrun => { arg => qr/^(?:-sdk|--sdk|-toolchain|--toolchain)$/ }, stdbuf => { arg => qr/^-[ioe]$/ }, ionice => { arg => qr/^-[cnp]$/ },
    script => { pos => 1 }, noglob => {}, nocorrect => {}, repeat => { pos => 1 },
    'cross-env' => { assign => 1 }, 'dotenv' => { arg => qr/^(?:-e|-p|-c|-v|--path|--variable|--cwd)$/ }, 'dotenv-cli' => { arg => qr/^(?:-e|-p|-c|-v|--path|--variable|--cwd)$/ },
    'env-cmd' => { arg => qr/^(?:-f|-e|--file|--environments|--rc-file|--use-shell)$/ },
    timeout => { arg => qr/^(?:-k|-s|--kill-after|--signal)$/, pos => 1, limit => 1 },
    gtimeout => { arg => qr/^(?:-k|-s|--kill-after|--signal)$/, pos => 1, limit => 1 },
);
# Runners: `X run Y` is Y. The words that follow are options (those in the regex take a value).
my %RUN = (
    uv => [qr/^run$/, qr/^(?:--with|--with-requirements|--project|--directory|-p|--python|--extra|--group|--env-file|--package|--index|-w|--with-editable)$/],
    poetry => [qr/^run$/], pipenv => [qr/^run$/], pdm => [qr/^run$/], rye => [qr/^run$/], hatch => [qr/^run$/],
    dotenvx => [qr/^run$/, qr/^(?:-f|--env-file|--env|-e|--convention)$/],
    bundle => [qr/^exec$/], mise => [qr/^(?:exec|x)$/], asdf => [qr/^exec$/], direnv => [qr/^exec$/],
);
my %ALIAS = (pip3 => 'pip', 'py.test' => 'pytest', gmake => 'make');
my %PATH_ALIAS = (mvnw => 'mvn', gradlew => 'gradle', 'mvnw.cmd' => 'mvn', 'gradlew.bat' => 'gradle');
# The variables that take a call out of the shared queue or its checks: an agent's tool call is never inside a heavy job.
my %FORGE = map { $_ => 1 } qw(HEAVY_DIR HEAVY_UNITS HEAVY_MAX_LOAD HEAVY_MAX_MEM HEAVY_HELD HEAVY_LEASE HEAVY_JOB
    HEAVY_TEST_NO_HELPER HEAVY_OVERRUN_FACTOR HEAVY_OVERRUN_WINDOW HEAVY_SAMPLE HEAVY_THROTTLE_PERIOD HEAVY_SYSCTL
    HEAVY_PS HEAVY_VM_STAT HEAVY_NOTIFYUTIL HEAVY_PMSET HEAVY_OSASCRIPT HEAVY_PROBE_FILE HEAVY_PROBE_TTL HEAVY_PROBE_TIMEOUT
    HEAVY_MAX_SWAPOUT HEAVY_MAX_THERMAL HEAVY_THERMAL_CALM HEAVY_MIN_BATTERY HEAVY_SWAP_SAMPLE HEAVY_QUICK_MAX
    HEAVY_MAX_HOPS HEAVY_HOP_LIMIT HEAVY_TEST HEAVY_TEST_NOW HEAVY_TEST_QUICK_WALL HEAVY_TEST_QUICK_CORES);
our %STRUCT;    # the commands that are more than a program name: handlers in Heavy/Classify/Commands.pm
my $heads;

sub classify {
    my ($text, %o) = @_;
    require POSIX;
    my $here = POSIX::getcwd() // '/';
    local $Heavy::Rules::ROOTS = {};      # what one call looks up in the file system is looked up once
    local $Heavy::Resolve::PKGDIRS = {};
    local ($WORDS, $AT);
    local $C = { units => $o{units} || $ENV{HEAVY_UNITS} || 4, cfg => $o{config_dir} // Heavy::Rules::config_dir(),
                 cwd => Heavy::Resolve::abspath($here, $o{cwd} // $here), depth => 0, vars => {},
                 heavy_paths => [ grep { defined } ref $o{heavy_path} ? @{$o{heavy_path}} : $o{heavy_path} ], funcs => {}, exported => {}, seen => {}, calling => {}, lay => {}, work => 0, pkgres => {} };
    $C->{start} = $C->{cwd};
    my $r = eval { string($text) };
    if (my $e = $@) {
        die $e unless ref $e && ref $e eq 'Heavy::Classify::Over';
        $r = res(unk('x:budget', length $text > 80 ? substr($text, 0, 80) . '...' : $text, undef, 'too long: the line, or a path in it, is longer than is followed'));
    }
    return summary($r);
}

# The work of one call is bounded: every step is paid for here, and past the budget the whole call ends as unknown. The
# rules matched are paid for by Heavy::Rules (it counts them in $Heavy::Rules::WORK).
sub charge {
    my ($n) = @_;
    $C->{work} += $n;
    over() if $C->{work} > $MAX_WORK;
}
sub over { die bless({}, 'Heavy::Classify::Over') }

# A path written in the line, joined to $dir. What is read from a path costs a stat a level, so a path over 1000 bytes or 100
# components (before or after the joining) ends the call as unknown, and the rest is paid for from the work budget.
sub apath {
    my ($dir, $p) = @_;
    path_check($p);
    my $a = Heavy::Resolve::abspath($dir, $p);
    path_check($a);
    return $a;
}
sub path_check {
    my ($p) = @_;
    over() if length $p > $MAX_PATH || ($p =~ tr{/}{}) > $MAX_COMP;
}
sub charge_rules { my $n = $Heavy::Rules::WORK; $Heavy::Rules::WORK = 0; charge($n / 3) if $n }

# --- results: { f => [findings], w => the width the part needs (what it contributes to a list or a pipeline) } ----------
sub contrib { $_[0]{verdict} eq 'wrapped' ? 0 : ($_[0]{width} // 0) }
sub res { my @f = @_; my $w = 0; for (@f) { my $c = contrib($_); $w = $c if $c > $w } return { f => \@f, w => $w } }
sub seq { my @r = @_; my $w = 0; $w = $_->{w} > $w ? $_->{w} : $w for @r; return { f => [ map { @{$_->{f}} } @r ], w => $w } }

sub mk {
    my ($verdict, $h, $reason, $norm, $st) = @_;
    my %f = (verdict => $verdict, reason => $reason, cmd => $norm, dir => $C->{cwd});
    $f{words} = [@$WORDS] if $WORDS;
    $f{at} = [@$AT] if $AT;
    my $repo = $st && defined $st->{gh_repo} ? $st->{gh_repo} : $C->{gh_repo};
    $f{gh_repo} = $repo if defined $repo;
    if (my $d = $DEF{$verdict}) {
        my $w = $h->{w} // $d->[0];
        $f{width} = $w > $C->{units} ? $C->{units} : $w;
        my $m = $h->{m} // $d->[1];
        $f{mem} = $m if defined $m;
        $f{limit} = $h->{t} // $d->[2];
    }
    $f{has_limit} = 1 if $st && $st->{limit};
    $f{overrides} = [ @{$st->{over}} ] if $st && @{$st->{over}};
    $f{note} = $h->{note} if $h->{note};
    return \%f;
}
sub unk { my ($reason, $norm, $st, $note) = @_; return mk('unknown', { note => $note }, $reason, $norm, $st) }
sub from_rule { my ($r, $norm, $st) = @_; return mk($r->{verdict}, { w => $r->{w}, m => $r->{m}, t => $r->{t} }, $r->{id}, $norm, $st) }

# The summary of a result: the most severe finding that is not under heavy decides the verdict.
sub summary {
    my ($r) = @_;
    my @f = @{$r->{f}};
    return { verdict => 'light', reason => 'x:empty', cmd => '', findings => [] } unless @f;
    my @un = grep { $_->{verdict} ne 'wrapped' } @f;
    @un = () if @un < @f && !grep { $_->{verdict} ne 'light' } @un;    # `cd x && heavy 600 mvn test`: all that matters is queued
    unless (@un) { my ($w) = grep { $_->{verdict} eq 'wrapped' } @f; return { verdict => 'wrapped', reason => $w->{reason}, cmd => $w->{cmd}, (map { $w->{$_} ? ($_ => $w->{$_}) : () } 'words'), findings => \@f } }
    my $i = 0;
    my ($top) = map { $_->[1] } sort { $SEV{$b->[1]{verdict}} <=> $SEV{$a->[1]{verdict}} || ($b->[1]{width} // 0) <=> ($a->[1]{width} // 0) || $a->[0] <=> $b->[0] }
                map { [ $i++, $_ ] } @un;
    my %o = (verdict => $top->{verdict}, reason => $top->{reason}, cmd => $top->{cmd}, findings => \@f);
    $o{words} = $top->{words} if $top->{words};
    if ($DEF{$top->{verdict}}) {
        my $w = $r->{w} > $C->{units} ? $C->{units} : $r->{w};
        $o{width} = $top->{width} > $w ? $top->{width} : $w;
        for my $k (qw(limit mem)) {
            my ($max) = sort { $b <=> $a } map { $_->{$k} } grep { defined $_->{$k} && $DEF{$_->{verdict}} } @un;
            $o{$k} = $max if defined $max;
        }
    }
    my %ov = map { $_ => 1 } map { @{$_->{overrides} || []} } @f;
    $o{overrides} = [ sort keys %ov ] if %ov;
    $o{advice} = $top->{advice} if $top->{advice};
    return \%o;
}

# A result as one finding (a package script, a local script, a git hook).
sub collapse {
    my ($r, $reason, $norm, $st) = @_;
    my $s = summary($r);
    my %f = (verdict => $s->{verdict}, reason => $reason, cmd => $norm, dir => $C->{cwd}, via => $s->{reason});
    $f{words} = [@$WORDS] if $WORDS;
    $f{at} = [@$AT] if $AT;
    @f{qw(width mem limit advice)} = @$s{qw(width mem limit advice)} if $DEF{$s->{verdict}};
    delete @f{grep { !defined $f{$_} } keys %f};
    $f{has_limit} = 1 if $st && $st->{limit};
    $f{overrides} = [ @{$st->{over}} ] if $st && @{$st->{over}};
    return \%f;
}

# The current directory after a cd to the word $d: undef when it cannot be named.
sub moved {
    my ($d) = @_;
    return undef if $d->{dyn};
    return apath($C->{cwd}, $d->{s}) if defined $C->{cwd};
    return $d->{s} =~ m{^/} ? apath('/', $d->{s}) : undef;
}

# What a subshell does to the directory and GH_REPO ends with it: ( ), a substitution, a stage of a pipeline and a
# string that another process runs. apart() runs $code that way; child() is a command string run that way.
sub apart {
    my ($code) = @_;
    my @was = @$C{qw(cwd gh_repo)};
    my $r = $code->();
    @$C{qw(cwd gh_repo)} = @was;
    return $r;
}
sub child { my ($text) = @_; return apart(sub { string($text) }) }

# --- rules layers ---------------------------------------------------------------------------------------------------
# The rules layers of the current directory (the one the call started in when a cd led somewhere unknown). The trust list
# holds real paths, so the directory is resolved through symlinks first.
sub layers {
    my $dir = $C->{cwd} // $C->{start};
    return $C->{lay}{$dir} ||= do {
        charge(20 + 5 * ($dir =~ tr{/}{}));    # the stats up the tree and the files read
        Heavy::Rules::layers(Cwd::abs_path($dir) // $dir, $C->{cfg});
    };
}

# The untrusted repository layer may only tighten: a loosening line is listed on the finding as ignored; a heavy, install
# or service line replaces a less severe result (never with a smaller width, memory or limit than it had) and widens an
# equal one. A finding that is wrapped (already queued) counts as the least severe.
sub final {
    my ($f, $norm) = @_;
    my $L = layers();
    my @hits = Heavy::Rules::find_all($L->{repo_untrusted}, $norm);
    charge_rules();
    for my $r (@hits) {
        my ($rv, $fv) = ($SEV{$r->{verdict}}, $SEV{$f->{verdict}} // -1);
        if ($r->{loosening} || $rv < $fv) { push @{$f->{ignored}}, $r->{id}; next }
        if ($rv > $fv) {
            my $n = from_rule($r, $norm, { limit => $f->{has_limit}, over => $f->{overrides} || [] });
            $n->{ignored} = $f->{ignored} if $f->{ignored};
            for my $k (qw(width mem limit)) { $n->{$k} = $f->{$k} if defined $f->{$k} && (!defined $n->{$k} || $f->{$k} > $n->{$k}) }
            %$f = %$n;
        } else {
            $f->{width} = $r->{w} > $C->{units} ? $C->{units} : $r->{w} if defined $r->{w} && defined $f->{width} && $r->{w} > $f->{width};
            $f->{mem} = $r->{m} if defined $r->{m} && (!defined $f->{mem} || $r->{m} > $f->{mem});
        }
    }
    return $f;
}

# Is this word one of the wrappers that run what follows (`env`, `sudo`, `timeout` ...)?
sub is_wrapper { return exists $WRAP{ $_[0] } }

sub known_head {
    my ($b) = @_;
    $heads //= { map { $_ => 1 } keys %{Heavy::Rules::builtin()->{by}}, keys %STRUCT, keys %WRAP, keys %RUN, qw(npm pnpm yarn bun npx bunx uvx python) };
    return $heads->{$b};
}

# Every word the classifier gives a meaning to before it looks at the rules table: the guard's prefilter is made of them and of the
# heads of the non-light rules. They come from the classifier's own tables (the commands with a handler, the wrappers, the runners,
# the aliases and path aliases, the tools that are refined or normalised), so a command added to one of them is in the prefilter
# without a second list to keep. Left out: the commands that only change the shell's own state (`cd`, `export` ...): they are
# light, and what follows them is matched on its own words.
my %STATE_ONLY = map { $_ => 1 } qw(cd pushd popd shift export declare typeset set unset);
sub all_heads {
    return ((grep { !$STATE_ONLY{$_} } keys %STRUCT), keys %WRAP, keys %RUN, keys %ALIAS, keys %PATH_ALIAS, Heavy::Tools::heads(),
            qw(npm pnpm yarn bun npx bunx uvx python));
}

# --- the tree ------------------------------------------------------------------------------------------------------------
sub string {
    my ($text) = @_;
    charge(10 + length($text) / 16);
    return res(unk('x:shell', $text, undef, 'too deep')) if $C->{depth} > $MAX_DEPTH;
    my $p = Heavy::Shell::parse($text);
    return res(unk('x:shell', length $text > 80 ? substr($text, 0, 80) . '...' : $text, undef, $p->{error})) if $p->{error};
    local $C->{depth} = $C->{depth} + 1;
    local $C->{funcs} = $p->{funcs};
    return list($p->{list});
}

sub list {
    my ($l) = @_;
    my @r;
    my ($max, $run) = (0, 0);
    my @was = @$C{qw(cwd gh_repo)};    # before this and-or list: `a && b &` runs all of it in a subshell
    for my $it (@{$l->{seq}}) {
        my $r = node($it->[0]);
        if ($it->[1] ne '&&' && $it->[1] ne '||') {
            @$C{qw(cwd gh_repo)} = @was if $it->[1] eq '&';
            @was = @$C{qw(cwd gh_repo)};
        }
        push @r, $r;
        $run += $r->{w};
        if ($it->[1] ne '&') { $max = $run if $run > $max; $run = 0 }
    }
    $max = $run if $run > $max;
    my $s = seq(@r);
    $s->{w} = $max;
    return $s;
}

sub node {
    my ($n) = @_;
    my @pre = map { my $l = $_; apart(sub { list($l) }) } @{$n->{rsubs} || []};
    my $r;
    if ($n->{t} eq 'cmd') { $r = cmd($n) }
    elsif ($n->{t} eq 'pipe') {
        my @p = stages(@{$n->{cmds}});
        my $text = piped_script($n->{cmds});
        $p[-1] = child($text) if defined $text;    # echo 'cmd' | bash: the script is the text that is piped in
        $r = seq(@p);
        my $w = 0;
        $w += $_->{w} for @p;
        $r->{w} = $w;
    }
    else {
        $r = $n->{sub} ? apart(sub { list($n->{body}) }) : list($n->{body});
    }
    return @pre ? seq(@pre, $r) : $r;
}

# The stages of a pipeline. Each is a subshell, but zsh runs the last one in the current shell and bash does not: where
# the two would differ, the directory and GH_REPO are not known, so that a merge after it is never judged by a guess.
sub stages {
    my @cmds = @_;
    my $last = pop @cmds;
    my @p = map { my $c = $_; apart(sub { node($c) }) } @cmds;
    my @was = @$C{qw(cwd gh_repo)};
    push @p, node($last);
    $C->{cwd} = undef if ($C->{cwd} // "\0") ne ($was[0] // "\0");
    $C->{gh_repo} = '$GH_REPO' if ($C->{gh_repo} // "\0") ne ($was[1] // "\0");    # no literal owner/repo
    return @p;
}

# The script that a pipeline hands to a shell on its standard input, when the command before it only prints text that is
# written out in the line (echo, printf without conversions, cat of a heredoc); undef otherwise.
sub piped_script {
    my ($cmds) = @_;
    return undef unless @$cmds >= 2;
    my ($src, $sh) = @$cmds[-2, -1];
    return undef unless $sh->{t} eq 'cmd' && @{$sh->{words}} && !grep { $_->{s} =~ /^(?:-c|--)\z/ || $_->{s} !~ /^-/ } @{$sh->{words}}[1 .. $#{$sh->{words}}];
    return undef unless $sh->{words}[0]{s} =~ /^(?:ba|z|da|k)?sh\z/ && !$sh->{words}[0]{dyn} && !defined $sh->{heredoc};
    return undef unless $src->{t} eq 'cmd' && @{$src->{words}} && !grep { $_->{dyn} } @{$src->{words}};
    my ($head, @a) = map { $_->{s} } @{$src->{words}};
    return join(' ', grep { !/^-[neE]+\z/ } @a) . "\n" if $head eq 'echo';
    return $a[0] =~ /%/ ? undef : do { (my $f = $a[0]) =~ s/\\n/\n/g; $f } if $head eq 'printf' && @a == 1;
    return $src->{heredoc} if $head eq 'cat' && !@a && defined $src->{heredoc};
    return undef;
}

sub cmd {
    my ($n) = @_;
    my @r;
    for my $w (@{$n->{words}}, map { $_->[2] } @{$n->{assigns}}) { for my $l (@{$w->{subs}}) { push @r, apart(sub { list($l) }) } }
    unless (@{$n->{words}}) {    # NAME=value alone: remembered, and exported while `set -a` is on
        for (@{$n->{assigns}}) {
            if ($_->[0] eq 'GH_REPO') {    # exported already, or by `set -a`: what runs next has it
                $C->{vars}{GH_REPO} = $_->[1];
                $C->{gh_repo} = $_->[1] if $C->{allexport} || length($C->{gh_repo} // '');
            }
            next unless $_->[0] =~ /^HEAVY_/;
            $C->{vars}{$_->[0]} = $_->[1];
            $C->{exported}{$_->[0]} = $_->[1] if $C->{allexport};
        }
    }
    if (@{$n->{words}}) {
        my $st = { over => [], limit => 0, forge => 0, heredoc => $n->{heredoc} };
        note_assign($st, $_->[0], $_->[1]) for @{$n->{assigns}};
        my $save = $C->{cwd};
        local $C->{moved};    # set by `env -C`: the directory of this command only
        push @r, simple(subst_params($n->{words}), $st);
        $C->{cwd} = $save if $C->{moved};
    }
    return @r ? seq(@r) : res();
}

sub note_assign {
    my ($st, $name, $value) = @_;
    $st->{gh_repo} = $value if $name eq 'GH_REPO';
    return unless $name =~ /^HEAVY_/;
    push @{$st->{over}}, $name;
    $st->{forge} = 1 if forges($name, $value);
}
sub forges { my ($n, $v) = @_; return $FORGE{$n} || ($n eq 'HEAVY_ENFORCE' && $v =~ /^(?:off|warn)\z/) || ($n eq 'HEAVY_ON_BATTERY' && $v eq 'ignore') ? 1 : 0 }

# --- one simple command -------------------------------------------------------------------------------------------------
sub simple {
    my ($w, $st) = @_;
    charge(10);
    local $WORDS = [ map { $_->{s} } @$w ];
    local $AT = $C->{depth} == 1 && !%{$C->{calling}} && defined $w->[0]{at} && defined $w->[-1]{at} ? [ $w->[0]{at}, $w->[0]{raw}, $w->[-1]{at} + length $w->[-1]{raw} ] : undef;
    local $C->{nest} = ($C->{nest} // 0) + 1;
    charge(1e9) if $C->{nest} > $MAX_NEST;
    my $guard;
    for ($guard = 0; $guard < 40; $guard++) {
        return res(mk('light', {}, 'x:empty', '', $st)) unless @$w;
        my $h = $w->[0];
        if ($h->{dyn}) {
            my $x = expand_home($h);
            if ($x && is_heavy_path($x->{s})) { $w = [ $x, @$w[1 .. $#$w] ]; next }
        }
        if ($h->{dyn}) {
            my $name = which_head($h);
            return res(unk('x:dynamic-head', $h->{s}, $st, 'the command name is not known before it runs')) unless defined $name;
            $w = [ { s => $name, raw => $name, dyn => 0, subs => [] }, @$w[1 .. $#$w] ];
            next;
        }
        my $name = $h->{s};
        my $slash = $name =~ m{/};
        my $base = $slash ? (split m{/}, $name)[-1] // '' : $name;
        return call_function($name, $st, $w) if !$slash && $C->{funcs}{$name};
        if ((my $wr = $WRAP{$base}) && (!$slash || $name =~ m{^/})) {
            if ($base eq 'command' && @$w > 1 && $w->[1]{s} =~ /^-[vV]$/) { return res(mk('light', {}, 'x:command-v', join(' ', map { $_->{s} } @$w), $st)) }
            $st->{limit} = 1 if $wr->{limit};
            $w = unwrap($w, $wr, $st);
            if (my $d = delete $st->{chdir}) { $C->{cwd} = moved($d); $C->{moved} = 1 }
            next;
        }
        return heavy_wrapper($w, $st) if $name eq 'heavy' || is_heavy_path($name);
        if ($base eq 'perl' && @$w > 3 && $w->[1]{s} eq '-e' && $w->[2]{s} =~ /\balarm\b.*\bexec\s*\(?\s*\@ARGV/s) {    # the limit idiom
            $st->{limit} = 1;
            $w = [ @$w[($w->[2]{s} =~ /\balarm\s*\(?\s*shift\b/ ? 4 : 3) .. $#$w] ];
            next;
        }
        if (my $rw = runner($base, $w)) { $w = $rw; next }
        if ($base =~ /^(?:npm|pnpm|yarn|bun)$/ && !$slash) {
            my $p = Heavy::Resolve::pm_split($base, [ @$w[1 .. $#$w] ]);
            $st->{pm} = $base;
            @$st{qw(pm_cwd ws)} = ($p->{cwd}, $p->{ws});
            $st->{implicit} = $p->{implicit};
            if ($p->{kind} eq 'exec') { $w = bin_names($p->{rest}); next }
            $w = $p->{kind} eq 'script' ? [ dummy('npm'), dummy('run'), dummy($p->{name}), @{$p->{rest}} ]
                                        : [ dummy($base), (defined $p->{sub} ? dummy($p->{sub}) : ()), @{$p->{rest}} ];
            last;
        }
        if ($base =~ /^python[\d.]*$/) {    # python -u -m X: the module X is the command
            my @a = @$w[1 .. $#$w];
            while (@a && $a[0]{s} =~ /^-[a-zA-Z]+\z/ && $a[0]{s} !~ /^-[mc]\z/) { my $o = shift(@a)->{s}; shift @a if $o =~ /^-[WXQ]\z/ && @a }
            if (@a > 1 && $a[0]{s} eq '-m') { $w = [ @a[1 .. $#a] ]; next }
        }
        last;
    }
    return res(unk('x:wrappers', join(' ', map { $_->{s} } @$w[0 .. ($#$w < 3 ? $#$w : 3)]) . ' ...', $st, 'too many wrappers in a row')) if $guard >= 40;
    return leaf($w, $st);
}

# $HOME/x, ${HOME}/x and ~/x as a word of the path they stand for (nothing else is expanded), or undef.
sub expand_home {
    my ($w) = @_;
    my $home = $ENV{HOME};
    return undef unless defined $home && $home =~ m{^/} && $w->{dyn};
    return undef unless $w->{raw} =~ m{^"?(?:~|\$HOME|\$\{HOME\})((?:/[^\$*?\[\]`"'~\\\s]*)?)"?\z};
    my $s = $home . $1;
    return { s => $s, raw => $s, dyn => 0, subs => [] };
}

# The installed `heavy` by path: under the home directory, or where the running heavy found itself.
sub is_heavy_path {
    my ($p) = @_;
    return 0 unless $p =~ m{^/};
    return 1 if defined $ENV{HOME} && $p eq "$ENV{HOME}/.local/bin/heavy";
    return (grep { $p eq $_ } @{$C->{heavy_paths}}) ? 1 : 0;
}

sub dummy { return { s => $_[0], raw => $_[0], dyn => 0, subs => [] } }

# The classification of the command once its wrappers and runners are gone.
sub leaf {
    my ($w, $st) = @_;
    my $name = $w->[0]{s};
    my $slash = $name =~ m{/};
    my $base = $slash ? (split m{/}, $name)[-1] // '' : $name;
    return res(unk('x:odd-head', $name, $st, 'the command name has blanks in it')) if $name =~ /\s/;
    my $nh = $name;
    if ($slash) { $nh = known_head($base) || $PATH_ALIAS{$base} ? ($PATH_ALIAS{$base} // $ALIAS{$base} // $base) : $name }
    else { $nh = $ALIAS{$name} // $name }
    $nh = 'python' if $nh =~ /^python[\d.]*$/;
    my @args = map { $_->{s} } @$w[1 .. $#$w];
    ($nh, @args) = Heavy::Tools::normalise($nh, @args);
    my $norm = join ' ', $nh, @args;
    local $WORDS = [$nh, @args];
    my $L = layers();
    my $own = Heavy::Rules::find($L->{repo_trusted}, $norm) // Heavy::Rules::find($L->{user}, $norm);
    charge_rules();
    return res(from_rule($own, $norm, $st)) if $own;
    if (my $s = $STRUCT{$nh}) { my $r = $s->($w, $st, $nh, $norm, \@args); return $r if $r }
    if ($slash && !known_head($base) && !$PATH_ALIAS{$base}) { return local_script($name, $st, $norm) }
    my $rule = Heavy::Rules::find($L->{builtin}, $norm);
    charge_rules();
    my $f;
    if ($rule) { $f = from_rule($rule, $norm, $st); Heavy::Tools::refine($f, $nh, \@args, $C->{units}) }
    else { $f = unk('x:none', $norm, $st) }
    return res(final($f, $norm));
}

# --- wrappers, runners and the heavy wrapper -------------------------------------------------------------------------------
sub unwrap {
    my ($w, $wr, $st) = @_;
    my @a = @$w[1 .. $#$w];
    my $env = $w->[0]{s} eq 'env';
    while (@a) {
        my $s = $a[0]{s};
        if ($s eq '--') { shift @a; last }
        if ($env && $s =~ /^(?:-u|--unset=?)(.*)\z/s) {    # env -u NAME
            shift @a;
            my $name = length $1 ? $1 : @a ? shift(@a)->{s} : '';
            $st->{gh_repo} = '' if $name eq 'GH_REPO';    # '': unset, also the one the session has
            next;
        }
        if ($env && $s =~ /^(?:-C|--chdir=?)(.*)\z/s) {    # env -C DIR
            my $o = shift @a;
            $st->{chdir} = length $1 ? { s => $1, dyn => $o->{dyn} } : shift @a;
            next;
        }
        if ($env && $s =~ /^(?:-S|--split-string)(?:=(.*))?\z|^-S(.+)\z/s) {    # env -S 'words': the words are the command
            shift @a;
            my $str = defined $1 ? $1 : defined $2 ? $2 : @a ? shift(@a)->{s} : '';
            return [ { s => '$?', raw => '$?', dyn => 1, subs => [] } ] if $str =~ /[\$`"'\\]/;    # not split here: unknown
            unshift @a, map { dummy($_) } split ' ', $str;
            next;
        }
        if ($s =~ /^-./) { shift @a; shift @a if $wr->{arg} && $s =~ $wr->{arg} && @a; next }
        if ($wr->{assign} && $s =~ /^([A-Za-z_]\w*)=(.*)\z/s) { note_assign($st, $1, $2); shift @a; next }
        last;
    }
    splice @a, 0, $wr->{pos} if $wr->{pos} && @a >= $wr->{pos};
    return \@a;
}

sub runner {
    my ($base, $w) = @_;
    my @a = @$w[1 .. $#$w];
    my $skip = sub {
        my ($takes) = @_;
        while (@a && $a[0]{s} =~ /^-/) { my $s = shift(@a)->{s}; last if $s eq '--'; shift @a if $takes && $s =~ $takes && @a }
    };
    if ($base eq 'npx' || $base eq 'bunx') { $skip->(qr/^(?:-p|--package|-c|--call|--node-arg|--shell)$/); return bin_names(\@a) }
    if ($base eq 'uvx') { $skip->(qr/^(?:--from|--with|-p|--python)$/); return bin_names(\@a) }
    if ($base eq 'uv' && @a > 1 && $a[0]{s} eq 'tool' && $a[1]{s} eq 'run') { splice @a, 0, 2; $skip->(); return \@a }
    if ($base eq 'nix' && @a && $a[0]{s} eq 'develop') {
        for my $i (1 .. $#a) { return [ @a[$i + 1 .. $#a] ] if $a[$i]{s} =~ /^(?:-c|--command)$/ && $i < $#a }
        return undef;
    }
    my $r = $RUN{$base} or return undef;
    return undef unless @a && $a[0]{s} =~ $r->[0];
    shift @a;
    $skip->($r->[1]);
    shift @a if $base eq 'direnv' && @a;
    shift @a if $base eq 'hatch' && @a > 1 && $a[0]{s} =~ /^[\w-]+:$/;
    return \@a;
}

# The first word of what a runner runs is a package, perhaps with a version (vitest@latest, @playwright/test@1.2): the
# program is its name.
my %PKGBIN = ('@playwright/test' => 'playwright');
sub bin_names {
    my ($a) = @_;
    return $a unless @$a && !$a->[0]{dyn};
    (my $n = $a->[0]{s}) =~ s/^((?:\@[^\/\@]+\/)?[^\/\@]+)\@[^\/]*\z/$1/;
    $n = $PKGBIN{$n} // $n;
    return $n eq $a->[0]{s} ? $a : [ dummy($n), @$a[1 .. $#$a] ];
}

# `$(which mvn) test`: the substitution names the tool.
sub which_head {
    my ($h) = @_;
    return undef unless @{$h->{subs}} == 1 && $h->{raw} =~ /^(?:"?\$\(.*\)"?|`.*`)\z/s;
    my $l = $h->{subs}[0];
    return undef unless @{$l->{seq}} == 1 && $l->{seq}[0][0]{t} eq 'cmd';
    my @s = map { $_->{s} } @{$l->{seq}[0][0]{words}};
    return $s[1] if @s == 2 && $s[0] eq 'which';
    return $s[2] if @s == 3 && "$s[0] $s[1]" =~ /^(?:command -v|type -p|type -P)\z/;
    return undef;
}

# The words of a command inside a function with the call's arguments put in: "$@", $@, $*, $1 ... $9. "$*" is one word.
sub subst_params {
    my ($words) = @_;
    my $p = $C->{params} or return $words;
    my @o;
    for my $w (@$words) {
        if ($w->{dyn} && $w->{s} =~ /^\$(?:\{[@*]\}|[@*])\z/) {
            if ($w->{raw} =~ /^"/ && $w->{s} =~ /\*/) { push @o, { s => join(' ', map { $_->{s} } @$p), raw => '', dyn => (grep { $_->{dyn} } @$p) ? 1 : 0, subs => [] } }
            else { push @o, @$p }
        } elsif ($w->{dyn} && $w->{raw} !~ /^'/ && $w->{s} =~ /^\$\{?([1-9])\}?\z/) {
            if (defined $p->[$1 - 1]) { push @o, $p->[$1 - 1] } elsif ($w->{raw} =~ /^"/) { push @o, dummy('') }
        } else { push @o, $w }
    }
    return \@o;
}

sub call_function {
    my ($name, $st, $w) = @_;
    charge(10);
    return res(unk('x:function', $name, $st, 'recursive or too deep')) if $C->{calling}{$name} || $C->{depth} > $MAX_DEPTH;
    local $C->{calling}{$name} = 1;
    local $C->{depth} = $C->{depth} + 1;
    local $C->{params} = [ @$w[1 .. $#$w] ];
    return node($C->{funcs}{$name});
}

sub heavy_wrapper {
    my ($w, $st) = @_;
    my @a = @$w[1 .. $#$w];
    my ($declared, $quick);
    while (@a) {
        my $s = $a[0]{s};
        if ($s =~ /^(?:-w|--width)$/) { shift @a; my $v = @a ? shift(@a)->{s} : ''; return usage($w, $st) unless $v =~ /^[1-9]\d*\z/; $declared = $v }
        elsif ($s =~ /^-w([1-9]\d*)\z/ || $s =~ /^--width=([1-9]\d*)\z/) { $declared = $1; shift @a }
        elsif ($s eq '--quick') { $quick = 1; shift @a }
        elsif ($s =~ /^(?:-m|--mem)$/) { shift @a; shift @a }
        elsif ($s =~ /^(?:-m\w+|--mem=.*|--container-limits|--hold-container)\z/) { shift @a }
        else { last }
    }
    return usage($w, $st) unless @a && $a[0]{s} =~ /^[1-9]\d*\z/ && @a > 1;
    my $seconds = shift(@a)->{s};
    my $inner = simple(\@a, { over => [], limit => 0, forge => 0, gh_repo => $st->{gh_repo} });
    my $forged = $st->{forge} || grep { forges($_, $C->{exported}{$_}) } keys %{$C->{exported}};
    my $default = $C->{units} >= 2 ? int($C->{units} / 2) : 1;
    $declared = $declared > $C->{units} ? $C->{units} : $declared if defined $declared;
    my %seen;
    my @over = grep { !$seen{$_}++ } @{$st->{over}}, sort keys %{$C->{exported}};
    if ($quick) {
        my $ok = !grep { my $v = $_->{verdict}; !($v =~ /^(?:light|unknown|quick|wrapped)\z/ || ($v eq 'heavy' && ($_->{width} // 1) <= 1)) } @{$inner->{f}};
        unless ($ok) {
            for (@{$inner->{f}}) {
                $_->{note} = '--quick is not accepted for this verdict';
                $_->{quick_at} = [ $w->[0]{at}, $a[0]{at} ] if defined $w->[0]{at} && defined $a[0]{at};    # the span of `heavy --quick N `, for a suggestion that replaces it
            }
            return $inner;
        }
    }
    my @out;
    for my $f (@{$inner->{f}}) {
        my %g = %$f;
        $g{overrides} = [ @over ] if @over;
        if ($forged) { $g{forged} = 1; $g{note} = 'a HEAVY_* variable takes this call out of the queue'; push @out, \%g; next }
        $g{inner} = $f->{inner} // $f->{verdict};
        $g{verdict} = 'wrapped';
        $g{declared_width} = $declared // $default;
        $g{declared_limit} = $seconds + 0;
        $g{quick} = 1 if $quick;
        $g{width_advice} = $f->{width} if !$f->{inner} && defined $f->{width} && $f->{width} > $g{declared_width} && $f->{verdict} =~ /^(?:heavy|service|install)\z/;
        push @out, \%g;
    }
    my $r = res(@out);
    return $r;
}
sub usage { my ($w, $st) = @_; return res(mk('light', {}, 'x:heavy-cmd', join(' ', map { $_->{s} } @$w), $st)) }

require Heavy::Classify::Commands;

1;
