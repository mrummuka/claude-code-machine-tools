# The full gate once, before the merge

Status: design, 2026-12-22.

## Problem

A pre-push hook that runs the whole suite makes every push a heavy job: it waits in line for `heavy`, then runs for minutes. Work
is pushed often (each finished step, so nothing lives only on one disk), but only the version that is merged needs the full
gate. In one repository 232 pushes in 11 days served 106 merged pull requests.

## Goals

- A push to a branch takes seconds and needs no `heavy`.
- No pull request is merged by a session unless the full gate passed on this machine for its head: today's promise.
- The same tree is not tested twice.
- Opt-in per repository. A repository that does nothing keeps its gate as it is.

Not goals: remote enforcement (branch protection is not available for private repositories on a free plan); choosing tests by
changed file.

## Parts

### 1. `bin/gate-pass`: the record

A pass is a file named by the git **tree** id in `<git common dir>/gate-pass/`, so all worktrees of a clone share it. It holds the
time, the commit, the command and the seconds it took.

    gate-pass run <command...>     run the command; when it exits 0, record HEAD's tree
    gate-pass check [<commit>]     exit 0 when the tree of <commit> (default HEAD) has a pass, 1 when not, 2 on any error

- The gate tests the files on disk, not a commit. So `run` refuses to start unless the working tree equals HEAD (nothing staged,
  changed or untracked; ignored files are allowed, as the gate reads them), and records nothing when HEAD or the working tree
  changed while the command ran.
- A failed command records nothing, removes an earlier pass of the same tree, and passes its exit code through.
- `run` on a tree that has a pass says so and exits 0 without running. `--force` runs it again.
- A pass older than 7 days does not count (ignored inputs, tools and dates drift); the next `run` deletes it.

### 2. The repository's opt-in and its pre-push hook

Opted in = a tracked file `.gate-at-merge` whose one line is the command that runs the full gate, for example
`heavy -w 3 1500 gate-pass run bash scripts/pre-push.sh`. The hook then decides by the pushed refs:

| pushed | runs |
|---|---|
| deletes only | nothing |
| any ref to the default branch, or input it cannot read | the full gate, unless the pushed tree has a pass |
| anything else | the quick checks (identity audit, validators: seconds), then one line that names the command of `.gate-at-merge` |

### 3. `hooks/merge-gate-guard.sh`: the merge

A PreToolUse hook on Bash. For a command that runs `gh pr merge` (as a command, not as text inside a quoted message):

1. Find the repository: `-R/--repo`, else the directory the command runs in; and its local clone.
2. Not opted in on the default branch as last fetched, nor in the pull request's head: allow.
3. Ask GitHub for the pull request's head commit, fetch it, run `gate-pass check` on it.
4. No pass: deny, and print the command of `.gate-at-merge` to run in a worktree of that branch.
5. `--match-head-commit` must be given and equal the commit that was checked: otherwise a push between the check and the merge
   slips in untested.
6. Anything it cannot work out in an opted-in repository (no network, a command it cannot parse, two merges in one command): deny,
   and say why.

## Limits

- The merge is a squash onto a default branch that may have moved, so the merged tree can differ from the tested one. The same
  holds with a gate at every push.
- A merge in the browser, through `gh api`, or on another machine is not seen by the guard.
- Ignored inputs of the gate (local databases) are not part of the tree id; the 7 days bound that.

## Order of work

1. `gate-pass` and its tests. 2. The guard and its tests. 3. A few pilot repositories, one after another. 4. After two days, count pushes, full runs, failures found
only at the merge and red default branches, then decide on other repositories. Rollback: delete `.gate-at-merge`; the hook and the guard
then behave as before.
