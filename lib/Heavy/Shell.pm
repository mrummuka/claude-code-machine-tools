# Heavy::Shell: a parser for the subset of POSIX sh that agents write (docs/design/classifier.md section 2).
# It never executes anything and never expands a variable: it only says which simple commands a command line contains,
# with their words, assignments and heredoc bodies. Core Perl only.
#
#   my $r = Heavy::Shell::parse($text);     # { list => NODE, funcs => { name => NODE } }  or  { error => REASON }
#
# Nodes:
#   { t => 'cmd',   words => [WORD...], assigns => [[name, value, WORD]...], heredoc => TEXT|undef, rsubs => [LIST...] }
#   { t => 'pipe',  cmds => [NODE...] }              commands that run together
#   { t => 'group', body => LIST, sub => 1|undef }     ( ... ) (sub is set: a subshell), { ...; }, a case statement
#   { t => 'list',  seq => [[NODE, SEP]...] }        SEP is the operator after the node: ; & && ||
# WORD: { s => text without quotes, raw => the source text, at => its offset in the text parsed, dyn => 1 when it has unexpanded parts ($X, a glob, ~, $(...)),
#        subs => [LIST...] the command substitutions and process substitutions inside it }.
#
# Flattened on purpose: if/while/until/for/case keywords are separators, so the commands of a loop body or an if branch
# are simply in the list (their order and the loop's repetition do not matter to a classifier). A for loop's word list
# is kept as the command `: WORDS` so that substitutions in it are still found. Redirections are recognised and dropped
# (a heredoc body and the targets of <<< and > are kept only for their substitutions). `[[ ... ]]` is one command.
#
# What it gives up on, and says so with `error` instead of guessing (the classifier then says `unknown`, which passes):
# an unbalanced quote, parenthesis or brace ('unbalanced quote', 'unbalanced parenthesis', 'unbalanced brace'), a stray
# `)` or `;;` ('syntax error'), a NUL byte ('nul byte'), more than 64 KiB ('too long'), more than 6 levels of nesting
# ('too deep'). The substitutions in an unquoted heredoc body and inside `${...}` are found like those of a double-quoted
# string; `$(( ))` is skipped, not parsed. zsh-only syntax parses as plain words, which is harmless.
package Heavy::Shell;
use strict;
use warnings;

our ($s, @pending, %funcs, $depth, $steps, $inbrace);
my $MAX_LEN   = 65536;
my $MAX_DEPTH = 6;
my $MAX_STEPS = 600_000;    # a bound on work, so no input can make the parser run long
my $END = qr/(?=[\s;&|()<>]|\z)/;

sub parse {
    my ($text) = @_;
    return { error => 'too long' } if length $text > $MAX_LEN;
    return { error => 'nul byte' } if index($text, "\0") >= 0;
    local $s = $text;
    local @pending;
    local %funcs;
    local $depth = 0;
    local $steps = 0;
    my $list;
    my $ok = eval { $list = parse_list('top'); 1 };
    unless ($ok) {
        my $e = $@;
        return { error => ref $e eq 'HASH' ? $e->{shell} : 'internal error' };
    }
    return { list => $list, funcs => {%funcs} };
}

sub fail { die { shell => $_[0] } }
sub step { fail('too long') if ++$steps > $MAX_STEPS }

# Blanks, line continuations and comments; newlines too when $nl. A newline is where a heredoc body starts.
sub ws {
    my ($nl) = @_;
    while (1) {
        next if $s =~ /\G(?:[ \t\r]+|\\\n)+/gc;
        next if $s =~ /\G#[^\n]*/gc;
        if ($nl && $s =~ /\G\n/gc) { heredocs() if @pending; next }
        last;
    }
}

sub heredocs {
    for my $h (splice @pending) {
        my $body = '';
        while (pos($s) < length $s) {
            $s =~ /\G([^\n]*)\n?/gc;
            my $line = $1;
            my $cmp = $line;
            $cmp =~ s/^\t+// if $h->{strip};
            last if $cmp eq $h->{delim};
            $body .= "$line\n";
        }
        $h->{cmd}{heredoc} = $body;
        push @{$h->{cmd}{rsubs}}, heredoc_subs($body) if !$h->{quoted} && $body =~ /[\$`]/;
    }
}

# The substitutions of an unquoted heredoc body: it is expanded like a double-quoted string, in which a `"` is just a character
# (a substitution in it nests through parse_list, which bounds the depth).
sub heredoc_subs {
    my ($body) = @_;
    local $s = $body;
    local @pending;
    my ($dyn, @subs) = (0);
    read_dq(\$dyn, \@subs, 1);
    return @subs;
}

# A list of pipelines. MODE: top, bt (the inside of backticks), paren (up to `)`), brace (up to `}`), case (up to `;;`).
sub parse_list {
    my ($mode) = @_;
    local $depth = $depth + ($mode eq 'top' ? 0 : 1);
    local $inbrace = $mode eq 'brace';
    fail('too deep') if $depth > $MAX_DEPTH;
    my @seq;
    while (1) {
        ws(1);
        my $at = pos($s) // 0;
        if ($s =~ /\G\z/gc) {
            fail($mode eq 'paren' ? 'unbalanced parenthesis' : $mode eq 'brace' ? 'unbalanced brace' : 'syntax error')
                unless $mode eq 'top' || $mode eq 'bt';
            last;
        }
        last if $mode eq 'paren' && $s =~ /\G\)/gc;
        last if $mode eq 'brace' && $s =~ /\G\}(?=[\s;&|()<>]|\z)/gc;
        if ($mode eq 'case') {
            last if $s =~ /\G(?:;;&|;;|;&)/gc;
            last if $s =~ /\G(?=esac$END)/;
        }
        fail('syntax error') if $s =~ /\G;;/;
        my $node = parse_pipeline();
        ws(0);
        my $sep = ';';
        if    ($s =~ /\G&&/gc)        { $sep = '&&' }
        elsif ($s =~ /\G\|\|/gc)      { $sep = '||' }
        elsif ($s =~ /\G;(?![;&])/gc) { }
        elsif ($s =~ /\G&(?!>)/gc)    { $sep = '&' }
        elsif ($s =~ /\G\n/gc)        { heredocs() if @pending }
        push @seq, [$node, $sep] if $node;
        fail('syntax error') if (pos($s) // 0) == $at;    # no progress: a stray `)` and the like
    }
    return { t => 'list', seq => \@seq };
}

sub parse_pipeline {
    my @cmds;
    while (1) {
        my $c = parse_command();
        push @cmds, $c if $c;
        ws(0);
        if ($s =~ /\G\|(?!\|)&?/gc) { ws(1); next }
        last;
    }
    return !@cmds ? undef : @cmds == 1 ? $cmds[0] : { t => 'pipe', cmds => \@cmds };
}

sub dummy { { s => $_[0], raw => $_[0], dyn => 0, subs => [] } }

sub parse_command {
    while (1) {
        ws(0);
        next if $s =~ /\G!(?=\s)/gc;
        next if $s =~ /\Gtime(?:\s+-p)?(?=\s+[({])/gc;    # time before a compound command: not a command of its own
        next if $s =~ /\G(?:then|do|else|elif|if|while|until|fi|done|esac)$END/gc;
        if ($s =~ /\G(?:for|select)(?=[\s(])/gc) {
            ws(0);
            if ($s =~ /\G\(\(/gc) { skip_arith(); next }
            read_word();
            ws(0);
            my $cmd = { t => 'cmd', words => [dummy(':')], assigns => [] };
            if ($s =~ /\Gin(?=[\s;])/gc) {
                while (1) {
                    ws(0);
                    last if $s =~ /\G(?:[;\n]|\z)/;
                    push @{$cmd->{words}}, read_word() // fail('syntax error');
                }
            }
            return $cmd if @{$cmd->{words}} > 1;
            next;
        }
        return parse_case() if $s =~ /\Gcase(?=\s)/gc;
        last;
    }
    return undef if $s =~ /\G(?:[|;&)\n]|\z)/;
    if ($s =~ /\G\(\(/gc) { skip_arith(); return redirs({ t => 'cmd', words => [dummy(':')], assigns => [] }) }
    if ($s =~ /\G\(/gc)   { return redirs({ t => 'group', sub => 1, body => parse_list('paren') }) }
    if ($s =~ /\G\{(?=\s)/gc) { return redirs({ t => 'group', body => parse_list('brace') }) }
    return simple();
}

sub parse_case {
    ws(0);
    my $subj = read_word();
    ws(1);
    $s =~ /\Gin(?=[\s;])/gc;
    my @seq;
    push @seq, [{ t => 'cmd', words => [dummy(':'), $subj], assigns => [] }, ';'] if $subj && @{$subj->{subs}};
    while (1) {
        ws(1);
        last if $s =~ /\Gesac$END/gc;
        fail('syntax error') if $s =~ /\G\z/;
        $s =~ /\G\(?(?:[^)'"\\]|'[^']*'|"(?:[^"\\]|\\.)*"|\\.)*\)/gcs or fail('syntax error');
        push @seq, @{parse_list('case')->{seq}};
    }
    return redirs({ t => 'group', body => { t => 'list', seq => \@seq } });
}

sub redirs {
    my ($node) = @_;
    while (1) { ws(0); redirect($node) or last }
    return $node;
}

sub simple {
    my $cmd = { t => 'cmd', words => [], assigns => [] };
    my $words = $cmd->{words};
    my $dbl = 0;    # inside [[ ... ]]
    while (1) {
        ws(0);
        last if $s =~ /\G(?:\z|\n)/;
        if ($dbl && $s =~ /\G(&&|\|\||[()<>])/gc) { push @$words, dummy($1); next }
        next if redirect($cmd);
        last if $s =~ /\G[|&;)]/;
        last if $inbrace && @$words && $s =~ /\G\}(?=[\s;&|()<>]|\z)/;    # zsh: `{ cmd }` needs no ; before the }
        if ($s =~ /\G\(/) {
            if (@$words == 1 && !@{$cmd->{assigns}} && $s =~ /\G\(\s*\)/gc) { return funcdef($words->[0]{s}) }
            fail('syntax error') unless !@$words && @{$cmd->{assigns}} && $s =~ /\G\([^)]*\)/gc;    # NAME=(array)
            next;
        }
        my $w = read_word() // fail('syntax error');
        if (!@$words) {
            if ($w->{raw} eq 'function') { ws(0); my $n = read_word() // fail('syntax error'); ws(0); $s =~ /\G\(\s*\)/gc; return funcdef($n->{s}) }
            if ($w->{raw} =~ /^([A-Za-z_]\w*)\+?=/) { push @{$cmd->{assigns}}, [$1, substr($w->{s}, length($1) + ($w->{raw} =~ /^\w+\+=/ ? 2 : 1)), $w]; next }
            $dbl = 1 if $w->{raw} eq '[[';
        }
        $dbl = 0 if $dbl && $w->{raw} eq ']]';
        push @$words, $w;
    }
    return $cmd;
}

sub funcdef {
    my ($name) = @_;
    ws(1);
    my $body = parse_command();
    $funcs{$name} = $body // { t => 'list', seq => [] };
    return undef;
}

# A redirection. Dropped, except for substitutions in its target and a heredoc, which goes onto the command.
sub redirect {
    my ($cmd) = @_;
    return 0 if $s =~ /\G[<>]\(/;
    return 0 unless $s =~ /\G\d*(<<<|<<-?|<&|>&|&>>|&>|>>|>\||<>|>|<)/gc;
    my $op = $1;
    ws(0);
    if ($op =~ /^<<-?$/) {
        my $w = read_word() // fail('syntax error');
        push @pending, { cmd => $cmd, delim => $w->{s}, strip => $op eq '<<-', quoted => $w->{raw} =~ /['"\\]/ ? 1 : 0 };
    } elsif ($op eq '<<<') {    # a here-string is a one-line heredoc
        my $w = read_word() // fail('syntax error');
        push @{$cmd->{rsubs}}, @{$w->{subs}};
        if ($w->{dyn}) { $cmd->{herestring_dyn} = 1; delete $cmd->{heredoc} } else { $cmd->{heredoc} = "$w->{s}\n"; delete $cmd->{herestring_dyn} }
    } elsif ($op =~ /&$/ && $s =~ /\G(?:\d+|-)/gc) {
    } else {
        my $w = read_word() // fail('syntax error');
        push @{$cmd->{rsubs}}, @{$w->{subs}};
    }
    return 1;
}

# One word, or undef where there is none (blank, operator, end). Quoting is removed in `s`, kept in `raw`.
sub read_word {
    my $start = pos($s) // 0;
    my ($txt, $dyn, $any, @subs) = ('', 0, 0);
    while (1) {
        ++$steps > $MAX_STEPS and fail('too long');
        last if $any && $s =~ /\G(?=[\s|&;()<>]|\z)/;    # the usual end of a word, before the long list below
        if ($s =~ /\G([^\s'"\\\$`|&;()<>*?\[]+)/gc) { $dyn = 1 if !$any && substr($1, 0, 1) eq '~'; $txt .= $1 }
        elsif ($s =~ /\G([*?\[])/gc)                { $txt .= $1; $dyn = 1 }
        elsif ($s =~ /\G\\\n/gc)                    { }
        elsif ($s =~ /\G\\(.)/gcs)                  { $txt .= $1 }
        elsif ($s =~ /\G\\\z/gc)                    { }
        elsif ($s =~ /\G'/gc)                       { $s =~ /\G([^']*)'/gc or fail('unbalanced quote'); $txt .= $1 }
        elsif ($s =~ /\G"/gc)                       { $txt .= read_dq(\$dyn, \@subs) }
        elsif ($s =~ /\G\$'/gc)                     { $s =~ /\G((?:[^'\\]|\\.)*)'/gcs or fail('unbalanced quote'); $txt .= ansi($1) }
        elsif (expansion(\$txt, \$dyn, \@subs))     { }
        elsif (!$any && $s =~ /\G[<>]\(/gc)         { my $b = pos($s); push @subs, parse_list('paren'); $txt .= substr($s, $b - 2, pos($s) - $b + 2); $dyn = 1 }
        else                                        { last }
        $any = 1;
    }
    return undef unless $any;
    my $raw = substr($s, $start, pos($s) - $start);
    $dyn = 0 if $raw eq '[' || $raw eq '[[';
    return { s => $txt, raw => $raw, dyn => $dyn, subs => \@subs, at => $start };
}

sub read_dq {    # after the opening quote; $here: the text of a heredoc body, which ends with the input
    my ($dyn, $subs, $here) = @_;
    my $txt = '';
    while (1) {
        ++$steps > $MAX_STEPS and fail('too long');
        if    ($here ? $s =~ /\G\z/gc : $s =~ /\G"/gc) { last }
        elsif ($here && $s =~ /\G"/gc)         { $txt .= '"' }
        elsif ($s =~ /\G([^"\\\$`]+)/gc)       { $txt .= $1 }
        elsif ($s =~ /\G\\([\$`"\\])/gc)       { $txt .= $1 }
        elsif ($s =~ /\G\\\n/gc)               { }
        elsif ($s =~ /\G\\/gc)                 { $txt .= '\\' }
        elsif (expansion(\$txt, $dyn, $subs))  { }
        else                                   { fail('unbalanced quote') }
    }
    return $txt;
}

# One $-expansion or backtick substitution, appended to the refs. 0 when the input is not at one.
sub expansion {
    my ($txt, $dyn, $subs) = @_;
    if ($s =~ /\G\$\(\(/gc) {
        my $b = pos($s);
        skip_arith();
        $$txt .= '$((' . substr($s, $b, pos($s) - $b);
    } elsif ($s =~ /\G\$\(/gc) {
        my $b = pos($s);
        push @$subs, parse_list('paren');
        $$txt .= '$(' . substr($s, $b, pos($s) - $b);
    } elsif ($s =~ /\G\$\{/gc) {
        my $b = pos($s);
        my $n = 1;
        local $depth = $depth + 1;    # a substitution inside the braces is a command of its own
        fail('too deep') if $depth > $MAX_DEPTH;
        while ($n) {
            ++$steps > $MAX_STEPS and fail('too long');
            if    ($s =~ /\G(?:[^{}'"\\\$`]+|\\.|'[^']*')/gcs) { }
            elsif ($s =~ /\G"/gc)  { my $d; read_dq(\$d, $subs) }
            elsif ($s =~ /\G\{/gc) { $n++ }
            elsif ($s =~ /\G\}/gc) { $n-- }
            elsif (expansion(\my $t, \my $d, $subs)) { }
            else { fail('unbalanced brace') }
        }
        $$txt .= '${' . substr($s, $b, pos($s) - $b);
    } elsif ($s =~ /\G(\$(?:[A-Za-z_]\w*|[0-9@*#?!\$-]))/gc) {
        $$txt .= $1;
    } elsif ($s =~ /\G\$/gc) {
        $$txt .= '$';
        return 1;
    } elsif ($s =~ /\G`/gc) {
        $s =~ /\G((?:[^`\\]|\\.)*)`/gcs or fail('unbalanced quote');
        my $raw = $1;
        (my $inner = $raw) =~ s/\\([`\\\$])/$1/g;
        $$txt .= "`$raw`";
        push @$subs, parse_sub($inner);
    } else {
        return 0;
    }
    $$dyn = 1;
    return 1;
}

# The text of backticks is a script of its own.
sub parse_sub {
    my ($text) = @_;
    local $s = $text;
    local @pending;
    return parse_list('bt');
}

# After `((` or `$((`: up to the matching `))`.
sub skip_arith {
    my $n = 2;
    while ($n) {
        ++$steps > $MAX_STEPS and fail('too long');
        if    ($s =~ /\G(?:[^()'"\\]+|\\.|'[^']*'|"(?:[^"\\]|\\.)*")/gcs) { }
        elsif ($s =~ /\G\(/gc) { $n++ }
        elsif ($s =~ /\G\)/gc) { $n-- }
        else { fail('unbalanced parenthesis') }
    }
}

sub ansi {
    my ($t) = @_;
    my %e = (n => "\n", t => "\t", r => "\r", '\\' => '\\', "'" => "'", '"' => '"', a => "\a", e => "\e");
    $t =~ s/\\(.)/exists $e{$1} ? $e{$1} : "\\$1"/ges;
    return $t;
}

1;
