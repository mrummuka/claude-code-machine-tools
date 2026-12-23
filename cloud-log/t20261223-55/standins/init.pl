# pid 1 of the namespace: starts the command, reaps every orphan at once (as launchd does), exits with the command's status
$SIG{TERM} = sub { kill 'KILL', -1; exit 143 }; my $c = fork; if (!$c) { exec @ARGV; exit 127 }
while (1) { my $p = wait; next if $p == -1 && $!{EINTR}; last if $p == -1; if ($p == $c) { my $s = $?; exit($s & 127 ? 128 + ($s & 127) : $s >> 8) } }
