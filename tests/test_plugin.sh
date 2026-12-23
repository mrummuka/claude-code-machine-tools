#!/bin/bash
# test_plugin.sh — the opt-in Claude Code plugin (plugin/, .claude-plugin/marketplace.json; docs/design/packaging.md): the shim that
# stands between the hook and the installed heavy-guard (it passes the payload on, and whatever the guard does, it stays silent and
# exits 0 unless the guard gave a decision), and `claude plugin validate` of the plugin and the marketplace.
#
#   test_plugin.sh        (skips the validate cases, with a notice, when no `claude` is on the PATH)
#
# Nothing here touches the real home or the real Claude configuration: validate reads files only, and runs with a throwaway HOME
# and CLAUDE_CONFIG_DIR.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SHIM=$ROOT/plugin/hooks/run-guard
T=$(mktemp -d "${TMPDIR:-/tmp}/heavy-plugin.XXXXXX" | sed "s#//*#/#g")
T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
unset HEAVY_GUARD_BIN HEAVY_TRACE HEAVY_TEST
export HOME="$T/home" CLAUDE_CONFIG_DIR="$T/claude" XDG_CONFIG_HOME="$T/xdg" XDG_STATE_HOME="$T/xdg"
mkdir -p "$HOME/.local/bin" "$CLAUDE_CONFIG_DIR"

if [ ! -x "$SHIM" ]; then bad "plugin/hooks/run-guard exists and is executable"; echo "$pass passed, $fail failed"; exit 1; fi
ok "plugin/hooks/run-guard exists and is executable"
head -1 "$SHIM" | grep -q '^#!/bin/sh' && ok "the shim is POSIX sh" || bad "the shim is not #!/bin/sh"

# fake guards: each records its arguments and stdin, then does something
mk() { printf '#!/bin/sh\n%s\n' "$2" >"$T/$1"; chmod +x "$T/$1"; }
mk record 'printf "%s\n" "$@" >"$0.args"; cat >"$0.in"; exit 0'
mk deny 'cat >/dev/null; printf "%s" "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"x\"}}"; exit 0'
mk die 'cat >/dev/null; echo "boom" >&2; exit 1'
mk exit2 'cat >/dev/null; echo "no" >&2; exit 2'
mk garbage 'cat >/dev/null; printf "this is not json\n"; exit 0'
mk garbage_rc 'cat >/dev/null; printf "{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\"}}"; exit 3'
mk partial 'cat >/dev/null; printf "{\"hookSpecificOutput\":{\"permissionDe"; exit 0'
mk silent 'cat >/dev/null; exit 0'
mk killed 'cat >/dev/null; kill -9 $$'
mk noisy 'cat >/dev/null; echo "diagnostic" >&2; exit 0'
printf '#!/bin/sh\nexit 0\n' >"$T/plain"   # not executable
run() {   # run GUARD [shim args]: OUT, ERR, RC; the payload on stdin is $PAYLOAD
  g=$1; shift
  OUT=$(printf '%s' "${PAYLOAD-}" | HEAVY_GUARD_BIN=$g perl -e 'alarm shift; exec @ARGV' 20 "$SHIM" "$@" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err")
}
PAYLOAD='{"tool_name":"Bash","tool_input":{"command":"mvn test"}}'

run "$T/missing" claude;  check "guard missing: exit 0, no output, no stderr" "$RC/$OUT/$ERR" "0//"
run "$T/plain" claude;    check "guard not executable: exit 0, no output, no stderr" "$RC/$OUT/$ERR" "0//"
run "$T" claude;          check "guard is a directory: exit 0, no output" "$RC/$OUT" "0/"
HOME=$T/nohome HEAVY_GUARD_BIN= perl -e 'alarm shift; exec @ARGV' 20 "$SHIM" claude </dev/null >"$T/o" 2>"$T/e"; check "no override and no guard in HOME/.local/bin: exit 0, silent" "$?/$(cat "$T/o")$(cat "$T/e")" "0/"
cp "$T/record" "$HOME/.local/bin/heavy-guard"
printf '%s' "$PAYLOAD" | env -u HEAVY_GUARD_BIN perl -e 'alarm shift; exec @ARGV' 20 "$SHIM" claude; check "no override: the guard in HOME/.local/bin is the one run" "$(tr '\n' ' ' <"$HOME/.local/bin/heavy-guard.args")" "--agent claude "
rm -f "$HOME/.local/bin/heavy-guard" "$HOME/.local/bin/heavy-guard.args" "$HOME/.local/bin/heavy-guard.in"
run "$T/record" claude
check "guard present: the arguments are --agent claude" "$(cat "$T/record.args" | tr '\n' ' ')" "--agent claude "
check "guard present: stdin is passed through unchanged" "$(cat "$T/record.in")" "$PAYLOAD"
run "$T/record" claude --post
check "the post hook: --agent claude --post" "$(cat "$T/record.args" | tr '\n' ' ')" "--agent claude --post "
check "guard present, silent: exit 0, no output" "$RC/$OUT" "0/"
PAYLOAD=$(printf '{"tool_name":"Bash","tool_input":{"command":"echo \\"a\\\\nb\\" && ls"}}\n\n  tail')   # quotes, backslashes, a blank line: byte for byte
run "$T/record" claude
check "stdin with quotes, backslashes and blank lines is passed byte for byte" "$(cat "$T/record.in" | od -An -c | tr -d ' \n')" "$(printf '%s' "$PAYLOAD" | od -An -c | tr -d ' \n')"
PAYLOAD='{"tool_name":"Bash","tool_input":{"command":"mvn test"}}'
run "$T/deny" claude
check "the guard's decision is passed on as it is, exit 0" "$RC/$OUT" '0/{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"x"}}'
run "$T/die" claude;       check "guard dies (exit 1): exit 0, no output" "$RC/$OUT" "0/"
run "$T/exit2" claude;     check "guard exits 2 (which would block the call): exit 0, no output" "$RC/$OUT" "0/"
run "$T/garbage" claude;   check "guard prints garbage: exit 0, nothing on stdout" "$RC/$OUT" "0/"
run "$T/garbage_rc" claude;check "guard prints a decision but exits 3: exit 0, nothing on stdout" "$RC/$OUT" "0/"
run "$T/partial" claude;   check "guard prints half a decision: exit 0, nothing on stdout" "$RC/$OUT" "0/"
run "$T/killed" claude;    check "guard killed by a signal: exit 0, nothing on stdout" "$RC/$OUT" "0/"
run "$T/noisy" claude;     check "the guard's own stderr line is not the shim's: exit 0, no output" "$RC/$OUT" "0/"
run "$T/deny" claude --post; check "the post hook never speaks: a decision on --post is dropped" "$RC/$OUT" "0/"
PAYLOAD=''; run "$T/record" claude
check "no stdin at all: exit 0" "$RC" 0
PAYLOAD='{"tool_name":"Bash","tool_input":{"command":"mvn test"}}'
check "the shim holds no logic of the guard: it is short (under 30 lines)" "$([ "$(wc -l <"$SHIM")" -lt 30 ] && echo yes)" yes
check "the shim writes nowhere (no redirection to a file, no mkdir, no touch)" "$(grep -cE '>[^&/ ]|>> |mkdir|touch|tee |mktemp' "$SHIM")" 0
# a guard that hangs is ended by the guard's own 3 s alarm, not by the shim (a hook timeout bounds the shim too): the real guard, told to hang
export HEAVY_TEST=1 HEAVY_GUARD_FAULT=hang HEAVY_STATE_DIR=$T/hangstate HEAVY_CONFIG_DIR=$T/hangconf
# (Alarms.pm notes every alarm the guard sets: one of 3 s and no `alarm 0` after it is a guard that was cut there)
mkdir -p "$T/alarms"
cat >"$T/alarms/Alarms.pm" <<'PM'
package Alarms;
BEGIN { *CORE::GLOBAL::alarm = sub { if ($0 =~ /heavy-guard/) { open my $h, ">>", $ENV{ALARMS}; print $h "$_[0]\n"; close $h } CORE::alarm($_[0]) } }
1;
PM
export ALARMS=$T/alarms/log PERL5OPT="-I$T/alarms -MAlarms"
PAYLOAD='{"tool_name":"Bash","tool_input":{"command":"ls"},"session_id":"s"}' run "$ROOT/bin/heavy-guard" claude
unset ALARMS PERL5OPT HEAVY_TEST HEAVY_GUARD_FAULT HEAVY_STATE_DIR HEAVY_CONFIG_DIR
check "a real guard that hangs: ended by its own alarm of 3 s, the shim exits 0 and says nothing" "$RC/$OUT/$(tr '\n' ' ' <"$T/alarms/log")" "0//3 "
# stdin reaches the real guard intact, in every shell the shim may run under (a 1 MB payload: the command is far over what the guard keeps)
big=$(perl -e 'print q~{"tool_name":"Bash","session_id":"s","tool_input":{"command":"echo ~, "x" x 1000000, q~"}}~')
mk cksum 'cksum >"$0.sum"; exit 0'
want=$(printf '%s' "$big" | cksum)
for sh in sh bash zsh dash ksh; do
  command -v $sh >/dev/null 2>&1 || { echo "skip stdin through $sh: not installed"; continue; }
  rm -f "$T/cksum.sum"; printf '%s' "$big" | HEAVY_GUARD_BIN=$T/cksum $sh "$SHIM" claude
  check "1 MB of stdin reaches the guard intact under $sh" "$(cat "$T/cksum.sum" 2>/dev/null)" "$want"
  HEAVY_STATE_DIR=$T/s.$sh HEAVY_CONFIG_DIR=$T/c.$sh; export HEAVY_STATE_DIR HEAVY_CONFIG_DIR; out=$(printf '%s' "$big" | HEAVY_GUARD_BIN=$ROOT/bin/heavy-guard $sh "$SHIM" claude 2>&1); rc=$?
  check "... and the real guard answers it under $sh: exit 0, nothing said" "$rc/$out" "0/"
  unset HEAVY_STATE_DIR HEAVY_CONFIG_DIR
done
check "the shim makes no network call" "$(grep -ciE 'curl|wget|nc |/dev/tcp' "$SHIM")" 0

# --- the manifests -------------------------------------------------------------------------------------------------------------
json() { perl -MJSON::PP -e 'local $/; my $j = eval { decode_json(<STDIN>) } or do { print "invalid JSON\n"; exit }; my $v = $j; for my $k (split /\./, $ARGV[0]) { $v = ref $v eq "ARRAY" ? $v->[$k] : ref $v eq "HASH" ? $v->{$k} : undef } print ref $v ? JSON::PP->new->canonical->encode($v) : defined $v ? $v : "-"' "$1"; }
P=$ROOT/plugin/.claude-plugin/plugin.json H=$ROOT/plugin/hooks/hooks.json M=$ROOT/.claude-plugin/marketplace.json
check "plugin.json: the name" "$(json name <"$P")" heavy-guard
check "plugin.json: a pinned version" "$(json version <"$P" | grep -cE '^[0-9]+\.[0-9]+\.[0-9]+$')" 1
check "marketplace.json: name and the one plugin, from ./plugin" "$(json name <"$M")/$(json plugins.0.name <"$M")/$(json plugins.0.source <"$M")" "machine-tools/heavy-guard/./plugin"
check "hooks.json: PreToolUse on Bash runs the shim with claude" "$(json hooks.PreToolUse.0.matcher <"$H")/$(json hooks.PreToolUse.0.hooks.0.command <"$H")/$(json hooks.PreToolUse.0.hooks.0.args <"$H")" 'Bash/${CLAUDE_PLUGIN_ROOT}/hooks/run-guard/["claude"]'
check "hooks.json: PostToolUse on Bash is async, with --post" "$(json hooks.PostToolUse.0.matcher <"$H")/$(json hooks.PostToolUse.0.hooks.0.async <"$H")/$(json hooks.PostToolUse.0.hooks.0.args <"$H")" 'Bash/true/["claude","--post"]'
check "hooks.json: the async post hook has a timeout of 5 s or less too" "$([ "$(json hooks.PostToolUse.0.hooks.0.timeout <"$H")" -le 5 ] 2>/dev/null && echo yes)" yes
check "hooks.json: a timeout of 5 s or less on the blocking hook" "$([ "$(json hooks.PreToolUse.0.hooks.0.timeout <"$H")" -le 5 ] && echo yes)" yes
check "hooks.json: no other event than PreToolUse and PostToolUse (nothing that costs context or runs on its own)" "$(perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print join ",", sort keys %{ $j->{hooks} }' <"$H")" "PostToolUse,PreToolUse"
check "the plugin has only wiring: no bin, skills, agents, commands, MCP servers or monitors, no scripts but the shim" "$(cd "$ROOT/plugin" && find . -type f | sort | tr '\n' ' ')" "./.claude-plugin/plugin.json ./hooks/hooks.json ./hooks/run-guard "
check "plugin.json declares no network hosts and no extra components" "$(perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print join ",", sort grep { !/^(?:name|version|description|author|license|homepage|repository|keywords)$/ } keys %$j' <"$P")" ""
check "no file of the plugin is a link (a link out of the plugin is rejected by Claude Code)" "$(find "$ROOT/plugin" -type l | wc -l | tr -d ' ')" 0

# --- claude plugin validate -------------------------------------------------------------------------------------------------------
if command -v claude >/dev/null 2>&1; then
  v() { VOUT=$(perl -e 'alarm shift; exec @ARGV' 60 claude plugin validate "$@" 2>&1 </dev/null); VRC=$?; }
  v "$ROOT/plugin";  check "claude plugin validate plugin/: passes" "$VRC" 0; [ $VRC = 0 ] || echo "$VOUT"
  v "$ROOT";         check "claude plugin validate . (the marketplace): passes" "$VRC" 0; [ $VRC = 0 ] || echo "$VOUT"
  v --strict "$ROOT/plugin"; check "claude plugin validate --strict plugin/: no warnings either" "$VRC" 0; [ $VRC = 0 ] || echo "$VOUT"
  mkdir -p "$T/bad/.claude-plugin"; printf '{"version":"1"}' >"$T/bad/.claude-plugin/plugin.json"
  v "$T/bad"; check "validate can fail (a plugin.json without a name is refused): the test is not vacuous" "$([ $VRC != 0 ] && echo failed)" failed
else
  echo "skip claude plugin validate: no claude on the PATH"
fi
echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
