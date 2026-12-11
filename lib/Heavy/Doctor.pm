# Heavy::Doctor: `heavy doctor`, one report that answers "is the guard actually on?" (docs/design/packaging.md section 6,
# docs/design/heavy-v2.md item 16). Read-only: it reads links, settings and logs, starts no process but the probe commands (each under a time limit), makes no connection and
# changes nothing (not even a permission). Loaded by bin/heavy only for `heavy doctor`; core Perl only.
#
#   heavy doctor [--json] [--since 24h]
#
# The checks, each ok, info (not a fault), warn or fail (both need attention), or unknown (it could not be told, and why):
#   install    the links install.sh makes: where each one points
#   plugin     is the heavy-guard plugin installed and enabled, read from Claude Code's own files (plugins/installed_plugins.json and
#              settings.json in its config directory); those files are Claude Code's, so a shape that is not the known one is "unknown"
#   guard      the mode and the settings file, and an override in the environment (HEAVY_GUARD_MODE, HEAVY_LIB)
#   log        size, generations, last write and permissions of the two logs, and the guard errors of the last 3 days
#   heartbeat  sessions that ran shell calls (read from the agent's own session transcripts, and from heavy's own records) but left
#              no guard record: the plugin is installed and the hook is not firing there. A cause is named when a settings file says so
#   probes     the machine probes (lib/Heavy/Probe.pm): which of them read, the values, which gate holds new jobs now, and the thermal
#              level cross-checked against NSProcessInfo. It reads the live machine (the commands `heavy` reads, each under a time limit),
#              compares the swap-out counter to the one in the queue's snapshot, and writes nothing: no snapshot, no gate state, no log
# Exit 0 when nothing needs attention, 1 when something does, 2 for a bad argument. Output holds codes, counts, times and
# working directories (as ~/...), never the text of a command.
package Heavy::Doctor;
use strict;
use warnings;
use Fcntl ();
use Heavy::Fs;
use Heavy::GuardConf;
use Heavy::Log;
use Heavy::LogRead;
use Heavy::Probe ();
use Heavy::Gate ();

my $ERR_DAYS = 3;
my $USAGE = "usage: heavy doctor [--json] [--since 24h]\n";
our $READING = '';    # what is being read: said when the alarm ends the doctor
my $TAIL = 8 * 1048576;    # of a session transcript, only the last 8 MiB is read: the window is the recent past

sub main {
    my ($args, %o) = @_;
    my ($out, $err) = ($o{out} // \*STDOUT, $o{err} // \*STDERR);
    my ($json, $since) = (0, '24h');
    my @a = @$args;
    while (@a) {
        my $s = shift @a;
        if ($s eq '--json') { $json = 1 }
        elsif ($s eq '--since' && @a) { $since = shift @a }
        elsif ($s =~ /^--since=(.+)\z/) { $since = $1 }
        else { print $err "heavy doctor: unexpected argument $s\n$USAGE"; return 2 }
    }
    my $now = Heavy::Fs::test_now() // time;
    my $from = Heavy::LogRead::since_time($since, $now);
    unless (defined $from) { print $err "heavy doctor: --since $since: not a time (90s, 30m, 2h, 7d)\n$USAGE"; return 2 }
    my $home = $o{home} // $ENV{HOME} // '';
    my %p = (root => $o{root}, sysctl => $o{sysctl}, max_load => $o{max_load}, max_mem => $o{max_mem}, home => $home, now => $now, from => $from, claude => claude_dir($home), config => Heavy::Fs::config_dir(), state => Heavy::Fs::state_dir());
    my $secs = ($ENV{HEAVY_DOCTOR_TIMEOUT} // '') =~ /^[1-9]\d*\z/ ? $ENV{HEAVY_DOCTOR_TIMEOUT} : 20;
    my (@checks, $plugin, $guard);
    my $done = do {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm $secs;
        my $ok = eval {
            push @checks, check_install(\%p);
            $plugin = check_plugin(\%p);
            push @checks, $plugin;
            $guard = check_guard(\%p, $plugin);
            push @checks, $guard, check_log(\%p), check_heartbeat(\%p, $plugin, $guard), check_probes(\%p);
            1;
        };
        my $e = $@;
        alarm 0;
        $ok ? undef : ($e eq "timeout\n" ? "timed out after $secs s while reading " . ($READING // '?') : 'stopped by an error: ' . (($e =~ /^(.*?)(?: at \S+ line \d+.*)?\z/s)[0] =~ s/\s+/ /gr));
    };
    if (defined $done) {    # what is known so far, and why the rest is not
        $done = Heavy::Fs::printable($done);
        $_->{text} = Heavy::Fs::printable($_->{text}) for @checks;
        if ($json) {
            require JSON::PP;
            print $out JSON::PP->new->utf8->canonical->pretty->encode({ ok => JSON::PP::false(), error => $done, state_dir => tilde($p{state}), checks => [map { { id => $_->{id}, status => $_->{status}, text => $_->{text} } } @checks] });
        }
        else { printf $out "  %-7s %-10s %s\n", "[$_->{status}]", $_->{id}, $_->{text} for @checks }
        print $err "heavy doctor: $done\n";
        return 1;
    }
    my $attention = grep { $_->{status} eq 'warn' || $_->{status} eq 'fail' } @checks;
    # Every line that holds a name from a file of somebody else's is one printable line.
    for my $c (@checks) { $c->{text} = Heavy::Fs::printable($c->{text}); $c->{more} = [map { Heavy::Fs::printable($_) } @{ $c->{more} }] if $c->{more} }
    my ($on, $why_off) = (1);
    my $gl = $checks[0]{links}{'heavy-guard'} // '';
    if ($gl eq 'missing' || $gl eq 'broken') { $on = 0; $why_off = 'heavy-guard is not linked: the hook has nothing to run' }
    elsif ($gl eq 'not-executable') { $on = 0; $why_off = 'heavy-guard is not executable: the hook has nothing to run' }
    elsif ($guard->{off_by}) { $on = 0; $why_off = $guard->{off_by} eq 'env' ? "HEAVY_GUARD_MODE=off is set in this environment" : 'guard.conf says mode off' }
    elsif ($plugin->{broken}) { $on = 0; $why_off = "the plugin's hook script is missing or not executable" }
    elsif (!$plugin->{installed}) { $on = 0; $why_off = 'the plugin is not installed' }
    elsif (!$plugin->{enabled} && $plugin->{status} eq 'unknown') { $on = undef }
    elsif (!$plugin->{enabled}) { $on = 0; $why_off = 'the plugin is disabled' }
    my $verdict = !defined $on ? 'the guard is not confirmed on: whether the plugin is enabled could not be read (see plugin)' : $on ? "the guard is ON ($guard->{mode} mode)" : "the guard is OFF: $why_off";
    if ($json) {
        require JSON::PP;
        my @c = map { my %c = %$_; { id => delete $c{id}, status => delete $c{status}, text => delete $c{text}, %{ _plain(\%c) } } } @checks;
        print $out JSON::PP->new->utf8->canonical->pretty->encode({ ok => $attention ? JSON::PP::false() : JSON::PP::true(), guard_on => $on ? JSON::PP::true() : JSON::PP::false(), (defined $on ? () : (guard_on_known => JSON::PP::false())),
            verdict => $verdict, state_dir => tilde($p{state}), checks => \@c });
    }
    else {
        print $out "heavy doctor: $verdict\n";
        for my $c (@checks) { printf $out "  %-7s %-10s %s\n", "[$c->{status}]", $c->{id}, $c->{text}; print $out "            $_\n" for @{ $c->{more} // [] } }
        print $out $attention ? "needs attention: $attention of " . @checks . " checks\n" : "nothing needs attention\n";
    }
    return $attention ? 1 : 0;
}

# What goes to --json besides id, status and text: the plain data fields of a check (not the lines meant for the terminal).
sub _plain {
    my ($c) = @_;
    my %o;
    for my $k (keys %$c) { next if $k eq 'more'; $o{$k} = $c->{$k} if !ref $c->{$k} || ref $c->{$k} eq 'ARRAY' || ref $c->{$k} eq 'HASH' }
    $o{detail} = $c->{more} if $c->{more};
    return \%o;
}

sub claude_dir {
    my ($home) = @_;
    return $ENV{CLAUDE_CONFIG_DIR} if defined $ENV{CLAUDE_CONFIG_DIR} && length $ENV{CLAUDE_CONFIG_DIR};
    return "$home/.claude";
}

# A path as ~/... when under HOME, and as one printable line (a name from a transcript or a settings file can hold anything).
sub tilde { my ($p) = @_; return Heavy::Fs::printable(Heavy::Log::home_as_tilde($p)) }

sub ago {
    my ($now, $t) = @_;
    my $d = $now - $t;
    return 'just now' if $d < 90;
    return int($d / 60) . ' min ago' if $d < 5400;
    return int($d / 3600) . ' h ago' if $d < 172800;
    return int($d / 86400) . ' d ago';
}

sub size_text {
    my ($n) = @_;
    return $n < 1024 ? "$n B" : $n < 1048576 ? sprintf('%.1f KiB', $n / 1024) : sprintf('%.1f MiB', $n / 1048576);
}

sub read_json {
    my ($path) = @_;
    $READING = $path;
    sleep 30 if $ENV{HEAVY_TEST} && $ENV{HEAVY_DOCTOR_HANG};    # a test of the alarm below
    my ($t, $why) = Heavy::Fs::slurp($path, 4 * 1048576);
    return (undef, $why) unless defined $t;
    return (undef, 'it is empty') unless length $t;
    require JSON::PP;
    my $j = eval { JSON::PP->new->decode($t) };
    return (undef, 'it is not valid JSON') unless defined $j;
    return ($j, undef);
}

# --- install ------------------------------------------------------------------------------------------------------------------
# A link that is ours: it says the path we would write, or it leads to the same file (a checkout reached through a symlinked path, a
# HOME that is a symlink). install.sh --check holds the same rule.
sub same_link {
    my ($dst, $src) = @_;
    return 1 if readlink($dst) eq $src;
    require Cwd;
    my ($a, $b) = (Cwd::abs_path($dst), Cwd::abs_path($src));
    return defined $a && defined $b && $a eq $b ? 1 : 0;
}

sub check_install {
    my ($p) = @_;
    my ($root, $home) = @$p{qw(root home)};
    my @items = ((map { ["$home/.local/bin/$_", "$root/bin/$_", $_] } qw(heavy heavy-guard mine awake)),
                 ["$home/.claude/hooks/junk-identity-guard.sh", "$root/hooks/junk-identity-guard.sh", 'hook'],
                 (map { ["$home/.claude/agents/$_", "$root/agents/$_", "agent $_"] } qw(implementer.md reviewer.md)));
    my (@more, %state);
    for my $i (@items) {
        my ($dst, $src, $name) = @$i;
        my $s = -l $dst ? (!-e $dst ? 'broken' : same_link($dst, $src) ? 'ok' : 'differs') : -e $dst ? 'differs' : 'missing';
        $s = 'not-executable' if $s eq 'ok' && $name !~ /^agent/ && !-x $dst;
        $state{$name} = $s;
        push @more, sprintf('%-9s %s%s', $s, tilde($dst), ($s eq 'differs' || $s eq 'broken') ? (-l $dst ? ' -> ' . tilde(readlink $dst) : ' (a file or directory that is not our link)') : '') unless $s eq 'ok';
    }
    my $core = grep { $state{$_} ne 'ok' } qw(heavy heavy-guard);
    my $rest = grep { $state{$_} ne 'ok' } grep { $_ ne 'heavy' && $_ ne 'heavy-guard' } keys %state;
    my $n_ok = grep { $_ eq 'ok' } values %state;
    my $status = $core ? 'fail' : $rest ? 'warn' : 'ok';
    my $text = $status eq 'ok' ? "all " . @items . " links point into this checkout" : "$n_ok of " . @items . " links point into this checkout; run ./install.sh in it";
    $text .= ' (heavy-guard is not linked: the hook has nothing to run)' if $state{'heavy-guard'} ne 'ok';
    return { id => 'install', status => $status, text => $text, root => tilde($root), links => \%state, ($status eq 'ok' ? () : (more => \@more)) };
}

# --- plugin -------------------------------------------------------------------------------------------------------------------
sub check_plugin {
    my ($p) = @_;
    my $dir = $p->{claude};
    my %r = (id => 'plugin', installed => 0, enabled => 0);
    unless (-d $dir) { return { %r, status => 'unknown', text => 'unknown: Claude Code has no configuration directory at ' . tilde($dir, $p->{home}) . ' (CLAUDE_CONFIG_DIR sets it)' } }
    my ($inst, $why) = read_json("$dir/plugins/installed_plugins.json");
    unless ($inst) {
        return { %r, status => 'info', text => 'not installed (opt-in; see the README): Claude Code has no plugins file yet' } if $why eq 'it is not there';
        return { %r, status => 'unknown', text => "unknown: plugins/installed_plugins.json: $why" };
    }
    my $plugins = ref $inst eq 'HASH' ? $inst->{plugins} : undef;
    return { %r, status => 'unknown', text => 'unknown: plugins/installed_plugins.json has a shape this doctor does not know (version ' . (ref $inst eq 'HASH' && defined $inst->{version} ? $inst->{version} : '?') . ')' }
        unless ref $plugins eq 'HASH';
    my ($id) = sort grep { /^heavy-guard\@/ } keys %$plugins;
    return { %r, status => 'info', text => 'not installed (opt-in): `claude plugin marketplace add <this checkout>` and `claude plugin install heavy-guard@machine-tools`' } unless defined $id;
    my $entry = ref $plugins->{$id} eq 'ARRAY' ? $plugins->{$id}[0] : undef;
    return { %r, status => 'unknown', text => "unknown: the entry for $id has a shape this doctor does not know" } unless ref $entry eq 'HASH';
    my ($set, $swhy) = read_json("$dir/settings.json");
    my $flag = ref $set eq 'HASH' && ref $set->{enabledPlugins} eq 'HASH' ? $set->{enabledPlugins}{$id} : undef;
    $flag = truthy($flag) ? 1 : 0 if defined $flag;
    $r{installed} = 1;
    $r{id_full} = $id;
    $r{version} = $entry->{version} if defined $entry->{version} && !ref $entry->{version};
    $r{scope} = $entry->{scope} if defined $entry->{scope} && !ref $entry->{scope};
    return { %r, id => 'plugin', status => 'unknown', text => "unknown: $id is installed, but settings.json does not say whether it is enabled" . (defined $swhy ? " (settings.json: $swhy)" : '') }
        unless defined $flag;
    if (!$flag) {
        return { %r, status => 'warn', text => "$id is installed but disabled: no hook runs (`claude plugin enable $id`, then a new session)" };
    }
    $r{enabled} = 1;
    # The cache copy is a snapshot (a plugin from a directory marketplace is copied too): its version against this checkout's
    my $path = $entry->{installPath};
    my $shim = defined $path && !ref $path ? "$path/hooks/run-guard" : undef;
    if (!defined $shim || !-x $shim) {
        $r{broken} = 1;
        return { %r, status => 'fail', text => "$id is enabled but its hook script is missing or not executable" . (defined $shim ? ': ' . tilde($shim) : '') };
    }
    # the folder Claude Code reads the plugin from (readFromFolder, when it records one) or this checkout's plugin/
    my $folder = defined $entry->{readFromFolder} && !ref $entry->{readFromFolder} && -d $entry->{readFromFolder} ? $entry->{readFromFolder} : "$p->{root}/plugin";
    my ($mine) = read_json("$folder/.claude-plugin/plugin.json");
    my $cv = ref $mine eq 'HASH' && !ref $mine->{version} ? $mine->{version} : undef;
    if (defined $cv && defined $r{version} && $cv ne $r{version}) {
        $r{folder_version} = $cv;
        return { %r, status => 'warn', text => Heavy::Fs::printable("$id: the installed copy is version $r{version}, " . ($folder eq "$p->{root}/plugin" ? 'this checkout has' : tilde($folder) . ' has') . " $cv; " .
            'whether a session loads the installed copy or the folder depends on this Claude Code version (`claude plugin list --json` shows both, as installPath and readFromFolder)') };
    }
    return { %r, status => 'ok', text => "$id " . ($r{version} // '') . ' is installed and enabled (' . ($r{scope} // 'user') . ' scope); a session started before this has not loaded it' };
}

# --- guard: mode, settings file, environment ---------------------------------------------------------------------------------
sub check_guard {
    my ($p, $plugin) = @_;
    my $conf = "$p->{config}/guard.conf";
    my $fc = Heavy::GuardConf::load($p->{config}, file_only => 1);
    my $file = $fc->{mode};
    my $eff = Heavy::GuardConf::load($p->{config})->{mode};
    my ($status, @why) = ('ok');
    my $exists = -e "$p->{config}/guard.conf";
    if (my $pr = $fc->{problem}) {
        $status = 'warn';
        push @why, $pr eq 'unknown mode word' ? "guard.conf has mode '" . Heavy::Fs::printable(substr($fc->{bad_mode}, 0, 30)) . "', which is not observe, enforce or off (treated as observe)"
            : $pr eq 'unreadable mode line' ? 'guard.conf has a mode line the guard cannot read (treated as observe)'
            : $pr eq 'cannot be read' ? 'guard.conf cannot be read (treated as observe)'
            : 'guard.conf is not a small text file (treated as observe)';
    }
    my $env_mode = defined $ENV{HEAVY_GUARD_MODE} && length $ENV{HEAVY_GUARD_MODE} ? $ENV{HEAVY_GUARD_MODE} : undef;
    my $env_lib = defined $ENV{HEAVY_LIB} && length $ENV{HEAVY_LIB} ? 1 : 0;
    my $env_bin = defined $ENV{HEAVY_GUARD_BIN} && length $ENV{HEAVY_GUARD_BIN} ? 1 : 0;
    push @why, 'HEAVY_GUARD_MODE is set in this environment' . ($eff ne $file ? " and overrides the file ($file) with $eff" : '') . ': a process that inherits it runs the guard in that mode' if defined $env_mode;
    push @why, 'HEAVY_LIB is set in this environment: the guard of a process that inherits it loads another tree of modules' if $env_lib;
    push @why, 'HEAVY_GUARD_BIN is set in this environment: the plugin\'s hook of a process that inherits it runs another guard than ~/.local/bin/heavy-guard' if $env_bin;
    $status = 'warn' if @why;
    my $off_by = $eff ne 'off' ? undef : $file eq 'off' ? 'file' : 'env';
    my $changed;
    if ($eff eq 'off' || $file eq 'off') {
        $status = 'warn';
        require Heavy::GuardReport;
        Heavy::GuardReport::scan('decisions', $p->{now} - 14 * 86400, ['"ev":"guard.mode"'], sub { my ($r) = @_; $changed //= $r if ($r->{mode} // '') eq 'off'; 1 });
        unshift @why, 'the guard does nothing and records nothing' . ($file ne 'off' ? '' : defined $changed ? ', switched ' . ago($p->{now}, $changed->{t}) : ', with no `heavy guard off` record in the last 14 days (the file was edited by hand?)');
    }
    my $text = "mode $eff" . ($exists ? '' : ' (default; no guard.conf)');
    $text .= '; ' . join('; ', @why) if @why;
    return { id => 'guard', status => $status, text => $text, mode => $eff, file_mode => $file, off_by => $off_by, settings_file => $exists ? 1 : 0, env_mode => $env_mode, env_lib => $env_lib, env_bin => $env_bin };
}

# --- the logs -------------------------------------------------------------------------------------------------------------------
sub check_log {
    my ($p) = @_;
    my $dir = $p->{state};
    my ($status, @more, %j) = ('ok');
    unless (-d $dir) {
        return { id => 'log', status => 'info', text => 'no state directory yet (' . tilde($dir) . '): nothing has been recorded', state_dir => tilde($dir) };
    }
    my @st = stat $dir;
    my $perm = $st[2] & 07777;
    my @bad;
    if ($st[4] == $< && $perm != 0700) { push @bad, sprintf('the state directory is mode %04o, should be 0700', $perm) }
    unless (-w $dir && -x $dir) { push @bad, 'the state directory is not writable: log records are dropped'; $status = 'fail' }
    my @summary;
    for my $which (qw(decisions calls)) {
        my @g = Heavy::Log::generations($which);
        my $size = 0;
        my $last;
        for my $f (@g) {
            my @s = stat $f;
            $size += $s[7];
            $last = $s[9] if !defined $last || $s[9] > $last;
            push @bad, sprintf('%s is mode %04o, should be 0600', (split m{/}, $f)[-1], $s[2] & 07777) if $s[4] == $< && ($s[2] & 07777) != 0600;
            if (!-w $f) { push @bad, (split m{/}, $f)[-1] . ' is not writable: records are dropped'; $status = 'fail' }
        }
        $j{$which} = { files => scalar @g, bytes => $size, last_write => $last };
        push @summary, @g ? "$which: " . @g . ' file' . (@g == 1 ? '' : 's') . ', ' . size_text($size) . ', last write ' . ago($p->{now}, $last) : "$which: no records";
    }
    # guard errors of the last days: their stage and count only (the text of an error is the log's, `heavy log --ev guard.error`)
    require Heavy::GuardReport;
    my (%stage, $last_err, $damaged);
    my $n = 0;
    Heavy::GuardReport::scan('decisions', $p->{now} - $ERR_DAYS * 86400, ['"ev":"guard.error"'], sub { my ($r) = @_; $n++; $stage{ $r->{stage} // '?' }++; $last_err //= $r->{t}; 1 }, \$damaged);
    if ($n) {
        $status = 'warn' if $status eq 'ok';
        push @bad, "$n guard error" . ($n == 1 ? '' : 's') . " in the last $ERR_DAYS days (last " . ago($p->{now}, $last_err) . '; stages ' . join(', ', map { "$_ x$stage{$_}" } map { s/[^\w.-]//gr } sort keys %stage) . '): `heavy log --ev guard.error`';
    }
    if ($damaged) { $status = 'warn' if $status eq 'ok'; push @bad, "$damaged damaged line" . ($damaged == 1 ? '' : 's') . ' in the logs' }
    $j{guard_errors} = $n;
    $j{damaged} = $damaged // 0;
    return { id => 'log', status => $status, text => join('; ', @summary) . (@bad ? '; ' . join('; ', @bad) : ''), state_dir => tilde($dir), %j };
}

# --- probes -----------------------------------------------------------------------------------------------------------------------
# The machine probes, read live (HEAVY_PROBE_FILE and the stub variables apply, as for heavy): which of them read, the figures, the
# gates that hold new jobs now. A probe that fails is a warning (its gate is off); a gate that holds is not a fault. Nothing is
# written: the snapshot is not cached, the gates' state is looked at, not changed. The thermal level is checked against
# NSProcessInfo's own (one 30 ms osascript call, under the same time limit as every probe): serious or worse there while notifyutil
# says nominal means the name notifyutil reads has changed and the thermal gate is blind (machine-probes.md section 3).
my %PROBE_LABEL = (load => 'load', pressure => 'memory pressure', memory => 'memory', swap => 'swap', thermal => 'thermal', power => 'power', lowpower => 'low power mode');
my %PROBE_OFF = (load => 'the load gate is off', pressure => 'the pressure gate is off', memory => 'the memory gate is off', swap => 'the swap gate is off',
    thermal => 'the thermal gate is off', power => 'the battery policy is off', lowpower => 'low power mode is ignored');
sub check_probes {
    my ($p) = @_;
    $READING = 'the machine probes';
    Heavy::Probe::take_env(\%ENV, $p->{sysctl});    # heavy took HEAVY_SYSCTL out of the environment, and hands it over
    my @now = Heavy::Probe::clock();
    my $dir = Heavy::Fs::queue_dir({ %ENV, HOME => $p->{home} });
    my $s = Heavy::Probe::snapshot(dir => $dir, now => \@now, force => 1, write => 0);
    my $cfg = eval { Heavy::Gate::config(units => 1, max_load => $p->{max_load}, max_mem => $p->{max_mem},    # the limits heavy itself judges by (bin/heavy)
         env => \%ENV) };
    my %r = (id => 'probes');
    unless ($cfg) { my $e = $@ =~ s/^heavy: //r =~ s/\s+\z//r; return { %r, status => 'warn', text => "a setting is not valid: $e" } }
    my $d = Heavy::Gate::decide($s, Heavy::Gate::read_state($dir), $cfg, \@now);
    my @bad = @{ $s->{errors} };
    my %bad = map { $_ => 1 } @bad;
    my @read = map { $PROBE_LABEL{$_} } grep { !$bad{$_} } qw(load pressure memory swap thermal power lowpower);
    my $text = !@bad ? join(', ', @read[0 .. $#read - 1]) . " and $read[-1] all read"
        : 'failing: ' . join(', ', map { "$_ ($PROBE_OFF{$_})" } @bad) . (@read ? '; read: ' . join(', ', @read) : '; none reads, the machine is treated as busy');
    $text .= $d->{busy} ? "; holding new jobs now: $d->{why}" : '; no gate is holding new jobs';
    my $f = sub { defined $_[0] ? $_[0] : '?' };
    my @more = (
        sprintf('load %s; memory in use %s (kernel free level %s, %s available); swap %s, swap-outs %s',
            defined $s->{load1} ? join(' ', map { $f->($s->{$_}) } qw(load1 load5 load15)) : '?',
            defined $s->{mem_pct} ? sprintf('%.1f%%', $s->{mem_pct}) : '?', defined $s->{mem_level} ? "$s->{mem_level}%" : '?',
            defined $s->{mem_available} ? sprintf('%.1f GB', $s->{mem_available} / 2**30) : '?',
            defined $s->{swap_used} ? sprintf('%.2f GB', $s->{swap_used} / 1024) : '?',
            defined $s->{swap_rate} ? "$s->{swap_rate} a second" : 'no rate (it needs two readings; the snapshot of a running heavy has one)'),
        sprintf('thermal %s; power %s%s, low power mode %s', defined $s->{thermal} ? Heavy::Probe::thermal_name($s->{thermal}) . " ($s->{thermal})" : '?',
            $f->($s->{power}), defined $s->{battery_pct} ? " $s->{battery_pct}%" : '', defined $s->{low_power} ? ($s->{low_power} ? 'on' : 'off') : '?'),
    );
    my $status = @bad ? 'warn' : 'ok';
    # the thermal cross-check, of a live reading only (a snapshot injected from a file has no machine behind it)
    my ($cross, %j);
    if ($s->{from} eq 'live' && defined $s->{thermal} && !$bad{thermal}) {
        my ($t) = Heavy::Probe::capture(Heavy::Probe::binary('osascript'), '-l', 'JavaScript', '-e', 'ObjC.import("Foundation"); $.NSProcessInfo.processInfo.thermalState');
        my ($js) = defined $t ? $t =~ /^\s*([0-3])\s*\z/ : ();
        if (!defined $js) { $cross = 'thermal cross-check: NSProcessInfo gave no answer (not a fault: notifyutil is the probe)' }
        elsif ($js >= 2 && $s->{thermal} == 0) {
            $status = 'warn';
            $cross = "thermal MISMATCH: NSProcessInfo says " . (qw(nominal fair serious critical))[$js] . " and notifyutil says nominal: the name notifyutil reads may have changed, and the thermal gate cannot see";
        }
        else { $cross = 'thermal cross-check: NSProcessInfo says ' . (qw(nominal fair serious critical))[$js] . ", notifyutil says $s->{thermal} (" . Heavy::Probe::thermal_name($s->{thermal}) . ')' }
        $j{thermal_crosscheck} = defined $js ? $js : undef;
    }
    push @more, $cross if defined $cross;
    return { %r, status => $status, text => $text, more => \@more, failing => \@bad, holding => $d->{busy} ? 1 : 0, holds => $d->{holds}, %j,
        values => { map { $_ => $s->{$_} } qw(load1 load5 load15 pressure swap_used swap_rate swapouts mem_pct mem_level mem_available thermal power battery_pct low_power) } };
}

# --- heartbeat --------------------------------------------------------------------------------------------------------------------
# Sessions with shell calls and no guard record. The evidence of shell calls is the agent's own transcript (best effort: its format is
# Claude Code's, and a transcript that cannot be read or parsed is skipped, said so) and heavy's own job records of that session.
sub check_heartbeat {
    my ($p, $plugin, $guard) = @_;
    my %r = (id => 'heartbeat');
    return { %r, status => 'info', text => 'not checked: the plugin is not installed' } unless $plugin->{installed};
    return { %r, status => 'info', text => 'not checked: the plugin is disabled' } unless $plugin->{enabled};
    return { %r, status => 'info', text => 'not checked: the guard is off' } if $guard->{mode} eq 'off';
    my ($from, $now) = @$p{qw(from now)};
    my $inst = installed_at($p);
    my $start = $from;
    $start = $inst if defined $inst && $inst > $start;
    # a log that rotated away its past cannot vouch for it
    my @cg = Heavy::Log::generations('calls');
    if (@cg) { my $t = first_time($cg[0]); $start = $t if defined $t && $t > $start && @cg > 1 }
    # who the guard has heard from since the window began
    require Heavy::GuardReport;
    my (%heard, %heavy);
    Heavy::GuardReport::scan('calls', $start, ['"ev":"call.start"'], sub { my ($r) = @_; $heard{ $r->{sess} // '' } = 1; 1 });
    Heavy::GuardReport::scan('decisions', $start, ['"ev":"guard.', '"ev":"job.', '"ev":"quick.'], sub {
        my ($r) = @_;
        my $s = $r->{sess} // '';
        if ($r->{ev} =~ /^guard\./) { $heard{$s} = 1 } else { $heavy{$s} ||= { calls => 0, cwd => $r->{cwd}, t => $r->{t} }; $heavy{$s}{calls}++ }
        1;
    });
    my %seen;    # session key => { calls, cwd, source }
    my $skipped = 0;
    my $unparsed = 0;
    my %early;    # the sessions that began before the install: out of the count whichever record shows them
    my $projects = "$p->{claude}/projects";
    for my $f (glob_transcripts($projects)) {
        my $mtime = (stat $f)[9] // 0;
        next if $mtime < $start;
        (my $id = $f) =~ s{.*/}{};
        $id =~ s/\.jsonl\z//;
        next unless $id =~ /^[\w-]{1,100}\z/;
        my $t = transcript($f, $start);
        unless ($t) { $unparsed++; next }
        next unless $t->{calls};
        if (defined $inst && defined $t->{began} && $t->{began} < $inst) { $skipped++; $early{"claude:$id"} = 1; next }
        $seen{"claude:$id"} = { calls => $t->{calls}, cwd => $t->{cwd}, source => 'transcript', last => $t->{last} };
    }
    for my $s (keys %heavy) { next unless $s =~ /^claude:/ && !$early{$s}; $seen{$s} //= { calls => $heavy{$s}{calls}, cwd => $heavy{$s}{cwd}, source => 'heavy jobs', last => $heavy{$s}{t} } }
    my @gaps = sort { $b->{last} <=> $a->{last} || $a->{sess} cmp $b->{sess} } map { { sess => $_, %{ $seen{$_} } } } grep { !$heard{$_} } keys %seen;
    my $checked = keys %seen;
    my $text = $checked ? "$checked session" . ($checked == 1 ? '' : 's') . ' with shell calls since ' . ago($now, $start) . ', ' . (@gaps ? scalar(@gaps) . ' with no guard record' : 'every one has guard records') : 'no sessions with shell calls since ' . ago($now, $start);
    $text .= "; $skipped began before the plugin was installed (not counted)" if $skipped;
    $text .= "; $unparsed transcript" . ($unparsed == 1 ? '' : 's') . ' could not be read (best effort)' if $unparsed;
    my @more;
    for my $g (@gaps[0 .. ($#gaps > 9 ? 9 : $#gaps)]) {
        $g->{cause} = cause($g->{cwd}, $p);
        push @more, "$g->{sess} ($g->{calls} shell call" . ($g->{calls} == 1 ? '' : 's') . ", $g->{source}, last " . ago($now, $g->{last}) . ') in ' . tilde($g->{cwd} // '?') . ': ' . $g->{cause};
    }
    push @more, '... and ' . (@gaps - 10) . ' more' if @gaps > 10;
    my %out = (%r, status => @gaps ? 'warn' : 'ok', text => $text . (@gaps ? ': the plugin is installed but its hook is not firing there' : ''), sessions_checked => $checked, silent_sessions => scalar @gaps,
        silent => [map { { sess => $_->{sess}, calls => $_->{calls}, cwd => tilde($_->{cwd} // '?'), source => $_->{source}, cause => $_->{cause} } } @gaps[0 .. ($#gaps > 9 ? 9 : $#gaps)]]);
    $out{more} = \@more if @more;
    return \%out;
}

sub installed_at {
    my ($p) = @_;
    my ($inst) = read_json("$p->{claude}/plugins/installed_plugins.json");
    return undef unless ref $inst eq 'HASH' && ref $inst->{plugins} eq 'HASH';
    my ($id) = sort grep { /^heavy-guard\@/ } keys %{ $inst->{plugins} };
    my $e = defined $id && ref $inst->{plugins}{$id} eq 'ARRAY' ? $inst->{plugins}{$id}[0] : undef;
    return ref $e eq 'HASH' ? iso_time($e->{installedAt}) : undef;
}

sub first_time {
    my ($file) = @_;
    my ($h) = Heavy::Fs::open_regular($file);
    return undef unless $h;
    my $l = <$h>;
    close $h;
    return defined $l && $l =~ /^\{"t":(\d+(?:\.\d+)?)/ ? $1 : undef;
}

sub iso_time {
    my ($s) = @_;
    return undef unless defined $s && !ref $s && $s =~ /^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)/;
    require Time::Local;
    return eval { Time::Local::timegm($6, $5, $4, $3, $2 - 1, $1) };
}

sub glob_transcripts {
    my ($dir) = @_;
    my @f;
    opendir(my $d, $dir) or return ();
    for my $p (sort readdir $d) {
        next if $p =~ /^\./ || !-d "$dir/$p";
        opendir(my $q, "$dir/$p") or next;
        push @f, map { "$dir/$p/$_" } grep { /\.jsonl\z/ && -f "$dir/$p/$_" } readdir $q;
    }
    return @f;
}

# One transcript: when it began, and its Bash tool calls since $start: { began, calls, cwd, last }; undef when it cannot be read. A
# transcript can be megabytes of which a few lines matter, so it is not decoded: the text is searched for the tool name (C speed), and
# only the lines that hold one are looked at, by pattern (a line is `{"type":"assistant","message":{... {"type":"tool_use","id":..,
# "name":"Bash",...}]},"timestamp":"..","cwd":"..",...}`; a quote inside a string is escaped, so these patterns cannot be met inside one).
# The tests hold it to what a full decode of each line gives (tests/doctor/unit_transcript.pl).
sub transcript {
    my ($file, $start) = @_;
    $READING = $file;
    my ($h) = Heavy::Fs::open_regular($file);
    return undef unless $h;
    binmode $h;
    my %t = (calls => 0);
    read($h, my $head, 32768);
    $t{began} = iso_time($1) if defined $head && $head =~ /"timestamp"\s*:\s*"([^"]+)"/;
    my $size = -s $h;
    my $buf = '';
    if ($size > $TAIL) { seek($h, $size - $TAIL, 0); read($h, $buf, $TAIL); $buf =~ s/\A[^\n]*\n// }    # the first line is partial
    else { seek($h, 0, 0); read($h, $buf, $size) }
    close $h;
    my @s = gmtime int $start;
    my $since = sprintf('%04d-%02d-%02dT%02d:%02d:%02d', $s[5] + 1900, $s[4] + 1, @s[3, 2, 1, 0]);    # ISO times sort as time does
    my ($pos, $last, $cwd) = (0);
    while (($pos = index($buf, '"Bash"', $pos)) >= 0) {
        my $from = rindex($buf, "\n", $pos) + 1;
        my $to = index($buf, "\n", $pos);
        $to = length $buf if $to < 0;
        my $line = substr($buf, $from, $to - $from);
        $pos = $to;
        next unless $line =~ /"type"\s*:\s*"assistant"/;
        my $n = () = $line =~ /"type"\s*:\s*"tool_use"[^{}]{0,200}?"name"\s*:\s*"Bash"/g;
        next unless $n;
        next unless $line =~ /.*"timestamp"\s*:\s*"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)[^"]*"/s && $1 ge $since;
        my $ts = $1;
        $t{calls} += $n;
        $last = $ts if !defined $last || $ts ge $last;
        $cwd = $1 if $line =~ /.*"cwd"\s*:\s*"((?:[^"\\]|\\.)*)"/s;
    }
    if (defined $last) {
        $t{last} = iso_time($last . 'Z');
        if (defined $cwd) { require JSON::PP; $t{cwd} = eval { JSON::PP->new->allow_nonref->decode(qq("$cwd")) } // $cwd }
    }
    return \%t;
}

# A JSON true (a JSON::PP boolean, or a 1), as opposed to false, 0, null or anything else.
sub truthy { my ($v) = @_; return 0 unless defined $v; return ref $v ? ($v == JSON::PP::true() ? 1 : 0) : ($v eq '1' ? 1 : 0) }

# A settings file that switches the guard off for a working directory, when one does.
sub cause {
    my ($cwd, $p) = @_;
    my @found;
    my @dirs;
    $cwd = "$p->{home}$1" if defined $cwd && $cwd =~ m{^~(/.*)?\z} && length $p->{home};
    if (defined $cwd && $cwd =~ m{^/}) { my $d = $cwd; for (1 .. 12) { push @dirs, $d; last if $d eq '/' || $d eq $p->{home}; $d =~ s{/[^/]*\z}{}; $d = '/' if $d eq '' } }
    for my $d (@dirs) {
        for my $f (qw(settings.json settings.local.json)) {
            my $path = "$d/.claude/$f";
            next unless -f $path;
            my ($j) = read_json($path);
            next unless ref $j eq 'HASH';
            push @found, tilde($path) . ' sets disableAllHooks' if truthy($j->{disableAllHooks});
            my $ep = ref $j->{enabledPlugins} eq 'HASH' ? $j->{enabledPlugins} : {};
            push @found, tilde($path) . ' disables ' . $_ for grep { /^heavy-guard\@/ && defined $ep->{$_} && !truthy($ep->{$_}) } sort keys %$ep;
        }
    }
    my ($u) = read_json("$p->{claude}/settings.json");
    push @found, 'the user settings set disableAllHooks' if ref $u eq 'HASH' && truthy($u->{disableAllHooks});
    return @found ? join('; ', @found) : 'no settings file explains it: the session may predate the plugin, or check /hooks inside it';
}

1;
