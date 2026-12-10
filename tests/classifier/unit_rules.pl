# unit_rules.pl: tests for lib/Heavy/Rules.pm (rules files: format, globs, layers, trust by content hash).
# Run by tests/test_classifier.sh.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib", $FindBin::Bin;
use File::Temp qw(tempdir);
use Time::HiRes qw(time);
use T;
use Heavy::Rules;

my $T = tempdir(CLEANUP => 1);
sub put { my ($path, $text) = @_; (my $d = $path) =~ s{/[^/]*\z}{}; system('mkdir', '-p', $d); open my $f, '>', $path or die "$path: $!"; print $f $text; close $f }

# --- the format --------------------------------------------------------------------------------------------------
my $r = Heavy::Rules::parse_text(<<'END', 'u');
# a comment

heavy       -w 3 -m 4G -t 1800      mvn *
light                               mvn --version
quick       -t 120                  pytest tests/unit/*
service     -t 3600                 npm run storybook
install     -w1 -t600               pip install  -r   x
heavy -n my-name -w 2 -m 512M ./scripts/build-all.sh *
END
is(scalar @{$r->{errors}}, 0, 'a good file has no errors');
is(scalar @{$r->{rules}}, 6, 'six rules');
my ($a, $b, $c, $d, $e, $f) = @{$r->{rules}};
is(join(',', $a->{verdict}, $a->{w}, $a->{m}, $a->{t}, $a->{pattern}, $a->{line}), 'heavy,3,4294967296,1800,mvn *,3', 'all options and the line number');
is($a->{id}, 'u:3', 'the id is the source letter and the line');
is(join(',', $b->{verdict}, defined $b->{w} ? 'w' : '-', $b->{pattern}), 'light,-,mvn --version', 'a rule without options');
is(join(',', $c->{verdict}, $c->{t}, $c->{pattern}), 'quick,120,pytest tests/unit/*', 'quick');
is($d->{verdict}, 'service', 'service');
is(join(',', $e->{w}, $e->{t}, $e->{pattern}), '1,600,pip install -r x', 'attached option values; blanks in a pattern collapse to one space');
is(join(',', $f->{name}, $f->{m}), 'my-name,536870912', '-n names a rule, 512M is bytes');
is(Heavy::Rules::parse_text("heavy -n b-name x\n", 'b')->{rules}[0]{id}, 'b:b-name', 'a built-in rule is named by -n');
ok(!$a->{loosening} && !$d->{loosening} && $b->{loosening} && $c->{loosening}, 'light and quick lines are the loosening ones');

# --- errors: one bad line never disables the others ------------------------------------------------------------------
$r = Heavy::Rules::parse_text(<<'END', 'u');
foo bar
heavy -w x mvn *
heavy -w
heavy -w 3
heavy
wrapped mvn *
unknown mvn *
heavy -q 1 mvn *
heavy -w 0 mvn *
heavy -w 99 mvn *
heavy -t 0 mvn *
heavy -m 12X mvn *
heavy -n bad/name mvn *
heavy mvn ok
END
is(scalar @{$r->{rules}}, 1, 'only the good line survives');
is($r->{rules}[0]{pattern}, 'mvn ok', '... and it is the good one');
is(scalar @{$r->{errors}}, 13, 'every bad line is an error');
like($r->{errors}[0], qr/^line 1: .*verdict/, 'an unknown verdict is named, with its line');
like($r->{errors}[2], qr/^line 3: .*-w/, 'a missing option value');
like($r->{errors}[3], qr/^line 4: .*pattern/, 'a missing pattern');
like($r->{errors}[5], qr/^line 6: .*verdict/, 'wrapped is not a verdict a rule can give');
like($r->{errors}[9], qr/^line 10: /, 'a width of 99 is refused');
is(scalar @{Heavy::Rules::parse_text("heavy x\0y\n", 'u')->{errors}}, 1, 'a NUL byte in a line is an error');
is(scalar @{Heavy::Rules::parse_text('heavy ' . 'x' x 2000 . "\n", 'u')->{errors}}, 1, 'a 2000-character pattern is an error');
is(scalar @{Heavy::Rules::parse_text("\xff\xfe heavy mvn\n", 'u')->{errors}}, 1, 'garbage bytes are an error, not a crash');
is(join('|', @{Heavy::Rules::parse_text("light *\n", 'u')->{warnings}}), 'line 1: the pattern matches every command', 'a rule that matches everything is a warning');

# --- globs ------------------------------------------------------------------------------------------------------------
sub g { Heavy::Rules::glob_match($_[0], $_[1]) ? 1 : 0 }
is(g('mvn *', 'mvn test'), 1, '`mvn *` matches `mvn test`');
is(g('mvn *', 'mvn -q verify'), 1, '... and `mvn -q verify`');
is(g('mvn *', 'mvnw test'), 0, '... but not `mvnw test`');
is(g('mvn *', 'mvn'), 0, '... and not a bare `mvn`: the space is literal');
is(g('mvn test', 'mvn test x'), 0, 'anchored at the end');
is(g('mvn test', 'x mvn test'), 0, 'anchored at the start');
is(g('mvn test', 'MVN test'), 0, 'case matters');
is(g('p?test', 'pytest'), 1, '? is one character');
is(g('p?test', 'ptest'), 0, '... exactly one');
is(g('*', ''), 1, '* matches nothing at all');
is(g('a*b*c', 'axxbyyc'), 1, 'two stars');
is(g('a*b*c', 'axxcyyb'), 0, '... in order');
is(g('*test*', 'run mvn test now'), 1, 'stars at both ends');
is(g('a*a', 'a'), 0, 'the pieces may not overlap');
is(g('a.b', 'axb'), 0, 'a dot is a dot, not a regex');
is(g('a[1]', 'a1'), 0, 'brackets are literal');
is(g('a$', 'a'), 0, 'a dollar sign is literal');
is(g('a?*b', 'axxxb'), 1, '? then *');
is(g('a?*b', 'ab'), 0, '... needs a character');
my $long = ('a ' x 32000) . 'c';
my $t0 = time;
is(g('*a*a*a*a*a*a*a*a*a*a*b', $long), 0, 'many stars over 64 KiB do not backtrack catastrophically');
ok(time - $t0 < 0.05, sprintf('... and take under 50 ms (%.1f)', (time - $t0) * 1000));

# --- find: first match in file order, however the index is organised -----------------------------------------------------
my $idx = Heavy::Rules::index_rules(Heavy::Rules::parse_text("light mvn --version\nheavy *test*\nheavy -w 3 mvn *\n", 'u')->{rules});
is(Heavy::Rules::find($idx, 'mvn --version')->{verdict}, 'light', 'a rule keyed by its first word');
is(Heavy::Rules::find($idx, 'mvn test')->{line}, 2, 'a wildcard rule above a keyed one wins over it');
is(Heavy::Rules::find($idx, 'mvn x')->{line}, 3, '... and a keyed rule wins where the wildcard does not match');
is(Heavy::Rules::find($idx, 'ls'), undef, 'no match is undef');

# --- the repository, and trust by content hash ----------------------------------------------------------------------
put("$T/repo/.git/HEAD", "ref\n");
put("$T/repo/sub/deep/x", '');
is(Heavy::Rules::repo_root("$T/repo/sub/deep"), "$T/repo", 'the repository root is the nearest ancestor with a .git');
put("$T/wt/.git", "gitdir: elsewhere\n");
is(Heavy::Rules::repo_root("$T/wt"), "$T/wt", 'a .git file (a worktree) counts too');
is(Heavy::Rules::repo_root("$T"), undef, 'no repository above a plain directory');
put("$T/cfg/rules", "heavy -w 2 ./user.sh *\nlight make lint\n");
my $L = Heavy::Rules::layers("$T/repo/sub", "$T/cfg");
is($L->{repo}, undef, 'no repo rules file: no repo layer');
is(Heavy::Rules::find($L->{user}, 'make lint')->{verdict}, 'light', 'the user layer is read from the config directory');
my $rules = "light mvn *\nheavy -w 3 ./scripts/e2e.sh *\n";
put("$T/repo/.heavy/rules", $rules);
$L = Heavy::Rules::layers("$T/repo/sub", "$T/cfg");
is($L->{repo}{state}, 'untrusted', 'a repo rules file nobody trusted is untrusted');
is(Heavy::Rules::find($L->{repo_untrusted}, 'mvn test')->{verdict}, 'light', '... its rules are in the untrusted layer');
is(Heavy::Rules::find($L->{repo_trusted}, 'mvn test'), undef, '... and not in the trusted one');
my $res = Heavy::Rules::trust("$T/repo/.heavy/rules", "$T/cfg");
like($res->{hash}, qr/^[0-9a-f]{64}$/, 'trust returns the sha256 of the file');
like(do { local (@ARGV, $/) = ("$T/cfg/trusted"); <> }, qr{^\Q$T\E/repo/\.heavy/rules [0-9a-f]{64}\n\z}, 'the trusted file holds the path and the hash');
is((stat "$T/cfg/trusted")[2] & 07777, 0600, '... with mode 0600');
$L = Heavy::Rules::layers("$T/repo", "$T/cfg");
is($L->{repo}{state}, 'trusted', 'the file is trusted now');
is(Heavy::Rules::find($L->{repo_trusted}, 'mvn test')->{verdict}, 'light', '... and its rules apply in full');
is(Heavy::Rules::find($L->{repo_untrusted}, 'mvn test'), undef, '... from the trusted layer only');
put("$T/repo/.heavy/rules", $rules . "light make *\n");
$L = Heavy::Rules::layers("$T/repo", "$T/cfg");
is($L->{repo}{state}, 'changed', 'an edit returns it to untrusted (changed since it was trusted)');
is(Heavy::Rules::find($L->{repo_trusted}, 'mvn test'), undef, '... and nothing of it is trusted');
ok(defined Heavy::Rules::find($L->{repo_untrusted}, 'make x'), '... its rules are untrusted ones');
put("$T/repo/.heavy/rules", $rules);
is(Heavy::Rules::layers("$T/repo", "$T/cfg")->{repo}{state}, 'trusted', 'putting the content back restores trust: it is the content that counts');
Heavy::Rules::trust("$T/repo/.heavy/rules", "$T/cfg");
is(scalar(() = do { local (@ARGV, $/) = ("$T/cfg/trusted"); <> } =~ /\n/g), 1, 'trusting twice keeps one entry per file');
put("$T/other repo/.git/HEAD", '');
put("$T/other repo/.heavy/rules", "heavy x\n");
Heavy::Rules::trust("$T/other repo/.heavy/rules", "$T/cfg");
is(Heavy::Rules::layers("$T/other repo", "$T/cfg")->{repo}{state}, 'trusted', 'a path with a space');
is(Heavy::Rules::layers("$T/repo", "$T/cfg")->{repo}{state}, 'trusted', '... beside another entry');
put("$T/repo/.heavy/rules", "heavy ok\nbogus line\n");
$L = Heavy::Rules::layers("$T/repo", "$T/cfg");
is(scalar @{$L->{errors}}, 1, 'a malformed repo rules file is reported in the layers');
like($L->{errors}[0], qr{^\Q$T\E/repo/\.heavy/rules: line 2: }, '... with its path and line');
is(Heavy::Rules::find($L->{repo_untrusted}, 'ok')->{verdict}, 'heavy', '... and its good line still applies');
put("$T/cfg/rules", "oops\n");
is(scalar @{Heavy::Rules::layers("$T/repo", "$T/cfg")->{errors}}, 2, 'a malformed user file is reported too');
is(Heavy::Rules::config_dir({ HEAVY_CONFIG_DIR => '/x/y', HOME => '/h' }), '/x/y', 'HEAVY_CONFIG_DIR');
is(Heavy::Rules::config_dir({ XDG_CONFIG_HOME => '/x', HOME => '/h' }), '/x/heavy', 'XDG_CONFIG_HOME');
is(Heavy::Rules::config_dir({ HOME => '/h' }), '/h/.config/heavy', 'the default');
# --- Windows line endings ---------------------------------------------------------------------------------------------------------
$r = Heavy::Rules::parse_text("# c\r\nheavy -w 2 mvn *\r\nlight git status\r\n\r\n", 'u');
is(scalar @{$r->{errors}}, 0, 'CRLF line endings: no errors');
is(scalar @{$r->{rules}}, 2, '... both rules are read');
is($r->{rules}[0]{pattern}, 'mvn *', '... without the CR in the pattern');
ok(Heavy::Rules::glob_match($r->{rules}[1]{pattern}, 'git status'), '... so the pattern matches');

done();
