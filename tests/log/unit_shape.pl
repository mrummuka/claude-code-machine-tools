# unit_shape.pl: tests for lib/Heavy/Shape.pm and lib/Heavy/Redact.pm: what the log stores of a command (decisions-log.md
# section 5). Every command with a secret in it must leave a record without that secret. Run by tests/test_log.sh.
use strict;
$| = 1;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib", "$FindBin::Bin/../classifier";
use File::Temp qw(tempdir);
use JSON::PP ();
use T;

alarm 120;
my $T = tempdir(CLEANUP => 1);
$ENV{HEAVY_STATE_DIR} = "$T/state";
$ENV{HEAVY_CONFIG_DIR} = "$T/cfg";
$ENV{HOME} = $T;
delete @ENV{qw(HEAVY_LOG CLAUDE_CODE_SESSION_ID)};
mkdir "$T/cfg";
require Heavy::Log;
require Heavy::Shape;
require Heavy::Redact;
my $J = JSON::PP->new->utf8->canonical;
sub slurp { my $f = shift; open my $h, '<', $f or return ''; local $/; my $t = <$h>; close $h; return $t }
sub rec {    # the record the log would hold for this command: fields, and the line as written
    my ($cmd, %o) = @_;
    my $f = Heavy::Log::command_fields($cmd, cwd => $T, units => 4, %o);
    unlink "$T/state/decisions.jsonl";
    Heavy::Log::reset();
    Heavy::Log::event('guard.pass', %$f);
    return ($f, slurp("$T/state/decisions.jsonl"));
}

# --- the shape table: command => [prog, sub, flags, argc] ---------------------------------------------------------------
my @shapes = (
    ['mvn test -T 2 -pl core',                            'mvn',     'test',      '-T,-pl',          2],
    ['mvn -q clean install -DskipTests',                  'mvn',     'clean',     '-q,-D',           1],
    ['mvn -Dtest=FooTest -Dpassword=hunter2x test',       'mvn',     'test',      '-D',              0],
    ['git commit -m "fix the thing"',                     'git',     'commit',    '-m',              1],
    ['git -C /some/dir status',                           'git',     'status',    '-C',              1],
    ['git push origin main',                              'git',     'push',      '',                2],
    ['git frobnicate-xyz one',                            'git',     'frobnicate-xyz', '',           1],
    ['git --some-unknown-option valueword push',          'git',     undef,       '--some-unknown-option', 2],
    ['docker run --rm -it -v /a:/b image cmd',            'docker',  'run',       '--rm,-it,-v',     3],
    ['docker 9f04c1e2a7b35d10abcdef0123456789abcdef01',   'docker',  undef,       '',                1],
    ['kubectl --token=abc123tok get pods',                'kubectl', 'get',       '--token',         1],
    ['kubectl --token abc123tok get pods',                'kubectl', 'get',       '--token',         2],
    ['npm run lint',                                      'npm',     'run lint',  '',                0],
    ['npm run deploy-with-SECRET',                        'npm',     'run',       '',                1],
    ['npm test',                                          'npm',     'run test',  '',                0],  # the classifier writes it as the script run it is
    ['make -j 4 test',                                    'make',    'test',      '-j',              1],
    ['make deploy TOKEN=abc123tok',                       'make',    'deploy',    '',                1],
    ['go test ./... -run TestFoo',                        'go',      'test',      '-run',            2],
    ['cargo +nightly test -p mycrate',                    'cargo',   'test',      '-p',              1],
    ['pytest -x tests/a.py',                              'pytest',  undef,       '-x',              1],
    ['npx vitest run --maxWorkers=3 src/a.test.ts',       'vitest',  undef,       '--maxWorkers',    2],
    ['./tools/ci/build-all.sh --foo bar',                 'build-all.sh', undef,  '--foo',           1],
    ['curl -H "Authorization: Bearer s3cr3t-fake" https://u:p4ss@host/x', 'curl', undef, '-H',        2],
    ['PGPASSWORD=hunter2x psql -p hunter2x -h db',        'psql',    undef,       '-p,-h',           2],
    ['mysql -phunter2x -u root',                          'mysql',   undef,       '-u',              2],
    ['mysql -pab -u root',                                'mysql',   undef,       '-u',              2],
    ['tar -xzvf backup.tgz',                              'tar',     undef,       '-xzvf',           1],
    ['ls -la --color=auto',                               'ls',      undef,       '-la,--color',     0],
    ['x --a --b --a --c',                                 'x',       undef,       '--a,--b,--c',     0],
    ['cd sub && npm test | tee out; mvn verify',          'mvn',     'verify',    '',                0],
);
for my $r (@shapes) {
    my ($cmd, $prog, $sub, $flags, $argc) = @$r;
    my ($f) = rec($cmd);
    my $got = join '|', map { $_ // '<none>' } $f->{prog}, $f->{sub}, join(',', @{ $f->{flags} || [] }), $f->{argc};
    my $want = join '|', $prog, $sub // '<none>', $flags, $argc;
    is($got, $want, "shape of: $cmd");
    my $shape = join ' ', $prog, (defined $sub ? $sub : ()), (length $flags ? split(/,/, $flags) : ()), "<$argc>";
    is($f->{shape}, $shape, "... and its shape string");
}
{
    my ($f) = rec('x ' . join(' ', map { "--flag$_" } 1 .. 30));
    is(scalar @{ $f->{flags} }, 16, 'at most 16 flags');
    ($f) = rec('x --' . ('a' x 32) . ' --' . ('b' x 31) . ' -' . ('c' x 32) . ' --d_e ---f --');
    is(join(',', @{ $f->{flags} || [] }), '--' . ('b' x 31), 'a flag name over 31 characters, or with odd characters, is an argument, not a flag');
    is($f->{argc}, 5, '... counted in argc');
    ($f) = rec('mvn ' . ('x' x 41));
    ok(!defined $f->{sub}, 'a verb of 41 characters is not a sub');
    ($f) = rec('npm test:unit');
    is($f->{sub}, 'test:unit', 'a verb may hold : _ . -');
    ($f) = rec('make a/b');
    ok(!defined $f->{sub}, 'a path is not a verb');
    ($f) = rec('docker abcdef0123456789abcdef');
    ok(!defined $f->{sub}, 'a run of 16 hex characters is not a verb');
    ($f) = rec('docker 1234567890123456');
    ok(!defined $f->{sub}, '... also when it is all digits (no letter to make it look like a token)');
    ($f) = rec('docker deadbeefdeadbeefdead');
    ok(!defined $f->{sub}, '... or all hex letters');
    ($f) = rec('docker Ab3dEf7hIj1kLm9nOp2q');
    ok(!defined $f->{sub}, 'nor a run of 16 or more letters and digits that looks like a token');
    ($f) = rec('docker composeverylongwordnumberone');
    is($f->{sub}, 'composeverylongwordnumberone', 'but a long word of letters only is a verb');
    ($f) = rec('docker mysession');
    ok(!defined $f->{sub}, 'a verb that matches the secret-name pattern is not a sub');
}
{
    my ($f) = rec('mvn test');
    is($f->{class}, 'heavy', 'class is the classifier verdict');
    is($f->{rule}, 'b:mvn', 'rule is the id of the rule that decided');
    is($f->{ncmd}, 1, 'ncmd counts the simple commands');
    ($f) = rec('cd x && mvn test | tee log');
    is($f->{ncmd}, 3, '... of the whole line');
    is($f->{prog}, 'mvn', '... while the shape is that of the one that set the verdict');
    ($f) = rec(['pytest', '-k', 'a b', 'tests/x.py']);
    is($f->{argc}, 2, 'a command given as words: a word with a space is one argument ... through the quoting');
    ok(!exists $f->{cmd}, 'no cmd by default');
    my ($f1) = rec('mvn test -T 2');
    my ($f2) = rec('mvn test -T 2');
    is($f1->{h}, $f2->{h}, 'the same command, the same h');
    my ($f3) = rec('mvn test -T 3');
    isnt($f1->{h}, $f3->{h}, 'another command, another h');
    my ($f4) = rec(['mvn', 'test', '-T', '2']);
    is($f4->{h}, $f1->{h}, 'a command as words hashes like the same command as text (lookup by --cmd finds it)');
    is(Heavy::Shape::argv_text(['a b', "it's", '', 'plain-1.2/x']), q{'a b' 'it'\''s' '' plain-1.2/x}, 'argv_text quotes the way a shell reads it back');
}

# --- no value of a command reaches the record ---------------------------------------------------------------------------
# Every command here carries values that must not appear anywhere in the record: fake secrets, paths, hosts, branch names.
my @leaks = (
    ['curl -H "Authorization: Bearer s3cr3t-fake" https://user:p4ssw0rd@api.example.com/v1/items', qw(s3cr3t-fake p4ssw0rd api.example.com user:)],
    ['curl --header "X-Api-Key: k3y-fake-value" -u admin:hunter2x https://h/x', qw(k3y-fake-value hunter2x admin)],
    ['PGPASSWORD=hunter2x psql -h db.internal -U admin mydb', qw(hunter2x db.internal admin mydb)],
    ['GITHUB_TOKEN=ghp_fakeTokenValue123 npm test', qw(ghp_fakeTokenValue123)],
    ['npm run deploy-with-SECRET', qw(deploy-with-SECRET)],
    ['npm run publish-with-token-123', qw(token-123)],
    ['git push https://tok3n-fake@github.com/org/private-repo.git feature/secret-branch-name', qw(tok3n-fake private-repo secret-branch-name)],
    ['git checkout -b feature/customer-acme-fix', qw(customer-acme)],
    ['docker login -u robot -p s3cr3t-fake registry.example.com', qw(s3cr3t-fake registry.example.com robot)],
    ['docker run -e DB_PASSWORD=hunter2x -v /home/someone/private:/data img', qw(hunter2x someone private)],
    ['kubectl --token=tok-abcdef123 --namespace prod-secrets get pods', qw(tok-abcdef123 prod-secrets)],
    ['kubectl --token tok-abcdef123 --namespace prod-secrets get pods', qw(tok-abcdef123 prod-secrets)],
    ['mysql -phunter2x -h dbhost.local -u root', qw(hunter2x dbhost.local)],
    ['mysql --password=hunter2x -u root', qw(hunter2x)],
    ['git commit -m "rotate the s3cr3t-fake password for acme"', qw(s3cr3t-fake acme rotate)],
    ['mvn test -Dpassword=hunter2x -Dtoken=abc123def -pl private-module', qw(hunter2x abc123def private-module)],
    ['pytest tests/test_acme_billing.py -k secret_case', qw(acme_billing secret_case)],
    ['./scripts/rotate-acme-keys.sh --env production --key AKIAFAKEFAKEFAKE', qw(AKIAFAKEFAKEFAKE production)],
    ['git 9f04c1e2a7b35d10abcdef0123456789abcdef01', qw(9f04c1e2a7b35d10)],
    ['docker abcdef0123456789abcdef0123 run', qw(abcdef0123456789)],
    ['make deploy TOKEN=abc123tok SECRETFILE=/etc/private/x', qw(abc123tok /etc/private)],
    ['aws s3 cp s3://private-bucket-name/key.txt . --profile prod-admin', qw(private-bucket prod-admin)],
    ['ssh -i ~/.ssh/id_rsa_acme deploy@10.1.2.3 "systemctl restart acme"', qw(id_rsa_acme 10.1.2.3 deploy@)],
    ["sh -c 'curl -H \"Authorization: Bearer inner-s3cr3t\" https://x/y'", qw(inner-s3cr3t)],
    ['npx vitest run --maxWorkers=3 src/secret-feature/a.test.ts', qw(secret-feature)],
    ["echo 'line one' \"line two s3cr3t-fake\"\nmvn test --token s3cr3t-fake", qw(s3cr3t-fake line)],
    ['env FOO=bar-secret-val BAR=\'x y s3cr3t-fake\' mvn test', qw(bar-secret-val s3cr3t-fake)],
);
# Quoted values with blanks in them: the words inside the quotes are one word, a value, whatever the classifier's flat normal form
# makes of them. Each command is also given as separate argv items, the way heavy --quick gets it.
my @quoted = (
    [['git', '-c', 'user.name=Alice hunter2', 'version'], qw(hunter2 Alice)],
    [['mvn', '-Dgpg.passphrase=correct hunter2', 'deploy'], qw(hunter2 correct)],
    [['git', '-c', 'http.extraHeader=Authorization: hunter2', 'push'], qw(hunter2)],
    [['gradle', '-Ppw=x hunter2', 'build'], qw(hunter2)],
    [['git', '-c', 'user.name=Alice Smith', 'commit'], qw(Smith Alice)],
    [['make', 'CFLAGS=-O2 -hunt', 'test'], qw(hunt)],
    [['mvn', '-pl', 'mod hunter2', 'test'], qw(hunter2)],
    [['mvn', '-D', 'a=b hunter2', 'test'], qw(hunter2)],
    [['gradle', '-p', 'dir hunter2', 'build'], qw(hunter2)],
    [['make', '-C', 'dir hunter2', 'test'], qw(hunter2)],
    [['pnpm', '--filter', 'pk hunter2', 'test'], qw(hunter2)],
    [['yarn', '--cwd', 'd hunter2', 'test'], qw(hunter2)],
    [['bun', '--cwd', 'd hunter2', 'test'], qw(hunter2)],
    [['npm', '--prefix', 'p hunter2', 'test'], qw(hunter2)],
    [['npm', '-w', 'a hunter2', 'run', 'build'], qw(hunter2)],
    [['docker', '--context', 'ctx hunter2', 'ps'], qw(hunter2)],
    [['docker', '-H', 'tcp://h hunter2', 'ps'], qw(hunter2)],
    [['kubectl', '-n', 'ns hunter2', 'get', 'pods'], qw(hunter2)],
    [['kubectl', '--context=ctx hunter2', 'get', 'pods'], qw(hunter2)],
    [['mvn', '-Dx=a hunter2', 'test'], qw(hunter2)],
    [['git', '-C', 'some dir hunter2', 'status'], qw(hunter2)],
    [['cargo', '--config', 'k=v hunter2', 'test'], qw(hunter2)],
    [['uv', '--directory', 'd hunter2', 'run', 'pytest'], qw(hunter2)],
);
for my $l (@quoted) {
    my ($argv, @secrets) = @$l;
    my $text = Heavy::Shape::argv_text($argv);
    for my $form ($argv, $text) {
        my ($f, $line) = rec($form);
        my @found = grep { index($line, $_) >= 0 } @secrets;
        is(join(',', @found), '', 'no quoted value in the record of ' . (ref $form ? 'argv: ' : '') . $text);
    }
}
my @quoted_text = (
    [q{git -c 'user.name=Alice hunter2' version}, qw(hunter2)],
    [q{mvn -Dgpg.passphrase="correct hunter2" deploy}, qw(hunter2)],
    [q{git -c "http.extraHeader=Authorization: hunter2" push}, qw(hunter2)],
    [q{gradle -Ppw="x hunter2" build}, qw(hunter2)],
    [q{make CFLAGS="-O2 -hunt" test}, qw(hunt)],
    [q{git -c $'user.name=Alice hunter2' version}, qw(hunter2)],
    [q{git -c user.name=Alice\ hunter2 version}, qw(hunter2)],
    [q{mvn -pl "mod hunter2" test}, qw(hunter2)],
    [q{cd x && env A=1 git -c 'user.name=Alice hunter2' version}, qw(hunter2)],
    [q{sh -c "git -c 'user.name=Alice hunter2' version"}, qw(hunter2)],
    [q{FOO=1 mvn "-Dx=a hunter2" test}, qw(hunter2)],
);
for my $l (@quoted_text) {
    my ($cmd, @secrets) = @$l;
    my ($f, $line) = rec($cmd);
    my @found = grep { index($line, $_) >= 0 } @secrets;
    is(join(',', @found), '', "no quoted value in the record of: $cmd");
}
# --- every kind of finding carries the words of its command; without them the shape holds the program and a count -------------
{
    open my $h, '>', "$T/run.sh" or die; print $h "#!/bin/sh\necho hi\n"; close $h; chmod 0755, "$T/run.sh";
    open $h, '>', "$T/package.json" or die; print $h '{"scripts":{"lint":"echo lint"}}'; close $h;
    my @rows = (    # wrapped, nested, script, command -v, heavy usage, dynamic head: the paths of the classifier that do not end in a rule
        q{heavy 5 git -c 'user.name=Alice zorblux' version},
        q{heavy --quick 20 heavy 5 git -c 'user.name=Alice zorblux' version},
        q{heavy 5 kubectl -n 'a zorblux' get pods},
        q{heavy 5 mvn -pl 'a zorblux' test},
        q{heavy 5 mvn -Dx='a zorblux' test},
        q{heavy -w 2 5 git -c 'a=b zorblux' status},
        q{sudo git -c 'a=b zorblux' status},
        q{sudo heavy 5 git -c 'a=b zorblux' status},
        q{cd x && env A=1 heavy 5 git -c 'a=b zorblux' status},
        q{./run.sh 'a --zorblux'},
        q{npm run lint -- --foo 'a --zorblux'},
        q{command -v 'a --zorblux'},
        q{heavy 'x --zorblux'},
        q{heavy 5},
        q{$CMD 'a --zorblux'},
        q{'a b' 'x --zorblux'},
        q{sh -c "git -c 'a zorblux' version"},
        q{sh ./run.sh 'a --zorblux'},
        q{git -c 'a zorblux' rebase --exec 'make test' main},
    );
    my @argv = (
        [qw(heavy 5 git -c), 'user.name=Alice zorblux', 'version'],
        ['heavy', '-w', '2', '5', 'mvn', '-pl', 'a zorblux', 'test'],
        ['heavy', '--quick', '20', 'heavy', '5', 'mvn', '-Dx=a zorblux', 'test'],
        ['./run.sh', 'a --zorblux'],
        ['command', '-v', 'a --zorblux'],
        ['heavy', 'x --zorblux'],
        ['npm', 'run', 'lint', '--', '--foo', 'a --zorblux'],
    );
    my $before = $Heavy::Shape::NO_WORDS;
    for my $cmd (@rows, @argv) {
        my ($f, $line) = rec($cmd);
        my $show = ref $cmd ? 'argv: ' . Heavy::Shape::argv_text($cmd) : $cmd;
        is(index($line, 'zorblux') >= 0 ? 'leaks' : 'clean', 'clean', "no word of a quoted value in the record of: $show");
    }
    is($Heavy::Shape::NO_WORDS, $before, 'every one of these findings had words');
    my ($f) = rec(q{heavy 5 git -c 'a zorblux' version});
    is(join('|', $f->{prog}, $f->{sub} // '-', @{ $f->{flags} }, $f->{argc}), 'git|version|-c|1', 'a wrapped command has the shape of the command it wraps');
    is($f->{class}, 'wrapped', '... and the class wrapped');
}
{
    # a finding without words (a kind of finding that does not set them): fail closed, program and count only
    require Heavy::Classify;
    no warnings 'redefine';
    local *Heavy::Classify::classify = sub { return { verdict => 'unknown', reason => 'x:test', cmd => 'mvn -pl a zorblux test --token abc', findings => [ { cmd => 'mvn -pl a zorblux test --token abc' } ] } };
    my $before = $Heavy::Shape::NO_WORDS;
    my ($f, $line) = rec('mvn -pl "a zorblux" test --token abc');
    is($Heavy::Shape::NO_WORDS, $before + 1, 'no words on the finding: counted');
    is(join('|', $f->{prog}, $f->{sub} // '-', scalar @{ $f->{flags} }, $f->{argc}), 'mvn|-|0|6', '... the shape is the program and a count');
    is($f->{shape}, 'mvn <6>', '... and no verb, no flag, no value');
    ok(index($line, 'zorblux') < 0 && index($line, '-pl') < 0 && index($line, 'abc') < 0, '... nothing of the arguments is in the record');
    local *Heavy::Classify::classify = sub { return { verdict => 'unknown', reason => 'x:test', cmd => 'AKIAIOSFODNN7EXAMPLE x', findings => [] } };
    ($f) = rec('AKIAIOSFODNN7EXAMPLE x');
    is($f->{prog}, '?', '... and a program name that looks like a key is not kept');
}
{
    # the program name is filtered like a verb
    for my $c ('ghp_0123456789abcdefghijklmnopqrstuvwxyz status', 'AKIAIOSFODNN7EXAMPLE', 'sk-ant-' . 'api03-abcdefghijklmnop12345 x', '0123456789abcdef0123 x') {
        my ($f, $line) = rec($c);
        is($f->{prog}, '?', "a program name that looks like a token is not kept: " . (split ' ', $c)[0]);
        ok(index($line, (split ' ', $c)[0]) < 0, '... and is not in the record');
    }
    my ($f) = rec('my-tool.v2 up');
    is($f->{prog}, 'my-tool.v2', 'an ordinary program name is kept');
}
{
    # a short option with its value attached is an argument, not a name
    for my $c (['sshpass -pabc ssh host', 'abc'], ['curl -uabc https://h/x', '-uabc'], ['curl -uabc:def https://h/x', 'abc'], ['mysql -pabc', 'abc']) {
        my ($f, $line) = rec($c->[0]);
        ok(index($line, $c->[1]) < 0, "no value attached to a short option in the record of: $c->[0]");
    }
    my ($f) = rec('tar -xzvf a.tgz');
    is(join(',', @{ $f->{flags} }), '-xzvf', 'a known cluster of flags is kept');
    ($f) = rec('ls -la');
    is(join(',', @{ $f->{flags} }), '-la', '... ls -la');
    ($f) = rec('mvn -pl core test');
    is(join(',', @{ $f->{flags} }), '-pl', 'an option the program is known to have is kept, mvn -pl');
}
for my $l (@leaks) {
    my ($cmd, @secrets) = @$l;
    my ($f, $line) = rec($cmd);
    my @found = grep { index($line, $_) >= 0 } @secrets;
    is(join(',', @found), '', "no value in the record of: " . (split /\n/, $cmd)[0]);
    ok(!exists $f->{cmd}, '... and no cmd field');
}
{
    # the same corpus through the redacted mode: the secrets named by the redaction rules are gone, cmd is there
    local $ENV{HEAVY_LOG} = 'redacted';
    my ($f, $line) = rec('GITHUB_TOKEN=ghp_fakeTokenValue123 curl -H "Authorization: Bearer s3cr3t-fake" https://user:p4ssw0rd@api.example.com/v1');
    ok(exists $f->{cmd} && $f->{redacted}, 'HEAVY_LOG=redacted adds cmd');
    my @found = grep { index($line, $_) >= 0 } qw(ghp_fakeTokenValue123 s3cr3t-fake p4ssw0rd);
    is(join(',', @found), '', '... redacted: no secret in the line');
    like($J->decode($line)->{cmd}, qr/^GITHUB_TOKEN=<redacted> curl -H "Authorization: <redacted>" https:\/\/<redacted>\@api\.example\.com\/v1\z/, '... as the rules say');
    ($f, $line) = rec(['printf', "a\nb\x01", 'x']);
    like($J->decode($line)->{cmd}, qr/^printf 'a\\nb\\x01' x\z/, 'newlines and control characters are escaped in cmd');
    ($f) = rec('echo ' . ('y ' x 400));
    ok(length($f->{cmd}) <= 512, 'cmd is cut to 512');
}
{
    local $ENV{HEAVY_LOG} = 'full';
    my ($f) = rec('mvn test');
    ok(!exists $f->{cmd}, 'there is no full mode: HEAVY_LOG=full adds nothing');
}
{
    local $ENV{HEAVY_LOG} = 'shape';
    my ($f) = rec('mvn test');
    ok(!exists $f->{cmd}, 'HEAVY_LOG=shape: no cmd');
}
{
    open my $c, '>', "$T/cfg/guard.conf" or die;
    print $c "# comment\nlog_commands = redacted\nmode = observe\n";
    close $c;
    my ($f) = rec('mvn test');
    ok(exists $f->{cmd}, 'log_commands = redacted in guard.conf adds cmd');
    local $ENV{HEAVY_LOG} = 'shape';
    ($f) = rec('mvn test');
    ok(!exists $f->{cmd}, '... and HEAVY_LOG overrides it');
    open $c, '>', "$T/cfg/guard.conf" or die;
    print $c "log_commands = full\n";
    close $c;
    delete $ENV{HEAVY_LOG};
    ($f) = rec('mvn test');
    ok(!exists $f->{cmd}, 'log_commands = full is not a mode');
    # one owner of the file's rules (Heavy::GuardConf): a trailing comment, the first of two lines of a key, a damaged file
    for my $c ([ "log_commands = redacted # why\n", 1, 'a trailing comment' ], [ "log_commands = full\nlog_commands = redacted\n", 0, 'the first line of a key wins (the second says redacted)' ],
               [ "log_commands = redacted\nlog_commands = full\n", 1, '... and the first says redacted' ], [ "  log_commands=redacted  \r\n", 1, 'spaces, no spaces round =, a CR' ],
               [ "# log_commands = redacted\n", 0, 'a commented line' ], [ "log_commands = redactedx\n", 0, 'a longer word' ],
               [ "log_commands = redacted\n\x01\n", 0, 'a file with a control character is not read at all' ] ) {
        open my $o, '>', "$T/cfg/guard.conf" or die;
        print $o $c->[0];
        close $o;
        is(Heavy::Log::redacted_mode(), $c->[1], "redacted_mode: $c->[2]");
    }
    unlink "$T/cfg/guard.conf";
}

# --- the redaction table ------------------------------------------------------------------------------------------------------
my $r30 = 'a' x 31;
my @red = (
    ['GITHUB_TOKEN=abc123xyz npm test',                       'GITHUB_TOKEN=<redacted> npm test',                          'an assignment whose name looks secret'],
    ['export API_KEY="a b c" && x',                           'export API_KEY=<redacted> && x',                            '... a quoted value'],
    ["X=1 MY_SECRET='p q' run",                               'X=1 MY_SECRET=<redacted> run',                              '... single quotes, other assignments stay'],
    ['cd x && SESSION_ID=abc123 run',                         'cd x && SESSION_ID=<redacted> run',                         '... after &&'],
    ['PATH=/usr/bin make',                                    'PATH=/usr/bin make',                                        'an assignment with a harmless name stays'],
    ['MONKEY=banana x',                                       'MONKEY=<redacted> x',                                       'a name that merely contains KEY is redacted (accepted)'],
    ['mvn -Dpassword=hunter2x test',                          'mvn -Dpassword=<redacted> test',                            'a Java property whose name looks secret'],
    ['curl --token abc123xyz https://x',                      'curl --token <redacted> https://x',                         'an option whose name looks secret, space form'],
    ['curl --password=hunter2 x',                             'curl --password=<redacted> x',                              '... equals form'],
    ['x --api-key=zzz --auth zzz',                            'x --api-key=<redacted> --auth <redacted>',                  '... several'],
    ['x --token --verbose',                                   'x --token --verbose',                                       '... an option after it is not its value'],
    ['mysql -p hunter2 -u root',                              'mysql -p <redacted> -u root',                               '-p after mysql'],
    ['mysql -phunter2 -u root',                               'mysql -p<redacted> -u root',                                '... attached'],
    ['psql -p 5432 -h x',                                     'psql -p <redacted> -h x',                                   '... and after psql (the port goes too)'],
    ['grep -p hunter2 file',                                  'grep -p hunter2 file',                                      '-p after another program stays'],
    ["curl -H 'Authorization: Bearer abcdef' https://x",      "curl -H 'Authorization: <redacted>' https://x",             'an HTTP header: the value after the colon'],
    ['curl --header "X-Api-Key: zzz" https://x',              'curl --header "X-Api-Key: <redacted>" https://x',           '... --header, double quotes'],
    ['wget --header=Cookie:abc=1 https://x',                  'wget --header=Cookie: <redacted> https://x',                '... --header=, unquoted, wget'],
    ['http GET https://x Authorization:abc',                  'http GET https://x Authorization:abc',                      'httpie positional headers are not -H (the rule is for -H/--header)'],
    ['git clone https://user:pa55@github.com/x/y.git',        'git clone https://<redacted>@github.com/x/y.git',           'user information in a URL'],
    ['git clone https://tok@github.com/x',                    'git clone https://<redacted>@github.com/x',                 '... user only'],
    ['git clone ssh://git@github.com/x',                      'git clone ssh://<redacted>@github.com/x',                   '... any scheme'],
    ['echo user@host.com https://host/a@b',                   'echo user@host.com https://host/a@b',                       'an @ that is not user information stays'],
    ["echo $r30",                                             "echo $r30",                                                 'a run of 31 characters stays'],
    ['echo ' . ('a' x 32),                                    'echo <redacted:32>',                                        'a run of 32 is redacted'],
    ['echo ' . ('a' x 33),                                    'echo <redacted:33>',                                        '... 33'],
    ['git checkout ' . ('0123456789abcdef' x 2) . '01234567', 'git checkout <redacted:40>',                                'a 40-character hash'],
    ['echo ' . ('Ab+/' x 10),                                 'echo <redacted:40>',                                        'base64 characters count'],
    ['echo ' . ('a' x 20) . ' ' . ('b' x 20),                 'echo ' . ('a' x 20) . ' ' . ('b' x 20),                     'two runs under 32 stay'],
    ["echo 'a\nb'",                                           "echo 'a\\nb'",                                              'a newline is escaped'],
    ["echo a\tb\x01",                                         'echo a\\tb\\x01',                                           'a tab and a control character are escaped'],
    ["echo \x{e4}\x{20ac} TOKEN=x",                           "echo \x{e4}\x{20ac} TOKEN=<redacted>",                      'Unicode stays'],
);
for my $r (@red) {
    my ($in, $out, $name) = @$r;
    is(Heavy::Redact::redact($in), $out, "redact: $name");
}
{
    my $long = 'ab ' x 300;
    my $o = Heavy::Redact::redact($long);
    is(length($o), 512, 'redact cuts to 512 bytes by default');
    my $u = Heavy::Redact::redact("\x{20ac} " x 300);
    ok(do { my $b = $u; utf8::encode($b); length($b) <= 512 }, '... bytes, not characters');
    like($u, qr/^(?:\x{20ac} )+\x{20ac}?\z/, '... without cutting a character in half');
    is(length(Heavy::Redact::redact($long, 100)), 100, 'a smaller cut can be asked for');
}
done();
