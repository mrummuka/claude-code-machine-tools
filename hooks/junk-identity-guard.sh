#!/bin/bash
# PreToolUse + PostToolUse (Bash) hook: no `git push` may carry commits whose author or committer is a throwaway
# identity (an email whose domain has no dot: t@t, root@localhost). Blocks (exit 2) before the push; after a push it
# reports junk that the push's own pre-push hook committed into the real repository.
# Why: a test run by a pre-push hook built a temp repo with `-c user.email=t@t`; git exports GIT_DIR into hooks, so the
# commits landed in the REAL repo and were pushed, and Vercel mailed "t@t attempted to deploy ... not a member of the
# team".
# What is checked: the commits reachable from HEAD and from every ref the command names (src of src:dst), or from
# all local branches for --all/--mirror, that are on no remote. Test: hooks/test_junk_identity_guard.sh
# JUNK_EMAIL_RE overrides the pattern (extended regex, matched against each email). Needs jq (without it the hook says so
# and exits 1, a visible non-blocking error). Only a `git push` written as a command of its own is recognised: not one
# hidden in `bash -c "..."` or after a global option other than -c and -C (`git --no-pager push`).
set -uf   # -f: no globbing of a `*` refspec below
RE=${JUNK_EMAIL_RE:-'^[^@]*@[^.@]*$'}

command -v jq >/dev/null 2>&1 || { echo "junk-identity-guard: jq is not installed, so this push was NOT checked for throwaway identities" >&2; exit 1; }
input=$(cat)
cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null)
event=$(printf '%s' "$input" | jq -r '.hook_event_name // "PreToolUse"' 2>/dev/null)
cwd=$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)
[ -n "$cwd" ] || cwd=$PWD

Q='("[^"]*"|'"'"'[^'"'"']*'"'"'|[^ ;&|()]+)'   # one word: double-quoted, single-quoted or bare
push_re="(^|[;&|( ])git( +-c +$Q| +-C +$Q)* +push( |\$|[;&|)])"
printf '%s' "$cmd" | grep -Eq "$push_re" || exit 0
# the first `git ... push` on the line: its own -C, and the `cd`s that come BEFORE it, set where the push runs
m=$(printf '%s' "$cmd" | grep -Eo "(^|[;&|( ])git( +-c +$Q| +-C +$Q)* +push" | head -1)
before=${cmd%%"$m"*}
unq() { local d=${1#[\"\']}; printf '%s' "${d%[\"\']}"; }

# Where: `cd <dir>` before the push, then `git -C <dir>`, relative to the hook's cwd. A directory that cannot be
# resolved here (a $VAR, a typo) falls back to the hook's cwd: never a silent pass.
start=$cwd
while read -r d; do
  [ -n "$d" ] || continue
  d=$(unq "$d")
  case "$d" in /*) cwd=$d ;; ~*) cwd=${d/#\~/$HOME} ;; *) cwd=$cwd/$d ;; esac
done < <( { printf '%s' "$before" | grep -Eo "(^|[;&| ])cd +$Q" | sed -E 's/^.*cd +//'
            printf '%s' "$m" | grep -Eo " -C +$Q" | sed -E 's/^ -C +//'; } )
git -C "$cwd" rev-parse --git-dir >/dev/null 2>&1 || cwd=$start
git -C "$cwd" rev-parse --git-dir >/dev/null 2>&1 || exit 0

# What: the words after `push`, up to the end of that command.
rest=${cmd#*"$m"}; rest=${rest%%[;&|)]*}
revs=(HEAD); first=1
for w in $rest; do
  case "$w" in
    --all|--mirror) revs=(--branches); break ;;
    -*) continue ;;
  esac
  if [ $first = 1 ]; then first=0; continue; fi   # the remote's name
  w=${w//[\'\"]/}; src=${w#+}; src=${src%%:*}
  [ -n "$src" ] && git -C "$cwd" rev-parse --verify -q "$src^{commit}" >/dev/null 2>&1 && revs+=("$src")
done

bad=$(git -C "$cwd" log --format='%h %ae %ce %s' "${revs[@]}" --not --remotes 2>/dev/null |
  awk -v re="$RE" '$2 ~ re || $3 ~ re {print "  " $0}')
[ -n "$bad" ] || exit 0

if [ "$event" = PostToolUse ]; then
  head="The pre-push hook of the push that just ran committed a throwaway identity into the REAL repository:"
  tail="Do not push again. A test built a temp repo but git acted on this one, because a git hook exports GIT_DIR and the other GIT_* variables: the test must run git without GIT_* (env without them). Drop the commits (reset the branch to what is on the remote; the work itself is elsewhere), fix the test, and file an issue in the repo."
else
  head="Blocked: this push would publish commits by a throwaway identity (author or committer email without a dot in its domain):"
  tail="Vercel mails \"not a member of the team\" for them and they pollute history. They usually come from a test that ran git without clearing GIT_* while a pre-push hook was running (GIT_DIR then points at the real repo). Do not push; drop the commits (git rebase --onto or reset to the remote tip), find the test, and file an issue."
fi
printf '%s\n%s\n%s\n' "$head" "$bad" "$tail" >&2
exit 2
