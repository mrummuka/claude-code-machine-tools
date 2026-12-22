# The full gate once, before the merge

Status: design, 2026-12-22, revised after an independent review.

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
time, the commit, the command and the seconds it took, written to a temporary file and renamed.

    gate-pass run                  run the repository's gate; when it exits 0, record HEAD's tree
    gate-pass check [<commit>]     exit 0 when the tree of <commit> (default HEAD) has a pass, 1 when not, 2 on any error

- `run` takes no command: it goes to the worktree's top level and runs the one line of `.gate-at-merge` as committed in HEAD, with stdin from
  /dev/null. So nobody can record a pass of something else, and a change that weakens the line shows in its diff.
- It first drops `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE` and `GIT_COMMON_DIR` (git exports them into hooks).
- The gate tests the files on disk, not a commit. `run` refuses, naming the paths, unless the working tree equals HEAD:
  `git status --porcelain --untracked-files=all --ignore-submodules=none` is empty and no file is marked assume-unchanged or
  skip-worktree (`git ls-files -v`). Ignored files are allowed, as the gate reads them.
- When HEAD or the working tree changed during the run, it records nothing and exits non-zero, naming what changed.
- A failed command records nothing, removes a pass of the same tree, and passes its exit code through. Exit 75 (`heavy` found no room,
  the gate did not run) changes no record. Of two runs of one tree the last to finish wins; no lock.
- `run` on a tree that has a pass says so and exits 0.
- A pass older than 7 days, dated in the future, empty or unreadable does not count.

### 2. The repository's opt-in and its pre-push hook

Opted in = a tracked file `.gate-at-merge` whose one line (the first that is not a comment; `#` starts a comment line) runs the full gate, for example `env -u SKIP_SLOW heavy -w 3 1500 bash scripts/pre-push.sh`.
The line unsets every variable that weakens that gate (dry run, allowed skips): a run with an escape hatch must never record.

| pushed | runs |
|---|---|
| deletes only | nothing |
| every updated remote ref is a branch (`refs/heads/*`), none of them the default branch or a branch that deploys | the quick checks (identity audit, validators: seconds), then one line that says `gate-pass run` before the merge |
| anything else: the default branch (also as `feature:main`), a tag, input it cannot read, no `origin/HEAD` | the full gate, unless every pushed commit has a pass |

That table has one owner, so the repositories' hooks do not each copy it:

    gate-pass push [<remote>]      reads git's pre-push lines on stdin; prints one line, `skip: why`, `quick: why` or `full: why`; exit 0

`skip`: deletes only, or every pushed commit has a pass. `quick`: the second row, and only when the merge guard is live. `full`:
everything else, any doubt or error included (still exit 0, with `full: ...`). A hook that gets no output or a non-zero exit must
treat it as full. `full` also when the remote is not `origin` (the guard knows a clone by its origin), and when
`.gate-at-merge` is neither on `origin/HEAD` nor in every pushed commit (not opted in: the guard would not stand behind a
quick push). Branches that deploy are further lines `deploys: <branch>` in `.gate-at-merge`, on the default branch or in a
pushed commit.

The quick path is taken only where the merge guard is live: the settings file names it and its target is executable. Elsewhere (another
machine, a cloud session, a broken link) the full gate runs at the push, as before, and the hook says why. History checks (the identity audit) stay
in the push hook, since a tree id does not cover them.

### 3. `hooks/merge-gate-guard`: the merge

A PreToolUse hook on Bash, in Perl, on `Heavy::Classify` (which already finds a command inside `bash -c`, `$(...)`, loops, `env`, `heavy`, and
ignores quoted text). It uses no network.

1. The text holds no `merge`: exit 0 at once, no child process, no module loaded.
2. For each `gh pr merge` (and `gh api .../pulls/N/merge`): the repository is `-R/--repo` or the URL, else the origin of the effective directory
   (the hook's cwd, `cd` and `env -C` before it). `GH_REPO` counts as `-R`. Through `gh api` only a `PUT` merges. Its clone is the current one if the origin matches, else one under `GATE_CLONES` (default `~/gits`).
3. Opted in = `.gate-at-merge` is on the clone's `origin/HEAD` (`origin/main` or `origin/master` where that is not set) or in the commit to be merged. Not opted in: allow, silently. No clone here: allow, with a message.
4. Opted in: `--match-head-commit` must be a literal 40-hex commit with a pass (`gate-pass check`, local). GitHub refuses the merge when the head is
   another commit, so no lookup is needed. `--auto` is denied (a later push would be merged); `--disable-auto` is allowed. A merge through `gh api` is denied: it is done with `gh pr merge`. So is a merge in the same call as
   `gate-pass run`: after `;` it would run also when the gate fails and removes the pass the hook has just seen.
5. A repository given as a variable, or text that cannot be parsed: deny when the current repository, or an opted-in one named in the text, is opted
   in; a variable as repository is always denied and asks for a literal, as is a directory that is one (`cd "$D"`) with no `-R`.
   "Cannot be parsed" also covers `bash -c` and `eval` with a variable in the string, and applies only to text that reads like a
   pull request merge (`gh` with `pr ... merge`, or `pulls/.../merge`).
6. A denial (exit 2) prints the exact commands to run, and that they are two separate calls: the gate, then the merge.
7. A failure after a merge was recognised denies; a failure before that allows.

## Limits

- The merge is a squash onto a default branch that may have moved, so the merged tree can differ from the tested one. The same holds
  with a gate at every push. During the pilot the gate also runs on the default branch once a day.
- Not seen: a merge in the browser, on another machine, or inside a script file.
- A pull request built elsewhere (a cloud session) has no pass here, so it needs one full run on this machine before its merge.
- Ignored inputs of the gate (local databases) are not part of the tree id; the 7 days bound that. An edit made and undone during the run is
  not seen.

## Order of work

1. `gate-pass` and its tests. 2. The guard and its tests, wired. 3. The pilot repositories, one after another; each one's instructions (and the global ones)
that say to push under `heavy` change with it, and its ignore patterns must cover linked `.venv` and `node_modules`. 4. After two days per repository, count pushes, full
runs, failures found only at the merge and red default branches, then decide on others. Rollback: delete `.gate-at-merge`; the hook and the guard then
behave as before.
