# writer.pl ID COUNT [MODE]: append COUNT records to the log of $HEAVY_STATE_DIR and print how many it wrote. Used by
# tests/test_log.sh for the concurrency and rotation tests. Each record carries its writer and sequence number (stage "wID",
# error "sequence N" and padding), in sizes from about 100 bytes to the 4 KiB cap.
#   MODE event (default): through Heavy::Log::event, with text of varied length, some of it non-ASCII (so a long field reaches the cap)
#   MODE small: through event, records of about 150 bytes (so that a number of them fits in a few generations of a small file)
#   MODE raw: through Heavy::Log::append, lines of exactly 4096 bytes with the newline (the largest record that is allowed)
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib";
use Heavy::Log;
my ($id, $count, $mode) = @ARGV;
$mode //= 'event';
srand($id * 7919 + $$);
my $n = 0;
for my $seq (1 .. $count) {
    if ($mode eq 'raw') {
        my $head = sprintf '{"t":1,"ev":"job.quick","v":2,"w":%d,"seq":%d,"pad":"', $id, $seq;
        my $line = $head . ('p' x (4095 - length($head) - 2)) . '"}';
        $n++ if eval { Heavy::Log::append('decisions', $line); 1 };
        next;
    }
    my $pad = $mode eq 'small' ? 'x' x int(rand(60)) : (rand() < 0.3 ? "\x{e9}" : 'x') x int(rand(1000));
    $n++ if Heavy::Log::event('guard.error', stage => "w$id", error => "sequence $seq $pad");
}
print "$n\n";
