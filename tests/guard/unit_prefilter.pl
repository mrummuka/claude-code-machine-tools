# unit_prefilter.pl: the guard's prefilter must clear only what the classifier calls light (docs/design/guard-hook.md section 4: a
# call it clears is never classified). Differential: every row of the classifier's corpus (with its fixtures) and of
# tests/guard/extra.tsv is classified, and every one whose verdict is not light or unknown must be matched by the prefilter (the
# guard's own test: the text after "command":" of the payload against the regex, or a repository with its own rules file). An
# unknown row is allowed to be cleared (the design passes unknown calls); the number of them is printed. Run by tests/test_guard.sh.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib", "$FindBin::Bin/../classifier";
use Cwd ();
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use JSON::PP;
use T;
use Heavy::Classify;
use Heavy::Prefilter;
use Heavy::Guard;

my $root = Cwd::abs_path("$FindBin::Bin/../..");
my $tmp = Cwd::abs_path(tempdir(CLEANUP => 1));
$ENV{HEAVY_STATE_DIR} = "$tmp/state";
system('cp', '-R', "$root/tests/classifier/fixtures", "$tmp/fx") == 0 or die "cannot copy the fixtures\n";
mkdir "$tmp/empty";
for my $fx (glob "$tmp/fx/*") {
    rename "$fx/_git", "$fx/.git";
    mkdir "$fx/_config" unless -d "$fx/_config";
    next unless open my $h, '<', "$fx/_trust";
    open my $out, '>', "$fx/_config/trusted" or die;
    while (<$h>) {
        chomp;
        my ($rel, $mode) = split ' ';
        open my $r, '<', "$fx/$rel" or die;
        local $/;
        my $text = <$r>;
        print $out "$fx/$rel ", sha256_hex(($mode // '') eq 'stale' ? "x\n" : $text), "\n";
    }
}
my @rows;
for my $file ("$root/tests/classifier/corpus.tsv", "$FindBin::Bin/extra.tsv") {
    open my $in, '<', $file or die "$file: $!";
    while (my $line = <$in>) {
        chomp $line;
        next if $line =~ /^#/ || $line !~ /\t/;
        my ($v, $w, $fx, $cmd) = split /\t/, $line, 4;
        $cmd //= '';
        if ($cmd =~ s/^!perl://) { $cmd = eval $cmd; die "row '$line': $@" if $@ }
        push @rows, [$fx, $cmd];
    }
}
my ($n, $checked, $cleared_unknown, %re, @miss) = (0, 0, 0);
for my $r (@rows) {
    my ($fx, $cmd) = @$r;
    my $dir = $fx eq '-' ? "$tmp/empty" : "$tmp/fx/$fx";
    my $cfg = $fx eq '-' ? "$tmp/empty" : "$dir/_config";
    my $res = eval { Heavy::Classify::classify($cmd, cwd => $dir, config_dir => $cfg, units => 4) } or next;
    $re{$cfg} //= Heavy::Prefilter::load($cfg, $root . '/lib');
    my $raw = JSON::PP->new->canonical->encode({ session_id => 's', tool_name => 'Bash', tool_input => { command => $cmd, description => 'x' }, tool_use_id => 'toolu_1', cwd => $dir });
    $raw =~ /"command"\s*:\s*"/g;
    my $at = pos($raw);
    my $re = $re{$cfg};
    my $pre = !$re || Heavy::Guard::prefilter_hit($re, $raw, $at) || Heavy::Guard::repo_rules($dir) ? 1 : 0;
    $n++;
    next if $res->{verdict} eq 'light';
    if ($res->{verdict} eq 'unknown') { $cleared_unknown++ unless $pre; next }
    $checked++;
    (my $c = $cmd) =~ s/\n/\\n/g;
    push @miss, sprintf('%-8s %s [%s]', $res->{verdict}, substr($c, 0, 100), $fx) unless $pre;
}
print "  $_\n" for @miss;
ok($n > 500, "the differential covers $n rows (classifier corpus, its fixtures, extra.tsv)");
ok($checked > 300, "... $checked of them are heavy, install, service, quick or wrapped");
is(scalar @miss, 0, 'every row the classifier calls anything but light or unknown is matched by the prefilter');
print "  ($cleared_unknown unknown rows are cleared: the design passes unknown calls)\n";
done();
