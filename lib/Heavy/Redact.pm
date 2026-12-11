# Heavy::Redact: the opt-in `redacted` text of a command (docs/design/decisions-log.md section 5): the command with what looks
# like a secret replaced, on one line, cut to 512 bytes. Pattern-based, so a secret it does not recognise stays: that is why
# it is opt-in, for a few days of debugging the classifier, and why there is no mode that keeps the text whole. Loaded only
# when the mode is on. Core Perl only.
package Heavy::Redact;
use strict;
use warnings;
use Heavy::Fs;
use Heavy::Shape;

my $VALUE = qr/'[^']*'|"(?:[^"\\]|\\.)*"|[^\s;&|()<>]*/;

sub redact {
    my ($text, $max) = @_;
    $max //= 512;
    my $s = $text;
    # 4. user information in a URL
    $s =~ s{(\b[A-Za-z][A-Za-z0-9+.-]*://)[^\s/@'"]*@}{$1<redacted>@}g;
    # 3. HTTP headers of curl, wget and http: the value after the colon
    if ($s =~ /\b(?:curl|wget|http|https|xh)\b/) {
        $s =~ s{(?<![\w-])(-H|--header)([\s=]+)('[^']*'|"(?:[^"\\]|\\.)*"|\S+)}{
            my ($opt, $sep, $v) = ($1, $2, $3);
            my $q = $v =~ /^(['"])/ ? $1 : '';
            my $in = length $q ? substr($v, 1, -1) : $v;
            $in =~ s/^([^:\s]+):.*\z/$1: <redacted>/s;
            "$opt$sep$q$in$q"
        }ge;
    }
    # 2. options whose name looks secret: --token X, --password=X; and -p X after mysql and psql
    $s =~ s{(?<![\w-])(--?[A-Za-z0-9][\w-]*)(=|\s+(?=[^\s-]))(?!<redacted)($VALUE)}{
        Heavy::Shape::secret_name($1) ? "$1$2<redacted>" : "$1$2$3"
    }ge;
    $s =~ s{(?<![\w-])(-p)(\s+(?=[^\s-])|(?=[^\s-]))($VALUE)}{"$1$2<redacted>"}ge if $s =~ /\b(?:mysql|mysqldump|mariadb|psql|pg_dump)\b/;
    # 1. assignments whose name looks secret: NAME=value, also as -DNAME=value
    $s =~ s{((?:^|[\s;&|(?]|-[A-Za-z]))([A-Za-z_][\w.]*)=(?!<redacted)($VALUE)}{
        Heavy::Shape::secret_name($2) ? "$1$2=<redacted>" : "$1$2=$3"
    }ge;
    # 5. long runs of base64 or hex characters
    $s =~ s{[A-Za-z0-9+/=_-]{32,}}{'<redacted:' . length($&) . '>'}ge;
    # 6. one line
    $s = Heavy::Fs::one_line($s);
    return cut($s, $max);
}

# At most $max bytes of UTF-8, never half a character.
sub cut {
    my ($s, $max) = @_;
    my $b = $s;
    utf8::encode($b);
    return $s if length $b <= $max;
    $b = substr($b, 0, $max);
    while (length $b) {    # a cut inside a character leaves bytes that are not UTF-8: take them off
        my $chars = $b;
        return $chars if utf8::decode($chars);
        $b = substr($b, 0, -1);
    }
    return '';
}

1;
