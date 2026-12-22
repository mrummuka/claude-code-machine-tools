# unit_classify.pl: tests for the fields lib/Heavy/Classify.pm puts on its results (reasons, limits, overrides, advice,
# wrapped verdicts, ignored untrusted rules). The corpus (corpus.tsv) holds the verdict table; this holds the details.
# Run by tests/test_classifier.sh.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib", $FindBin::Bin;
use File::Temp qw(tempdir);
use T;
use Heavy::Rules;
use Heavy::Classify;

my $T = tempdir(CLEANUP => 1);
mkdir "$T/cfg" or die;
sub c { my ($cmd, %o) = @_; return Heavy::Classify::classify($cmd, cwd => $T, config_dir => "$T/cfg", units => 4, %o) }
sub f0 { return c(@_)->{findings}[0] }

# --- the built-in table loads ----------------------------------------------------------------------------------------
my $b = Heavy::Rules::builtin();
is(scalar @{$b->{errors}}, 0, 'the built-in rules file has no errors') or print "  $_\n" for @{$b->{errors}};
ok(scalar @{$b->{rules}} > 100, 'the built-in rules file has more than 100 rules');

# --- verdict, hints and reasons -----------------------------------------------------------------------------------------
my $r = c('mvn test');
is($r->{verdict}, 'heavy', 'mvn test is heavy');
is($r->{width}, 3, 'mvn test asks for 3 units');
is($r->{limit}, 1800, 'mvn test gets the limit of its rule');
like($r->{reason}, qr/^b:/, 'the reason of a built-in rule starts with b:');
like(c('frobnicate --now')->{reason}, qr/^x:none\z/, 'a command nobody knows has reason x:none');
is(c('frobnicate --now')->{verdict}, 'unknown', 'a command nobody knows is unknown');
is(c('ls -l')->{verdict}, 'light', 'ls is light');
is(c('')->{verdict}, 'light', 'an empty command is light');
is(c('npm install')->{verdict}, 'install', 'npm install is an install');
is(c('npm install')->{limit}, 600, 'an install gets limit 600');
is(c('npm install')->{width}, 1, 'an install has width 1');

# --- the most severe finding decides; width is the max of a list, the sum of a pipeline -----------------------------------
is(c('ls; mvn test')->{verdict}, 'heavy', 'a list is as severe as its worst part');
is(c('mvn test; mvn verify')->{width}, 3, 'a list takes the largest width');
is(c('mvn test | mvn verify')->{width}, 4, 'a pipeline sums widths, capped at the units');
is(c('mvn test & mvn verify')->{width}, 4, 'background jobs run together: widths are summed');
is(c('mvn test', units => 2)->{width}, 2, 'a width is capped at the units');

# --- limits, overrides, wrappers -----------------------------------------------------------------------------------------
ok(!f0('mvn test')->{has_limit}, 'no limit: has_limit is unset');
ok(f0('timeout 60 mvn test')->{has_limit}, 'timeout sets has_limit');
is(c('timeout 60 mvn test')->{verdict}, 'heavy', 'timeout is stripped');
is(join(',', @{f0('HEAVY_UNITS=9 mvn test')->{overrides}}), 'HEAVY_UNITS', 'a HEAVY_* assignment is listed as an override');
is(c('env FOO=1 nice -n 5 mvn test')->{verdict}, 'heavy', 'env and nice are stripped');
is(c('sh -c "mvn test"')->{verdict}, 'heavy', 'a -c string is classified');
is(c('echo "mvn test"')->{verdict}, 'light', 'a quoted word is not a command');
is(c("cat <<'EOF'\nmvn test\nEOF")->{verdict}, 'light', 'a heredoc body is not a command');

# --- the heavy wrapper ---------------------------------------------------------------------------------------------------
$r = c('heavy -w 3 600 mvn test');
is($r->{verdict}, 'wrapped', 'heavy -w 3 600 mvn test is wrapped');
is($r->{findings}[0]{declared_width}, 3, 'the declared width is kept');
is($r->{findings}[0]{inner}, 'heavy', 'the inner verdict is kept');
is(c('heavy 600 mvn test')->{findings}[0]{declared_width}, 2, 'no -w: the default width is half the units');
is(c('heavy -w3 600 mvn test')->{verdict}, 'wrapped', '-w3 is recognised');
is(c('heavy --width=3 600 mvn test')->{verdict}, 'wrapped', '--width=3 is recognised');
is(c('heavy -w 1 600 mvn test')->{findings}[0]{width_advice}, 3, 'a declared width below the need carries advice');
isnt_wrapped('HEAVY_DIR=/x heavy -w 3 600 mvn test', 'HEAVY_DIR forges the wrapper');
isnt_wrapped('export HEAVY_UNITS=99; heavy -w 3 600 mvn test', 'an exported HEAVY_UNITS forges the wrapper');
sub isnt_wrapped { my ($cmd, $n) = @_; my $v = c($cmd)->{verdict}; ok($v ne 'wrapped', $n) }

# --- untrusted repository rules may only tighten --------------------------------------------------------------------------------
mkdir "$T/repo" or die; mkdir "$T/repo/.git" or die; mkdir "$T/repo/.heavy" or die;
open my $h, '>', "$T/repo/.heavy/rules" or die; print $h "light mvn *\nheavy -w 4 frobnicate *\n"; close $h;
$r = c('mvn test', cwd => "$T/repo");
is($r->{verdict}, 'heavy', 'an untrusted repo rule that would loosen is ignored');
is(join(',', @{$r->{findings}[0]{ignored} || []}), 'r:1', 'the ignored line is listed');
$r = c('frobnicate x', cwd => "$T/repo");
is($r->{verdict}, 'heavy', 'an untrusted repo rule may tighten');
is($r->{width}, 4, 'the tightening rule sets the width');

# --- a hook that cannot be resolved stays unknown, and says so --------------------------------------------------------------
mkdir "$T/hk" or die; mkdir "$T/hk/.git" or die; mkdir "$T/hk/.git/hooks" or die;
open $h, '>', "$T/hk/.git/hooks/pre-push" or die; print $h "#!/bin/sh\n\"\$PY\" -m pytest\n"; close $h; chmod 0755, "$T/hk/.git/hooks/pre-push";
$r = c('git push', cwd => "$T/hk");
is($r->{verdict}, 'unknown', 'a hook that runs a command held in a variable is unknown, not light');
like($r->{findings}[0]{note} // '', qr/could not be resolved/, '... and the finding says the hook could not be resolved');
is($r->{findings}[0]{reason}, 'x:git-hook', '... naming the hook as the reason');

# --- cd to an unknown place, then an absolute cd, resolves again -----------------------------------------------------------------
mkdir "$T/pk" or die;
open $h, '>', "$T/pk/package.json" or die; print $h '{"scripts": {"test": "mvn test"}}'; close $h;
is(c("cd \$X; cd $T/pk; npm test")->{verdict}, 'heavy', 'an absolute cd after an unknown one names the directory again');
is(c("cd \$X; npm test", cwd => "$T/pk")->{verdict}, 'unknown', 'but a relative step from an unknown one does not');

# --- only the heavy that this machine runs is the wrapper ----------------------------------------------------------------------
mkdir "$T/bin" or die;
is(c("$T/bin/heavy 600 mvn test")->{verdict}, 'unknown', 'a heavy at some other path is not the wrapper');
is(c("$T/bin/heavy 600 mvn test", heavy_path => "$T/bin/heavy")->{verdict}, 'wrapped', '... unless it is the one that is running');
is(c("$T/bin/heavy 600 mvn test", heavy_path => ["/x/y", "$T/bin/heavy"])->{verdict}, 'wrapped', '... in a list of paths too');
ok(c('perl -e \'alarm 600; exec @ARGV\' mvn test')->{findings}[0]{has_limit}, 'perl alarm N: has_limit');
is(c('perl -e \'alarm shift; exec @ARGV\' 600 mvn test')->{findings}[0]{cmd}, 'mvn test', 'perl alarm shift: the limit is not part of the command');
is(c('perl -e \'alarm 600; exec @ARGV\' mvn test')->{findings}[0]{cmd}, 'mvn test', 'perl alarm N: the first argument is kept');

# --- an untrusted rule on a hook that runs under heavy: no warnings; it may tighten but never lower --------------------------------
{
    mkdir "$T/wr" or die; mkdir "$T/wr/.git" or die; mkdir "$T/wr/.git/hooks" or die; mkdir "$T/wr/.heavy" or die;
    open my $hk, '>', "$T/wr/.git/hooks/pre-push" or die; print $hk "#!/bin/sh\nheavy -w 3 600 mvn test\n"; close $hk; chmod 0755, "$T/wr/.git/hooks/pre-push";
    open my $rl, '>', "$T/wr/.heavy/rules" or die; print $rl "heavy -w 2 git push*\nheavy -w 1 -t 30 pytest *\nheavy -w 1 -t 10 mvn *\n"; close $rl;
    my @w;
    local $SIG{__WARN__} = sub { push @w, @_ };
    $r = c('git push', cwd => "$T/wr");
    is(scalar @w, 0, 'a wrapped hook result and an untrusted rule: no warnings') or print "  $_" for @w;
    is($r->{verdict}, 'heavy', '... the rule tightens a push whose hook was wrapped to heavy');
    is($r->{width}, 2, '... with its width');
    $r = c('pytest tests/test_a.py::test_x', cwd => "$T/wr");
    is($r->{verdict}, 'heavy', 'an untrusted heavy rule replaces a quick verdict');
    ok($r->{limit} >= 120, '... and does not lower the limit (quick has 120, the rule asks for 30)');
    $r = c('mvn test', cwd => "$T/wr");
    is($r->{width}, 3, 'an untrusted rule of the same severity does not lower the width');
    is($r->{limit}, 1800, '... or the limit');
}

# --- git hooks and git's own configuration -------------------------------------------------------------------------------
{
    require POSIX;
    my $n = 0;
    my $put = sub { my ($path, $text, $mode) = @_; (my $dir = $path) =~ s{/[^/]*\z}{}; system('mkdir', '-p', $dir); open my $f, '>', $path or die "$path: $!"; print $f $text; close $f; chmod $mode // 0644, $path };
    my $repo = sub { my $d = "$T/gh" . $n++; $put->("$d/.git/hooks/pre-push", "#!/bin/sh\nmvn test\n", 0755); $put->("$d/.git/config", "[core]\n\tbare = false\n"); return $d };
    my $push = sub { my ($d) = @_; return c('git push', cwd => $d) };
    my $why = sub { join ' ', map { ($_->{note} // '') . ' ' . ($_->{reason} // '') } @{$_[0]{findings}} };

    is($push->($repo->())->{verdict}, 'heavy', 'git push in a repository with a heavy pre-push hook is heavy');

    my $d = $repo->();
    $put->("$T/gcfg$n", "[core]\n\thooksPath = /somewhere/hooks\n");
    { local $ENV{GIT_CONFIG_GLOBAL} = "$T/gcfg$n"; my $r = $push->($d);
      is($r->{verdict}, 'unknown', 'a global core.hooksPath: the push is unknown (the hooks are somewhere else)');
      like($why->($r), qr/core\.hooksPath is set outside the repository/, '... and says why');
      $put->("$d/.git/config", "[core]\n\thooksPath = .git/hooks\n");
      is($push->($d)->{verdict}, 'heavy', '... unless the repository sets it itself'); }

    $d = $repo->();
    $put->("$T/home$n/.gitconfig", "[user]\n\tname = x\n[core]\n\thooksPath = ~/hooks\n");
    { local $ENV{GIT_CONFIG_GLOBAL}; delete $ENV{GIT_CONFIG_GLOBAL}; local $ENV{HOME} = "$T/home$n"; local $ENV{XDG_CONFIG_HOME};
      is($push->($d)->{verdict}, 'unknown', 'core.hooksPath in ~/.gitconfig'); }
    $d = $repo->(); $n++;
    $put->("$T/home$n/.config/git/config", "[core]\n\thooksPath = /h\n");
    { local $ENV{GIT_CONFIG_GLOBAL}; delete $ENV{GIT_CONFIG_GLOBAL}; local $ENV{HOME} = "$T/home$n"; local $ENV{XDG_CONFIG_HOME}; delete $ENV{XDG_CONFIG_HOME};
      is($push->($d)->{verdict}, 'unknown', 'core.hooksPath in ~/.config/git/config'); }
    $d = $repo->(); $n++;
    $put->("$T/xdg$n/git/config", "[core]\n\thooksPath = /h\n");
    { local $ENV{GIT_CONFIG_GLOBAL}; delete $ENV{GIT_CONFIG_GLOBAL}; local $ENV{HOME} = "$T/nohome"; local $ENV{XDG_CONFIG_HOME} = "$T/xdg$n";
      is($push->($d)->{verdict}, 'unknown', 'core.hooksPath in $XDG_CONFIG_HOME/git/config'); }
    $d = $repo->(); $n++;
    $put->("$T/inc$n/more", "[core]\n\thooksPath = /h\n");
    $put->("$T/inc$n/gitconfig", "[include]\n\tpath = more\n");
    { local $ENV{GIT_CONFIG_GLOBAL} = "$T/inc$n/gitconfig";
      is($push->($d)->{verdict}, 'unknown', 'core.hooksPath in a file that the global config includes'); }
    $d = $repo->(); $n++;
    $put->("$T/cyc$n/gitconfig", "[include]\n\tpath = gitconfig\n\tpath = gitconfig\n");
    { local $ENV{GIT_CONFIG_GLOBAL} = "$T/cyc$n/gitconfig"; local $SIG{ALRM} = sub { die "hang\n" }; alarm 10;
      my $v = eval { $push->($d)->{verdict} } // 'hang'; alarm 0;
      is($v, 'heavy', 'a config that includes itself is read three levels deep and no further'); }
    $d = $repo->(); $n++;
    $put->("$T/sys$n", "[core]\n\thooksPath = /h\n");
    { local $ENV{GIT_CONFIG_SYSTEM} = "$T/sys$n"; local $ENV{GIT_CONFIG_NOSYSTEM}; delete $ENV{GIT_CONFIG_NOSYSTEM};
      is($push->($d)->{verdict}, 'unknown', 'core.hooksPath in the system config'); }
    $d = $repo->();
    { local $ENV{GIT_CONFIG_COUNT} = 1; local $ENV{GIT_CONFIG_KEY_0} = 'core.hooksPath'; local $ENV{GIT_CONFIG_VALUE_0} = '/h';
      my @w; local $SIG{__WARN__} = sub { push @w, @_ };
      is($push->($d)->{verdict}, 'unknown', 'core.hooksPath given in the environment');
      is(scalar @w, 0, '... without warnings'); }
    $d = $repo->(); $n++;
    POSIX::mkfifo("$T/gfifo$n", 0600) or die;
    { local $ENV{GIT_CONFIG_GLOBAL} = "$T/gfifo$n"; my $r = $push->($d);
      is($r->{verdict}, 'unknown', 'a global git config that is not a regular file: unknown');
      like($why->($r), qr/cannot be read: not a regular file/, '... and says why'); }

    for my $bad (['a FIFO', sub { POSIX::mkfifo($_[0], 0600) or die }], ['a symlink to /dev/zero', sub { symlink '/dev/zero', $_[0] or die }],
                 ['a file over 64 KiB', sub { $put->($_[0], "[core]\n" . ("# x\n" x 30000)) }]) {
        $d = $repo->();
        unlink "$d/.git/config";
        $bad->[1]->("$d/.git/config");
        my $r = $push->($d);
        is($r->{verdict}, 'unknown', "the repository's .git/config is $bad->[0]: the push is unknown, not light");
        like($why->($r), qr/repository configuration cannot be read/, '... and says why');
    }
    $d = $repo->(); unlink "$d/.git/config";
    is($push->($d)->{verdict}, 'heavy', 'a repository with no .git/config at all is read as one without settings');
}


# --- where the guard puts `heavy`: the offset of the first word of a top-level command (guard-hook.md section 3) ---------------
{
    my $line = 'cd app && FOO=1 mvn test | tee log';
    my ($mvn) = grep { $_->{verdict} eq 'heavy' } @{ c($line)->{findings} };
    is(join(',', @{ $mvn->{at} || [] }), index($line, 'mvn') . ',mvn,' . (index($line, 'test') + 4), 'a finding has the offset and text of its first word (after the assignments), and where its last word ends');
    my $q = "x && sudo  'mvn' test";
    my ($f) = grep { $_->{verdict} eq 'heavy' } @{ c($q)->{findings} };
    is(join(',', @{ $f->{at} || [] }), index($q, 'sudo') . ',sudo,' . length($q), 'the first word of the segment is the wrapper, not what it wraps');
    ($f) = grep { $_->{verdict} eq 'heavy' } @{ c(q{sh -c 'mvn test'})->{findings} };
    ok(!$f->{at}, 'a command inside a string given to a shell has no offset in the line');
    ($f) = grep { $_->{verdict} eq 'heavy' } @{ c('f() { mvn test; }; f')->{findings} };
    ok(!$f || !$f->{at}, 'nor one that runs through a function');
    my $w = f0('heavy -w 2 600 mvn test');
    is($w->{declared_limit}, 600, 'a wrapped finding has the limit that was given');
    is($w->{declared_width}, 2, '... and the width');
}

# --- the directory a command runs in: on every finding (the merge guard reads it), never in the log ------------------------
sub dirs { return join ',', map { $_->{dir} // '-' } grep { $_->{cmd} =~ /^gh / } @{ c(@_)->{findings} } }
is(f0('gh pr view')->{dir}, $T, 'a finding has the directory of the call');
is(dirs('gh pr view; cd sub && gh pr view'), "$T,$T/sub", 'a cd moves what follows');
is(dirs('cd "$X" && gh pr view'), '-', 'a directory that is not known is undef');
is(dirs('cd "$X"; cd /x && gh pr view'), '/x', '... until a cd to an absolute path');
is(dirs('(cd sub); gh pr view'), $T, 'a subshell takes its cd with it');
is(dirs('env -C sub gh pr view; gh pr view'), "$T/sub,$T", 'env -C moves its own command only');
is(dirs('env -Csub gh pr view'), "$T/sub", 'env -Cdir');
is(dirs('env --chdir=sub gh pr view'), "$T/sub", 'env --chdir=dir');
is(dirs('env --chdir sub gh pr view'), "$T/sub", 'env --chdir dir');
is(dirs('env -C "$X" gh pr view; gh pr view'), "-,$T", 'env -C to a variable: unknown, for that command');
is(dirs('cd sub && heavy 600 env -C deeper gh pr view; gh pr view'), "$T/sub/deeper,$T/sub", 'env -C under heavy');
is(f0('GH_REPO=o/r gh pr view')->{gh_repo}, 'o/r', 'a finding has the GH_REPO it runs with');
ok(!exists f0('gh pr view')->{gh_repo}, 'and none when there is none');
is(dirs('x=$(cd sub && gh pr view); gh pr view'), "$T/sub,$T", 'a cd in a substitution applies inside it only');
is(dirs('cd sub | gh pr view; gh pr view'), "$T,$T", 'a cd in a stage of a pipeline stays there');
is(dirs('cd sub && gh pr view & gh pr view'), "$T/sub,$T", 'a cd in an & list stays there');
is(dirs('cd sub; true && cd deeper & gh pr view'), "$T/sub", '... which starts after the last ; before it');
is(dirs('true | cd sub; gh pr view'), '-', 'a cd in the last stage: not known (zsh moves, bash does not)');
is(dirs('cd sub; true | cd .; gh pr view'), "$T/sub", '... unless both end in the same place');
is(c('true | export GH_REPO=o/r; gh pr view')->{findings}[-1]{gh_repo}, '$GH_REPO', 'GH_REPO from the last stage: not known');
require Heavy::Shape;
local $ENV{HEAVY_STATE_DIR} = "$T/state";
my $logged = Heavy::Shape::fields('gh pr view', cwd => "$T/a-private-dir", config_dir => "$T/cfg", units => 4);
ok(!exists $logged->{dir} && !grep({ !ref && defined && /a-private-dir/ } values %$logged), 'the log\'s fields hold no directory');

done();
