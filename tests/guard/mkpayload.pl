# mkpayload.pl: a Claude Code hook payload for the guard's tests, on stdout.
#   mkpayload.pl COMMAND [key=value ...]
# keys: file=PATH (the command is read from PATH), session (default sess-1), cwd, id (tool_use_id), tool (default Bash), bg (run_in_background), timeout (ms), agent (agent_id),
#       event=post (a PostToolUse payload; rc= and out= go in tool_response), nocwd=1, raw=TEXT (print TEXT as it is).
use strict;
use warnings;
use JSON::PP;
my ($cmd, @kv) = @ARGV;
my %o = map { /^([a-z]+)=(.*)\z/s ? ($1 => $2) : () } @kv;
if (defined $o{file}) { open my $h, '<', $o{file} or die; local $/; $cmd = <$h> }
if (defined $o{raw}) { print $o{raw}; exit }
my %p = (session_id => $o{session} // 'sess-1', tool_name => $o{tool} // 'Bash', tool_use_id => $o{id} // 'toolu_' . join('', map { ('a'..'z', 0..9)[rand 36] } 1 .. 12),
         hook_event_name => ($o{event} // '') eq 'post' ? 'PostToolUse' : 'PreToolUse', transcript_path => '/nonexistent/t.jsonl');
$p{cwd} = $o{cwd} // $ENV{PWD} unless $o{nocwd};
$p{agent_id} = $o{agent}, $p{agent_type} = 'general-purpose' if defined $o{agent};
my %in = (command => $cmd, description => 'a test call');
$in{run_in_background} = JSON::PP::true if $o{bg};
$in{timeout} = $o{timeout} + 0 if defined $o{timeout};
$p{tool_input} = $o{tool} && $o{tool} ne 'Bash' ? { prompt => $cmd } : \%in;
if (($o{event} // '') eq 'post') { $p{tool_response} = { stdout => $o{out} // '', stderr => '', interrupted => JSON::PP::false, (defined $o{rc} ? (exit_code => $o{rc} + 0) : ()) } }
print JSON::PP->new->canonical->encode(\%p);
