# Heavy::Log: the append-only decisions log (docs/design/decisions-log.md): what heavy and the guard decided, one JSON object
# per line, never the text of a command (only its shape and a keyed hash; Heavy::Shape). Core Perl only, and light on
# purpose: the writer loads nothing but Fcntl and Heavy::Fs (the guard's fast path appends a record without JSON::PP, POSIX
# or Time::HiRes), and bin/heavy loads it only when it has a record to write.
#
#   Heavy::Log::event('job.quick', job => $id, wall => 3.2, ...)   write one record; 1 when written, 0 when not (fail open: a
#                                                                   log that cannot be written never changes what a job does;
#                                                                   one stderr line per process says so)
#   Heavy::Log::command_fields($command, ...)                      the shape, class, rule and hash fields of a command (a
#                                                                   string or a list of words), to pass on to event()
#   Heavy::Log::quick_allowed($session)                            may this session start another `heavy --quick` (section 5.4)
#   Heavy::Log::generations('decisions')                           the files of one log, oldest first (for readers)
#
# Writing (section 4): one syswrite of one record, under 4 KiB, to a file opened O_APPEND: records of concurrent writers do not
# mix. The state directory is 0700 and its files 0600 whatever the umask. Above HEAVY_LOG_MAX (8 MiB; 16 MiB for calls.jsonl)
# the file rotates, under a non-blocking flock on rotate.lock: .2 -> .3, .1 -> .2, file -> .1, four generations in all.
package Heavy::Log;
use strict;
use warnings;
use Fcntl qw(O_WRONLY O_RDWR O_RDONLY O_APPEND O_CREAT O_EXCL O_NOFOLLOW O_NONBLOCK LOCK_EX LOCK_NB LOCK_UN);
use Heavy::Fs;

our $MAX_RECORD = 4096;
my %FILE = (decisions => 'decisions.jsonl', calls => 'calls.jsonl');
my %MAX  = (decisions => 8 * 1048576, calls => 16 * 1048576);

# Every field a record can hold, with its type: n number, s string (with the most bytes it keeps), b boolean, a list of strings.
# The order is the order they are written in. A field not in this list is dropped, so no free text gets into the log by
# accident; later phases add what their events carry.
my @FIELDS = (
    # common (section 2)
    [t => 'n'], [ev => 's'], [v => 'n'], [sess => 's'], [pid => 'n'], [job => 's'], [cwd => 's'],
    # the command (section 5)
    [prog => 's'], [sub => 's'], [flags => 'a'], [argc => 'n'], [shape => 's'], [ncmd => 'n'], [class => 's'], [rule => 's'], [h => 's'], [hi => 's'], [cmd => 's'],
    # event-specific, flat
    [width => 'n'], [mem => 'n'], [limit => 'n'], [rc => 'n'], [wall => 'n'], [cpu => 'n'], [peak_rss => 'n'],
    [cores_avg => 'n'], [cores_p90 => 'n'], [throttled_s => 'n'], [why => 's'], [leftovers => 'n'], [measured => 'b'], [enforce => 's'], [duty => 'n'],
    [waited => 'n'], [units => 'n'], [agent => 's'], [tool_use_id => 's'], [mode => 's'], [prev => 's'], [dur_ms => 'n'], [dur => 'n'],
    [overrides => 'a'], [power => 's'], [battery_pct => 'n'], [low_power => 'b'], [rank => 'n'], [cores => 'n'], [action => 's'],
    [state => 's'], [signal => 's'], [pre => 'b'], [suggestion_shape => 's'], [stage => 's'], [error => 's'], [agent_type => 's'],
    [nested => 'b'], [gate => 's'], [load => 'n'], [mem_used => 'n'], [pressure => 's'], [swapout_rate => 'n'], [thermal => 's'], [units_used => 'n'],
    [waiting => 'n'], [busy => 'b'], [busy_why => 's'], [decision => 's'], [held_s => 'n'], [source => 's'], [lease => 's'], [pool => 'n'],
    [outer => 'n'], [reason => 's'], [until => 'n'], [ids => 'a'], [project => 's'], [path => 's'], [sha => 's'],
    [advice => 'a'], [bg => 'b'], [passed => 'n'],
);
my %TYPE  = map { $_->[0] => $_->[1] } @FIELDS;
my @ORDER = map { $_->[0] } @FIELDS;
my %CUT   = (why => 1024, error => 1024, cmd => 512, shape => 300, path => 300);    # the most characters a text field keeps (default 200)
my @COMMON  = qw(t ev v sess pid job cwd);
my @COMMAND = qw(prog sub flags argc shape ncmd class rule h hi cmd);

# The events (section 3): the log each goes to, whether it carries command fields, and its own fields. Later phases add their
# own rows (job.* lifecycle events, held.*, probes ...) when their emitters exist.
our %EVENTS;
{
    # What the guard (docs/design/guard-hook.md) records of a call: reason is the code of the rule that decided (heavy, install,
    # service, service-foreground, quick-nolimit, quick-width, quick-rate, override, self-trust, self-guard), advice the codes of what a
    # passed call could do better (width, workers), width and limit what the guard would reserve (or the call declared), bg
    # whether the call ran in the background.
    my $guard = [qw(tool_use_id agent_type reason advice overrides width limit bg dur_ms)];
    my %e = (
        'guard.pass' => [1, @$guard], 'guard.would_deny' => [1, @$guard, 'suggestion_shape'], 'guard.deny' => [1, @$guard, 'suggestion_shape'],
        'guard.rewrite' => [1, @$guard], 'guard.rewrite_denied' => [1, @$guard], 'guard.mode' => [0, qw(mode prev why)],
        'guard.error' => [0, qw(stage error tool_use_id)],
        'launch' => [0, qw(agent_type nested load mem_used pressure swapout_rate thermal power battery_pct low_power units_used waiting busy busy_why)],
        'gate.launch' => [0, qw(decision held_s why agent_type)],
        # a change of the machine between calm and busy (heavy-v2.md, decisions-log.md section 3): the gate that holds (or held), why, the
        # probe values (mem_used is a percentage of the memory), the power state and the units a job may take; calm adds how long it was busy
        'gate.busy' => [0, qw(gate why load mem_used pressure swapout_rate thermal power battery_pct low_power units)],
        'gate.calm' => [0, qw(gate why load mem_used pressure swapout_rate thermal power battery_pct low_power units waited)],
        'probe.error' => [0, qw(source error)], 'probe.mismatch' => [0, qw(source error)],
        'job.queued' => [1, qw(width mem limit rank overrides)], 'job.wait' => [0, qw(why waited power battery_pct low_power)],
        'job.start' => [0, qw(waited passed units mem enforce power battery_pct low_power)], 'job.overrun' => [0, qw(cores width action)],
        'job.throttle' => [0, qw(state duty cores)],
        'job.end' => [1, qw(rc wall cpu cores_avg cores_p90 throttled_s leftovers measured peak_rss signal why)],
        'job.timeout' => [0, qw(limit throttled_s)], 'job.giveup' => [0, qw(waited passed why)],
        'job.quick' => [1, qw(limit rc wall cpu cores_avg enforce leftovers overrides)],
        'quick.misuse' => [1, qw(limit rc wall cpu cores_avg why)],
        'held.nested' => [0, qw(lease pool width waited)], 'held.forged' => [0, qw(outer reason)], 'held.legacy' => [0, qw(outer reason)],
        'held.giveup' => [0, qw(lease pool waited)], 'res.exceeded' => [0, qw(mem peak_rss)], 'res.killed' => [0, qw(mem peak_rss)],
        'urgent.set' => [0, 'until'], 'urgent.off' => [0],
        'container.detached' => [0, qw(ids project)], 'container.stopped' => [0, qw(ids project)],
        'trust.add' => [0, qw(path sha)], 'trust.invalid' => [0, qw(path sha)], 'report.summary' => [0],
        'log.mode' => [0, qw(mode prev)],
        'call.start' => [0, qw(tool_use_id agent_type pre prog), file => 'calls'], 'call.end' => [1, qw(tool_use_id dur rc), file => 'calls'],
    );
    for my $ev (keys %e) {
        my ($cmd, @f) = @{ $e{$ev} };
        my %o = (file => 'decisions');
        %o = (%o, splice(@f, -2)) if @f >= 2 && $f[-2] eq 'file';
        $EVENTS{$ev} = { %o, cmd => $cmd, fields => [@f] };
    }
}

my ($warned, %ready, $key_cache);
sub reset { ($warned, %ready, $key_cache) = (); }    # the tests move the state directory between cases

sub field_order { return @ORDER }

sub state_dir { return Heavy::Fs::state_dir() }

# The largest size of one file of this log, in bytes: HEAVY_LOG_MAX (a number, with K or M) for both, or the default.
sub max_size {
    my ($which) = @_;
    my ($n, $u) = ($ENV{HEAVY_LOG_MAX} // '') =~ /^([1-9]\d*)([KkMm]?)\z/;
    return $MAX{$which} unless defined $n;
    return $n * ($u =~ /k/i ? 1024 : $u =~ /m/i ? 1048576 : 1);
}

# The files of one log that exist, the oldest first: .3, .2, .1 and the current one.
sub generation_paths {
    my ($which) = @_;
    my $f = state_dir() . '/' . $FILE{$which};
    return ("$f.3", "$f.2", "$f.1", $f);
}
sub generations { return grep { -f $_ } generation_paths(@_) }

# The session key (heavy-v2.md 4.4): claude:<id>, else tty:<name> for a person in a terminal, else none.
sub session_key {
    my $id = $ENV{CLAUDE_CODE_SESSION_ID} // '';
    return "claude:$id" if $id =~ /^[\w-]{1,100}\z/;
    if (-t STDIN) {
        require POSIX;
        my $tty = POSIX::ttyname(0);
        return 'tty:' . $tty =~ s{^/dev/}{}r if defined $tty && $tty =~ m{^/dev/[\w./-]{1,60}\z};
    }
    return 'none';
}

# --- writing ---------------------------------------------------------------------------------------------------------------
sub warn_once {
    my ($why, $what) = @_;
    $what //= 'records are dropped';
    $why =~ s/\s+/ /g;
    $why =~ s/ at \S+ line \d+\.?\s*\z//;
    warn "heavy: log: $why ($what; the job is not affected)\n" unless $warned++;
}

sub event {
    my ($ev, %f) = @_;
    my $ok = eval { write_event($ev, %f); 1 };
    warn_once($@ || 'unknown error') unless $ok;
    return $ok ? 1 : 0;
}

sub test_now { return Heavy::Fs::test_now() }    # the clock a test sets (Heavy::Fs), so that fixture logs have the times the test wants

sub write_event {
    my ($ev, %f) = @_;
    my $def = $EVENTS{$ev} or die "no such event: $ev\n";
    my %ok = map { $_ => 1 } @COMMON, @{ $def->{fields} }, ($def->{cmd} ? grep({ $_ ne 'cmd' } @COMMAND) : ());
    $ok{cmd} = 1 if delete $f{redacted} && $def->{cmd};    # Heavy::Shape sets it, only in redacted mode (section 5)
    delete $f{redacted};
    delete $f{$_} for grep { !$ok{$_} } keys %f;
    my $tn = test_now();
    $f{t}    = !exists $f{t} ? (defined $tn ? $tn : defined &Time::HiRes::time ? sprintf('%.3f', Time::HiRes::time()) : time) : $f{t};
    $f{ev}   = $ev;
    $f{v}    = 2;
    $f{sess} //= session_key();
    $f{pid}  = $$;
    $f{cwd}  = home_as_tilde(defined $f{cwd} ? $f{cwd} : here());
    append($def->{file}, encode(\%f));
}

sub here {
    my $pwd = $ENV{PWD};
    if (defined $pwd) {    # the shell's own idea of where it is, when it is where it says (two stats beat loading Cwd)
        my @a = stat '.';
        my @b = stat $pwd;
        return $pwd if @a && @b && $a[0] == $b[0] && $a[1] == $b[1];
    }
    require Cwd;
    return Cwd::getcwd() // '?';
}
sub home_as_tilde {
    my ($d) = @_;
    my $h = $ENV{HOME};
    return $d unless defined $h && length $h && $h ne '/';
    return $d eq $h ? '~' : substr($d, 0, length($h) + 1) eq "$h/" ? '~' . substr($d, length $h) : $d;
}

# One line of JSON, ASCII only, at most $MAX_RECORD bytes with its newline. What does not fit goes in this order: the flags, then
# the lists (halved until they fit), then the text fields (the longest first, halved). The time, event, session and pid stay.
sub encode {
    my ($f) = @_;
    my $line = json($f);
    return $line if length $line <= $MAX_RECORD - 1;
    delete $f->{flags};
    $line = json($f);
    while (length $line > $MAX_RECORD - 1) {
        my ($long) = sort { @{ $f->{$b} } <=> @{ $f->{$a} } } grep { ref $f->{$_} eq 'ARRAY' && @{ $f->{$_} } } keys %$f;
        last unless defined $long;
        splice @{ $f->{$long} }, int(@{ $f->{$long} } / 2);
        delete $f->{$long} unless @{ $f->{$long} };
        $line = json($f);
    }
    while (length $line > $MAX_RECORD - 1) {
        my ($long) = sort { length($f->{$b}) <=> length($f->{$a}) } grep { defined $f->{$_} && !ref $f->{$_} && $TYPE{$_} eq 's' && $_ ne 'ev' && $_ ne 'sess' } keys %$f;
        last unless defined $long && length $f->{$long};
        $f->{$long} = substr($f->{$long}, 0, int(length($f->{$long}) / 2));
        $line = json($f);
    }
    if (length $line > $MAX_RECORD - 1) { delete $f->{$_} for grep { !/^(?:t|ev|v|sess|pid)\z/ } keys %$f; $line = json($f) }
    return $line;
}

sub json {
    my ($f) = @_;
    my @out;
    for my $k (@ORDER) {
        next unless defined $f->{$k};
        my $type = $TYPE{$k};
        my $v = $f->{$k};
        if ($type eq 'n') { next unless $v =~ /^-?\d+(?:\.\d+)?\z/; push @out, qq("$k":) . ($v + 0) }
        elsif ($type eq 'b') { push @out, qq("$k":) . ($v ? 'true' : 'false') }
        elsif ($type eq 'a') { push @out, qq("$k":[) . join(',', map { str($_, 64) } @{ ref $v ? $v : [$v] }) . ']' }
        else { push @out, qq("$k":) . str($v, $CUT{$k} // 200) }
    }
    return '{' . join(',', @out) . '}';
}

# A JSON string, plain ASCII: control characters, quotes, backslashes and every non-ASCII character escaped; bytes that are not
# UTF-8 are taken as Latin-1. Cut to $max characters first.
sub str {
    my ($s, $max) = @_;
    $s = "$s";
    utf8::decode($s);    # a failed decode leaves the bytes, which then stand for themselves
    $s = substr($s, 0, $max) if length $s > $max;
    $s =~ s{(["\\])}{\\$1}g;
    $s =~ s{([^\x20-\x7e])}{ my $c = ord $1; $c > 0xffff ? sprintf('\\u%04x\\u%04x', 0xd7c0 + ($c >> 10), 0xdc00 + ($c & 0x3ff)) : sprintf('\\u%04x', $c) }ge;
    return qq("$s");
}

sub ensure_dir {
    my ($dir) = @_;
    return if $ready{$dir};
    unless (-d $dir) {
        my $old = umask 077;
        my $path = '';
        for my $part (grep { length } split m{/+}, $dir) {
            $path .= "/$part";
            next if -d $path;
            mkdir $path, 0700 or do { my $e = "$!"; umask $old; die "cannot create $path: $e\n" unless -d $path };
        }
        umask $old;
    }
    my @st = stat $dir or die "cannot read $dir: $!\n";
    die "$dir is not a directory\n" unless -d _;
    die "$dir is not ours\n" unless $st[4] == $<;
    Heavy::Fs::tighten($dir, 0700);
    $ready{$dir} = 1;
}

# Open for appending (read and write, so that the end of the file can be looked at; O_APPEND puts every write at the end all
# the same): a symbolic link is refused, and what is not a regular file (a FIFO would block a writer, a device ...).
sub open_log {
    my ($path) = @_;
    my $old = umask 077;
    my $ok = sysopen(my $fh, $path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0600);
    my $err = "$!";
    umask $old;
    die "cannot open $path: $err\n" unless $ok;
    unless (-f $fh && (stat _)[4] == $<) { close $fh; die "$path is not a regular file of ours\n" }
    Heavy::Fs::tighten($path, 0600);
    return $fh;
}

sub append {
    my ($which, $line) = @_;
    my $dir = state_dir();
    ensure_dir($dir);
    my $path = "$dir/$FILE{$which}";
    rotate($path, $which);
    my $fh = open_log($path);
    # A record cut short by an earlier crash leaves a line without its newline: this record must not join it, so it starts
    # with a newline of its own (the same write). A reader skips the empty line a race can leave.
    $line = "\n$line" if torn($fh);
    $line .= "\n";
    my $n = syswrite($fh, $line);
    my $err = "$!";
    close $fh;
    die "cannot write $path: $err\n" unless defined $n;
    die "short write to $path ($n of " . length($line) . " bytes)\n" if $n != length $line;
}

sub torn {
    my ($fh) = @_;
    my $size = -s $fh or return 0;
    sysseek($fh, $size - 1, 0) or return 0;
    my $last;
    return (sysread($fh, $last, 1) // 0) == 1 && $last ne "\n" ? 1 : 0;
}

# Rotate when the file is above its maximum; whoever gets rotate.lock does it, the others write on.
sub rotate {
    my ($path, $which) = @_;
    my $size = (stat $path)[7] // return;
    return if $size <= max_size($which);
    my $lock = state_dir() . '/rotate.lock';
    my $old = umask 077;
    my $ok = sysopen(my $lf, $lock, O_WRONLY | O_CREAT | O_NOFOLLOW, 0600);
    umask $old;
    return unless $ok;
    if (flock($lf, LOCK_EX | LOCK_NB)) {
        $size = (stat $path)[7] // 0;    # someone may have rotated it meanwhile
        if ($size > max_size($which)) {
            rename "$path.2", "$path.3";
            rename "$path.1", "$path.2";
            rename $path, "$path.1";
        }
        flock($lf, LOCK_UN);
    }
    close $lf;
}

# --- the keyed hash ---------------------------------------------------------------------------------------------------------
# 32 random bytes in the state directory, made on first use. A key of another length is left as it is (replacing it would
# start new groups without a word) and gives no hash.
sub key {
    my (%o) = @_;
    return $key_cache if defined $key_cache;
    my $dir = state_dir();
    my $kf = "$dir/key";
    unless ($o{create} // 1) { return $key_cache = read_key($kf) }    # a reader makes no state
    ensure_dir($dir);
    my $k = read_key($kf);
    unless (defined $k) {
        # made under a temporary name, then linked in: whoever loses the race finds the winner's complete key
        my $tmp = "$dir/.key.$$";
        my $old = umask 077;
        my $ok = sysopen(my $w, $tmp, O_WRONLY | O_CREAT | O_EXCL, 0600);
        umask $old;
        die "cannot create the key: $!\n" unless $ok;
        open(my $r, '<', '/dev/urandom') or die "cannot read /dev/urandom: $!\n";
        binmode $r;
        read($r, my $rand, 32) == 32 or die "cannot read /dev/urandom\n";
        close $r;
        syswrite($w, $rand) == 32 or die "cannot write the key: $!\n";
        close $w;
        link $tmp, $kf;
        unlink $tmp;
        $k = read_key($kf) // die "cannot read the key file $kf\n";
    }
    return $key_cache = $k;
}
# The key, undef when there is no key file, and an error when there is one that is not ours or not 32 bytes.
sub read_key {
    my ($kf) = @_;
    sysopen(my $h, $kf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or do { return undef if $!{ENOENT}; die "cannot read $kf: $!\n" };
    die "$kf is not a regular file of ours\n" unless -f $h && (stat _)[4] == $<;
    my $n = sysread($h, my $k, 33);
    close $h;
    die "the key file $kf is not 32 bytes\n" unless defined $n && $n == 32;
    Heavy::Fs::tighten($kf, 0600);
    return $k;
}

# The first 16 hex digits of HMAC-SHA-256 of a normalised command under the key, or undef when there is no key (create => 0:
# a reader never makes the key).
sub keyed_hash {
    my ($norm, %o) = @_;
    my $k = eval { key(%o) };
    unless (defined $k) { warn_once($@ || 'no key', 'records are written without a hash') if $o{create} // 1; return undef }
    require Digest::SHA;
    utf8::encode($norm) if utf8::is_utf8($norm);
    return substr(Digest::SHA::hmac_sha256_hex($norm, $k), 0, 16);
}

# --- what is stored of a command -------------------------------------------------------------------------------------------
# Whether the opt-in `redacted` text is on: HEAVY_LOG=redacted, or `log_commands = redacted` in guard.conf (HEAVY_LOG wins,
# whatever it says). Anything else is the shape only: there is no mode that keeps the text whole.
sub redacted_mode {
    return $ENV{HEAVY_LOG} eq 'redacted' ? 1 : 0 if defined $ENV{HEAVY_LOG} && length $ENV{HEAVY_LOG};
    require Heavy::GuardConf;    # the file's one reader: its first-line, comment and damaged-file rules
    return (Heavy::GuardConf::load(Heavy::Fs::config_dir(), file_only => 1)->{log_commands} // '') eq 'redacted' ? 1 : 0;
}

# The shape, class, rule and hash fields of a command (a string or a list of words), for event(): Heavy::Shape.
sub command_fields {
    require Heavy::Shape;
    return Heavy::Shape::fields(@_);
}

# Why a `--quick` run was not quick: 'wall' (more than 30 s of wall time), 'cores' (more than 1.5 cores on average), both
# joined by a comma, or '' (heavy-v2.md 5.4). Under a second the cores figure is noise (a burst of a few hundred milliseconds
# on many cores costs the machine nothing), so it counts only from a second of wall time on. %o: wall, cores: lower limits, for tests.
sub quick_misuse {
    my ($wall, $cores, %o) = @_;
    my ($max_wall, $max_cores) = ($o{wall} // 30, $o{cores} // 1.5);
    my @why;
    push @why, 'wall' if $wall > $max_wall;
    push @why, 'cores' if $wall >= 1 && $cores > $max_cores;
    return join ',', @why;
}

# The whole seconds since the start record of a call (call.start in calls.jsonl, found by its tool_use_id in the last 1 MiB), or
# undef when there is none. The ids are Claude Code's own, so the match is on the text of the line.
sub call_duration {
    my ($id, %o) = @_;
    return undef unless defined $id && $id =~ /^[\w-]{1,100}\z/;
    my $path = state_dir() . '/' . $FILE{calls};
    sysopen(my $h, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return undef;
    return undef unless -f $h;
    my $size = -s $h;
    my $from = $size > 1048576 ? $size - 1048576 : 0;
    sysseek($h, $from, 0);
    my ($buf, $got) = ('', 0);
    while ($got < 1048576 && (my $n = sysread($h, $buf, 65536, length $buf))) { $got += $n }
    close $h;
    my $needle = qq("tool_use_id":) . str($id, 100);
    my $at = rindex($buf, $needle);
    while ($at >= 0) {
        my $s = rindex($buf, "\n", $at) + 1;
        my $e = index($buf, "\n", $at);
        my $line = substr($buf, $s, ($e < 0 ? length $buf : $e) - $s);
        if ($line =~ /^\{"t":(\d+(?:\.\d+)?),"ev":"call\.start"/) {
            my $d = ($o{now} // test_now() // time) - $1;
            return $d < 0 ? 0 : int($d);
        }
        $at = $at > 0 ? rindex($buf, $needle, $at - 1) : -1;
    }
    return undef;
}

# --- the --quick rate limit (heavy-v2.md 5.4) --------------------------------------------------------------------------------
# More than HEAVY_QUICK_PER_HOUR (20) quick runs, or more than 3 quick.misuse, from one session within an hour: no more
# `heavy --quick` for it. Counted from the last 256 KiB of decisions.jsonl, which is all the guard reads for it. Returns
# (1) or (0, the reason). The run that would be asked for counts: with 20 runs made, the 21st is refused.
sub quick_allowed {
    my ($session, %o) = @_;
    return 1 unless defined $session && length $session;
    my $per = ($ENV{HEAVY_QUICK_PER_HOUR} // '') =~ /^([1-9]\d*)\z/ ? $1 : 20;
    my $now = $o{now} // time;
    my $path = state_dir() . '/' . $FILE{decisions};
    sysopen(my $h, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return 1;
    return 1 unless -f $h;
    my $size = -s $h;
    my $from = $size > 262144 ? $size - 262144 : 0;
    sysseek($h, $from, 0);
    my ($buf, $got) = ('', 0);
    while ($got < 262144 && (my $n = sysread($h, $buf, 65536, length $buf))) { $got += $n }
    close $h;
    $buf =~ s/\A[^\n]*\n// if $from;    # the first line is cut in the middle
    my ($runs, $misuse) = (0, 0);
    my $needle = qq("sess":) . str($session, 120);
    for my $l (split /\n/, $buf) {
        next unless index($l, $needle) >= 0;
        my ($t) = $l =~ /^\{"t":(\d+)/ or next;
        next if $t < $now - 3600;
        if (index($l, '"ev":"job.quick"') >= 0) { $runs++ }
        elsif (index($l, '"ev":"quick.misuse"') >= 0) { $misuse++ }
    }
    return (0, "$runs quick runs in the last hour (the limit is $per): use the queue, heavy -w N <seconds> <command>") if $runs >= $per;
    return (0, "$misuse runs in the last hour were not quick (more than 3): use the queue, heavy -w N <seconds> <command>") if $misuse > 3;
    return 1;
}

1;
