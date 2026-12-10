# Heavy::Resolve: the resolvers that read a few small files (docs/design/classifier.md section 5): package.json scripts,
# local shell scripts, git hooks; and the small pieces of syntax the classifier needs to read the arguments of a package
# manager and of `python -c`. Nothing here classifies: it hands text back, and Heavy::Classify classifies it. A file read
# is capped at 64 KiB. Core Perl only; JSON::PP is loaded only when a package.json is read.
package Heavy::Resolve;
use strict;
use warnings;
use Heavy::Rules ();

my $CAP = 65536;

my %JSON;

# An absolute, normalised path from $dir and a path written in a command (. and .. are folded, symlinks are not read).
sub abspath {
    my ($dir, $p) = @_;
    $p = "$dir/$p" unless $p =~ m{^/};
    my @o;
    for (split m{/+}, $p) {
        next if $_ eq '' || $_ eq '.';
        if ($_ eq '..') { pop @o } else { push @o, $_ }
    }
    return '/' . join '/', @o;
}

# --- package managers: what `npm`, `pnpm`, `yarn` or `bun` was asked to do --------------------------------------------
my %TAKES = (    # leading options that take a value
    npm  => qr/^(?:--prefix|-C|--workspace|-w|--userconfig|--cache|--registry|--loglevel|--tag|--otp)$/,
    pnpm => qr/^(?:-C|--dir|--filter|-F|--workspace-dir|--reporter|--loglevel|--store-dir)$/,
    yarn => qr/^(?:--cwd|--cache-folder|--modules-folder|--network-timeout|--registry|--mutex)$/,
    bun  => qr/^(?:--cwd|-c|--config|--registry)$/,
);
my %CWD = (npm => qr/^(?:--prefix|-C)$/, pnpm => qr/^(?:-C|--dir)$/, yarn => qr/^--cwd$/, bun => qr/^--cwd$/);
my %WS  = (npm => qr/^(?:--workspaces|-ws|--workspace|-w)$/, pnpm => qr/^(?:-r|--recursive|--filter|-F)$/, yarn => qr/^$/, bun => qr/^--filter$/);
my %BUILTIN = (
    npm  => qr/^(?:ci|install|i|add|install-test|it|install-ci-test|cit|update|up|upgrade|rebuild|rb|dedupe|ddp|prune|uninstall|un|remove|rm|r|link|ln|unlink|audit|fund|init|create|publish|pack|version|view|v|info|show|ls|list|la|ll|outdated|config|c|set|get|help|search|find|doctor|explain|why|root|prefix|bin|cache|ping|whoami|login|logout|adduser|token|team|access|dist-tag|deprecate|owner|profile|star|stars|unpublish|repo|bugs|docs|home|edit|explore|org|sbom|set-script|shrinkwrap|completion|diff|query|hook|--version|-v|-V|--help|-h)$/,
    pnpm => qr/^(?:add|install|i|update|up|upgrade|remove|rm|uninstall|link|ln|unlink|import|rebuild|rb|prune|fetch|install-test|it|patch|patch-commit|patch-remove|audit|list|ls|ll|outdated|why|licenses|create|init|publish|pack|deploy|env|setup|store|config|c|get|set|root|bin|help|cache|completion|doctor|self-update|--version|-v|-V|--help|-h)$/,
    yarn => qr/^(?:add|install|remove|upgrade|up|upgrade-interactive|link|unlink|import|info|list|ls|outdated|why|audit|init|create|config|cache|global|bin|dedupe|set|version|versions|plugin|help|pack|publish|login|logout|owner|tag|team|policies|licenses|check|workspaces|--version|-v|-V|--help|-h)$/,
    bun  => qr/^(?:install|i|add|a|remove|rm|update|upgrade|link|unlink|pm|create|init|build|test|repl|--version|-v|--help|-h)$/,
);

# pm_split($manager, \@words): the words after the head, as word hashes. Returns
#   { kind => 'script', name => 'test', rest => [WORD...], cwd => 'sub'|undef, ws => 0|1 }   a package script
#   { kind => 'exec', rest => [WORD...] }                                                      `exec`/`dlx`: run a program
#   { kind => 'builtin', sub => 'install'|undef, rest => [WORD...], cwd => ..., ws => ... }     the manager's own command
sub pm_split {
    my ($mgr, $w) = @_;
    my @w = @$w;
    my ($cwd, $ws);
    while (@w && $w[0]{s} =~ /^-/ && $w[0]{s} !~ $BUILTIN{$mgr}) {
        my $o = shift(@w)->{s};
        my ($name, $val) = $o =~ /^(--[\w-]+)=(.*)\z/s ? ($1, $2) : ($o, undef);
        $val = @w ? shift(@w)->{s} : '' if !defined $val && $name =~ $TAKES{$mgr};
        $cwd = $val if defined $val && $name =~ $CWD{$mgr};
        $ws = 1 if $name =~ $WS{$mgr};
    }
    my $sub = @w ? shift(@w)->{s} : undef;
    return { kind => 'builtin', sub => $mgr eq 'yarn' ? 'install' : undef, rest => [], cwd => $cwd, ws => $ws } unless defined $sub;
    $ws = 1 if grep { $_->{s} =~ $WS{$mgr} } @w;    # `npm test --workspaces`
    my ($name, $implicit);
    if ($sub =~ /^(?:exec|dlx)$/ || ($mgr eq 'bun' && $sub eq 'x') || ($mgr eq 'npm' && $sub eq 'x')) {
        while (@w && $w[0]{s} =~ /^-/) {
            my $s = shift(@w)->{s};
            last if $s eq '--';
            shift @w if $s =~ /^(?:-p|--package|-c|--call)$/ && @w;
        }
        return { kind => 'exec', rest => \@w, cwd => $cwd };
    }
    if ($sub =~ /^(?:run|run-script|rum|urn)$/) {
        shift @w while @w && $w[0]{s} =~ /^-/;
        $name = @w ? shift(@w)->{s} : undef;
        return { kind => 'builtin', sub => 'run', rest => [], cwd => $cwd, ws => $ws } unless defined $name;
    } elsif ($mgr eq 'bun' && $sub eq 'test') {
        return { kind => 'builtin', sub => $sub, rest => \@w, cwd => $cwd, ws => $ws };
    } elsif ($sub =~ /^(?:test|t|tst)$/) {
        $name = 'test';
    } elsif ($mgr eq 'npm' && $sub =~ /^(?:start|stop|restart)$/) {
        $name = $sub;
    } elsif ($mgr eq 'yarn' && $sub eq 'workspace' && @w >= 2) {    # yarn workspace NAME SCRIPT: a script of some workspace
        shift @w;
        $name = shift(@w)->{s};
        $ws = 1;
    } elsif ($sub =~ $BUILTIN{$mgr}) {
        return { kind => 'builtin', sub => $sub, rest => \@w, cwd => $cwd, ws => $ws };
    } elsif ($mgr eq 'npm') {
        return { kind => 'builtin', sub => $sub, rest => \@w, cwd => $cwd, ws => $ws };    # an npm command nobody listed
    } else {
        $name = $sub;    # pnpm and yarn and bun run a script by its name, or a binary of that name when there is no such script
        $implicit = 1;
    }
    return { kind => 'script', name => $name, rest => \@w, cwd => $cwd, ws => $ws, implicit => $implicit };
}

# The directory whose package.json a package manager run in $dir uses: the nearest one going up, as far as the repository's
# top (and no further than the home directory); outside a repository, only $dir itself.
our $PKGDIRS;    # a hash while the classifier runs: the answers of one call
sub pkg_dir {
    my ($dir) = @_;
    return $PKGDIRS->{$dir} //= pkg_dir_($dir) if $PKGDIRS;
    return pkg_dir_($dir);
}
sub pkg_dir_ {
    my ($dir) = @_;
    my $top = Heavy::Rules::repo_root($dir);
    my $d = $dir;
    for (1 .. 24) {
        return $d if -f "$d/package.json";
        last if !defined $top || $d eq $top || $d eq '/' || (defined $ENV{HOME} && $d eq $ENV{HOME});
        $d =~ s{/[^/]*\z}{};
        $d = '/' unless length $d;
    }
    return $dir;
}

# True when $dir has a package.json that is a regular file too large to read (over 64 KiB).
sub pkg_too_big {
    my ($dir) = @_;
    my @st = stat "$dir/package.json" or return 0;
    return -f _ && $st[7] > $CAP ? 1 : 0;
}

# The "scripts" of the package.json in $dir, or undef.
sub scripts_of {
    my ($dir) = @_;
    my $path = "$dir/package.json";
    my @st = stat $path or return undef;
    return undef unless -f _ && $st[7] <= $CAP;
    my $j = $JSON{$path};
    unless ($j && $j->[0] == $st[9] && $j->[1] == $st[7]) {
        require JSON::PP;
        my $text = Heavy::Rules::slurp($path);
        my $d = eval { JSON::PP::decode_json($text) };
        $j = $JSON{$path} = [ $st[9], $st[7], ref $d eq 'HASH' && ref $d->{scripts} eq 'HASH' ? $d->{scripts} : undef ];
    }
    return $j->[2];
}

# --- shell scripts and git hooks ---------------------------------------------------------------------------------------

# The text of a file the classifier may read as a shell script: a regular file of at most 64 KiB that starts with a #! that
# names a shell, or is called *.sh, or (a git hook) is executable and starts with no #!. undef otherwise.
sub script_text {
    my ($path, $hook) = @_;
    my @st = stat $path or return undef;
    return undef unless -f _ && $st[7] <= $CAP;
    my $t = Heavy::Rules::slurp($path);
    return undef unless defined $t && substr($t, 0, 512) !~ /\0/;
    if ($t =~ /^#![ \t]*(\S+)(?:[ \t]+(.*))?/) {
        my ($prog, $arg) = ($1, $2 // '');
        $prog = (split m{/}, $arg =~ /^(?:-\S+\s+)*(\S+)/ ? $1 : $prog)[-1] if $prog =~ m{/env$};
        return $t if (split m{/}, $prog)[-1] =~ /^(?:ba|z|da|k|a)?sh$/;
        return undef;
    }
    return $t if $path =~ /\.sh$/ || $hook;
    return undef;
}

# core.hooksPath in the text of a git config file: the last value there, or $hp when the file does not set it. A plain
# [include] path is read too (relative to the including file, at most three levels deep); [includeIf] is not evaluated.
sub hooks_path_in {
    my ($text, $hp, $file, $level) = @_;
    my $sect = '';
    for (split /\n/, $text) {
        if (/^\s*\[\s*([\w.-]+)/) { $sect = lc $1; next }
        if ($sect eq 'core' && /^\s*hooksPath\s*=\s*(.*?)\s*$/i) { ($hp = $1) =~ s/^"(.*)"$/$1/ }
        elsif ($sect eq 'include' && ($level // 0) < 3 && /^\s*path\s*=\s*(.*?)\s*$/i) {
            (my $inc = $1) =~ s/^"(.*)"$/$1/;
            $inc =~ s{^~(?=/)}{$ENV{HOME} // ''};
            $inc = abspath(defined $file ? $file =~ s{/[^/]*\z}{}r : '/', $inc);
            my ($t, $why) = Heavy::Rules::slurp($inc);
            $hp = hooks_path_in($t, $hp, $inc, ($level // 0) + 1) if defined $t;
        }
    }
    return $hp;
}

# The git config files outside the repository, in the order git reads them (the repository's own comes after them).
sub global_configs {
    my @f;
    push @f, defined $ENV{GIT_CONFIG_SYSTEM} ? $ENV{GIT_CONFIG_SYSTEM} : ('/etc/gitconfig', '/opt/homebrew/etc/gitconfig', '/usr/local/etc/gitconfig') unless $ENV{GIT_CONFIG_NOSYSTEM};
    if (defined $ENV{GIT_CONFIG_GLOBAL}) { push @f, $ENV{GIT_CONFIG_GLOBAL} }
    elsif (defined $ENV{HOME}) { push @f, (defined $ENV{XDG_CONFIG_HOME} && length $ENV{XDG_CONFIG_HOME} ? $ENV{XDG_CONFIG_HOME} : "$ENV{HOME}/.config") . '/git/config', "$ENV{HOME}/.gitconfig" }
    return grep { $_ ne '/dev/null' && -e $_ } @f;
}

# The pre-push or pre-commit hook for the repository around $dir: { path, exec, root } or undef when there is none; or
# { unknown => REASON } when git's configuration cannot be read, or sets core.hooksPath outside the repository (then the
# hooks run from a place that is not looked at here). The hooks directory is core.hooksPath from the repository's config
# when it has one, else <git dir>/hooks; a path ending in /_ (husky 9) holds stubs that run the files one directory up.
# `exec` says whether git would run it (the file, or the stub, is executable). A worktree's .git is a file naming its own
# directory, which names the common one.
sub git_hook {
    my ($dir, $hook) = @_;
    my $root = Heavy::Rules::repo_root($dir) // return undef;
    my $common = "$root/.git";
    if (-f $common) {
        my ($g) = (Heavy::Rules::slurp($common, 4096) // '') =~ /^gitdir:\s*(.+?)\s*$/m or return undef;
        my $gd = abspath($root, $g);
        my ($c) = (Heavy::Rules::slurp("$gd/commondir", 4096) // '') =~ /^(\S.*?)\s*$/m;
        $common = defined $c ? abspath($gd, $c) : $gd;
    }
    my ($hp, $outside);
    for my $f (global_configs()) {
        my ($t, $why) = Heavy::Rules::slurp($f);
        return { unknown => "the git configuration $f cannot be read: " . ($why // 'unreadable') } unless defined $t;
        my $v = hooks_path_in($t, undef, $f);
        ($hp, $outside) = ($v, 1) if defined $v;
    }
    for (grep { /^GIT_CONFIG_KEY_\d+\z/ && lc $ENV{$_} eq 'core.hookspath' } keys %ENV) { $outside = 1 }
    if (-e "$common/config") {
        my ($t, $why) = Heavy::Rules::slurp("$common/config");
        return { unknown => 'the repository configuration cannot be read: ' . ($why // 'unreadable') } unless defined $t;
        my $v = hooks_path_in($t, undef, "$common/config");
        ($hp, $outside) = ($v, 0) if defined $v;
    }
    return { unknown => "core.hooksPath is set outside the repository (" . ($hp // 'in the environment') . ")" } if $outside;
    my $hdir = defined $hp && length $hp ? abspath($root, $hp =~ s{^~(?=/)}{$ENV{HOME} // ''}er) : "$common/hooks";
    if ($hdir =~ m{/_$}) {    # husky 9: git runs the stub in _/, which runs the person's file one directory up (no exec bit needed)
        my $user = abspath($hdir, '..') . "/$hook";
        return undef unless -f $user;
        return { path => $user, exec => -x "$hdir/$hook" ? 1 : 0, root => $root };
    }
    return { path => "$hdir/$hook", exec => -x "$hdir/$hook" ? 1 : 0, root => $root } if -f "$hdir/$hook";
    return undef;
}

# --- python -c ---------------------------------------------------------------------------------------------------------

# The commands a `python -c` program starts through subprocess or os.system, as far as they are written out as literals.
sub python_c {
    my ($code) = @_;
    return () unless $code =~ /\b(?:subprocess|os\.(?:system|popen))\b/;
    my @c;
    while ($code =~ /(?:subprocess\.\w+|os\.(?:system|popen))\(\s*(\[[^\]]*\]|'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*")/gs) {
        my $a = $1;
        if ($a =~ /^\[/) { push @c, join ' ', map { substr($_, 1, -1) } $a =~ /('(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*")/g }
        else { push @c, substr($a, 1, -1) }
    }
    return @c;
}

1;
