# unit_read.pl: tests for lib/Heavy/LogRead.pm, the queries behind `heavy log` (docs/design/decisions-log.md section 6), on
# fixture logs of known content. Run by tests/test_log.sh.
use strict;
$| = 1;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib", "$FindBin::Bin/../classifier";
use File::Temp qw(tempdir);
use POSIX ();
use JSON::PP ();
use Time::HiRes ();
use T;

alarm 120;
my $T = tempdir(CLEANUP => 1);
my $S = "$T/state";
mkdir $S, 0700;
$ENV{HEAVY_STATE_DIR} = $S;
$ENV{HEAVY_CONFIG_DIR} = "$T/cfg";
$ENV{HOME} = $T;
$ENV{TZ} = 'UTC';
POSIX::tzset();
delete @ENV{qw(HEAVY_LOG CLAUDE_CODE_SESSION_ID)};
require Heavy::Log;
require Heavy::LogRead;
my $J = JSON::PP->new->utf8->canonical;
no warnings 'once';

# $now is fixed so that the expected output is too. A record: [age in seconds, event, session, extra fields as a JSON fragment].
my $now = 1_765_400_000;
sub rec {
    my ($age, $ev, $sess, $more) = @_;
    return sprintf('{"t":%d.123,"ev":"%s","v":2,"sess":"%s","pid":42%s}', $now - $age, $ev, $sess, length $more ? ",$more" : '') . "\n";
}
sub put { my ($file, @lines) = @_; open my $h, '>', "$S/$file" or die; print $h @lines; close $h }
put('decisions.jsonl.2', rec(86400 * 3, 'job.quick', 'claude:a', '"wall":1.5,"class":"quick","rule":"b:pytest","shape":"pytest -x <1>","h":"aaaaaaaaaaaaaaaa"'),
                         rec(86400 * 3 - 5, 'quick.misuse', 'claude:a', '"wall":40,"why":"wall"'));
put('decisions.jsonl.1', rec(7200, 'job.quick', 'claude:b', '"wall":2,"class":"heavy","rule":"b:mvn","shape":"mvn test -T <1>","h":"bbbbbbbbbbbbbbbb"'),
                         rec(7100, 'guard.would_deny', 'claude:b', '"class":"heavy","rule":"b:mvn","shape":"mvn test <0>","dur_ms":12'));
put('decisions.jsonl', rec(3000, 'job.quick', 'claude:a', '"wall":3,"class":"heavy","rule":"b:mvn","shape":"mvn verify <0>","h":"cccccccccccccccc"'),
                       rec(2000, 'quick.misuse', 'claude:a', '"wall":33.2,"cpu":60,"cores_avg":1.8,"why":"wall,cores","class":"heavy","rule":"b:mvn","shape":"mvn verify <0>"'),
                       rec(100, 'job.quick', 'claude:b', '"wall":1,"class":"light","rule":"b:basics","shape":"true --token <2>"'),
                       rec(50, 'guard.would_deny', 'claude:a', '"class":"heavy","rule":"u:3","shape":"npm run test <0>","dur_ms":9'),
                       rec(10, 'quick.misuse', 'claude:b', '"wall":31,"why":"wall"'));
put('calls.jsonl', rec(30, 'call.start', 'claude:a', '"tool_use_id":"toolu_1","pre":true,"prog":"mvn"'));

sub run {
    my (@args) = @_;
    open my $out, '>', \my $o or die;
    open my $err, '>', \my $e or die;
    my $rc = Heavy::LogRead::main(\@args, out => $out, err => $err, now => $now, units => 4);
    close $out; close $err;
    return ($o // '', $e // '', $rc);
}
sub nl { my @l = split /\n/, $_[0]; return scalar @l }
sub evs { my ($o) = @_; return join ' ', map { /^\S+ \S+  (\S+)/ ? $1 : '?' } split /\n/, $o }
sub shapes { my ($o) = @_; return join '|', map { /  (?:\S+)  (?:\S+)  (.*?)(?:  \S+\/\S+)?(?:  \S+=.*)?$/ ? $1 : '?' } split /\n/, $o }

{
    my ($o, $e, $rc) = run('-n', 'all');
    is($rc, 0, 'a query exits 0');
    is(evs($o), 'job.quick quick.misuse job.quick guard.would_deny job.quick quick.misuse job.quick guard.would_deny quick.misuse', 'every record of every generation, oldest first (.2, .1, the current file)');
    is($e, '', '... and nothing on stderr');
    my @l = split /\n/, $o;
    like($l[0], qr/^2025-12-07 \d\d:\d\d:\d\d  job\.quick  claude:a  pytest -x <1>  quick\/b:pytest  wall=1\.5$/, 'a line: time, event, session, shape, class/rule, then the other fields');
    like($l[5], qr/^2025-12-10 \d\d:\d\d:\d\d  quick\.misuse  claude:a  mvn verify <0>  heavy\/b:mvn  wall=33\.2 cpu=60 cores_avg=1\.8 why=wall,cores$/, '... with its own fields in the order the table has them');
    like($l[8], qr/^2025-12-10 \d\d:\d\d:\d\d  quick\.misuse  claude:b  wall=31 why=wall$/, '... and no shape when the record has none');
}
{
    my ($o) = run();
    is(nl($o), 9, 'the default is the last 20 records (here: all 9)');
    ($o) = run('-n', '3');
    is(evs($o), 'job.quick guard.would_deny quick.misuse', '-n 3: the last three, oldest first');
    ($o) = run('-n3');
    is(evs($o), 'job.quick guard.would_deny quick.misuse', '-n3 too');
    ($o) = run('-n', '1', '--ev', 'job.quick');
    like($o, qr/claude:b  true --token <2>/, '-n applies after the filters');
}
{
    my ($o) = run('--ev', 'quick.misuse', '-n', 'all');
    is(evs($o), 'quick.misuse quick.misuse quick.misuse', '--ev: an event');
    ($o) = run('--ev', 'job.quick,guard.would_deny', '-n', 'all');
    is(nl($o), 6, '--ev: a list');
    ($o) = run('--ev', 'would_deny', '-n', 'all');
    is(evs($o), 'guard.would_deny guard.would_deny', '--ev: the part after the dot is enough');
    ($o) = run('--ev', 'quick.*', '-n', 'all');
    is(evs($o), 'quick.misuse quick.misuse quick.misuse', '--ev: a prefix with *');
    ($o) = run('--ev', 'guard.*', '-n', 'all');
    is(evs($o), 'guard.would_deny guard.would_deny', '--ev: guard.*');
    ($o) = run('--ev', 'nothing', '-n', 'all');
    is($o, '', '--ev: an event that is not there gives nothing');
}
{
    my ($o) = run('--session', 'claude:a', '-n', 'all');
    is(nl($o), 5, '--session: one session');
    ok(!($o =~ /claude:b/), '... only that one');
    {
        local $ENV{CLAUDE_CODE_SESSION_ID} = 'b';
        ($o) = run('--mine', '-n', 'all');
        is(nl($o), 4, '--mine: this session (claude:<CLAUDE_CODE_SESSION_ID>)');
    }
    ($o) = run('--class', 'heavy', '-n', 'all');
    is(evs($o), 'job.quick guard.would_deny job.quick quick.misuse guard.would_deny', '--class: the classifier verdict');
}
{
    my ($o) = run('--since', '1h', '-n', 'all');
    is(nl($o), 5, '--since 1h: the records of the last hour');
    ($o) = run('--since', '4h', '-n', 'all');
    is(nl($o), 7, '--since 4h: reaches into the rotated file');
    ($o) = run('--since', '30m', '-n', 'all');
    is(nl($o), 3, '--since 30m');
    ($o) = run('--since', '90s', '-n', 'all');
    is(nl($o), 2, '--since 90s');
    ($o) = run('--since', '7d', '-n', 'all');
    is(nl($o), 9, '--since 7d: everything');
    ($o) = run('--since', '30', '-n', 'all');
    is(nl($o), 3, '--since 30: plain numbers are minutes');
    ($o) = run('--since', '2025-12-10', '-n', 'all');
    like(evs($o), qr/^job\.quick guard\.would_deny job\.quick/, '--since a date');
    for my $bad ('2026-13-45', '2026-02-30', '2026-12-10T25:00', '2026-12-10T10:61', '2026-00-10') {
        my (undef, undef, $rcb) = run('--since', $bad);
        is($rcb, 2, "--since $bad: an impossible date is a usage error");
    }
    (undef, undef, my $rcok) = run('--since', '2026-02-28T23:59:59');
    is($rcok, 0, '--since: a real date with a time is fine');
    my ($o2, $e, $rc) = run('--since', 'soon');
    is($rc, 2, '--since with nonsense is a usage error');
    like($e, qr/--since/, '... that names the option');
}
{
    my ($o) = run('--summary');
    like($o, qr/^decisions: 9 records, 2025-12-07 \d\d:\d\d to 2025-12-10 \d\d:\d\d$/m, '--summary: the count and the period');
    like($o, qr/^  job\.quick +4$/m, '... counts per event');
    like($o, qr/^  quick\.misuse +3$/m, '... all of them');
    like($o, qr/^  heavy +5$/m, '... per class');
    like($o, qr/^  claude:a +5$/m, '... per session');
    ($o) = run('--summary', '--since', '1h');
    like($o, qr/^decisions: 5 records/m, '--summary honours the filters');
    ($o) = run('--summary', '--json');
    my $j = eval { $J->decode($o) } || {};
    is($j->{records}, 9, '--summary --json: records');
    is($j->{by_ev}{'job.quick'}, 4, '... by_ev');
    is($j->{by_class}{heavy}, 5, '... by_class');
    is($j->{by_sess}{'claude:a'}, 5, '... by_sess');
    is($j->{damaged}, 0, '... damaged');
}
{
    my ($o) = run('--json', '-n', '2');
    my @l = split /\n/, $o;
    is(scalar @l, 2, '--json: one record a line');
    is($J->decode($l[1])->{ev}, 'quick.misuse', '... the stored record, as JSON');
    like($l[1], qr/^\{"t":1765399990\.123,"ev":"quick\.misuse"/, '... as it was written');
}
{
    my ($o) = run('--calls');
    like($o, qr/call\.start  claude:a/, '--calls reads calls.jsonl');
    like($o, qr/ pre=true( |$)/m, '... a boolean field is shown as true (it was shown as ?)');
    like(Heavy::LogRead::format_line('{"t":1765399990,"ev":"guard.pass","sess":"claude:a","bg":false,"measured":true,"width":3}'), qr/width=3 measured=true.* bg=false$/, 'bg=false and measured=true in `heavy log`');
    ($o) = run();
    ok($o !~ /call\.start/, 'and decisions.jsonl does not have them');
}
{
    # damaged lines: a torn record, garbage, an empty line; they are skipped and counted
    open my $h, '>>', "$S/decisions.jsonl" or die;
    print $h '{"t":1765399999.1,"ev":"job.qu', "\n", "garbage\n", "\n", '{"t":1765399999.2,"ev":"job.quick","v":2,"sess":"claude:z","pid":1,"wall":', "\n";
    close $h;
    my ($o, $e, $rc) = run('-n', 'all');
    is(nl($o), 9, 'damaged lines are skipped');
    like($e, qr/^3 damaged lines skipped$/m, '... and counted on stderr (empty lines are not damage)');
    is($rc, 0, '... which is not an error');
    ($o) = run('--summary', '--json');
    is($J->decode($o)->{damaged}, 3, '--summary --json counts them');
    ($o, $e) = run('--json', '-n', '2');
    like($e, qr/damaged/, 'also with --json (on stderr, so stdout stays JSON)') ;
}
{
    # lookup by command despite the hash
    system('rm', '-rf', $S); mkdir $S, 0700; Heavy::Log::reset();
    for my $c ('mvn test -T 2', 'mvn test -T 2', 'mvn test -T 3', 'pytest -x tests/a.py') {
        my $f = Heavy::Log::command_fields($c, cwd => $T, units => 4);
        Heavy::Log::event('job.quick', %$f, wall => 1, t => $now - 10);
    }
    my ($o, $e, $rc) = run('--cmd', 'mvn test -T 2', '-n', 'all');
    is(nl($o), 2, '--cmd finds the records of that command, by its keyed hash');
    like($o, qr/mvn test -T <1>/, '... (and shows their shape)');
    ($o) = run('--cmd', 'mvn   test   -T 2', '-n', 'all');
    is(nl($o), 2, '--cmd normalises the text the way the classifier does');
    ($o) = run('--cmd', 'cd /tmp && FOO=1 mvn test -T 2', '-n', 'all');
    is(nl($o), 0, '--cmd of a different line (a cd in front is another command line) finds the line it is');
    ($o) = run('--cmd', 'pytest -x tests/a.py', '-n', 'all');
    is(nl($o), 1, '--cmd: another command, its own record');
    ($o) = run('--cmd', 'ls', '-n', 'all');
    is($o, '', '--cmd: no record for a command that never ran');
    unlink "$S/key"; Heavy::Log::reset();
    ($o, $e, $rc) = run('--cmd', 'mvn test -T 2');
    is($rc, 0, 'without a key: not an error');
    is(-e "$S/key" ? 'made' : 'not made', 'not made', '... and a query does not create the key');
    like($e, qr/no key/, '... it says why nothing was found');
}
{
    my ($o, $e, $rc) = run('--bogus');
    is($rc, 2, 'an unknown option is a usage error');
    like($e, qr/^heavy log: unknown option --bogus/m, '... named');
    ($o, $e, $rc) = run('-n', 'x');
    is($rc, 2, '-n x is a usage error');
    ($o, $e, $rc) = run('--ev');
    is($rc, 2, '--ev without a value is a usage error');
    ($o, $e, $rc) = run('--mine', '--session', 'x');
    is($rc, 2, '--mine and --session together are a usage error');
    ($o, $e, $rc) = run('--json', '--summary', '--cmd');
    is($rc, 2, '--cmd without a value is a usage error');
    system('rm', '-rf', $S);
    ($o, $e, $rc) = run();
    is($rc, 0, 'no log at all: exit 0');
    is($o, '', '... no output');
    like($e, qr/no decisions log yet/, '... and a line on stderr saying so');
}
{
    # an unreadable log is said so, and is not "no records"
    mkdir $S, 0700;
    put('decisions.jsonl', rec(10, 'job.quick', 'claude:a', '"wall":1'));
    chmod 0000, "$S/decisions.jsonl";
    my ($o, $e, $rc) = run('-n', 'all');
    chmod 0600, "$S/decisions.jsonl";
    isnt($rc, 0, 'an unreadable log exits non-zero');
    like($e, qr/^heavy log: cannot read \S*decisions\.jsonl: /m, '... and says which file on stderr');
    ($o, $e, $rc) = run('-n', 'all');
    is($rc, 0, 'readable again: exit 0');
}
{
    # text from the log reaches the terminal as one printable line; --json is the stored record as it is
    mkdir $S, 0700;
    put('decisions.jsonl', rec(10, 'quick.misuse', 'claude:a', '"why":"a\\u0000b\\u001b[31mred\\u009b2Jx\\nnext","wall":40'));
    my ($o) = run('-n', 'all');
    like($o, qr/why=a\\x00b\\x1b\[31mred\\u009b2Jx\\nnext/, 'NUL, ESC, C1 and newline in a text field are shown escaped');
    ok($o !~ /[^\x20-\x7e\n]/, '... so that nothing but printable ASCII and the line end is printed');
    is(nl($o), 1, '... and the record is still one line');
    ($o) = run('--json', '-n', 'all');
    like($o, qr/\\u0000b\\u001b/, '--json keeps the record as stored');
}
{
    # a decisions.jsonl that is not a file (a directory, a FIFO) is an error, not "no log yet"
    system('rm', '-rf', $S); mkdir $S, 0700;
    mkdir "$S/decisions.jsonl";
    my ($o, $e, $rc) = run('-n', 'all');
    is($rc, 1, 'a directory in place of the log: exit 1');
    like($e, qr/^heavy log: cannot read \S*decisions\.jsonl: not a regular file$/m, '... and says so on stderr');
    rmdir "$S/decisions.jsonl";
    POSIX::mkfifo("$S/decisions.jsonl", 0600) or die;
    ($o, $e, $rc) = run('-n', 'all');
    is($rc, 1, 'a FIFO in place of the log: exit 1, without blocking');
    like($e, qr/not a regular file/, '... and says so');
    unlink "$S/decisions.jsonl";
    ($o, $e, $rc) = run('-n', 'all');
    is($rc, 0, 'nothing there at all: exit 0');
    like($e, qr/no decisions log yet/, '... "no log yet"');
}
sub slurp { my $f = shift; open my $h, '<', $f or return ''; local $/; my $t = <$h>; return $t }
done();
