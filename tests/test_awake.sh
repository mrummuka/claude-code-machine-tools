#!/usr/bin/env bash
# test_awake.sh: bin/awake against stub osascript and caffeinate (no real Amphetamine, no real sleep prevention).
#   STUB=ok      Amphetamine answers and gives an indefinite session
#   STUB=finite  Amphetamine answers but the session has an end time  -> fallback
#   STUB=silent  Amphetamine does not answer (osascript fails)        -> fallback
set -u
BIN=${AWAKE_BIN:-$(cd "$(dirname "$0")/.." && pwd)/bin/awake}
T=$(mktemp -d); mkdir -p "$T/bin"; trap 'for f in "$T"/state*/caffeinate.pid; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null; done; rm -rf "$T"' EXIT
cat > "$T/bin/osascript" <<'STUB'
#!/usr/bin/env bash
cmd="$*"; echo "$cmd" >> "$AWAKE_LOG"
[ "${STUB:-ok}" = silent ] && exit 1
case "$cmd" in
  *"get session is active"*) echo true ;;
  *"get session time remaining"*) [ "$STUB" = finite ] && echo 3600 || echo 0 ;;
esac
STUB
printf '#!/bin/bash\necho "caffeinate $*" >> "$AWAKE_LOG"\nexec /bin/sleep 600\n' > "$T/bin/caffeinate"; chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" AWAKE_TIMEOUT=3 AWAKE_LOG="$T/log"
fail=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fail=1; }
run() { STUB=$1 AWAKE_STATE="$T/state.$1" "$BIN" "${@:2}"; }

: > "$T/log"; out=$(run ok 2>&1)
echo "$out" | grep -q "indefinite" && ok "Amphetamine answers: indefinite session reported" || bad "no indefinite report: $out"
grep -q "duration:0" "$T/log" && ok "started with duration 0" || bad "duration 0 not used"
grep -q "displaySleepAllowed:false" "$T/log" && ok "display kept awake by default" || bad "display flag wrong"
grep -q "^caffeinate" "$T/log" && bad "caffeinate started although Amphetamine worked" || ok "no caffeinate when Amphetamine works"
: > "$T/log"; run ok --display-sleep-ok >/dev/null 2>&1; grep -q "displaySleepAllowed:true" "$T/log" && ok "--display-sleep-ok passes through" || bad "--display-sleep-ok ignored"

: > "$T/log"; out=$(run finite 2>&1)
grep -q "^caffeinate -dims" "$T/log" && ok "a finite session falls back to caffeinate -dims" || bad "no fallback on a finite session: $out"
p=$(cat "$T/state.finite/caffeinate.pid" 2>/dev/null); kill -0 "$p" 2>/dev/null && ok "fallback pid tracked and alive" || bad "fallback pid missing"
out=$(run finite 2>&1); echo "$out" | grep -q "already running" && ok "second start does not start a second caffeinate" || bad "duplicate caffeinate: $out"
run finite --off >/dev/null 2>&1; sleep 0.5; kill -0 "$p" 2>/dev/null && bad "--off left caffeinate running" || ok "--off ends the fallback"

: > "$T/log"; out=$(run silent 2>&1)
echo "$out" | grep -q "no answer" && ok "silent Amphetamine reported" || bad "silent case not reported: $out"
p=$(cat "$T/state.silent/caffeinate.pid" 2>/dev/null); kill -0 "$p" 2>/dev/null && ok "silent Amphetamine: fallback running" || bad "silent: no fallback"
run silent --status 2>&1 | grep -q "running (pid" && ok "--status sees the fallback" || bad "--status misses the fallback"
run silent --off >/dev/null 2>&1; run silent --status >/dev/null 2>&1; [ $? = 1 ] && ok "--status exits 1 when nothing runs" || bad "--status exit code wrong"
"$BIN" --bogus >/dev/null 2>&1; [ $? = 2 ] && ok "unknown option exits 2" || bad "unknown option accepted"
[ $fail = 0 ] && echo "all tests passed" || { echo "SOME TESTS FAILED"; exit 1; }
