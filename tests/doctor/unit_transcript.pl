# unit_transcript.pl: Heavy::Doctor::transcript reads a session transcript for its Bash tool calls without decoding every line. It must
# give what a full JSON decode of each line gives (the reference below) on the lines a transcript holds, and be fast on a big one.
# Run by tests/test_doctor.sh.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib", "$FindBin::Bin/../classifier";
use File::Temp qw(tempdir);
use Steps;    # before JSON::PP, whose work counts too
use JSON::PP;
use Heavy::Doctor;

my $tmp = tempdir(CLEANUP => 1);
my ($pass, $fail) = (0, 0);
sub ok { my ($c, $n) = @_; if ($c) { $pass++; print "ok   $n\n" } else { $fail++; print "FAIL $n\n" } }
my $js = JSON::PP->new->canonical;
my $T0 = 1790000000;
sub iso { my @t = gmtime shift; sprintf('%04d-%02d-%02dT%02d:%02d:%02d.000Z', $t[5] + 1900, $t[4] + 1, @t[3, 2, 1, 0]) }
sub line { return $js->encode($_[0]) . "\n" }
# a line as Claude Code writes it: the message first, with its items in the order type, id, name, input; then the times and the rest
sub item { my ($type, $id, $name, $input) = @_; return qq({"type":"$type","id":"$id","name":"$name","input":) . $js->encode($input) . '}' }
sub asst { my ($t, $cwd, @items) = @_; return '{"parentUuid":"x","isSidechain":false,"message":{"role":"assistant","content":[' . join(',', map { ref $_ ? $js->encode($_) : $_ } @items) . ']},"type":"assistant","timestamp":"' . iso($t) . '","cwd":' . $js->encode($cwd) . ',"sessionId":"s"}' . "\n" }
sub bash { return item('tool_use', 'toolu_1', 'Bash', { command => $_[0] // 'ls' }) }
sub other { return item('tool_use', 'toolu_2', 'Read', { file_path => '/x' }) }

# the reference: decode every line that mentions Bash, count the tool_use items named Bash, as the doctor used to
sub reference {
    my ($file, $start) = @_;
    open my $h, '<', $file or die;
    my %t = (calls => 0);
    while (my $l = <$h>) {
        next unless index($l, 'Bash') >= 0;
        my $r = eval { JSON::PP->new->decode($l) } or next;
        next unless ref $r eq 'HASH' && ($r->{type} // '') eq 'assistant' && ref $r->{message} eq 'HASH' && ref $r->{message}{content} eq 'ARRAY';
        (my $iso = $r->{timestamp}) =~ /^(\d+)-(\d+)-(\d+)T(\d+):(\d+):(\d+)/ or next;
        require Time::Local;
        my $when = Time::Local::timegm($6, $5, $4, $3, $2 - 1, $1);
        next unless $when >= $start;
        my $n = grep { ref $_ eq 'HASH' && ($_->{type} // '') eq 'tool_use' && ($_->{name} // '') eq 'Bash' } @{ $r->{message}{content} };
        next unless $n;
        $t{calls} += $n; $t{cwd} = $r->{cwd}; $t{last} = $when;
    }
    return \%t;
}

my $f = "$tmp/a.jsonl";
open my $o, '>', $f or die;
print $o line({ type => 'user', message => { role => 'user', content => 'hello' }, timestamp => iso($T0 - 7200), cwd => '/w', sessionId => 's' });
print $o line({ type => 'api-request-shape', sessionId => 's', timestamp => iso($T0 - 7100), shape => { tools => [{ name => 'Bash', description => 'runs' }, { name => 'Read' }] } });
print $o asst($T0 - 7000, '/old', bash());                                        # before the window
print $o asst($T0 - 3000, '/w', other());                                         # not Bash
print $o asst($T0 - 2900, '/w', { type => 'text', text => 'a "name":"Bash" in prose' }, bash('echo "name":"Bash"'));
print $o asst($T0 - 2800, '/w', bash(), bash('pwd'));                             # two calls in one line
print $o line({ type => 'user', message => { role => 'user', content => [{ type => 'tool_result', tool_use_id => 'toolu_1', content => '{"type":"tool_use","name":"Bash"}' }] }, timestamp => iso($T0 - 2700), cwd => '/w' });
print $o asst($T0 - 2600, "/tmp/evil\x1b[31mRED\nNEW\x{e4}", bash());             # a cwd with escapes and a non-ASCII letter
print $o '{"type":"attachment","message":{"role":"user","content":[' . bash() . ']},"timestamp":"' . iso($T0 - 2650) . '","cwd":"/att"}' . "\n";   # a tool_use that is not the assistant's
{ (my $l = asst($T0 - 2550, '/spaced', bash(), other(), bash('pwd'))) =~ s/":(?=["{\[])/": /g; $l =~ s/",(?=")/", /g; print $o $l }    # the same line with spaces after the colons and commas
print $o "not json at all \"name\":\"Bash\"\n";
print $o asst($T0 - 2500, '/w', item('tool_use', 't', 'Write', { name => 'Bash', file => 'x' }));   # an input that has a name of its own
close $o;
for my $start ($T0 - 8000, $T0 - 2900, $T0 - 2700, $T0) {
    my ($got, $want) = (Heavy::Doctor::transcript($f, $start), reference($f, $start));
    ok(($got->{calls} // -1) == $want->{calls} && ($got->{last} // 0) == ($want->{last} // 0), "calls and last time as a full decode gives, from " . ($start - $T0));
    ok(($got->{cwd} // '') eq ($want->{cwd} // ''), "... and the working directory" . (defined $want->{cwd} ? '' : ' (none)'));
}
ok(Heavy::Doctor::transcript($f, $T0 - 8000)->{began} == $T0 - 7200, 'it began when its first line says');

# a transcript larger than the tail it reads: the calls in the tail count, the partial first line of the tail does not
my $big = "$tmp/big.jsonl";
open $o, '>', $big or die;
print $o asst($T0 - 3000, '/early', bash()) for 1 .. 3;
print $o line({ type => 'pad', x => 'y' x 1000 }) for 1 .. 9000;                 # about 9 MB
print $o asst($T0 - 1000, '/late', bash());
close $o;
my $g = Heavy::Doctor::transcript($big, $T0 - 8000);
ok($g->{calls} == 1 && $g->{cwd} eq '/late', 'a transcript over the 8 MiB tail: only the tail is read');

# work: about 4 MB of a realistic mix of lines; a full decode of every Bash line executes hundreds of statements a line, a scan about ten
my ($mb, $n) = (0, 0);
for my $i (1 .. 4) {
    my $p = "$tmp/s$i.jsonl";
    open $o, '>', $p or die;
    print $o line({ type => 'user', message => { content => 'hello' }, timestamp => iso($T0 - 7200), cwd => '/w' });
    my $size = 0;
    while ($size < 1_000_000) {
        my $l = asst($T0 - 3000 + $n % 1000, '/w', { type => 'text', text => 'p' x 300 }, bash('SECRET ' . ('z' x 500)));
        $l .= line({ type => 'user', message => { content => [{ type => 'tool_result', tool_use_id => 'toolu_1', content => 'OUT ' x 200 }] }, timestamp => iso($T0 - 3000), cwd => '/w' });
        $l .= asst($T0 - 3000, '/w', other());
        print $o $l; $size += length $l; $n++;
    }
    close $o;
    $mb += $size / 1e6;
}
my $calls = 0;
my ($work) = steps(sub { $calls += Heavy::Doctor::transcript("$tmp/s$_.jsonl", $T0 - 8000)->{calls} for 1 .. 4 });
printf "     %.0f MB, %d calls in %d statements\n", $mb, $calls, $work;
ok($calls == $n, 'every call counted');
ok(within($work, 10 * 3 * $n) && $work > $n, sprintf('the scan takes at most 10 statements a line (took %.1f)', $work / (3 * $n)));

print "$pass passed, $fail failed\n";
exit($fail ? 1 : 0);
