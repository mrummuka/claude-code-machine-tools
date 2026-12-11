# run_corpus.pl CORPUS.TSV: classify every row of the corpus in this one process and compare (verdict, width) with the
# row. The fixtures are copied to a temporary directory first (a `_git` there becomes `.git`, `_trust` becomes an entry in
# the fixture's trusted file), so the repository's own .git never reaches them. Prints one FAIL line per wrong row, then
# "ok" / "FAIL" lines about the totals and the time. Run by tests/test_classifier.sh.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib", $FindBin::Bin;
use Cwd ();
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use Time::HiRes qw(time);
use T;
use Heavy::Classify;
use Heavy::Shape;

my $corpus = shift or die "usage: run_corpus.pl CORPUS.TSV\n";
my $tmp = Cwd::abs_path(tempdir(CLEANUP => 1));    # the trust list holds real paths
$ENV{HEAVY_STATE_DIR} = "$tmp/state";    # the log's key is made there when a row goes through Heavy::Shape
system('cp', '-R', "$FindBin::Bin/fixtures", "$tmp/fx") == 0 or die "cannot copy the fixtures\n";
system('mkdir', '-p', "$tmp/empty");
for my $fx (glob "$tmp/fx/*") {
    rename "$fx/_git", "$fx/.git";
    mkdir "$fx/_config" unless -d "$fx/_config";
    next unless open my $h, '<', "$fx/_trust";
    open my $out, '>', "$fx/_config/trusted" or die;
    while (<$h>) {
        chomp;
        my ($rel, $mode) = split ' ';
        open my $r, '<', "$fx/$rel" or die "$fx/$rel";
        local $/;
        my $text = <$r>;
        print $out "$fx/$rel ", sha256_hex(($mode // '') eq 'stale' ? "an older version\n" : $text), "\n";
    }
}

open my $in, '<', $corpus or die "$corpus: $!\n";
my @rows;
while (my $line = <$in>) {
    chomp $line;
    next if $line =~ /^#/ || $line !~ /\t/;
    my ($verdict, $width, $fixture, $cmd) = split /\t/, $line, 4;
    $cmd //= '';
    if ($cmd =~ s/^!perl://) { $cmd = eval $cmd; die "row '$line': $@" if $@ }
    push @rows, { n => $., verdict => $verdict, width => $width, fixture => $fixture, cmd => $cmd };
}

Heavy::Classify::classify('true', cwd => "$tmp/empty", config_dir => "$tmp/empty", units => 4);    # load the built-in rules before timing
my ($bad, $slow, $nowords, %seen) = (0, 0, 0);
my $t0 = time;
for my $r (@rows) {
    my $dir = $r->{fixture} eq '-' ? "$tmp/empty" : "$tmp/fx/$r->{fixture}";
    my $cfg = $r->{fixture} eq '-' ? "$tmp/empty" : "$dir/_config";
    my $t = time;
    my $res = Heavy::Classify::classify($r->{cmd}, cwd => $dir, config_dir => $cfg, units => 4);
    my $ms = (time - $t) * 1000;
    if ($ms > 50) {    # a busy machine: the better of two runs
        $t = time;
        Heavy::Classify::classify($r->{cmd}, cwd => $dir, config_dir => $cfg, units => 4);
        my $again = (time - $t) * 1000;
        $ms = $again if $again < $ms;
    }
    my $show = length $r->{cmd} > 100 ? substr($r->{cmd}, 0, 100) . '...' : $r->{cmd};
    $show =~ s/\n/\\n/g;
    $seen{$r->{verdict}}++;
    my $got_w = defined $res->{width} ? $res->{width} : '-';
    if ($res->{verdict} ne $r->{verdict} || ($r->{width} ne '-' && $got_w ne $r->{width})) {
        $bad++;
        print "FAIL row $r->{n} [$r->{fixture}] $show: got $res->{verdict}/$got_w ($res->{reason}), want $r->{verdict}/$r->{width}\n";
    }
    # The log reads the words of the finding that decided (Heavy::Shape): every kind of finding of the corpus must carry them,
    # or the shape falls back to the program and a count, and a new kind of finding has quietly stopped being logged in full.
    my $nw = $Heavy::Shape::NO_WORDS;
    Heavy::Shape::fields($r->{cmd}, cwd => $dir, config_dir => $cfg, units => 4);
    if ($Heavy::Shape::NO_WORDS != $nw) { $nowords++; print "FAIL row $r->{n} [$r->{fixture}] $show: the finding has no words (Heavy::Shape fails closed)\n" }
    if ($ms > 50) { $slow++; print "FAIL row $r->{n} took " . sprintf('%.0f', $ms) . " ms (limit 50): $show\n" }
}
my $secs = time - $t0;
ok($bad == 0, sprintf('the corpus: %d rows, %d wrong', scalar @rows, $bad));
ok(@rows >= 300, 'the corpus has hundreds of rows (' . scalar(@rows) . ')');
ok($seen{$_}, "the corpus has $_ rows") for qw(light quick heavy install service unknown wrapped);
ok($nowords == 0, 'every row has words on the finding that decides it (the log needs them)');
ok($slow == 0, 'no single row takes more than 50 ms');
ok($secs < 2, sprintf('the whole corpus classifies in under 2 s (%.2f s, %.2f ms a row)', $secs, $secs * 1000 / @rows));
done();
