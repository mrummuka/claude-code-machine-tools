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
#                                                                       (under heavy), ignored (untrusted rules that would loosen)
# The width of a list is the largest of its parts, a pipeline's is the sum (they run together), capped at the units.
package Heavy::Classify;
use strict;
use warnings;
use Heavy::Shell;
use Heavy::Rules;
use Heavy::Tools;
use Heavy::Resolve;

our $C;    # the state of one classify() call
my %SEV = (light => 0, unknown => 1, quick => 2, install => 3, heavy => 4, service => 5);
my %DEF = (heavy => [2, undef, 900], install => [1, undef, 600], quick => [1, undef, 120], service => [1, undef, 3600]);
my $MAX_DEPTH = 6;

# Wrappers: they run what follows. arg = options that take a value, pos = positional words to skip, limit = sets a time limit.
my %WRAP = (
    env => { arg => qr/^(?:-u|-C|-S|--unset|--chdir|--split-string)$/, assign => 1 },
    command => {}, builtin => {}, exec => { arg => qr/^-a$/ }, nohup => {}, setsid => {}, chronic => {}, unbuffer => {},
    time => { arg => qr/^(?:-o|--output|-f|--format)$/ }, nice => { arg => qr/^(?:-n|--adjustment)$/ },
    caffeinate => { arg => qr/^-[tw]$/ }, taskpolicy => { arg => qr/^-[cdgl]$/ },
    sudo => { arg => qr/^-[ughprtCDTU]$/ }, doas => { arg => qr/^-[uC]$/ }, arch => { arg => qr/^-e$/ },
    xcrun => { arg => qr/^(?:-sdk|--sdk|-toolchain|--toolchain)$/ }, stdbuf => { arg => qr/^-[ioe]$/ }, ionice => { arg => qr/^-[cnp]$/ },
    script => { pos => 1 },
    timeout => { arg => qr/^(?:-k|-s|--kill-after|--signal)$/, pos => 1, limit => 1 },
    gtimeout => { arg => qr/^(?:-k|-s|--kill-after|--signal)$/, pos => 1, limit => 1 },
);
# Runners: `X run Y` is Y. The words that follow are options (those in the regex take a value).
my %RUN = (
    uv => [qr/^run$/, qr/^(?:--with|--with-requirements|--project|--directory|-p|--python|--extra|--group|--env-file|--package|--index|-w|--with-editable)$/],
    poetry => [qr/^run$/], pipenv => [qr/^run$/], pdm => [qr/^run$/], rye => [qr/^run$/], hatch => [qr/^run$/],
    bundle => [qr/^exec$/], mise => [qr/^(?:exec|x)$/], asdf => [qr/^exec$/], direnv => [qr/^exec$/],
);
my %ALIAS = (pip3 => 'pip', 'py.test' => 'pytest', gmake => 'make');
my %PATH_ALIAS = (mvnw => 'mvn', gradlew => 'gradle', 'mvnw.cmd' => 'mvn', 'gradlew.bat' => 'gradle');
# The variables that take a call out of the shared queue or its checks: an agent's tool call is never inside a heavy job.
my %FORGE = map { $_ => 1 } qw(HEAVY_DIR HEAVY_UNITS HEAVY_MAX_LOAD HEAVY_MAX_MEM HEAVY_HELD HEAVY_LEASE HEAVY_JOB
    HEAVY_TEST_NO_HELPER HEAVY_OVERRUN_FACTOR HEAVY_OVERRUN_WINDOW HEAVY_SAMPLE HEAVY_THROTTLE_PERIOD HEAVY_SYSCTL);
my %STRUCT;
my $heads;

sub classify {
    my ($text, %o) = @_;
    require POSIX;
    my $here = POSIX::getcwd() // '/';
    local $C = { units => $o{units} || $ENV{HEAVY_UNITS} || 4, cfg => $o{config_dir} // Heavy::Rules::config_dir(),
                 cwd => Heavy::Resolve::abspath($here, $o{cwd} // $here), depth => 0, funcs => {}, exported => {}, seen => {}, calling => {}, lay => {} };
    return summary(string($text));
}

# --- results: { f => [findings], w => the width the part needs (what it contributes to a list or a pipeline) } ----------
sub contrib { $_[0]{verdict} eq 'wrapped' ? 0 : ($_[0]{width} // 0) }
sub res { my @f = @_; my $w = 0; for (@f) { my $c = contrib($_); $w = $c if $c > $w } return { f => \@f, w => $w } }
sub seq { my @r = @_; my $w = 0; $w = $_->{w} > $w ? $_->{w} : $w for @r; return { f => [ map { @{$_->{f}} } @r ], w => $w } }

sub mk {
    my ($verdict, $h, $reason, $norm, $st) = @_;
    my %f = (verdict => $verdict, reason => $reason, cmd => $norm);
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
    unless (@un) { return { verdict => 'wrapped', reason => $f[0]{reason}, cmd => $f[0]{cmd}, findings => \@f } }
    my $i = 0;
    my ($top) = map { $_->[1] } sort { $SEV{$b->[1]{verdict}} <=> $SEV{$a->[1]{verdict}} || ($b->[1]{width} // 0) <=> ($a->[1]{width} // 0) || $a->[0] <=> $b->[0] }
                map { [ $i++, $_ ] } @un;
    my %o = (verdict => $top->{verdict}, reason => $top->{reason}, cmd => $top->{cmd}, findings => \@f);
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
    my %f = (verdict => $s->{verdict}, reason => $reason, cmd => $norm, via => $s->{reason});
    @f{qw(width mem limit advice)} = @$s{qw(width mem limit advice)} if $DEF{$s->{verdict}};
    delete @f{grep { !defined $f{$_} } keys %f};
    $f{has_limit} = 1 if $st && $st->{limit};
    $f{overrides} = [ @{$st->{over}} ] if $st && @{$st->{over}};
    return \%f;
}

# --- rules layers ---------------------------------------------------------------------------------------------------
sub layers { return $C->{lay}{$C->{cwd}} //= Heavy::Rules::layers($C->{cwd}, $C->{cfg}) }

# The untrusted repository layer may only tighten: a loosening line is listed on the finding as ignored; a heavy, install
# or service line replaces a less severe result and widens an equal one.
sub final {
    my ($f, $norm) = @_;
    my $L = layers();
    for my $r (Heavy::Rules::find_all($L->{repo_untrusted}, $norm)) {
        my ($rv, $fv) = ($SEV{$r->{verdict}}, $SEV{$f->{verdict}});
        if ($r->{loosening} || $rv < $fv) { push @{$f->{ignored}}, $r->{id}; next }
        if ($rv > $fv) {
            my $n = from_rule($r, $norm, { limit => $f->{has_limit}, over => $f->{overrides} || [] });
            $n->{ignored} = $f->{ignored} if $f->{ignored};
            %$f = %$n;
        } else {
            $f->{width} = $r->{w} > $C->{units} ? $C->{units} : $r->{w} if defined $r->{w} && defined $f->{width} && $r->{w} > $f->{width};
            $f->{mem} = $r->{m} if defined $r->{m} && (!defined $f->{mem} || $r->{m} > $f->{mem});
        }
    }
    return $f;
}

sub known_head {
    my ($b) = @_;
    $heads //= { map { $_ => 1 } keys %{Heavy::Rules::builtin()->{by}}, keys %STRUCT, keys %WRAP, keys %RUN, qw(npm pnpm yarn bun npx bunx uvx python) };
    return $heads->{$b};
}

# --- the tree ------------------------------------------------------------------------------------------------------------
sub string {
    my ($text) = @_;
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
    for my $it (@{$l->{seq}}) {
        my $r = node($it->[0]);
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
    my @pre = map { list($_) } @{$n->{rsubs} || []};
    my $r;
    if ($n->{t} eq 'cmd') { $r = cmd($n) }
    elsif ($n->{t} eq 'pipe') { my @p = map { node($_) } @{$n->{cmds}}; $r = seq(@p); my $w = 0; $w += $_->{w} for @p; $r->{w} = $w }
    else {
        my $save = $C->{cwd};
        $r = list($n->{body});
        $C->{cwd} = $save if $n->{sub};
    }
    return @pre ? seq(@pre, $r) : $r;
}

sub cmd {
    my ($n) = @_;
    my @r;
    for my $w (@{$n->{words}}, map { $_->[2] } @{$n->{assigns}}) { push @r, list($_) for @{$w->{subs}} }
    if (@{$n->{words}}) {
        my $st = { over => [], limit => 0, forge => 0, heredoc => $n->{heredoc} };
        note_assign($st, $_->[0], $_->[1]) for @{$n->{assigns}};
        push @r, simple($n->{words}, $st);
    }
    return @r ? seq(@r) : res();
}

sub note_assign {
    my ($st, $name, $value) = @_;
    return unless $name =~ /^HEAVY_/;
    push @{$st->{over}}, $name;
    $st->{forge} = 1 if forges($name, $value);
}
sub forges { my ($n, $v) = @_; return $FORGE{$n} || ($n eq 'HEAVY_ENFORCE' && $v =~ /^(?:off|warn)\z/) ? 1 : 0 }

# --- one simple command -------------------------------------------------------------------------------------------------
sub simple {
    my ($w, $st) = @_;
    for (my $guard = 0; $guard < 40; $guard++) {
        return res(mk('light', {}, 'x:empty', '', $st)) unless @$w;
        my $h = $w->[0];
        if ($h->{dyn}) {
            my $name = which_head($h);
            return res(unk('x:dynamic-head', $h->{s}, $st, 'the command name is not known before it runs')) unless defined $name;
            $w = [ { s => $name, raw => $name, dyn => 0, subs => [] }, @$w[1 .. $#$w] ];
            next;
        }
        my $name = $h->{s};
        my $slash = $name =~ m{/};
        my $base = $slash ? (split m{/}, $name)[-1] // '' : $name;
        return call_function($name, $st) if !$slash && $C->{funcs}{$name};
        if ((my $wr = $WRAP{$base}) && (!$slash || $name =~ m{^/})) {
            if ($base eq 'command' && @$w > 1 && $w->[1]{s} =~ /^-[vV]$/) { return res(mk('light', {}, 'x:command-v', join(' ', map { $_->{s} } @$w), $st)) }
            $st->{limit} = 1 if $wr->{limit};
            $w = unwrap($w, $wr, $st);
            next;
        }
        return heavy_wrapper($w, $st) if $base eq 'heavy';
        if ($base eq 'perl' && @$w > 3 && $w->[1]{s} eq '-e' && $w->[2]{s} =~ /alarm.*exec\s*\@ARGV/s) {
            $st->{limit} = 1;
            $w = [ @$w[4 .. $#$w] ];
            next;
        }
        if (my $rw = runner($base, $w)) { $w = $rw; next }
        if ($base =~ /^(?:npm|pnpm|yarn|bun)$/ && !$slash) {
            my $p = Heavy::Resolve::pm_split($base, [ @$w[1 .. $#$w] ]);
            $st->{pm} = $base;
            @$st{qw(pm_cwd ws)} = ($p->{cwd}, $p->{ws});
            if ($p->{kind} eq 'exec') { $w = $p->{rest}; next }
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
    return leaf($w, $st);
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
    my $norm = join ' ', $nh, @args;
    my $L = layers();
    if (my $r = Heavy::Rules::find($L->{repo_trusted}, $norm) // Heavy::Rules::find($L->{user}, $norm)) {
        return res(from_rule($r, $norm, $st));
    }
    if (my $s = $STRUCT{$nh}) { my $r = $s->($w, $st, $nh, $norm, \@args); return $r if $r }
    if ($slash && !known_head($base) && !$PATH_ALIAS{$base}) { return local_script($name, $st, $norm) }
    my $rule = Heavy::Rules::find($L->{builtin}, $norm);
    my $f;
    if ($rule) { $f = from_rule($rule, $norm, $st); Heavy::Tools::refine($f, $nh, \@args, $C->{units}) }
    else { $f = unk('x:none', $norm, $st) }
    return res(final($f, $norm));
}

# --- wrappers, runners and the heavy wrapper -------------------------------------------------------------------------------
sub unwrap {
    my ($w, $wr, $st) = @_;
    my @a = @$w[1 .. $#$w];
    while (@a) {
        my $s = $a[0]{s};
        if ($s eq '--') { shift @a; last }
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
    if ($base eq 'npx' || $base eq 'bunx') { $skip->(qr/^(?:-p|--package|-c|--call|--node-arg|--shell)$/); return \@a }
    if ($base eq 'uvx') { $skip->(qr/^(?:--from|--with|-p|--python)$/); return \@a }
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

sub call_function {
    my ($name, $st) = @_;
    return res(unk('x:function', $name, $st, 'recursive or too deep')) if $C->{calling}{$name} || $C->{depth} > $MAX_DEPTH;
    local $C->{calling}{$name} = 1;
    local $C->{depth} = $C->{depth} + 1;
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
    my $inner = simple(\@a, { over => [], limit => 0, forge => 0 });
    my $forged = $st->{forge} || grep { forges($_, $C->{exported}{$_}) } keys %{$C->{exported}};
    my $default = $C->{units} >= 2 ? int($C->{units} / 2) : 1;
    $declared = $declared > $C->{units} ? $C->{units} : $declared if defined $declared;
    my %seen;
    my @over = grep { !$seen{$_}++ } @{$st->{over}}, sort keys %{$C->{exported}};
    if ($quick) {
        my $ok = !grep { my $v = $_->{verdict}; !($v =~ /^(?:light|unknown|quick|wrapped)\z/ || ($v eq 'heavy' && ($_->{width} // 1) <= 1)) } @{$inner->{f}};
        unless ($ok) {
            $_->{note} = '--quick is not accepted for this verdict' for @{$inner->{f}};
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
        $g{quick} = 1 if $quick;
        $g{width_advice} = $f->{width} if !$f->{inner} && defined $f->{width} && $f->{width} > $g{declared_width} && $f->{verdict} =~ /^(?:heavy|service|install)\z/;
        push @out, \%g;
    }
    my $r = res(@out);
    return $r;
}
sub usage { my ($w, $st) = @_; return res(mk('light', {}, 'x:heavy-cmd', join(' ', map { $_->{s} } @$w), $st)) }

# --- the commands that are more than a program name -----------------------------------------------------------------------
$STRUCT{cd} = $STRUCT{pushd} = sub {
    my ($w, $st, $nh, $norm) = @_;
    my @a = grep { $_->{s} !~ /^-[PLe@]+\z/ } @$w[1 .. $#$w];
    my $d = $a[0];
    if (!defined $d) { $C->{cwd} = $ENV{HOME} if $nh eq 'cd' && defined $ENV{HOME} }
    elsif (!$d->{dyn} && $d->{s} ne '-') { $C->{cwd} = Heavy::Resolve::abspath($C->{cwd}, $d->{s}) }
    return res(mk('light', {}, "x:$nh", $norm, $st));
};

$STRUCT{export} = $STRUCT{declare} = $STRUCT{typeset} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    return undef if $nh ne 'export' && !grep { /^-[a-zA-Z]*x/ } @$args;
    for (@$args) { $C->{exported}{$1} = $2 if /^(HEAVY_\w+)=(.*)\z/s }
    return res(mk('light', {}, "x:$nh", $norm, $st));
};

$STRUCT{$_} = \&shell for qw(bash sh zsh dash ksh);
sub shell {
    my ($w, $st, $nh, $norm) = @_;
    my @a = @$w[1 .. $#$w];
    my ($i, $code) = (0);
    while ($i <= $#a) {
        my $s = $a[$i]{s};
        if ($s eq '--') { $i++; last }
        last unless $s =~ /^[-+]./;
        if ($s =~ /^[-+]o\z|^-O\z/) { $i += 2; next }
        if ($s =~ /^-[a-zA-Z]*c[a-zA-Z]*\z/) { $code = $a[$i + 1]; $i += 2; last }
        $i++;
    }
    my $save = $C->{cwd};
    my $r;
    if ($code) {
        return res(unk('x:shell-c', $norm, $st, 'the command string is not known before it runs')) if $code->{dyn};
        $r = string($code->{s});
    } elsif ($i <= $#a) {
        return res(unk('x:local-script', $norm, $st, 'the script name is not known before it runs')) if $a[$i]{dyn};
        $r = local_script($a[$i]{s}, $st, $norm);
    } elsif (defined $st->{heredoc}) {
        $r = string($st->{heredoc});
    } else {
        return res(unk('x:shell-stdin', $norm, $st, 'the script comes from standard input'));
    }
    $C->{cwd} = $save;
    return $r;
}

$STRUCT{eval} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    return res(unk('x:eval', $norm, $st, 'the command string is not known before it runs')) if grep { $_->{dyn} } @$w[1 .. $#$w];
    return string(join ' ', @$args);
};
$STRUCT{source} = $STRUCT{'.'} = sub {
    my ($w, $st, $nh, $norm) = @_;
    return res(unk('x:local-script', $norm, $st, 'no script named')) unless @$w > 1 && !$w->[1]{dyn};
    return local_script($w->[1]{s}, $st, $norm);
};

# A script file read as shell, one level deep: what it runs that is another script is unknown.
sub local_script {
    my ($path, $st, $norm, $hook) = @_;
    return res(unk('x:local-script', $norm, $st, 'a script that starts a script')) if $C->{script};
    my $abs = Heavy::Resolve::abspath($C->{cwd}, $path);
    my $text = Heavy::Resolve::script_text($abs, $hook);
    return res(final(unk('x:local-script', $norm, $st, 'not a shell script, or not readable'), $norm)) unless defined $text;
    local $C->{script} = 1;
    my $save = $C->{cwd};
    my $r = string($text);
    $C->{cwd} = $save;
    return res(final(collapse($r, 'x:local-script', $norm, $st), $norm));
}

$STRUCT{xargs} = sub {
    my ($w, $st, $nh, $norm) = @_;
    my @a = @$w[1 .. $#$w];
    my $p = 1;
    while (@a && $a[0]{s} =~ /^-/) {
        my $o = shift(@a)->{s};
        if ($o =~ /^(?:-P|--max-procs)$/) { $p = @a ? shift(@a)->{s} : 1 }
        elsif ($o =~ /^-P(\d+)\z/ || $o =~ /^--max-procs=(\d+)\z/) { $p = $1 }
        elsif ($o =~ /^(?:-n|-I|-L|-d|-a|-E|-s|-J|--max-args|--max-lines|--delimiter|--arg-file|--eof|--replace)$/) { shift @a }
        last if $o eq '--';
    }
    return undef unless @a;
    $p = $C->{units} unless $p =~ /^[1-9]\d*\z/;
    return scale(simple(\@a, { %$st, over => [ @{$st->{over}} ] }), $p);
};
sub scale {
    my ($r, $p) = @_;
    for (@{$r->{f}}) { $_->{width} = $_->{width} * $p > $C->{units} ? $C->{units} : $_->{width} * $p if defined $_->{width} && $_->{verdict} ne 'wrapped' }
    $r->{w} = $r->{w} * $p > $C->{units} ? $C->{units} : $r->{w} * $p;
    return $r;
}

$STRUCT{parallel} = sub {
    my ($w, $st, $nh, $norm) = @_;
    my @a = @$w[1 .. $#$w];
    my $p = $C->{units};
    while (@a && $a[0]{s} =~ /^-/) {
        my $o = shift(@a)->{s};
        if ($o =~ /^(?:-j|--jobs)$/) { $p = @a ? shift(@a)->{s} : $p }
        elsif ($o =~ /^-j(\d+)\z/ || $o =~ /^--jobs=(\d+)\z/) { $p = $1 }
        elsif ($o =~ /^(?:-n|-N|-a|--colsep|--results)$/) { shift @a }
    }
    my @cmd;
    while (@a && $a[0]{s} !~ /^::::?$/) { push @cmd, shift @a }
    return undef unless @cmd;
    $p = $C->{units} unless $p =~ /^[1-9]\d*\z/;
    return scale(simple(\@cmd, { %$st, over => [ @{$st->{over}} ] }), $p);
};

$STRUCT{find} = sub {
    my ($w, $st, $nh, $norm) = @_;
    my @a = @$w[1 .. $#$w];
    my @r = (res(mk('light', {}, 'x:find', $norm, $st)));
    while (@a) {
        my $s = shift(@a)->{s};
        next unless $s =~ /^-(?:exec|execdir|ok|okdir)\z/;
        my @c;
        push @c, shift @a while @a && $a[0]{s} !~ /^[;+]\z/;
        shift @a;
        push @r, simple(\@c, { %$st, over => [ @{$st->{over}} ] }) if @c;
    }
    return @r > 1 ? seq(@r) : undef;
};

$STRUCT{watch} = sub {
    my ($w, $st, $nh, $norm) = @_;
    my @a = @$w[1 .. $#$w];
    while (@a && $a[0]{s} =~ /^-/) { my $o = shift(@a)->{s}; shift @a if $o =~ /^(?:-n|--interval)$/ && @a }
    return undef unless @a;
    my $r = simple(\@a, { %$st, over => [ @{$st->{over}} ] });
    for (grep { $_->{verdict} ne 'wrapped' } @{$r->{f}}) {
        my $f = $_;
        %$f = (%$f, verdict => 'service', reason => 'x:watch', width => $f->{width} || 1, limit => 3600);
    }
    $r->{w} ||= 1;
    return $r;
};

$STRUCT{ssh} = sub {
    my ($w, $st, $nh, $norm) = @_;
    my @a = map { $_->{s} } @$w[1 .. $#$w];
    my $skip;
    for my $s (@a) {
        if ($skip) { $skip = 0; next }
        if ($s =~ /^-[bcDeFIiJLlmOopQRSWw]\z/) { $skip = 1; next }
        next if $s =~ /^-/;
        (my $host = $s) =~ s/^.*@//;
        return res(unk('x:ssh-localhost', $norm, $st, 'what runs on this machine through ssh')) if $host =~ /^(?:localhost|127\.0\.0\.1|::1|\[::1\])\z/;
        last;
    }
    return undef;
};

$STRUCT{git} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    my @a = @$args;
    my $dir = $C->{cwd};
    my $i = 0;
    while ($i <= $#a && $a[$i] =~ /^-/) {
        if ($a[$i] eq '-C' && $i < $#a) { $dir = Heavy::Resolve::abspath($dir, $a[$i + 1]); $i += 2 }
        elsif ($a[$i] =~ /^(?:-c|--git-dir|--work-tree|--namespace|--exec-path)$/) { $i += 2 }
        else { $i++ }
    }
    my $sub = $a[$i] // '';
    return undef unless $sub eq 'push' || $sub eq 'commit';
    my @rest = @a[$i + 1 .. $#a];
    return undef if grep { /^(?:--no-verify|--dry-run|-n)\z/ } @rest;    # -n is --dry-run for push, --no-verify for commit
    my $h = Heavy::Resolve::git_hook($dir, $sub eq 'push' ? 'pre-push' : 'pre-commit') or return undef;
    return undef unless $h->{exec};
    my $text = Heavy::Resolve::script_text($h->{path}, 1);
    return res(final(unk('x:git-hook', $norm, $st, 'the hook is not a shell script'), $norm)) unless defined $text;
    return res(unk('x:git-hook', $norm, $st, 'a hook that starts a script')) if $C->{script};
    my $save = $C->{cwd};
    $C->{cwd} = $h->{root};
    my $r = do { local $C->{script} = 1; string($text) };
    $C->{cwd} = $save;
    my $f = collapse($r, 'x:git-hook', $norm, $st);
    @$f{qw(verdict)} = ('light') if $f->{verdict} eq 'unknown';    # a hook that runs nothing we know is no reason to hold the push
    return res(final($f, $norm));
};

$STRUCT{python} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    my ($i) = grep { $args->[$_] eq '-c' } 0 .. $#$args;
    return undef unless defined $i && $i < $#$args && !$w->[$i + 2]{dyn};
    my @r = map { string($_) } Heavy::Resolve::python_c($args->[$i + 1]);
    return undef unless @r;
    $_->{via} = 'python -c' for map { @{$_->{f}} } @r;
    return seq(@r);
};

# npm run NAME: the scripts of the package.json in the directory, and, for npm, pre and post scripts.
$STRUCT{npm} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    return undef unless @$args >= 2 && $args->[0] eq 'run';
    my $name = $args->[1];
    if ($st->{ws}) { return res(final(mk('heavy', { w => 3, t => 900, note => 'workspaces are not enumerated' }, 'x:npm-workspaces', $norm, $st), $norm)) }
    my $cwd = defined $st->{pm_cwd} ? Heavy::Resolve::abspath($C->{cwd}, $st->{pm_cwd}) : $C->{cwd};
    my $r = script_result($name, $cwd, $st->{pm} // 'npm');
    return res(final(unk('x:npm-script', $norm, $st, 'no such script, or no package.json'), $norm)) unless $r;
    return res(final(collapse($r, 'x:npm-script', $norm, $st), $norm));
};

# The result of package script NAME in $dir, or undef when there is none or it loops.
sub script_result {
    my ($name, $dir, $mgr) = @_;
    my $scripts = Heavy::Resolve::scripts_of($dir) or return undef;
    return undef unless defined $scripts->{$name} && !ref $scripts->{$name};
    my $key = "$dir\0$name";
    return undef if $C->{seen}{$key} || ($C->{npm_depth} // 0) >= 4;
    local $C->{seen}{$key} = 1;
    local $C->{npm_depth} = ($C->{npm_depth} // 0) + 1;
    local $C->{cwd} = $dir;
    my @r;
    for my $n ($mgr eq 'npm' ? ("pre$name", $name, "post$name") : ($name)) {
        next unless defined $scripts->{$n} && !ref $scripts->{$n};
        my $r = string($scripts->{$n});
        push @r, $r;
    }
    return @r ? seq(@r) : undef;
}

# run-s / run-p / npm-run-all / concurrently: script names (with * patterns) and, for concurrently, commands.
$STRUCT{$_} = \&run_all for qw(run-s run-p npm-run-all concurrently);
sub run_all {
    my ($w, $st, $nh, $norm, $args) = @_;
    my $parallel = $nh eq 'run-p' || $nh eq 'concurrently';
    my @names;
    for (@$args) {
        if (/^(?:-p|--parallel)\z/) { $parallel = 1 } elsif (/^(?:-s|--serial|--sequential)\z/) { $parallel = 0 }
        elsif (/^-/) { next } else { push @names, $_ }
    }
    my $scripts = Heavy::Resolve::scripts_of($C->{cwd}) || {};
    my @r;
    for my $n (@names) {
        if ($nh eq 'concurrently' && $n !~ /^(?:npm|pnpm|yarn|bun):/) { push @r, string($n); next }
        (my $s = $n) =~ s/^(?:npm|pnpm|yarn|bun)://;
        my @m = $s =~ /\*/ ? grep { Heavy::Rules::glob_match($s, $_) } sort keys %$scripts : ($s);
        for my $m (@m) { my $r = script_result($m, $C->{cwd}, 'npm'); push @r, $r if $r }
    }
    return res(unk('x:npm-script', $norm, $st, 'no such scripts')) unless @r;
    my $s = seq(@r);
    if ($parallel) { my $w = 0; $w += $_->{w} for @r; $s->{w} = $w }
    return $s;
}

1;
