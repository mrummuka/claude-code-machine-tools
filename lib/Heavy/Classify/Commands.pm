# Heavy::Classify::Commands: the commands that are more than a program name (cd, export, shell -c, xargs, find -exec, git
# push, npm run, ...). Each handler is stored in %Heavy::Classify::STRUCT under the command's name and is called by
# Heavy::Classify::leaf with the words, the state of the simple command, the normalised head and line and the arguments;
# it returns a result or undef to let the rules decide. It is part of package Heavy::Classify, only kept in its own file
# to keep the modules small.
package Heavy::Classify;
use strict;
use warnings;

our ($C, %STRUCT);    # declared in Heavy/Classify.pm

# --- the commands that are more than a program name -----------------------------------------------------------------------
# A directory the call cannot name (cd "$X", cd -, popd) leaves the current directory unknown (undef) until a cd to an
# absolute path: what would be read from it is then unknown too, never read from the directory before.
$STRUCT{cd} = $STRUCT{pushd} = sub {
    my ($w, $st, $nh, $norm) = @_;
    my @a = grep { $_->{s} !~ /^-[PLe@]+\z/ && $_->{s} ne '--' } @$w[1 .. $#$w];
    my $d = $a[0];
    if (!defined $d) { $C->{cwd} = $ENV{HOME} if $nh eq 'cd' && defined $ENV{HOME} }
    else {
        $d = expand_home($d) // $d;
        $C->{cwd} = $d->{s} eq '-' ? undef : moved($d);
    }
    return res(mk('light', {}, "x:$nh", $norm, $st));
};
$STRUCT{popd} = sub { my ($w, $st, $nh, $norm) = @_; $C->{cwd} = undef; return res(mk('light', {}, 'x:popd', $norm, $st)) };

# `shift [N]` inside a function drops the first arguments of its call.
$STRUCT{shift} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    my $n = @$args && $args->[0] =~ /^[0-9]+\z/ ? $args->[0] : 1;
    splice @{$C->{params}}, 0, $n if $C->{params};
    return res(mk('light', {}, 'x:shift', $norm, $st));
};

# Variables that reach the environment of what runs next: `export NAME[=value]`, `declare -x`, and what is assigned while
# `set -a` is on. A plain NAME=value is only remembered (a later `export NAME` makes it an exported one).
$STRUCT{export} = $STRUCT{declare} = $STRUCT{typeset} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    return undef if $nh ne 'export' && !grep { /^-[a-zA-Z]*x/ } @$args;
    my $no = grep { $_ eq '-n' } @$args;    # export -n: not exported any more
    for (@$args) {
        if (/^GH_REPO(?:=(.*))?\z/s) { $C->{gh_repo} = $no ? '' : $1 // $C->{vars}{GH_REPO} }
        elsif (/^(HEAVY_\w+)=(.*)\z/s) { $C->{exported}{$1} = $2 }
        elsif (/^(HEAVY_\w+)\z/ && exists $C->{vars}{$1}) { $C->{exported}{$1} = $C->{vars}{$1} }
    }
    return res(mk('light', {}, "x:$nh", $norm, $st));
};

# `unset GH_REPO`: '' stands for unset, also over the one the session has. The rules decide the verdict.
$STRUCT{unset} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    if (grep { $_ eq 'GH_REPO' } @$args) { $C->{gh_repo} = ''; delete $C->{vars}{GH_REPO} }
    return undef;
};

# `set -a` / `set -o allexport`: assignments from now on are exported; `+a` stops that (what was exported stays).
$STRUCT{set} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    my @a = @$args;
    while (@a) {
        my $o = shift @a;
        if ($o =~ /^-[a-zA-Z]*a/ && $o !~ /^--/) { $C->{allexport} = 1 }
        elsif ($o =~ /^\+[a-zA-Z]*a/) { $C->{allexport} = 0 }
        elsif ($o =~ /^([-+])o\z/ && @a && $a[0] eq 'allexport') { $C->{allexport} = $1 eq '-' ? 1 : 0; shift @a }
    }
    return res(mk('light', {}, 'x:set', $norm, $st));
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
    local $C->{gh_repo} = $st->{gh_repo} // $C->{gh_repo};    # the shell inherits it, and its exports end with it
    my $r;
    if ($code) {
        return res(unk('x:shell-c', $norm, $st, 'the command string is not known before it runs')) if $code->{dyn};
        $r = string($code->{s});
    } elsif ($i <= $#a) {
        return res(unk('x:local-script', $norm, $st, 'the script name is not known before it runs')) if $a[$i]{dyn};
        return simple([ @a[$i .. $#a] ], $st) if $a[$i]{s} =~ m{(?:^|/)(?:mvnw|gradlew)\z};    # sh ./mvnw test: the wrapper is the tool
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
    return local_script($w->[1]{s}, $st, $norm, undef, 1);
};

# A script file read as shell, one level deep: what it runs that is another script is unknown.
sub local_script {
    my ($path, $st, $norm, $hook, $sourced) = @_;
    return res(unk('x:local-script', $norm, $st, 'a script that starts a script')) if $C->{script};
    return res(unk('x:local-script', $norm, $st, 'the directory is not known')) unless defined $C->{cwd} || $path =~ m{^/};
    my $abs = apath($C->{cwd} // '/', $path);
    my $text = Heavy::Resolve::script_text($abs, $hook);
    return res(final(unk('x:local-script', $norm, $st, 'not a shell script, or not readable'), $norm)) unless defined $text;
    local $C->{script} = 1;
    my $r;
    if ($sourced) { my $cwd = $C->{cwd}; $r = string($text); $C->{cwd} = $cwd }    # the current shell: its exports stay
    else { $r = child($text) }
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

# git: the commands that run other commands (rebase --exec, bisect run, submodule foreach), and push and commit, which run
# the repository's hook.
$STRUCT{git} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    my @a = @$args;
    my $dir = $C->{cwd};
    my ($i, $hooks_cfg) = (0);
    while ($i <= $#a && $a[$i] =~ /^-/) {
        if ($a[$i] eq '-C' && $i < $#a) { $dir = defined $dir || $a[$i + 1] =~ m{^/} ? apath($dir // '/', $a[$i + 1]) : undef; $i += 2 }
        elsif ($a[$i] eq '-c' && $i < $#a) { $hooks_cfg = 1 if $a[$i + 1] =~ /^core\.hookspath=/i; $i += 2 }
        elsif ($a[$i] =~ /^(?:--git-dir|--work-tree|--namespace|--exec-path)$/) { $i += 2 }
        else { $i++ }
    }
    my $sub = $a[$i] // '';
    my @rest = @a[$i + 1 .. $#a];
    my @wr = @$w[$i + 2 .. $#$w];    # the words of @rest
    if ($i > 0 && $sub =~ /^(?:gc|repack)\z/) { return simple([ dummy('git'), @$w[$i + 1 .. $#$w] ], { %$st, over => [ @{$st->{over}} ] }) }    # git -C DIR gc: the rule of `git gc`
    if ($sub eq 'rebase') {    # --exec CMD, -x CMD: a command run after each commit
        my @r = res(mk('light', {}, 'x:git-rebase', $norm, $st));
        for my $k (0 .. $#rest) {
            my $cmd = $rest[$k] =~ /^(?:-x|--exec)\z/ ? $rest[$k + 1] : $rest[$k] =~ /^--exec=(.*)\z/s ? $1 : $rest[$k] =~ /^-x(.+)\z/s ? $1 : next;
            push @r, defined $cmd ? child($cmd) : res(unk('x:git-rebase', $norm, $st, 'no command after --exec'));
        }
        return @r > 1 ? seq(@r) : undef;
    }
    if ($sub eq 'bisect' && @rest && $rest[0] eq 'run') {    # git bisect run CMD ARGS
        return res(unk('x:git-bisect', $norm, $st, 'no command after run')) unless @rest > 1;
        return seq(res(mk('light', {}, 'x:git-bisect', $norm, $st)), simple([ @wr[1 .. $#wr] ], { %$st, over => [ @{$st->{over}} ] }));
    }
    if ($sub eq 'submodule' && grep { $_ eq 'foreach' } @rest) {    # git submodule foreach [--recursive] 'CMD'
        my ($k) = grep { $rest[$_] eq 'foreach' } 0 .. $#rest;
        my @c = grep { $_ ne '--recursive' } @rest[$k + 1 .. $#rest];
        return res(unk('x:git-submodule', $norm, $st, 'no command after foreach')) unless @c;
        return seq(res(mk('light', {}, 'x:git-submodule', $norm, $st)), child(join ' ', @c));
    }
    return undef unless $sub eq 'push' || $sub eq 'commit';
    return undef if grep { $_ eq '--no-verify' || ($sub eq 'commit' && $_ eq '-n') } @rest;    # push -n is --dry-run, which runs the hook
    return res(final(unk('x:git-hook', $norm, $st, 'the directory is not known, so its hook cannot be read'), $norm)) unless defined $dir;
    return res(final(unk('x:git-hook', $norm, $st, 'core.hooksPath is set on the command line'), $norm)) if $hooks_cfg;
    my $h = Heavy::Resolve::git_hook($dir, $sub eq 'push' ? 'pre-push' : 'pre-commit') or return undef;
    return res(final(unk('x:git-hook', $norm, $st, $h->{unknown}), $norm)) if $h->{unknown};
    return undef unless $h->{exec};
    my $text = Heavy::Resolve::script_text($h->{path}, 1);
    return res(final(unk('x:git-hook', $norm, $st, 'the hook is not a shell script'), $norm)) unless defined $text;
    return res(unk('x:git-hook', $norm, $st, 'a hook that starts a script')) if $C->{script};
    my $r = apart(sub { local $C->{cwd} = $h->{root}; local $C->{script} = 1; string($text) });
    my $f = collapse($r, 'x:git-hook', $norm, $st);
    $f->{note} = 'the hook could not be resolved: ' . ($f->{via} // 'unknown') if $f->{verdict} eq 'unknown';
    return res(final($f, $norm));
};

# trap 'COMMANDS' SIGNALS: the commands run when the signal comes.
$STRUCT{trap} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    my @a = grep { $_ !~ /^(?:-p|-l|--)\z/ } @$args;
    return undef unless @a >= 2 && length $a[0] && $a[0] ne '-';
    return seq(res(mk('light', {}, 'x:trap', $norm, $st)), child($a[0]));
};

# docker exec [options] CONTAINER COMMAND... (also podman, and `compose exec [options] SERVICE COMMAND...`): what it costs is
# what the command costs.
$STRUCT{docker} = $STRUCT{podman} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    my @a = @$args;
    shift @a if @a && $a[0] eq 'compose' && @a > 1 && $a[1] eq 'exec';
    return undef unless @a && $a[0] eq 'exec';
    shift @a;
    while (@a && $a[0] =~ /^-/) {
        my $o = shift @a;
        last if $o eq '--';
        shift @a if $o =~ /^(?:-e|--env|-u|--user|-w|--workdir|--env-file|--detach-keys|-T|--index)\z/ && @a;
    }
    shift @a;    # the container or service
    return undef unless @a;
    return simple([ map { dummy($_) } @a ], { %$st, over => [ @{$st->{over}} ] });
};

$STRUCT{python} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    my ($i) = grep { $args->[$_] eq '-c' } 0 .. $#$args;
    return undef unless defined $i && $i < $#$args && !$w->[$i + 2]{dyn};
    my @r = map { child($_) } Heavy::Resolve::python_c($args->[$i + 1]);
    return undef unless @r;
    $_->{via} = 'python -c' for map { @{$_->{f}} } @r;
    return seq(@r);
};

# npm run NAME: the scripts of the nearest package.json, and, for npm, pre and post scripts. Where pnpm, yarn or bun were
# asked for `NAME` and there is no such script, NAME is a program they run from node_modules/.bin.
$STRUCT{npm} = sub {
    my ($w, $st, $nh, $norm, $args) = @_;
    return undef unless @$args >= 2 && $args->[0] eq 'run';
    my ($name, @rest) = @$args[1 .. $#$args];
    if ($st->{ws}) { return res(final(mk('heavy', { w => 3, t => 900, note => 'workspaces are not enumerated' }, 'x:npm-workspaces', $norm, $st), $norm)) }
    my $start = defined $st->{pm_cwd} ? apath($C->{cwd} // '/', $st->{pm_cwd}) : $C->{cwd};
    return res(final(unk('x:npm-script', $norm, $st, 'the directory is not known'), $norm)) unless defined $start && (defined $C->{cwd} || $st->{pm_cwd} =~ m{^/});
    my $cwd = Heavy::Resolve::pkg_dir($start);
    if (Heavy::Resolve::pkg_too_big($cwd)) { return res(final(mk('heavy', { w => 3, t => 900, note => 'package.json is too large (over 64 KiB) to read' }, 'x:npm-script', $norm, $st), $norm)) }
    my $r = script_result($name, $cwd, $st->{pm} // 'npm');
    if (!$r && $st->{implicit}) {
        my %again = (%$st, implicit => 0, pm => undef, ws => 0, pm_cwd => undef, over => [ @{$st->{over}} ]);
        return simple([ map { dummy($_) } $name, @rest ], \%again);
    }
    return res(final(unk('x:npm-script', $norm, $st, 'no such script, or no package.json'), $norm)) unless $r;
    return res(final(collapse($r, 'x:npm-script', $norm, $st), $norm));
};

# The result of package script NAME in $dir, or undef when there is none or it loops. A script is expanded once per call:
# the next time it is asked for, the earlier result is copied (so a package.json whose scripts call each other many times
# costs one expansion each).
sub script_result {
    my ($name, $dir, $mgr) = @_;
    charge(10);
    my $scripts = Heavy::Resolve::scripts_of($dir) or return undef;
    return undef unless defined $scripts->{$name} && !ref $scripts->{$name};
    my $key = "$dir\0$name\0$mgr";
    if (exists $C->{pkgres}{$key}) {
        my $c = $C->{pkgres}{$key} or return undef;    # in progress: a cycle
        return { w => $c->{w}, f => [ map { { %$_ } } @{$c->{f}} ] };
    }
    return undef if ($C->{npm_depth} // 0) >= 12;
    $C->{pkgres}{$key} = undef;    # in progress
    local $C->{npm_depth} = ($C->{npm_depth} // 0) + 1;
    local $C->{cwd} = $dir;
    local $C->{depth} = 0;    # script after script is bounded by npm_depth, not by the depth of nested -c strings
    my @r;
    for my $n ($mgr eq 'npm' ? ("pre$name", $name, "post$name") : ($name)) {
        next unless defined $scripts->{$n} && !ref $scripts->{$n};
        push @r, child($scripts->{$n});
    }
    my $r = @r ? seq(@r) : undef;
    $C->{pkgres}{$key} = $r;
    return $r && { w => $r->{w}, f => [ map { { %$_ } } @{$r->{f}} ] };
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
    return res(unk('x:npm-script', $norm, $st, 'the directory is not known')) unless defined $C->{cwd};
    my $scripts = Heavy::Resolve::scripts_of($C->{cwd}) || {};
    my @r;
    for my $n (@names) {
        if ($nh eq 'concurrently' && $n !~ /^(?:npm|pnpm|yarn|bun):/) { push @r, child($n); next }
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
