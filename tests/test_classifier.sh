#!/bin/bash
# test_classifier.sh — tests for the command classifier (lib/Heavy/{Shell,Rules,Classify,Resolve,Tools,Cli}.pm and the
# `heavy classify`, `heavy check-rules` and `heavy trust` subcommands).
#
#   test_classifier.sh                test $HEAVY_BIN (default: bin/heavy of this repo)
#
# The Perl unit tests and the corpus (tests/classifier/corpus.tsv: every row is a command and the verdict it must get,
# all classified in one process, which must take under 2 s) run first; the rest drives the subcommands as a user would.
# Nothing here touches the real rules, the real trust list or the real queue.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=${HEAVY_BIN:-$ROOT/bin/heavy}
T=$(mktemp -d "${TMPDIR:-/tmp}/heavy-classifier.XXXXXX" | sed "s#//*#/#g")
T=$(cd "$T" && pwd -P)    # the trust list holds real paths
trap 'rm -rf "$T"' EXIT
unset HEAVY_HELD HEAVY_UNITS HEAVY_DEFAULT_WIDTH
export HEAVY_DIR="$T/queue" HEAVY_CONFIG_DIR="$T/cfg" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
now() { perl -MTime::HiRes=time -e 'printf "%.0f\n", time * 1000'; }

# The Perl test files print "ok   name" / "FAIL name" lines and "N passed, M failed" last.
for t in unit_shell unit_rules unit_classify unit_limits; do
  out=$(perl -e 'alarm shift; exec @ARGV' 120 perl "$ROOT/tests/classifier/$t.pl" 2>&1); rc=$?
  echo "$out" | grep '^FAIL' 
  check "$t.pl: $(echo "$out" | tail -1)" "$rc" 0
done
out=$(perl -e 'alarm shift; exec @ARGV' 120 perl "$ROOT/tests/classifier/run_corpus.pl" "$ROOT/tests/classifier/corpus.tsv" 2>&1); rc=$?
echo "$out" | grep '^FAIL'
check "the corpus: $(echo "$out" | tail -1)" "$rc" 0

# --- heavy classify -----------------------------------------------------------------------------------------------------
first() { "$BIN" classify "$@" 2>&1 | head -1; }
case "$(first -- 'mvn test')" in "heavy  width "*"limit "*"(b:mvn)") ok "classify: mvn test is heavy, with width, limit and reason" ;; *) bad "classify: mvn test (got '$(first -- 'mvn test')')" ;; esac
case "$(first -- 'ls -l')" in "light  "*) ok "classify: ls is light" ;; *) bad "classify: ls (got '$(first -- 'ls -l')')" ;; esac
case "$(first -- 'heavy -w 3 600 mvn test')" in "wrapped  "*) ok "classify: a command under heavy is wrapped" ;; *) bad "classify: wrapped" ;; esac
case "$(first mvn test)" in "heavy  "*) ok "classify: words without -- are the command" ;; *) bad "classify: words without --" ;; esac
"$BIN" classify --json -- 'mvn test' | perl -MJSON::PP -e 'my $j = decode_json(join "", <STDIN>); exit($j->{verdict} eq "heavy" && $j->{width} == 3 && @{$j->{findings}} == 1 ? 0 : 1)'
check "classify --json: a JSON object with the verdict, width and findings" $? 0
for c in 'mvn test' 'heavy 5 git -c "a b" status' 'cd x && npm test | tee log' 'heavy -w 3 1800 mvn test -T 3' 'heavy --quick 60 mvn test' 'GH_REPO=o/r gh pr view'; do
  "$BIN" classify --json -- "$c" | perl -MJSON::PP -e 'my $j = decode_json(join "", <STDIN>); my $n = 0; for my $k (qw(words at declared_limit quick_at dir gh_repo)) { $n++ if exists $j->{$k}; $n += exists $_->{$k} ? 1 : 0 for @{$j->{findings}} } exit($n)'
  check "classify --json: no internal words, at, declared_limit, quick_at, dir or gh_repo key (the log's and the guard's, not part of the output): $c" $? 0
done
case "$("$BIN" classify -- "$BIN 600 mvn test" | head -1)" in "wrapped  "*) ok "classify: the heavy that is running is the wrapper, by its own path" ;; *) bad "classify: the running heavy by path (got '$("$BIN" classify -- "$BIN 600 mvn test" | head -1)')" ;; esac
case "$("$BIN" classify -- "$T/other/heavy 600 mvn test" | head -1)" in "unknown  "*) ok "classify: a heavy at another path is not the wrapper" ;; *) bad "classify: heavy at another path" ;; esac
"$BIN" classify >/dev/null 2>&1; check "classify: no command is a usage error" $? 2
"$BIN" classify --bogus -- x >/dev/null 2>&1; check "classify: an unknown option is a usage error" $? 2
[ -e "$HEAVY_DIR" ]; check "classify leaves the queue's state directory alone" $? 1
t0=$(now); "$BIN" classify -- 'cd sub && npm test | tee out; mvn verify' >/dev/null; t1=$(now)
if [ $((t1 - t0)) -lt 200 ]; then ok "classify: one command in $((t1 - t0)) ms (under 200)"; else bad "classify: one command took $((t1 - t0)) ms"; fi

# --cwd and the repository's rules file: untrusted until `heavy trust`, untrusted again after an edit
R="$T/repo"; mkdir -p "$R/.git" "$R/.heavy" "$R/sub"
printf 'light mvn *\n' >"$R/.heavy/rules"
check "an untrusted repo rule that loosens is ignored" "$("$BIN" classify --cwd "$R" -- 'mvn test' | head -1 | cut -d' ' -f1)" heavy
"$BIN" classify --cwd "$R" -- 'mvn test' | grep -q 'ignored repo rules'; check "the ignored rule is reported" $? 0
"$BIN" trust "$R" >"$T/trust.out"; check "trust: exit 0" $? 0
grep -q '^    1: light mvn \*$' "$T/trust.out"; check "trust: prints the rules it trusts, with their lines" $? 0
grep -q "^trusted $R/.heavy/rules" "$T/trust.out"; check "trust: names the file" $? 0
grep -qE "^$R/.heavy/rules [0-9a-f]{64}\$" "$HEAVY_CONFIG_DIR/trusted"; check "trust: the path and the content hash are recorded" $? 0
check "a trusted repo rule applies" "$("$BIN" classify --cwd "$R/sub" -- 'mvn test' | head -1 | cut -d' ' -f1)" light
ln -s "$R" "$T/link"
check "a trusted repo rule applies through a symlink to the directory" "$("$BIN" classify --cwd "$T/link/sub" -- 'mvn test' | head -1 | cut -d' ' -f1)" light
printf 'light mvn *\nlight gradle *\n' >"$R/.heavy/rules"
check "an edited repo rules file is untrusted again" "$("$BIN" classify --cwd "$R" -- 'mvn test' | head -1 | cut -d' ' -f1)" heavy
"$BIN" trust "$T/nonexistent" >/dev/null 2>&1; check "trust: a missing file is an error" $? 1
mkdir -p "$T/repo3/.git" "$T/repo3/.heavy"; echo 'light mvn *' >"$T/repo3/.heavy/rules"; ln -s "$T/repo3" "$T/link3"
"$BIN" trust "$T/link3" >/dev/null
check "trust through a symlink records the real path" "$("$BIN" classify --cwd "$T/repo3" -- 'mvn test' | head -1 | cut -d' ' -f1)" light
mkdir -p "$T/repo4/.git" "$T/repo4/.heavy"; printf '# all\nlight *\n' >"$T/repo4/.heavy/rules"
"$BIN" trust "$T/repo4" >"$T/trust.out"; check "trust: a rules file with a bad pattern still trusts (exit 0)" $? 0
grep -q 'warning: line 2: the pattern matches every command' "$T/trust.out"; check "trust: warns that a pattern matches every command" $? 0
"$BIN" trust a b >/dev/null 2>&1; check "trust: two arguments are a usage error" $? 2

# --- heavy check-rules --------------------------------------------------------------------------------------------------
printf '# fine\nheavy -w 2 mvn *\nlight git status\n' >"$T/good.rules"
"$BIN" check-rules "$T/good.rules" >"$T/cr.out"; check "check-rules: a good file passes" $? 0
grep -q '(2 rules)' "$T/cr.out"; check "check-rules: counts the rules" $? 0
printf 'heavy -w 2 mvn *\nfrobnicate mvn *\nheavy -w x mvn *\n' >"$T/bad.rules"
"$BIN" check-rules "$T/bad.rules" >"$T/cr.out"; check "check-rules: a malformed file fails" $? 1
grep -q "bad.rules: line 2:" "$T/cr.out" && grep -q "bad.rules: line 3:" "$T/cr.out"; check "check-rules: names each bad line" $? 0
"$BIN" check-rules "$T/missing" >/dev/null; check "check-rules: a missing file fails" $? 1
perl -e 'print "heavy mvn *\n", "# padding\n" x 8000' >"$T/big.rules"
"$BIN" check-rules "$T/big.rules" >"$T/cr.out"; check "check-rules: a rules file over 64 KiB fails" $? 1
grep -q 'too large' "$T/cr.out"; check "check-rules: ... and says it is too large" $? 0
mkfifo "$T/fifo.rules"; t0=$(now)
perl -e 'alarm shift; exec @ARGV' 10 "$BIN" check-rules "$T/fifo.rules" >"$T/cr.out"; check "check-rules: a FIFO fails without blocking" $? 1
grep -q 'not a regular file' "$T/cr.out"; check "check-rules: ... and says what it is" $? 0
mkdir -p "$HEAVY_CONFIG_DIR"; printf 'nonsense\n' >"$HEAVY_CONFIG_DIR/rules"
(cd "$T" && "$BIN" check-rules >"$T/cr.out"); check "check-rules: with no arguments it checks the user's file" $? 1
grep -q "cfg/rules: line 1:" "$T/cr.out"; check "check-rules: ... and names it" $? 0
rm "$HEAVY_CONFIG_DIR/rules"
(cd "$T" && "$BIN" check-rules >"$T/cr.out"); check "check-rules: the built-in rules pass" $? 0
(cd "$R" && "$BIN" check-rules | grep -q 'has changed since it was trusted'); check "check-rules: says that this repository's edited rules file is no longer trusted" $? 0
mkdir -p "$T/repo2/.git" "$T/repo2/.heavy"; echo 'light x' >"$T/repo2/.heavy/rules"
(cd "$T/repo2" && "$BIN" check-rules | grep -q 'is untrusted'); check "check-rules: says that a new repository rules file is untrusted" $? 0

# --- the queue path does not load the classifier -----------------------------------------------------------------------
mkdir "$T/probe"
cat >"$T/probe/Probe.pm" <<'PM'
package Probe;
END { open my $f, '>>', $ENV{PROBE_OUT} or exit; print $f join(',', sort grep { m{^Heavy/} } keys %INC), "\n"; close $f }
1;
PM
export HEAVY_MAX_LOAD=1000 HEAVY_MAX_MEM=101 HEAVY_POLL=0.1 HEAVY_SWAP_SAMPLE=0 HEAVY_ON_BATTERY=ignore HEAVY_MAX_THERMAL=5 HEAVY_MAX_SWAPOUT=1000000000
PROBE_OUT="$T/probe.queue" PERL5OPT="-I$T/probe -MProbe" "$BIN" 5 true; check "a job still runs" $? 0
PROBE_OUT="$T/probe.classify" PERL5OPT="-I$T/probe -MProbe" "$BIN" classify -- 'mvn test' >/dev/null
[ -f "$T/probe.queue" ]; check "the probe ran on the queue path (its file exists)" $? 0
[ -f "$T/probe.classify" ]; check "the probe ran on the classify path (its file exists)" $? 0
check "a job that runs loads the queue's modules (Fs, Gate, Probe), the job side (Job) and the log with the classifier its records are made with: none of the guard, the CLI, the reports or the doctor" "$(cat "$T/probe.queue" 2>/dev/null | tr -d '\n')" "Heavy/Classify.pm,Heavy/Classify/Commands.pm,Heavy/Fs.pm,Heavy/Gate.pm,Heavy/GuardConf.pm,Heavy/Job.pm,Heavy/Log.pm,Heavy/Probe.pm,Heavy/Resolve.pm,Heavy/Rules.pm,Heavy/Shape.pm,Heavy/Shell.pm,Heavy/Tools.pm"
case "$(cat "$T/probe.classify" 2>/dev/null)" in *Heavy/Classify.pm*) ok "classify loads the classifier" ;; *) bad "classify loads the classifier" ;; esac

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
