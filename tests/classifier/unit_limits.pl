# unit_limits.pl: the classifier does bounded work on hostile input: files that are not regular files or are huge, and
# command lines that expand into millions of steps. Work is counted in executed statements (Steps.pm), not in time; a hang is
# stopped by the alarm.
# Run by tests/test_classifier.sh.
use strict;
$|= 1;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib", $FindBin::Bin;
use File::Temp qw(tempdir);
use POSIX ();
use T;
use Steps;
use Heavy::Rules;
use Heavy::Classify;

alarm 60;    # a blocked open (a FIFO) is a failure, not a hang
my $T = tempdir(CLEANUP => 1);
mkdir "$T/cfg" or die;
my @warn;
$SIG{__WARN__} = sub { push @warn, @_ };
sub put { my ($path, $text) = @_; (my $d = $path) =~ s{/[^/]*\z}{}; system('mkdir', '-p', $d); open my $f, '>', $path or die "$path: $!"; print $f $text; close $f }
sub c { my ($cmd, %o) = @_; return Heavy::Classify::classify($cmd, cwd => $T, config_dir => "$T/cfg", units => 4, %o) }
# The work of one call, in executed statements, and its result.
sub work { my ($cmd, %o) = @_; return steps(sub { scalar c($cmd, %o) }) }
sub repo { my ($name) = @_; my $d = "$T/$name"; mkdir $d; mkdir "$d/.git"; mkdir "$d/.heavy"; return $d }

# --- files that are not what they should be ---------------------------------------------------------------------------------
{
    my $d = repo('fifo');
    POSIX::mkfifo("$d/.heavy/rules", 0600) or die;
    my ($n, $r) = work('mvn test', cwd => $d);
    ok(within($n, 60_000), "a FIFO as .heavy/rules does not block ($n statements)");
    is($r->{verdict}, 'heavy', '... and the command is classified without it');
}
{
    my $d = repo('zero');
    symlink '/dev/zero', "$d/.heavy/rules" or die;
    my ($n, $r) = work('mvn test', cwd => $d);
    ok(within($n, 60_000), "a symlink to /dev/zero as .heavy/rules is not read ($n statements)");
    is($r->{verdict}, 'heavy', '... and the command is classified without it');
    my $L = Heavy::Rules::layers($d, "$T/cfg");
    like(join("\n", @{$L->{errors}}), qr/not a regular file/, '... and layers() reports it');
}
{
    my $d = repo('gitfifo');
    POSIX::mkfifo("$d/.git/config", 0600) or die;
    put("$d/.git/hooks/pre-push", "#!/bin/sh\nmvn test\n"); chmod 0755, "$d/.git/hooks/pre-push";
    my ($n, $r) = work('git push', cwd => $d);
    ok(within($n, 60_000), "a FIFO as .git/config does not block ($n statements)");
}
{
    mkdir "$T/cfg2" or die;
    POSIX::mkfifo("$T/cfg2/rules", 0600) or die;
    my ($n, $r) = work('mvn test', config_dir => "$T/cfg2");
    ok(within($n, 60_000), "a FIFO as the user's rules file does not block ($n statements)");
}
{
    my $d = repo('bigrules');
    put("$d/.heavy/rules", "heavy mvn *\n" . ("# padding\n" x 8000));
    my $L = Heavy::Rules::layers($d, "$T/cfg");
    like(join("\n", @{$L->{errors}}), qr/too large/, 'a rules file over 64 KiB is an error');
    is(scalar @{$L->{repo_untrusted}{rules} || []}, 0, '... and none of its rules are used');
    put("$T/cfg/rules", "light mvn *\n" . ("# padding\n" x 8000));
    $L = Heavy::Rules::layers($T, "$T/cfg");
    like(join("\n", @{$L->{errors}}), qr/too large/, 'the same for the user\'s file');
    is(c('mvn test')->{verdict}, 'heavy', '... which is then ignored (its light rule does not apply)');
    unlink "$T/cfg/rules";
}
{
    my $d = repo('bigpkg');
    my $json = '{"scripts": {"test": "true"}}';
    put("$d/package.json", $json . (' ' x 70000));
    my $r = c('npm run test', cwd => $d);
    is($r->{verdict}, 'heavy', 'a package.json over 64 KiB makes npm run heavy, as for workspaces');
    like($r->{findings}[0]{note} // '', qr/too large/, '... and says why');
    put("$d/package.json", $json);
    is(c('npm run test', cwd => $d)->{verdict}, 'light', '(the same script in a small file is light)');
}

# --- bounded work ---------------------------------------------------------------------------------------------------------------
sub unknown_fast {
    my ($name, $cmd, %o) = @_;
    my $most = delete $o{most} // 800_000;    # about twice what the costliest case without a limit of its own needs
    @warn = ();
    my ($n, $r) = work($cmd, %o);
    ok(within($n, $most), "$name: at most $most statements ($n)");
    is($r->{verdict}, 'unknown', "$name: unknown");
    like(join(' ', map { $_->{note} // '', $_->{reason} } @{$r->{findings}}), qr/too long|too deep|too many/, "$name: says why");
    is(scalar @warn, 0, "$name: no warnings") or print "  $_" for @warn;
}
{
    my @f = map { my $n = $_ + 1; "f$_() { " . join(' ', ("f$n;") x 12) . " }" } 1 .. 5;
    unknown_fast('six functions calling the next one twelve times', join("\n", @f, 'f6() { mvn test; }', 'f1'));
}
{
    my $d = repo('fan');
    my %s = map { my $n = $_ + 1; ("s$_" => join(' ; ', ("npm run s$n") x 40)) } 1 .. 6;
    $s{s7} = 'echo done';
    require JSON::PP;
    put("$d/package.json", JSON::PP::encode_json({ scripts => \%s }));
    @warn = ();
    my ($n, $r) = work('npm run s1', cwd => $d);
    ok(within($n, 250_000), "scripts calling the next 40 times: at most 250000 statements ($n)");
    is($r->{verdict}, 'light', '... and, since each script is read once, the answer is right');
    is(scalar @warn, 0, '... without warnings');
}
{
    my $d = repo('cyc');
    put("$d/package.json", JSON::PP::encode_json({ scripts => { a => join(' ; ', ('npm run b') x 6), b => join(' ; ', ('npm run a') x 6) } }));
    my ($n, $r) = work('npm run a', cwd => $d);
    ok(within($n, 15_000), "two scripts that call each other six times each: a cycle is cut at once ($n statements)");
    is($r->{verdict}, 'unknown', '... and is unknown');
}
unknown_fast('xargs ten thousand times', ('xargs ' x 10000) . 'ls');
unknown_fast('nohup ten thousand times', ('nohup ' x 10000) . 'ls');
unknown_fast('find -exec four thousand times', 'find . ' . ('-exec ls {} \\; ' x 4000), most => 2_100_000);
{
    my $d = repo('wild');
    put("$d/.heavy/rules", join('', map { "heavy *x$_\n" } 1 .. 5000));
    unknown_fast('5000 wildcard untrusted rules over a 2000-command line', join('; ', ('echo a') x 2000), cwd => $d, most => 4_500_000);
}
# A path costs a stat per level and each new directory costs its rules layers: both are paid for from the work budget, and a
# path over 1000 bytes or 100 components ends the call as unknown.
{
    my $deep = join('/', ('d') x 30000);
    unknown_fast('cd to a 30000-component path, then npm test', "cd $deep; npm test");
    unknown_fast('npm --prefix a 5000-component path', 'npm --prefix ' . join('/', ('d') x 5000) . ' test');
    unknown_fast('cd to a 5000-component path, then a script', 'cd ' . join('/', ('d') x 5000) . ' && ./x.sh');
    unknown_fast('a chain of 1600 cd d', ('cd d; ' x 1600) . 'npm test');
    unknown_fast('600 cds into different directories, each followed by npm test', join('; ', map { "cd $T/d$_; npm test" } 1 .. 600));
    unknown_fast('600 relative cds, each followed by npm test', join('; ', map { "cd d$_; npm test" } 1 .. 600));
    unknown_fast('a function that does cd d; npm test, called 1500 times', 'f() { cd d; npm test; }; ' . join('; ', ('f') x 1500));
    unknown_fast('git -C a 5000-component path push', 'git -C ' . join('/', ('d') x 5000) . ' push');
    unknown_fast('41 chained env words', ('env ' x 41) . 'mvn test');
    my @d = map { my $d = repo("many$_"); put("$d/package.json", '{"scripts": {"test": "true"}}'); $d } 1 .. 20;
    @warn = ();
    my ($n, $r) = work(join('; ', map { "cd $_ && npm test" } @d));
    ok(within($n, 60_000), "20 directories, each with its own npm test, are followed ($n statements)");
    is($r->{verdict}, 'light', '... and the answer is right');
}
{
    # what one call looks up in the file system is looked up once: the memo of repo_root and pkg_dir is on while it runs, off after
    my $d = repo('memo');
    put("$d/package.json", '{"scripts": {"test": "true"}}');
    my (%roots, %pkgs);
    {
        no warnings 'redefine';
        my ($rr, $pd) = (\&Heavy::Rules::repo_root, \&Heavy::Resolve::pkg_dir_);
        local *Heavy::Rules::repo_root = sub { $roots{ref $Heavy::Rules::ROOTS}++; goto &$rr };
        local *Heavy::Resolve::pkg_dir_ = sub { $pkgs{ref $Heavy::Resolve::PKGDIRS}++; goto &$pd };
        c('npm test; npm test; npm test', cwd => $d);
    }
    ok($roots{HASH} && !$roots{''}, 'repo_root runs with a memo during a call');
    is($pkgs{HASH}, 1, '... and pkg_dir looks a directory up once for three npm tests');
    is(ref $Heavy::Rules::ROOTS, '', '... the memo is gone after the call');
}
{
    my ($n, $r) = work('sh -c ' . ("'" x 1) . join('; ', ('ls') x 100) . "'");
    ok(within($n, 60_000), "an ordinary 100-command script is not cut short ($n statements)");
    is($r->{verdict}, 'light', '... and is light');
}

done();
