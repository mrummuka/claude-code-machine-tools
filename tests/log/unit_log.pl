# unit_log.pl: tests for lib/Heavy/Log.pm (the decisions-log writer: docs/design/decisions-log.md sections 1 to 4).
# Run by tests/test_log.sh. Everything happens in a temporary HEAVY_STATE_DIR.
use strict;
$| = 1;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib", "$FindBin::Bin/../classifier";
use File::Temp qw(tempdir);
use Fcntl qw(:DEFAULT :flock);
use POSIX ();
use JSON::PP ();
use T;

alarm 120;    # a blocked open (a FIFO) is a failure, not a hang
my $T = tempdir(CLEANUP => 1);
my $S = "$T/state";
$ENV{HEAVY_STATE_DIR} = $S;
$ENV{HOME} = "$T/home";
mkdir $ENV{HOME};
delete @ENV{qw(HEAVY_LOG HEAVY_LOG_MAX CLAUDE_CODE_SESSION_ID HEAVY_JOB HEAVY_CONFIG_DIR)};
no warnings "once";
my @warn;
$SIG{__WARN__} = sub { push @warn, @_ };
require Heavy::Log;
my $J = JSON::PP->new->utf8->canonical;
sub slurp { my $f = shift; open my $h, '<', $f or return ''; local $/; my $t = <$h>; close $h; return $t }
sub lines { return grep { length } split /\n/, slurp(shift) }
sub mode { my @s = lstat shift or return 'none'; return sprintf '%04o', $s[2] & 07777 }
sub fresh { system('rm', '-rf', $S); Heavy::Log::reset(); @warn = () }

# --- state directory and files: owner only, whatever the umask ---------------------------------------------------------
{
    fresh();
    my $old = umask 000;
    ok(Heavy::Log::event('job.quick', wall => 1.5), 'an event is written');
    umask $old;
    is(mode($S), '0700', 'the state directory is created 0700 under umask 000');
    is(mode("$S/decisions.jsonl"), '0600', 'decisions.jsonl is 0600');
    is(sprintf('%04o', umask), sprintf('%04o', $old), 'the caller umask is restored');
    chmod 0755, $S; chmod 0644, "$S/decisions.jsonl";
    Heavy::Log::reset();
    Heavy::Log::event('job.quick', wall => 1);
    is(mode($S), '0700', 'a state directory an older run left wide is tightened');
    is(mode("$S/decisions.jsonl"), '0600', '... and its log file');
    fresh();
    $ENV{HEAVY_STATE_DIR} = "$T/a/b/c/heavy";
    umask 000;
    Heavy::Log::event('job.quick', wall => 1);
    umask $old;
    is(mode("$T/a/b/c/heavy"), '0700', 'missing parents are created');
    $ENV{HEAVY_STATE_DIR} = $S;
    system('rm', '-rf', "$T/a");
}

# --- the record ---------------------------------------------------------------------------------------------------------
{
    fresh();
    local $ENV{CLAUDE_CODE_SESSION_ID} = 'abc-123';
    local $ENV{HEAVY_JOB} = '99.1700000000';
    Heavy::Log::event('job.quick', wall => '2.5', cpu => 0.5, cores_avg => 0.2, rc => 3, job => '81386.1765130000', cwd => "$ENV{HOME}/src/app", limit => 60, enforce => 'throttle', overrides => ['HEAVY_UNITS'], leftovers => 0);
    my @l = lines("$S/decisions.jsonl");
    is(scalar @l, 1, 'one line per record');
    my $r = eval { $J->decode($l[0]) } || {};
    is($r->{ev}, 'job.quick', 'ev');
    is($r->{v}, 2, 'schema version 2');
    is($r->{sess}, 'claude:abc-123', 'the session key is claude:<id>');
    is($r->{pid}, $$, 'pid is the writer');
    is($r->{job}, '81386.1765130000', 'job as given');
    is($r->{cwd}, '~/src/app', 'the home directory is shown as ~');
    ok($r->{t} =~ /^\d{10}(?:\.\d{1,3})?\z/ && abs($r->{t} - time) < 5, 't is epoch seconds');
    is($r->{wall}, 2.5, 'a numeric field is a number');
    ok(ref $r->{overrides} eq 'ARRAY' && $r->{overrides}[0] eq 'HEAVY_UNITS', 'a list field is an array');
    like($l[0], qr/^\{"t":/, 'the record starts with t, then ev, v: tail and eye can read it');
    delete $ENV{CLAUDE_CODE_SESSION_ID};
    Heavy::Log::event('job.quick', wall => 1);
    my $r2 = $J->decode((lines("$S/decisions.jsonl"))[1]);
    like($r2->{sess}, qr/^(?:tty:\S+|none)\z/, 'without a Claude session: tty:<name> or none');
    ok(!exists $r2->{job}, 'no job field unless the caller gives one (HEAVY_JOB is not guessed)');
}
{
    fresh();
    Heavy::Log::event('job.quick', wall => 1, cwd => '/home/someone/else');
    is($J->decode((lines("$S/decisions.jsonl"))[0])->{cwd}, '/home/someone/else', 'a cwd outside the home directory is as it is');
    Heavy::Log::event('job.quick', wall => 1, cwd => "$ENV{HOME}-other/x");
    is($J->decode((lines("$S/decisions.jsonl"))[1])->{cwd}, "$ENV{HOME}-other/x", 'a sibling directory that merely starts with the home path is not ~');
    Heavy::Log::event('job.quick', wall => 1, cwd => $ENV{HOME});
    is($J->decode((lines("$S/decisions.jsonl"))[2])->{cwd}, '~', 'the home directory itself is ~');
}

# --- the event table ----------------------------------------------------------------------------------------------------
{
    fresh();
    my %ev = %Heavy::Log::EVENTS;
    my @design = qw(guard.pass guard.would_deny guard.deny guard.rewrite guard.rewrite_denied guard.mode guard.error launch gate.launch
        gate.busy gate.calm probe.error probe.mismatch job.queued job.wait job.start job.overrun job.throttle job.end job.timeout job.giveup
        job.quick quick.misuse held.nested held.forged held.legacy held.giveup res.exceeded res.killed urgent.set urgent.off
        container.detached container.stopped trust.add trust.invalid report.summary log.mode call.start call.end);
    my @missing = grep { !$ev{$_} } @design;
    is("@missing", '', 'every event of decisions-log.md section 3 is in the table');
    is($ev{'call.start'}{file}, 'calls', 'call.start goes to calls.jsonl');
    is($ev{'call.end'}{file}, 'calls', 'call.end goes to calls.jsonl');
    is($ev{'job.quick'}{file}, 'decisions', 'job.quick goes to decisions.jsonl');
    ok(!Heavy::Log::event('no.such.event', wall => 1), 'an event that is not in the table is refused');
    ok(!-e "$S/decisions.jsonl" || !slurp("$S/decisions.jsonl"), '... and writes nothing');
    Heavy::Log::event('job.quick', wall => 1, password => 'hunter2', argv => 'x', bogus => 'y');
    my $r = $J->decode((lines("$S/decisions.jsonl"))[0]);
    ok(!grep({ exists $r->{$_} } qw(password argv bogus)), 'a field the event does not define is dropped (no free text gets in by accident)');
    Heavy::Log::event('job.quick', wall => 1, flags => ['-x'], cmd => 'curl -H secret');
    $r = $J->decode((lines("$S/decisions.jsonl"))[-1]);
    is($r->{flags}[0], '-x', 'command fields are kept: flags');
    ok(!exists $r->{cmd}, 'cmd is not written unless the caller says it is redacted text');
    Heavy::Log::event('job.quick', wall => 1, cmd => 'curl <redacted>', redacted => 1);
    $r = $J->decode((lines("$S/decisions.jsonl"))[-1]);
    is($r->{cmd}, 'curl <redacted>', 'cmd is written when it is marked redacted (redacted mode)');
    ok(!exists $r->{redacted}, '... and the marker itself is not');
    Heavy::Log::event('guard.mode', mode => 'observe', cmd => 'x', redacted => 1);
    ok(!exists $J->decode((lines("$S/decisions.jsonl"))[-1])->{cmd}, 'an event without command fields never gets cmd');
    fresh();
    Heavy::Log::event('call.start', tool_use_id => 'toolu_01', pre => 1, prog => 'mvn');
    ok(!-e "$S/decisions.jsonl", 'a call.start does not touch decisions.jsonl');
    is($J->decode((lines("$S/calls.jsonl"))[0])->{pre}, JSON::PP::true, 'a boolean field is true/false');
}

# --- escaping: whatever the field holds, one line of valid JSON --------------------------------------------------------
{
    fresh();
    my @nasty = ("a\nb", "tab\there", "quote\"back\\slash", "ctl\x01\x1f\x7f", "unicode \x{20ac}\x{1f600} \x{e4}", "\xc3\xa4 bytes", "bad \xff\xfe utf8", "line\r\nsep\x{2028}", "x" x 5000);
    for my $s (@nasty) { Heavy::Log::event('guard.error', stage => 's', error => $s) }
    my @l = lines("$S/decisions.jsonl");
    is(scalar @l, scalar @nasty, 'every nasty string is one line');
    my $bad = grep { !eval { $J->decode($_); 1 } } @l;
    is($bad, 0, '... of valid JSON');
    is($J->decode($l[0])->{error}, "a\nb", 'a newline round-trips');
    like($J->decode($l[4])->{error}, qr/^unicode \x{20ac}\x{1f600} \x{e4}\z/, 'characters round-trip');
    ok(!grep({ /[^\x20-\x7e]/ } @l), 'the file is plain ASCII, so any reader or terminal copes');
    ok((grep { length > 4096 } @l) == 0, 'no line is over 4 KiB');
}

# --- the size limit: flags go first, then text --------------------------------------------------------------------------
{
    fresh();
    my @flags = map { '--flag-number-' . $_ . ('x' x 12) } 1 .. 16;
    Heavy::Log::event('job.end', prog => 'p' x 60, flags => \@flags, shape => 's' x 250, rule => 'r' x 250, why => "\x{e4}" x 1000, sub => 'u' x 90, class => 'heavy', rc => 0);
    my @l = lines("$S/decisions.jsonl");
    ok(@l == 1 && length($l[0]) <= 4095, 'a record over the cap is cut to fit, not dropped or split (' . length($l[0] // '') . ' bytes)');
    my $r = $J->decode($l[0]);
    ok(!exists $r->{flags}, 'flags are cut first');
    ok(length($r->{why}) < 1000, 'then the longest text');
    is($r->{class}, 'heavy', 'short fields survive');
    is($r->{rule}, 'r' x 200, '... whole');
    is($r->{ev}, 'job.end', 'the core survives');
    fresh();
    Heavy::Log::event('guard.pass', prog => 'mvn', flags => ['-T', '-pl'], shape => 'mvn test -T -pl <1>');
    is(join(',', @{ $J->decode((lines("$S/decisions.jsonl"))[0])->{flags} }), '-T,-pl', 'a small record keeps its flags');
    fresh();
    Heavy::Log::event('guard.error', stage => 'a' x 300, error => "é" x 900);
    ok(length((lines("$S/decisions.jsonl"))[0]) <= 4095, 'multi-byte text is cut by encoded size');
}

# --- fail open ------------------------------------------------------------------------------------------------------------
{
    fresh();
    my $before = () = @warn;
    # a state directory that is a regular file
    open my $f, '>', "$T/notadir" or die; close $f;
    $ENV{HEAVY_STATE_DIR} = "$T/notadir";
    Heavy::Log::reset();
    ok(!Heavy::Log::event('job.quick', wall => 1), 'a state directory that is a file: the event is dropped');
    Heavy::Log::event('job.quick', wall => 1) for 1 .. 3;
    is(scalar @warn, 1, '... with one warning per process, however many events fail');
    like($warn[0], qr/^heavy: log: /, '... which says where it comes from');
    ok(defined $warn[0] && $warn[0] !~ /\n.*\n/s, '... on one line');
    $ENV{HEAVY_STATE_DIR} = $S;

    fresh();
    mkdir "$T/ro", 0500;
    $ENV{HEAVY_STATE_DIR} = "$T/ro/state";
    ok(!Heavy::Log::event('job.quick', wall => 1), 'a state directory that cannot be created: dropped') if $< != 0;
    ok(!-e "$T/ro/state", '... nothing written') if $< != 0;
    chmod 0700, "$T/ro";
    $ENV{HEAVY_STATE_DIR} = $S;

    fresh();
    mkdir $S, 0500;
    ok(Heavy::Log::event('job.quick', wall => 1), 'a state directory of ours that is read-only is tightened to 0700 and used');
    chmod 0700, $S;

    fresh();
    mkdir $S, 0700;
    POSIX::mkfifo("$S/decisions.jsonl", 0600) or die;
    my $t0 = time;
    ok(!Heavy::Log::event('job.quick', wall => 1), 'decisions.jsonl is a FIFO: dropped');
    ok(time - $t0 < 3, '... without blocking');
    unlink "$S/decisions.jsonl";

    fresh();
    mkdir $S, 0700;
    open $f, '>', "$T/target" or die; close $f;
    symlink "$T/target", "$S/decisions.jsonl" or die;
    ok(!Heavy::Log::event('job.quick', wall => 1), 'decisions.jsonl is a symlink: dropped');
    is(-s "$T/target", 0, '... and the target is not written through it');
    unlink "$S/decisions.jsonl";

    fresh();
    mkdir "$T/realstate", 0700;
    symlink "$T/realstate", $S or die;
    ok(Heavy::Log::event('job.quick', wall => 1), 'a state directory that is a link to a directory of ours is fine');
    ok(-s "$T/realstate/decisions.jsonl", '... and is written');
    unlink $S;

    # a state directory that belongs to someone else is not used (/usr is root's)
    SKIP: {
        if ((stat '/usr')[4] == $<) { ok(1, 'skipped: running as the owner of /usr'); last SKIP }
        fresh();
        local $ENV{HEAVY_STATE_DIR} = '/usr';
        ok(!Heavy::Log::event('job.quick', wall => 1), 'a state directory of another user: dropped');
        ok((grep { /is not ours/ } @warn) ? 1 : 0, '... because it is not ours (and not because the write failed)');
    }
}
{
    fresh();
    mkdir $S, 0700;
    # a torn last line (no newline) must not swallow the next record
    open my $f, '>', "$S/decisions.jsonl" or die; print $f '{"t":1,"ev":"job.qu'; close $f;
    Heavy::Log::event('job.quick', wall => 1);
    my @l = lines("$S/decisions.jsonl");
    is(scalar @l, 2, 'a torn last line stays one line and the next record starts its own');
    ok(eval { $J->decode($l[1]); 1 }, '... and parses');
}

# --- the keyed hash ----------------------------------------------------------------------------------------------------
{
    fresh();
    my $h = Heavy::Log::keyed_hash('mvn test -T 2');
    like($h, qr/^[0-9a-f]{16}\z/, 'h is 16 hex digits');
    is(Heavy::Log::keyed_hash('mvn test -T 2'), $h, 'the same normalised command, the same hash');
    isnt(Heavy::Log::keyed_hash('mvn test -T 3'), $h, 'another command, another hash');
    is(-s "$S/key", 32, 'the key is 32 bytes, made on first use');
    is(mode("$S/key"), '0600', '... and 0600');
    my $key = slurp("$S/key");
    unlink "$S/key"; Heavy::Log::reset();
    my $h2 = Heavy::Log::keyed_hash('mvn test -T 2');
    isnt($h2, $h, 'a different key gives a different hash');
    isnt(slurp("$S/key"), $key, '... and a new key is made when the file is gone');
    # it is an HMAC-SHA-256 of the command under the key
    require Digest::SHA;
    is($h2, substr(Digest::SHA::hmac_sha256_hex('mvn test -T 2', slurp("$S/key")), 0, 16), 'h is the first 16 hex digits of HMAC-SHA-256 under the key');
    isnt($h2, substr(Digest::SHA::sha256_hex('mvn test -T 2'), 0, 16), '... not a plain SHA-256');
    # a key of the wrong length is not replaced (that would start new groups silently) and gives no hash
    open my $f, '>', "$S/key" or die; print $f "short"; close $f; chmod 0600, "$S/key";
    Heavy::Log::reset();
    @warn = (); Heavy::Log::reset();
    ok(!defined Heavy::Log::keyed_hash('x'), 'a key of the wrong length gives no hash');
    like($warn[0] // '', qr/not 32 bytes.*records are written without a hash/, '... and the warning says what happens: the records are written without h');
    ok(($warn[0] // '') !~ /dropped/, '... not that they are dropped');
    is(slurp("$S/key"), 'short', '... and is left as it is');
    unlink "$S/key";
    # a key that is a symlink is not followed, not even to a good key of ours
    open $f, '>', "$T/goodkey" or die; binmode $f; print $f 'k' x 32; close $f; chmod 0600, "$T/goodkey";
    symlink "$T/goodkey", "$S/key" or die;
    Heavy::Log::reset();
    ok(!defined Heavy::Log::keyed_hash('x'), 'a key file that is a symlink is not read: no hash');
    ok(-l "$S/key", '... and is left as it is');
    unlink "$S/key";
    # the key is never in the log
    fresh();
    Heavy::Log::event('job.quick', wall => 1, h => Heavy::Log::keyed_hash('abc'));
    my $k = slurp("$S/key");
    ok(index(slurp("$S/decisions.jsonl"), unpack('H*', $k)) < 0 && index(slurp("$S/decisions.jsonl"), $k) < 0, 'the key does not appear in the log');
    # wide key file is tightened
    chmod 0644, "$S/key"; Heavy::Log::reset(); Heavy::Log::keyed_hash('x');
    is(mode("$S/key"), '0600', 'a key file left wide is tightened');
}
{
    # eight processes that start at once end up with one key, and every one of them hashes with it
    fresh();
    my @h;
    for my $i (1 .. 8) {
        pipe(my $r, my $w) or die;
        my $p = fork;
        if (!$p) { close $r; Heavy::Log::reset(); print $w Heavy::Log::keyed_hash('same') // 'none'; close $w; POSIX::_exit(0) }
        close $w;
        push @h, [$p, $r];
    }
    my %seen;
    for (@h) { my ($p, $r) = @$_; local $/; my $v = <$r>; waitpid $p, 0; $seen{$v}++ }
    is(scalar(keys %seen), 1, 'eight processes racing to make the key all end up with the same one');
    ok(!exists $seen{none}, '... and all of them hash');
    opendir(my $dh, $S) or die;
    is(join(',', sort grep { /^\.key/ } readdir $dh), '', '... no temporary key files are left behind');
}

# --- Heavy::Fs: where state and settings live, and the program-name filter (shared with the guard's fast path) -------------------
{
    is(Heavy::Fs::state_dir({ HEAVY_STATE_DIR => '/s', XDG_STATE_HOME => '/x', HOME => '/h' }), '/s', 'state_dir: HEAVY_STATE_DIR first');
    is(Heavy::Fs::state_dir({ XDG_STATE_HOME => '/x', HOME => '/h' }), '/x/heavy', '... then XDG_STATE_HOME');
    is(Heavy::Fs::state_dir({ HOME => '/h' }), '/h/.local/state/heavy', '... then the home directory');
    is(Heavy::Fs::state_dir({ HEAVY_STATE_DIR => '', HOME => '/h' }), '/h/.local/state/heavy', '... an empty setting is not a setting');
    is(Heavy::Fs::config_dir({ HEAVY_CONFIG_DIR => '/c', XDG_CONFIG_HOME => '/x', HOME => '/h' }), '/c', 'config_dir: HEAVY_CONFIG_DIR first');
    is(Heavy::Fs::config_dir({ XDG_CONFIG_HOME => '/x', HOME => '/h' }), '/x/heavy', '... then XDG_CONFIG_HOME');
    is(Heavy::Fs::config_dir({ HOME => '/h' }), '/h/.config/heavy', '... then the home directory');
    is(Heavy::Fs::prog_name('/usr/bin/mvn'), 'mvn', 'prog_name: the basename');
    is(Heavy::Fs::prog_name('AKIAIOSFODNN7EXAMPLE'), undef, '... not a key');
    is(Heavy::Fs::prog_name('FOO=bar'), undef, '... not an assignment');
    is(Heavy::Fs::prog_name("'quoted"), undef, '... not a quote');
    is(Heavy::Fs::prog_name(undef), undef, '... not nothing');
}

# --- quick_misuse: the limits of design 5.4 ---------------------------------------------------------------------------------
{
    is(Heavy::Log::quick_misuse(30, 1), '', 'quick_misuse: exactly 30 s of wall time is still quick');
    is(Heavy::Log::quick_misuse(30.2, 0.1), 'wall', '... a little over is not');
    is(Heavy::Log::quick_misuse(10, 1.5), '', 'exactly 1.5 cores on average is still quick');
    is(Heavy::Log::quick_misuse(10, 1.6), 'cores', '... a little over is not');
    is(Heavy::Log::quick_misuse(10, 1.9), 'cores', '... 1.9 cores neither');
    is(Heavy::Log::quick_misuse(31, 3), 'wall,cores', 'both reasons, joined by a comma');
    is(Heavy::Log::quick_misuse(0.5, 8), '', 'a burst under a second is no load, whatever its cores');
    is(Heavy::Log::quick_misuse(1, 8), 'cores', '... from a second of wall time on it counts');
    is(Heavy::Log::quick_misuse(5, 0.9, wall => 4, cores => 0.5), 'wall,cores', 'the limits can be lowered for a test');
}

# --- rotation ------------------------------------------------------------------------------------------------------------
{
    fresh();
    mkdir $S, 0700;
    local $ENV{HEAVY_LOG_MAX} = 1000;
    my $line = ('x' x 99) . "\n";
    open my $f, '>', "$S/decisions.jsonl" or die; print $f $line x 10; close $f;    # exactly 1000 bytes
    is(-s "$S/decisions.jsonl", 1000, 'fixture: a file of exactly HEAVY_LOG_MAX');
    Heavy::Log::event('job.quick', wall => 1);
    ok(!-e "$S/decisions.jsonl.1", 'a file of exactly the maximum is not rotated');
    open $f, '>>', "$S/decisions.jsonl" or die; print $f "y\n"; close $f;    # now 1000 + a record + 2 bytes: above
    my $size = -s "$S/decisions.jsonl";
    ok($size > 1000, 'fixture: above the maximum');
    Heavy::Log::event('job.quick', wall => 2);
    ok(-e "$S/decisions.jsonl.1", 'a file above the maximum is rotated to .1');
    is(-s "$S/decisions.jsonl.1", $size, '... whole');
    is(scalar(lines("$S/decisions.jsonl")), 1, '... and the new file has the new record');
    ok(-e "$S/rotate.lock" && mode("$S/rotate.lock") eq '0600', 'rotate.lock is 0600');
    # one byte over is already over
    system('rm', '-rf', $S); mkdir $S, 0700;
    open $f, '>', "$S/decisions.jsonl" or die; print $f $line x 10, "\n"; close $f;
    is(-s "$S/decisions.jsonl", 1001, 'fixture: one byte above the maximum');
    Heavy::Log::event('job.quick', wall => 3);
    ok(-e "$S/decisions.jsonl.1", 'one byte above the maximum is rotated');
    # four generations at most
    for my $i (1 .. 6) {
        open $f, '>>', "$S/decisions.jsonl" or die; print $f $line x 12; close $f;
        Heavy::Log::event('job.quick', wall => $i);
    }
    ok(-e "$S/decisions.jsonl.1" && -e "$S/decisions.jsonl.2" && -e "$S/decisions.jsonl.3", 'generations .1 .2 .3 exist');
    ok(!-e "$S/decisions.jsonl.4", 'no generation .4: the oldest is dropped');
    my @g = Heavy::Log::generations('decisions');
    is(join(',', map { (split m{/}, $_)[-1] } @g), 'decisions.jsonl.3,decisions.jsonl.2,decisions.jsonl.1,decisions.jsonl', 'generations() lists oldest first');
    # the calls log has its own, larger, default
    delete $ENV{HEAVY_LOG_MAX};
    is(Heavy::Log::max_size('decisions'), 8 * 1048576, 'the decisions log is capped at 8 MiB per file');
    is(Heavy::Log::max_size('calls'), 16 * 1048576, 'the calls log at 16 MiB');
    $ENV{HEAVY_LOG_MAX} = '2K'; is(Heavy::Log::max_size('decisions'), 2048, 'HEAVY_LOG_MAX takes K');
    $ENV{HEAVY_LOG_MAX} = '3M'; is(Heavy::Log::max_size('calls'), 3 * 1048576, '... and M, for both files');
    $ENV{HEAVY_LOG_MAX} = 'junk'; is(Heavy::Log::max_size('decisions'), 8 * 1048576, '... and a bad value is the default');
}

# --- the session key ------------------------------------------------------------------------------------------------------
{
    local $ENV{CLAUDE_CODE_SESSION_ID} = 'f00d-1';
    is(Heavy::Log::session_key(), 'claude:f00d-1', 'claude:<id>');
    local $ENV{CLAUDE_CODE_SESSION_ID} = 'bad id; rm';
    like(Heavy::Log::session_key(), qr/^(?:tty:\S+|none)\z/, 'an id that is not a plain word is not trusted');
}

# --- a record that does not fit: lists go first, then text; the session and the command stay ------------------------------------
{
    fresh();
    my %cmd = (prog => 'mvn', sub => 'test', flags => ['-T'], argc => 1, shape => 'mvn test -T <1>', ncmd => 1, class => 'heavy', rule => 'b:mvn', h => '0123456789abcdef');
    ok(Heavy::Log::event('job.quick', %cmd, sess => 'claude:big', wall => 2, rc => 0, overrides => [map { "HEAVY_PADDING_VARIABLE_$_" } 1 .. 2000]), 'a record with 2000 overrides is written');
    my ($line) = lines("$S/decisions.jsonl");
    ok(length($line) + 1 <= 4096, '... within 4 KiB');
    my $r = eval { $J->decode($line) } || {};
    is($r->{sess}, 'claude:big', '... with its session');
    is($r->{shape}, 'mvn test -T <1>', '... and its shape');
    is($r->{h}, '0123456789abcdef', '... and its hash');
    is($r->{class}, 'heavy', '... and its class');
    ok(ref $r->{overrides} eq 'ARRAY' && @{ $r->{overrides} } > 0 && @{ $r->{overrides} } < 2000, '... the list was cut, not dropped');
    local $ENV{HEAVY_QUICK_PER_HOUR} = 1;
    my ($ok) = Heavy::Log::quick_allowed('claude:big');
    ok(!$ok, '... and quick_allowed counts the run');
    fresh();
    Heavy::Log::event('job.quick', %cmd, sess => 'claude:big', error => 'x' x 5000, why => 'y' x 5000, path => 'z' x 5000, overrides => [map { "N$_" } 1 .. 2000]);
    ($line) = lines("$S/decisions.jsonl");
    $r = eval { $J->decode($line) } || {};
    ok(length($line) + 1 <= 4096 && $r->{sess} eq 'claude:big' && $r->{shape}, 'text fields are cut after the lists, the session and the shape stay');
}

# --- quick_allowed: the guard's rate limit, read from the log tail ----------------------------------------------------
{
    fresh();
    mkdir $S, 0700;
    my $now = time;
    my $w = sub { my ($t, $ev, $sess) = @_; return qq({"t":$t,"ev":"$ev","v":2,"sess":"$sess"}\n) };    # as the writer lays a record out
    open my $f, '>', "$S/decisions.jsonl" or die;
    print $f $w->($now - 60 * $_, 'job.quick', 'claude:a') for 1 .. 5;
    print $f $w->($now - 60 * $_, 'job.quick', 'claude:b') for 1 .. 21;
    print $f $w->($now - 4000, 'job.quick', 'claude:a') for 1 .. 30;    # older than an hour
    print $f $w->($now - 100 * $_, 'quick.misuse', 'claude:c') for 1 .. 3;
    print $f $w->($now - 100 * $_, 'quick.misuse', 'claude:d') for 1 .. 4;
    print $f $w->($now - 10, 'job.end', 'claude:a');
    close $f;
    my ($ok, $why) = Heavy::Log::quick_allowed('claude:a');
    ok($ok, '5 quick runs in the last hour (30 older ones do not count): allowed');
    ($ok, $why) = Heavy::Log::quick_allowed('claude:b');
    ok(!$ok, '21 quick runs in an hour: refused');
    like($why, qr/21 quick runs in the last hour.*20/, '... and says why');
    ($ok) = Heavy::Log::quick_allowed('claude:c');
    ok($ok, '3 misuses: allowed');
    ($ok, $why) = Heavy::Log::quick_allowed('claude:d');
    ok(!$ok, '4 misuses (more than 3) in an hour: refused');
    like($why, qr/4 .*not quick.*3/, '... and says why');
    ($ok) = Heavy::Log::quick_allowed('claude:nobody');
    ok($ok, 'a session with no records is allowed');
    ($ok) = Heavy::Log::quick_allowed('');
    ok($ok, 'an empty session key is allowed (nothing to count)');
    {
        local $ENV{HEAVY_QUICK_PER_HOUR} = 3;
        ok(!(Heavy::Log::quick_allowed('claude:a'))[0], 'HEAVY_QUICK_PER_HOUR sets the limit');
        local $ENV{HEAVY_QUICK_PER_HOUR} = 'x';
        ok((Heavy::Log::quick_allowed('claude:a'))[0], '... a bad value is the default');
    }
    # exactly the limit: 20 runs are allowed to be made, the 21st is refused
    open $f, '>', "$S/decisions.jsonl" or die;
    print $f $w->($now - $_, 'job.quick', 'claude:e') for 1 .. 19;
    close $f;
    ok((Heavy::Log::quick_allowed('claude:e'))[0], '19 runs made: the 20th is allowed');
    open $f, '>>', "$S/decisions.jsonl" or die; print $f $w->($now - 1, 'job.quick', 'claude:e'); close $f;
    ok(!(Heavy::Log::quick_allowed('claude:e'))[0], '20 runs made: the 21st would be more than 20, refused');
    # only the tail is read: 256 KiB
    open $f, '>', "$S/decisions.jsonl" or die;
    print $f $w->($now - 30, 'job.quick', 'claude:f') for 1 .. 30;
    print $f ("{\"t\":$now,\"ev\":\"job.end\",\"sess\":\"claude:z\",\"pad\":\"" . ('p' x 900) . "\"}\n") x 320;    # about 300 KiB after them
    close $f;
    ok((Heavy::Log::quick_allowed('claude:f'))[0], 'records older than the last 256 KiB are not counted (the cost stays small)');
    # a missing or unreadable log means nothing to count
    unlink "$S/decisions.jsonl";
    ok((Heavy::Log::quick_allowed('claude:a'))[0], 'no log: allowed');
}
done();
