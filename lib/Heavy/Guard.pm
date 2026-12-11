# Heavy::Guard: the guard hook's fast path (docs/design/guard-hook.md sections 1, 4 and 5), run by bin/heavy-guard for every shell
# call of an agent. Everything here keeps to the latency budget: only strict, warnings, Heavy::Fs, Heavy::Log, Heavy::GuardConf and
# Heavy::Prefilter are loaded, ids are taken from the raw text with anchored regexes, and nothing is parsed, classified or forked
# until the prefilter says the call could be anything but light. Then Heavy::GuardCall takes over.
#
#   heavy-guard --agent claude          PreToolUse: reads the hook's JSON on stdin; writes a start record to calls.jsonl for every
#                                       Bash call; for a call the prefilter matches, classifies it, decides (the table in section
#                                       3), logs the decision to decisions.jsonl and, in enforce mode, answers with a deny.
#   heavy-guard --agent claude --post   PostToolUse (async): writes the end record, with the duration since the start record.
#                                       (--event post is the same.)
#
# Fail-open everywhere: whatever goes wrong (input, a module, the classifier, the log, the clock) the exit code is 0, stdout is
# empty (the call goes on as if there were no guard), and at most one short line goes to stderr. The error is logged as
# guard.error when the log can be written. A hang ends at the alarm. Core Perl only.
package Heavy::Guard;
use strict;
use warnings;
use Heavy::Fs;
use Heavy::GuardConf;
use Heavy::Log;
use Heavy::Prefilter;

our $STAGE = 'start';
our %CTX;    # sess, cwd and tool_use_id of the call, once read: what a guard.error is filed under
my $LIMIT = 1 << 20;    # the most of the input that is read: a hook payload is a few KiB, and a command over this is not looked at

# Where the failure test hooks in: HEAVY_GUARD_FAULT=<stage> makes that stage die, for the fail-open tests. Only with HEAVY_TEST=1,
# so that a stray variable never breaks a real guard.
sub fault {
    my ($stage) = @_;
    return unless $ENV{HEAVY_TEST};
    my $want = $ENV{HEAVY_GUARD_FAULT} // '';
    select(undef, undef, undef, 30) if $want eq 'hang';
    die "fault injected in $stage\n" if $want eq $stage;
}

# run(root, args...): the exit code, always 0.
sub run {
    my ($root, @argv) = @_;
    my ($agent, $post) = ('claude', 0);
    while (@argv) {
        my $a = shift @argv;
        if ($a eq '--agent') { $agent = shift(@argv) // '' }
        elsif ($a eq '--post') { $post = 1 }
        elsif ($a eq '--event') { $post = (shift(@argv) // '') eq 'post' ? 1 : 0 }
        else { return 0 }
    }
    return 0 unless $agent eq 'claude';
    my $warned;
    local $SIG{__WARN__} = sub { print STDERR $_[0] unless $warned++ };
    local $SIG{ALRM} = sub { exit 0 };
    alarm 3;
    my $out;
    unless (eval { $out = body($root, $post); 1 }) {
        my $e = $@;
        my $code = Heavy::Guard::short_error($e);
        eval { Heavy::Log::event('guard.error', stage => $STAGE, error => $code, %CTX) };
        warn "heavy-guard: $STAGE: $code; the call is passed\n";
        $out = undef;
    }
    print $out if defined $out;
    alarm 0;
    return 0;
}

sub short_error {
    my ($e) = @_;
    return eval { require Heavy::GuardCall; Heavy::GuardCall::error_code($e) } // do { my $s = "$e"; $s =~ s/\s.*//s; length $s > 60 ? substr($s, 0, 60) : $s };
}

sub body {
    my ($root, $post) = @_;
    my $config = Heavy::Fs::config_dir();
    my $conf = Heavy::GuardConf::load($config);
    return undef if $conf->{mode} eq 'off';
    $STAGE = 'read';
    fault('read');
    return undef if -t STDIN;
    my $raw = '';
    while ((my $n = sysread(STDIN, $raw, 65536, length $raw)) && length $raw < $LIMIT) { }
    return undef unless defined $raw;
    unless ($raw =~ /\A\s*\{/) {
        Heavy::Log::event('guard.error', stage => 'input', error => length $raw ? 'not json' : 'empty input', sess => 'none');
        warn "heavy-guard: input: " . (length $raw ? 'not json' : 'empty') . "; the call is passed\n";
        return undef;
    }
    return undef unless $raw =~ /"tool_name"\s*:\s*"Bash"/;
    my ($id) = $raw =~ /"tool_use_id"\s*:\s*"([\w-]{1,100})"/;
    my ($sid) = $raw =~ /"session_id"\s*:\s*"([\w-]{1,100})"/;
    my $sess = defined $sid ? "claude:$sid" : 'none';
    my ($cwd) = $raw =~ m{"cwd"\s*:\s*"(/[^"\\]{0,500})"};
    my ($atype) = $raw =~ /"agent_type"\s*:\s*"([\w:.-]{1,40})"/;    # set when the call is made inside a subagent
    %CTX = (tool_use_id => $id, sess => $sess, cwd => $cwd);
    return post($root, $raw, $id, $sess, $cwd, $conf) if $post;

    return undef unless $raw =~ /"command"\s*:\s*"/g;
    my $at = pos($raw);
    my ($first) = substr($raw, $at, 400) =~ /\A\s*(?:[A-Za-z_]\w*=[^\s"\\]*\s+)*([^\s"\;|&()<>=]+)/;
    my $prog = defined $first ? Heavy::Fs::prog_name($first) : undef;

    $STAGE = 'prefilter';
    fault('prefilter');
    my $re = Heavy::Prefilter::load($config, $root . '/lib');
    my $pre = !$re || prefilter_hit($re, $raw, $at) || repo_rules($cwd) ? 1 : 0;

    $STAGE = 'log';
    fault('log');
    Heavy::Log::event('call.start', sess => $sess, cwd => $cwd, tool_use_id => $id, pre => $pre, prog => $prog, agent_type => $atype);
    return undef unless $pre;

    require Heavy::GuardCall;
    return Heavy::GuardCall::call({ raw => $raw, conf => $conf, config => $config, root => $root, id => $id, sess => $sess, cwd => $cwd, agent_type => $atype, fault => \&fault });
}

# Does the command in the raw payload (from offset $at, the text after `"command":"`) hold a word the prefilter knows? The quotes and
# escaped backslashes are taken out first, so that a shell's own spelling of a word (`m""vn`, `'mvn'`, `m\vn`) does not hide it;
# the text of the other fields after the command can only cost a classification, never a miss.
sub prefilter_hit {
    my ($re, $raw, $at) = @_;
    my $t = substr($raw, $at);
    $t =~ s/\\["\\]|'//g;
    return $t =~ $re ? 1 : 0;
}

# A repository's own rules can tighten a command whose head no other rule names, and the prefilter cannot know which repository
# it is in before it parses: so a call from a directory under a repository with a .heavy/rules file always goes on.
sub repo_rules {
    my ($d) = @_;
    return 0 unless defined $d;
    for (1 .. 40) {
        return 1 if -e "$d/.heavy/rules";
        return 0 if -e "$d/.git";
        last unless $d =~ s{/[^/]*\z}{} && length $d;
    }
    return 0;
}

# The end of a call (PostToolUse, async): call.end with the duration since the start record, the exit code when the payload has one,
# and, for a call that took over 30 s, the shape of the command, so `heavy report fn` can see the long ones the classifier called
# light.
sub post {
    my ($root, $raw, $id, $sess, $cwd, $conf) = @_;
    return undef unless defined $id;
    $STAGE = 'post';
    fault('post');
    my $dur = Heavy::Log::call_duration($id);
    my ($rc) = $raw =~ /"(?:exit_code|exitCode|returncode)"\s*:\s*(-?\d{1,4})\b/;
    my %f = (tool_use_id => $id, sess => $sess, cwd => $cwd, dur => $dur, rc => $rc);
    if (defined $dur && $dur >= 30) {
        require Heavy::GuardCall;
        %f = (%f, Heavy::GuardCall::command_fields_of($raw, $root, $cwd));
    }
    Heavy::Log::event('call.end', %f);
    return undef;
}

1;
