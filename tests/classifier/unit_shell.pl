# unit_shell.pl: tests for lib/Heavy/Shell.pm (the parser behind the classifier). Run by tests/test_classifier.sh.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib", $FindBin::Bin;
use T;
use Steps;
use Heavy::Shell;

# d(): a parse as one line. Words of a simple command are joined by spaces ('$' in front of a dynamic word, `NAME=` for an
# assignment), `|` joins a pipeline, the list separators are written as they are, (..) is a group.
sub w { my $w = shift; ($w->{dyn} ? '$' : '') . $w->{s} }
sub d {
    my $n = shift;
    return '' unless $n;
    if ($n->{t} eq 'cmd') { return join ' ', (map { "$_->[0]=" } @{$n->{assigns}}), map { w($_) } @{$n->{words}} }
    if ($n->{t} eq 'pipe') { return join ' | ', map { d($_) } @{$n->{cmds}} }
    if ($n->{t} eq 'group') { return '(' . d($n->{body}) . ')' }
    my @s = @{$n->{seq}};
    my $o = '';
    for my $i (0 .. $#s) {
        $o .= d($s[$i][0]);
        $o .= " $s[$i][1] " if $i < $#s;
    }
    return $o;
}
sub p { my $r = Heavy::Shell::parse($_[0]); $r->{error} ? "ERR:$r->{error}" : d($r->{list}) }
sub first_cmd { my $r = Heavy::Shell::parse($_[0]); my $n = $r->{list}{seq}[0][0]; $n->{t} eq 'pipe' ? $n->{cmds}[0] : $n }

is(p('mvn test'), 'mvn test', 'a simple command');
is(p("echo 'a b' \"c d\" e\\ f"), 'echo a b c d e f', 'single quotes, double quotes and a backslash space');
is(scalar @{first_cmd("echo 'a b' \"c d\" e\\ f")->{words}}, 4, '... are one word each');
is(p('echo "a\"b" "\$x" \'$y\''), 'echo a"b $x $y', 'escapes in double quotes; quoted dollar signs are not dynamic');
is(p('echo $X'), 'echo $$X', 'an unquoted variable is a dynamic word');
is(p('echo "$X"'), 'echo $$X', 'a variable inside double quotes is dynamic');
is(p('echo *.c'), 'echo $*.c', 'a glob is dynamic');
is(p('echo "*"'), 'echo *', 'a quoted glob is not');
is(p('echo ~/x'), 'echo $~/x', 'a leading tilde is dynamic');
is(p("echo \$'a\\nb'"), "echo a\nb", 'ANSI-C quoting');
is(p("echo a\\\nb"), 'echo ab', 'a line continuation joins');
is(p('echo a # mvn test'), 'echo a', 'a comment is dropped');
is(p('echo a#b'), 'echo a#b', 'a hash inside a word is not a comment');
is(p('[ -f x ]'), '[ -f x ]', '[ is an ordinary head, not dynamic');
is(p('[[ -f x && -f y ]] && ls'), '[[ -f x && -f y ]] && ls', '[[ ]] is one command: && inside it does not split');

is(p('a && b || c ; d'), 'a && b || c ; d', 'list operators');
is(p('a; b'), 'a ; b', 'semicolon');
is(p("a\nb"), 'a ; b', 'newline separates');
is(p('a & b'), 'a & b', 'background separator');
is(p('a | b | c'), 'a | b | c', 'pipeline');
is(p('a |& b'), 'a | b', 'pipe with stderr');
is(p('! a'), 'a', 'negation is dropped');
is(p('cd x && mvn test | tee log'), 'cd x && mvn test | tee log', 'the design example');
is(p("a &&\nb"), 'a && b', 'a newline after && continues');
is(p("a |\nb"), 'a | b', 'a newline after | continues');

is(p('a > f 2>&1 >> g < h &> i >| j 2>/dev/null'), 'a', 'redirections are dropped');
is(p('a <<< "x y"'), 'a', 'a here-string is dropped');
is(p('a 2> f b'), 'a b', 'words after a redirection stay');
is(p('echo 2'), 'echo 2', 'a bare number is a word');
is(p('echo a>f'), 'echo a', 'a redirection glued to a word');

is(p('A=1 B="x y" cmd arg'), 'A= B= cmd arg', 'assignments in front');
is(p('A=1'), 'A=', 'an assignment alone');
is(p('echo A=1'), 'echo A=1', 'an assignment-looking argument is a word');
is(p('"A=1" cmd'), 'A=1 cmd', 'a quoted name is not an assignment');
my $c = first_cmd('A=1 B=2 cmd');
is($c->{assigns}[1][0] . '/' . $c->{assigns}[1][1], 'B/2', 'assignment names and values are kept');

my $r = Heavy::Shell::parse('echo $(mvn test) `vitest run`');
my $cmd = $r->{list}{seq}[0][0];
is(scalar @{$cmd->{words}[1]{subs}}, 1, 'a command substitution is parsed');
is(d($cmd->{words}[1]{subs}[0]), 'mvn test', '... into its commands');
is(d($cmd->{words}[2]{subs}[0]), 'vitest run', 'a backtick substitution too');
ok($cmd->{words}[1]{dyn}, 'a substitution makes the word dynamic');
$r = Heavy::Shell::parse('a $(b $(c))');
is(d($r->{list}{seq}[0][0]{words}[1]{subs}[0]{seq}[0][0]{words}[1]{subs}[0]), 'c', 'substitutions nest');
$r = Heavy::Shell::parse('x "$(mvn test)"');
is(d($r->{list}{seq}[0][0]{words}[1]{subs}[0]), 'mvn test', 'a substitution inside double quotes');
$r = Heavy::Shell::parse('diff <(a x) <(b y)');
is(scalar(map { @{$_->{subs} || []} } @{$r->{list}{seq}[0][0]{words}}), 2, 'process substitutions');
is(p('echo $((1 + 2))'), 'echo $$((1 + 2))', 'arithmetic expansion is not a command');
is(p('echo ${X:-a b} c'), 'echo $${X:-a b} c', 'a parameter expansion is one dynamic word');
is(p('echo $? $# $1'), 'echo $$? $$# $$1', 'special parameters');

$r = Heavy::Shell::parse("cat <<EOF\nmvn test\nEOF\nls");
is(d($r->{list}), 'cat ; ls', 'a heredoc body is not a command');
is($r->{list}{seq}[0][0]{heredoc}, "mvn test\n", '... it is kept on the command');
$r = Heavy::Shell::parse("bash <<-'X'\n\tmvn test\n\tX\nls");
is($r->{list}{seq}[0][0]{heredoc}, "\tmvn test\n", '<<- with a quoted delimiter: the closing line may be indented');
is(d($r->{list}), 'bash ; ls', '... and the next line is a command again');
$r = Heavy::Shell::parse("cat <<A <<B\n1\nA\n2\nB\n");
is($r->{list}{seq}[0][0]{heredoc}, "2\n", 'two heredocs on one line: the command keeps the last');
$r = Heavy::Shell::parse("cat <<EOF\nno end");
is($r->{list}{seq}[0][0]{heredoc}, "no end\n", 'a heredoc without its end line reads to the end');
$r = Heavy::Shell::parse("echo \$(cat <<EOF\nx\nEOF\n) y");
is(d($r->{list}{seq}[0][0]{words}[1]{subs}[0]), 'cat', 'a heredoc inside a substitution');
is($r->{list}{seq}[0][0]{words}[1]{subs}[0]{seq}[0][0]{heredoc}, "x\n", '... keeps its body');
is(p("a <<EOF && b\nx\nEOF\n"), 'a && b', 'the rest of the line after a heredoc operator still parses');

is(p('(cd x; mvn test)'), '(cd x ; mvn test)', 'a subshell');
is(p('{ a; b; }'), '(a ; b)', 'a brace group');
is(p('{ a; b; } > out'), '(a ; b)', 'redirections after a group');
is(p('echo }'), 'echo }', 'a closing brace as an argument');
is(p('(a) | b'), '(a) | b', 'a group in a pipeline');
$r = Heavy::Shell::parse('f() { mvn test; }; f');
is(join(',', keys %{$r->{funcs}}), 'f', 'a function is recorded');
is(d($r->{funcs}{f}), '(mvn test)', '... with its body');
is(d($r->{list}), 'f', '... and the definition itself is not a command');
$r = Heavy::Shell::parse("function g { x; }\ng");
is(join(',', keys %{$r->{funcs}}), 'g', 'the function keyword form');
is(p('for f in a $(ls); do mvn test; done'), ': a $$(ls) ; mvn test', 'a for loop: its word list and body');
is(p('while true; do a; done'), 'true ; a', 'a while loop');
is(p('if [ -f x ]; then a; elif b; then c; else d; fi'), '[ -f x ] ; a ; b ; c ; d', 'if / elif / else');
is(p('case $x in a|b) mvn test;; *) vitest ;; esac'), '(mvn test ; vitest)', 'case branches are commands');
is(p('for ((i=0;i<3;i++)); do a; done'), 'a', 'an arithmetic for loop');
is(p('(( x++ )); a'), ': ; a', 'an arithmetic command');
is(p('done'), '', 'a stray keyword');
is(p('a; done | tee x'), 'a ; tee x', 'a loop in a pipeline');
is(p('for x in 1 2 3; do echo $x; done | sort'), ': 1 2 3 ; echo $$x ; sort', 'the commands of a loop piped on (flattened: sort stands alone)');

is(p('echo "abc'), 'ERR:unbalanced quote', 'an unbalanced double quote');
is(p("echo 'abc"), 'ERR:unbalanced quote', 'an unbalanced single quote');
is(p('echo $(abc'), 'ERR:unbalanced parenthesis', 'an unbalanced substitution');
is(p('(a'), 'ERR:unbalanced parenthesis', 'an unbalanced group');
is(p('{ a'), 'ERR:unbalanced brace', 'an unbalanced brace group');
is(p('a )'), 'ERR:syntax error', 'a stray parenthesis');
is(p('echo `abc'), 'ERR:unbalanced quote', 'an unbalanced backtick');
is(p("mvn test\0"), 'ERR:nul byte', 'a NUL byte');
is(p('x' x 65537), 'ERR:too long', 'more than 64 KiB');
is(p('x' x 65536), 'x' x 65536, 'exactly 64 KiB is fine');
is(p('echo ' . '$(' x 7 . 'true' . ')' x 7), 'ERR:too deep', 'substitutions nested 7 deep');
isnt_err(p('echo ' . '$(' x 6 . 'true' . ')' x 6), 'substitutions nested 6 deep are accepted');
is(p('( ' x 7 . 'true' . ' )' x 7), 'ERR:too deep', 'groups nested 7 deep');
isnt_err(p('( ' x 6 . 'true' . ' )' x 6), 'groups nested 6 deep are accepted');
is(p(';;'), 'ERR:syntax error', 'a stray ;;');
is(p(''), '', 'an empty command');
is(p('   '), '', 'a blank command');
is(p('a &&'), 'a', 'a trailing &&');
is(p('| a'), 'a', 'a leading pipe');

for my $evil (['parens', '(' x 20000], ['dollars', '$(' x 20000], ['quotes', "'" x 20001], ['backticks', '`' x 9999],
              ['heredocs', "cat <<A\n" x 5000], ['semicolons', ';' x 60000], ['words', 'a ' x 30000], ['braces', '{ ' x 20000],
              ['mixed', '"$(`' x 10000]) {
    my ($n, $res) = steps(sub { scalar eval { Heavy::Shell::parse($evil->[1]) } });
    ok(defined $res && !$@, "adversarial input '$evil->[0]' does not die");
    ok(within($n, 40 * length $evil->[1]), sprintf("adversarial input '%s' (%d bytes) parses in at most 40 statements a byte (%d)", $evil->[0], length $evil->[1], $n));
    cheap(@$evil);
}
# What one statement costs is not counted (a split of the rest of a long line at every word): the CPU time of an uncounted parse
# shows it. The limit is several times what the worst of these inputs takes, so only a parse that became many times slower fails.
sub cheap {
    my ($name, $text) = @_;
    my $s = cpu_seconds(sub { eval { Heavy::Shell::parse($text) } });
    ok($s < 0.5, sprintf("adversarial input '%s' parses in under 0.5 s of CPU time (%.2f)", $name, $s));
}
sub isnt_err { ok($_[0] !~ /^ERR/, $_[1]) }
# --- zsh forms: a brace group closed on the same line, time before a compound command, here-strings ---------------------------
is(p('{ mvn test }'), '(mvn test)', 'zsh: a brace group may end without a ; before the }');
is(p('{ mvn test; }'), '(mvn test)', '... and the bash form still works');
is(p('{ echo a; echo b }'), '(echo a ; echo b)', '... after several commands');
is(p('echo }'), 'echo }', 'a } outside a brace group is a word');
is(p('{ echo } ; ls'), '(echo) ; ls', '... a } before a ; closes the group (zsh)');
is(p('time (mvn test)'), '(mvn test)', 'time before a subshell is not a command');
is(p('time -p { mvn test; }'), '(mvn test)', 'time -p before a brace group');
is(p('time mvn test'), 'time mvn test', 'time before a command is the command time');
is(p('time(x)'), 'ERR:syntax error', 'time( without a blank is not the keyword');
$r = Heavy::Shell::parse("bash <<< 'mvn test'");
is($r->{list}{seq}[0][0]{heredoc}, "mvn test\n", 'a here-string is kept like a heredoc body');
$r = Heavy::Shell::parse('bash <<< "$X"');
ok(!defined $r->{list}{seq}[0][0]{heredoc} && $r->{list}{seq}[0][0]{herestring_dyn}, 'a here-string with an expansion says so');

# --- substitutions in an unquoted heredoc body and inside ${...} -------------------------------------------------------------
sub subs_of { my ($t) = @_; my $r = Heavy::Shell::parse($t); return "ERR:$r->{error}" if $r->{error}; my $c = first_cmd($t); return join(' | ', map { d($_) } @{$c->{rsubs} || []}, map { @{$_->{subs}} } @{$c->{words}}) }
is(subs_of("cat <<EOF\n\$(mvn test)\nEOF\n"), 'mvn test', 'an unquoted heredoc body: the command substitution is found');
is(subs_of("cat <<EOF\nsay \"hi\" `mvn test` \$HOME\nEOF\n"), 'mvn test', '... a backtick one too, with a plain " in the text');
is(subs_of("cat <<'EOF'\n\$(mvn test)\nEOF\n"), '', 'a quoted delimiter: the body is text');
is(subs_of("cat <<\"EOF\"\n\$(mvn test)\nEOF\n"), '', '... with double quotes too');
is(subs_of("cat <<\\EOF\n\$(mvn test)\nEOF\n"), '', '... and with a backslash');
is(subs_of("cat <<EOF\n\\\$(mvn test)\nEOF\n"), '', 'an escaped dollar-paren in an unquoted body is text');
is(subs_of("cat <<EOF\n\$(mvn test\nEOF\n"), 'ERR:unbalanced parenthesis', 'an unbalanced substitution in a body is an error');
is(subs_of('echo ${x:-$(mvn test)}'), 'mvn test', 'a substitution inside ${...}');
is(subs_of('echo "${x:-`mvn test`}"'), 'mvn test', '... a backtick one, inside double quotes');
is(subs_of('echo ${a:-${b:-$(mvn test)}} "${c#"$(ls)"}"'), 'mvn test | ls', '... nested, and inside quotes in the braces');
is(subs_of('echo ${x:-{a,b}}'), '', 'a plain brace in ${...} stays text');
is(p('echo ${x:-$(a)} b'), 'echo $${x:-$(a)} b', '... the word is still one dynamic word');
for my $evil (['heredoc with substitutions', "cat <<A\n" . ('$(' x 3000) . "\nA\n"], ['nested ${', '${' x 20000], ['heredocs with bodies', "cat <<A\n\$(ls)\nA\n" x 3000], ['${ with quotes', '${x:-' . ('"$(' x 5000)]) {
    my @w; local $SIG{__WARN__} = sub { push @w, @_ };
    my ($n, $res) = steps(sub { scalar eval { Heavy::Shell::parse($evil->[1]) } });
    ok(defined $res && !$@ && !@w, "adversarial input '$evil->[0]' does not die or warn");
    ok(within($n, 40 * length $evil->[1]), sprintf("adversarial input '%s' (%d bytes) parses in at most 40 statements a byte (%d)", $evil->[0], length $evil->[1], $n));
    cheap(@$evil);
}


done();
