# heavy v2: the command classifier

Part of the [heavy v2 design](heavy-v2.md). Feature 4: deciding, from a shell command string,
whether it starts heavy work, and how much.

## 1. Output

`classify(command, cwd, context) -> list of findings, one per simple command, plus a summary`.

Each finding has a **verdict**:

| Verdict | Meaning | Guard action when not wrapped |
|---|---|---|
| `light` | known to be cheap (`mvn --version`, `docker ps`, `npm view`) | pass |
| `quick` | a heavy tool narrowed to a small target (one test file, `pytest --lf`) | pass if it has a time limit (`heavy --quick`, `perl -e 'alarm ...'`, `timeout`); else deny with the quick form |
| `heavy` | needs the queue | deny with the wrapped form |
| `service` | never ends by itself (dev server, watch mode, emulator, `compose up`) | deny unless wrapped with a limit and backgrounded; watch modes denied with their one-shot form |
| `unknown` | not recognised | pass, logged |
| `wrapped` | already under `heavy` (or `heavy --quick` for quick verdicts) | pass |

and, for `heavy`, `quick` and `service`, **hints**: `width` (units), `mem` (bytes), `limit`
(seconds), and `reason` (which rule or resolver decided, for the deny message and the log).

The summary verdict of a command line is the most severe of its findings
(`service` > `heavy` > `quick` > `unknown` > `light`), excluding findings inside a `heavy`
wrapper. Width hints of a list are the maximum, not the sum: `a && b` runs one after the other.
Pipelines (`a | b`) run together, so their widths add, capped at the unit count.

## 2. Parsing: `Heavy::Shell`

A hand-written tokenizer and recursive-descent parser for the POSIX sh subset that agents write.
It never executes anything and never expands variables.

Handled:

- Quoting: `'...'`, `"..."` (with `\"`, `\\`, `\$`, `` \` ``), `$'...'`, backslash escapes, line
  continuations.
- Operators: `;`, newline, `&&`, `||`, `|`, `|&`, `&`, `( ... )`, `{ ...; }`, `!`.
- Redirections are recognised and dropped (`>`, `>>`, `<`, `2>&1`, `&>`, `<<<`, `>|`, `N>`).
- Heredocs: `<<EOF`, `<<-EOF`, `<<'EOF'`. The body is kept; when the command reading it is a shell
  (`bash`, `sh`, `zsh`, `bash -s`), the body is parsed as a script.
- Command substitution `$( ... )`, backticks, process substitution `<( ... )`, `>( ... )`: parsed
  recursively; each inner simple command is classified as well.
- `name() { ...; }` and `function name { ...; }` in the same command line: the body is stored and
  a later call of `name` is classified as its body.
- `for`/`while`/`until`/`if`/`case` bodies: the commands inside are classified (a loop of
  `mvn test` is heavy).
- Recursion depth limit 6, input size limit 64 KiB; beyond either, the finding is `unknown` with
  reason "too deep" or "too long" (never a crash, never a hang).

A word is kept as text with a flag "has unexpanded parts" (`$X`, `*`, `~`, `$(...)`). A command
whose first word has unexpanded parts (`$RUNNER test`) is `unknown`.

Rejected alternative: calling `bash -n` or a real shell to parse. It does not return a syntax
tree, would cost a process, and zsh syntax differs anyway. Rejected: pure regex matching (the
existing push guard's approach), which cannot tell `echo "mvn test"` from `mvn test`.

The Bash tool runs commands in the user's shell (zsh here). Agents write portable sh almost
always; zsh-only syntax (`=(...)`, glob qualifiers) parses as plain words, which is harmless.

## 3. Normalising a simple command

Steps, applied repeatedly until the head is stable:

1. Drop leading assignments `NAME=value` (remember them: `CI=1`, `JOBS=8` can matter to hints).
2. Unwrap wrappers, skipping their own options:
   `env [-i] [-u N] [N=v]...`, `command`, `builtin`, `exec`, `nohup`, `time [-p]`,
   `/usr/bin/time [-lp]`, `nice [-n N]`, `caffeinate [-dimsu]...`, `taskpolicy [opts]`,
   `sudo [opts]`, `doas`, `arch -arm64|-x86_64`, `xcrun`, `stdbuf ...`, `ionice`, `chronic`,
   `unbuffer`, `script -q /dev/null`, `timeout N`, `gtimeout N`.
   Time-limit wrappers (`timeout`, `gtimeout`, `perl -e 'alarm shift; exec @ARGV' N`) set a
   `has_limit` flag used for `quick` verdicts.
3. Re-dispatch runners to the tool they run:
   `npx [-y] X`, `pnpm exec X`, `pnpm dlx X`, `yarn dlx X`, `yarn exec X`, `bunx X`, `bun x X`,
   `uv run X`, `uvx X`, `poetry run X`, `pipenv run X`, `hatch run X`, `pdm run X`, `rye run X`,
   `bundle exec X`, `mise exec -- X`, `asdf exec X`, `direnv exec . X`, `nix develop -c X`.
   `python[3[.N]] -m X` becomes module `X`; `python -c '...'` scans the string for known tool
   names inside `subprocess`/`os.system` calls (best effort, logged as such).
4. Fan-out commands: `xargs [opts] X ...` and `parallel X` classify `X`, and multiply width by
   `-P N` when present. `find ... -exec X {} ;` / `-execdir` / `-ok` classify `X`. `watch X`
   classifies `X` and marks it `service`.
5. Shell strings: `sh|bash|zsh|dash [-l] [-e] -c STRING [args]` and `eval STRING...` parse STRING
   recursively. `source F` / `. F` and `bash F` / `sh F` read the script file `F` (section 5).
6. Paths: `/opt/x/bin/mvn`, `./mvnw`, `./gradlew`, `../gradlew` reduce to the tool name (`mvn`,
   `gradle`). A head that is a relative or absolute path to a file in the working tree that is not a
   known tool is a local script (section 5).
7. `heavy [options] <seconds> X...` marks everything in `X` as `wrapped` (still classified, for the
   log and for width advice). `heavy --quick <seconds> X` marks `wrapped-quick`.

The working directory for resolution is the hook's `cwd`, updated by `cd DIR` and `pushd DIR`
segments earlier in the same list (as the push guard already does), and by tool options
(`npm --prefix D`, `pnpm -C D`/`--dir D`, `yarn --cwd D`, `make -C D`, `mvn -f D/pom.xml`,
`gradle -p D`, `git -C D`). A directory that cannot be resolved (contains `$`) falls back to the
hook's cwd.

## 4. Built-in knowledge

Built-in rules live in `share/heavy/rules.default` (the same format users write, section 6), so
they are readable and are tested by the same parser. Anything that needs code (reading
`package.json`, extracting worker counts from flags) is a **resolver** in `Heavy::Classify`.

Default hints. Widths assume a 4-unit machine and are capped at the unit count; memory figures are
starting points to be replaced by learned values (heavy-v2.md, deferred work).

| Tool and form | Verdict | width / mem / limit | Notes |
|---|---|---|---|
| `mvn` / `mvnw` lifecycle goals (`compile`, `test`, `verify`, `package`, `install`, `-pl ... test`) | heavy | 3 / 4G / 1800 | width from `-T N` (or `-T 1C` = cores); advice: `-T 3` |
| `mvn --version`, `-v`, `help:*`, `dependency:tree` | light | | |
| `mvn -Dtest=One test` (one class) | quick | 1 / 2G / 300 | JVM start-up dominates |
| `gradle`/`gradlew` tasks `build`, `test`, `assemble*`, `check`, `connected*`, `lint*` | heavy | 3 / 4G / 1800 | width from `--max-workers N`; the Gradle daemon outlives the job (section 8) |
| `gradle --version`, `tasks`, `help`, `projects` | light | | starts a daemon, noted in the log |
| `npm|pnpm|yarn|bun` `test`, `t`, `run X`, `X` (pnpm/yarn script shorthand) | resolved (section 5) | | |
| `npm ci`, `npm install` (no args or with args), `pnpm install`, `yarn install`, `bun install` | heavy | 1 / 1G / 600 | open decision 2 in heavy-v2.md |
| `npm view|info|ls|outdated|config|whoami|help|--version|-v`, `npm pack --dry-run` | light | | |
| `node --test` | heavy | `--test-concurrency=N` or 2 / 1G / 900 | |
| `node --test FILE` (one file) | quick | 1 | |
| `node script.js` | unknown | | |
| `vitest run`, `vitest --run` | heavy | `--maxWorkers=N` or 3 / 2G / 900 | advice: `--maxWorkers=3` |
| `vitest` (watch is the default), `vitest watch`, `jest --watch`, `--watchAll` | service | | denied with the `run` form |
| `jest` | heavy | `-w N`/`--maxWorkers` or 3 / 2G / 900 | `--runInBand` gives width 1 |
| `jest FILE`, `vitest run FILE` (one file) | quick | 1 / 1G / 120 | |
| `pytest`, `python -m pytest`, `py.test` | heavy | `-n N` or 1 / 1G / 900 | `-n auto` counts as all units |
| `pytest PATH::test` or a single file, `--lf` with `-x` | quick | 1 / 512M / 120 | |
| `pytest --collect-only`, `--co`, `--version`, `-h`, `--fixtures` | light | | |
| `python -m unittest` (discover), `tox`, `nox` | heavy | 1 (tox/nox: 3) / 1G / 900 | |
| `python -m unittest tests.test_x` | quick | 1 | |
| `mypy`, `pyright`, `tsc` (no `--watch`) | heavy | 1 / 2G / 600 | `tsc --version` light; `tsc --watch` service |
| `eslint .`, `pylint`, `ruff check .` | eslint/pylint heavy 1; ruff light | | ruff is fast |
| `vite build`, `next build`, `webpack`, `rollup -c`, `astro build`, `nuxt build`, `turbo run X`, `nx run-many` | heavy | 2 (turbo/nx: 3) / 2G / 900 | |
| `vite`, `vite dev`, `next dev`, `npm run dev` (resolved), `webpack serve` | service | 1 / 1G / 3600 | |
| `playwright test` | heavy | `--workers=N` + 1 or 3 / 3G / 1800 | advice: `--workers=2` |
| `playwright install` | heavy | 1 / 1G / 900 | download and extraction |
| `cypress run` | heavy | 3 / 3G / 1800 | `cypress open` service |
| `cargo build|test|check|clippy|bench|run|install` | heavy | `-j N` or 3 / 3G / 1800 | advice: `-j 3` |
| `cargo --version|metadata|tree|fmt` | light | | |
| `go test` | heavy | `-p N` or 3 / 2G / 900 | |
| `go build|vet|generate` | heavy | 2 / 2G / 900 | `go version|env|list -m` light |
| `make`, `gmake`, `ninja`, `cmake --build`, `bazel build|test`, `meson compile` | heavy | `-j N` or 2 (bazel 4) / 2G / 1800 | `make -n`, `-q`, `help`, `clean` light |
| `xcodebuild` (build, test, archive) | heavy | 4 / 6G / 3600 | `-list`, `-version`, `-showsdks` light |
| `swift build|test` | heavy | 3 / 3G / 1800 | |
| `emulator -avd X`, Android emulator binaries | service | 2 / 4G / 3600 | |
| `java -jar X` | heavy | 1 / 1G / 900 | `java -version` light |
| `docker`, `podman`, `container` | see [containers.md](containers.md) | | |
| `git push` (not `--no-verify`, not `--dry-run`) | resolved: heavy only when a pre-push hook runs heavy work | hook's verdict | section 5 |
| `git commit` with a pre-commit hook | resolved likewise | | |
| `pre-commit run --all-files` | heavy | 2 / 1G / 900 | |
| `mutmut run`, `stryker run`, `cosmic-ray exec` | heavy | 3 / 2G / 3600 | mutation sweeps |
| `ffmpeg`, `HandBrakeCLI` | heavy | 2 / 1G / 3600 | |
| `brew install|upgrade|reinstall` | heavy | 1 / 1G / 1800 | may build from source |
| `pip install`, `uv sync`, `poetry install` | heavy | 1 / 1G / 600 | open decision 2 |

Anything not in the table and not matched by a rule is `unknown`.

## 5. Resolvers that read files

These read at most a few small files and only on the matching path.

- **Package scripts** (`npm test`, `npm run X`, `pnpm X`, `yarn X`, `bun run X`): read
  `package.json` in the effective directory (64 KiB cap), parse with `JSON::PP`, take
  `scripts.X` (plus `preX`/`postX` for npm), and classify that string recursively (depth 4, with
  a visited set against `"a": "npm run b", "b": "npm run a"`). `npm-run-all`, `run-s`, `run-p`
  and `concurrently` arguments are script names or commands and are followed. Workspaces flags
  (`-w`, `--workspaces`, `--filter`, `-r`) make the verdict the worst over the matching
  workspaces' scripts, or `heavy` with width 3 when they cannot be enumerated cheaply. A
  missing `package.json` or script: `unknown`.
- **Local scripts** (`./x.sh`, `bash x.sh`, `sh x.sh`, `source x.sh`, a path head that is a
  regular file of at most 64 KiB starting with a `#!` naming a shell, or with a `.sh` name): the
  file is parsed as a script, one level deep (commands that call other local scripts inside it
  are `unknown`, not followed). Binary or other-language scripts are `unknown`.
- **Git hooks** (`git push`, `git commit`): find the hooks directory (`core.hooksPath` read from
  `.git/config` text when present, else `.git/hooks`; also `.husky/` and `.githooks/` when
  `hooksPath` points there) and classify the `pre-push` or `pre-commit` script as a local
  script. Heavy contents make the push heavy, with the hook's width. A push with no hook, or a
  hook that only lints, stays `light`. This replaces the person's memory of which repos have a
  test-running pre-push hook.

Cost: one `stat` and a read per file. `JSON::PP` load (about 5 ms) only for package scripts.

## 6. Rules files

### Format

Line-based, one rule per line, `#` comments, blank lines ignored:

```
# verdict   options                 pattern (glob over the normalised command)
heavy       -w 3 -m 4G -t 1800      mvn *
light                               mvn --version
heavy       -w 2                    ./scripts/build-all.sh *
quick       -t 120                  pytest tests/unit/*
service     -t 3600                 npm run storybook
light                               make lint
heavy       -w 4 -m 8G              ollama run *
```

- `verdict` is one of `heavy`, `quick`, `service`, `light`.
- `options` use `heavy`'s own spelling: `-w N`, `-m SIZE`, `-t SECONDS`.
- `pattern` is matched against the normalised command (section 3): head and arguments joined by
  single spaces, after unwrapping and runner re-dispatch. `*` matches any text including spaces,
  `?` one character, everything else literally; the match is anchored at both ends. So
  `mvn *` matches `mvn test` and `mvn -q verify`, but not `mvnw test` (normalisation already
  turned `./mvnw` into `mvn`).
- Package script names can be targeted as `npm run X` regardless of which manager ran them
  (`pnpm X`, `yarn X` normalise to `npm run X`).

Why this format: it needs no parser library on the hot path, a person can read and edit it, the
existing tools' conventions (`HEAVY_*` variables, ticket files) are already plain text, and a
line format can be inspected with `grep`. Rejected: JSON (module load on every matching call,
awkward to hand-edit, no comments). Rejected: Perl or shell code (a repo could ship code that the
guard would execute). Rejected: regular expressions (too easy to write a pattern that matches
everything, and catastrophic backtracking is possible on long commands); globs are enough for
command shapes.

### Layers and precedence

1. Repo rules: `<repo root>/.heavy/rules`, where the repo root is the nearest ancestor of the
   effective directory containing `.git`.
2. User rules: `$HEAVY_CONFIG_DIR/rules`.
3. Built-in rules and resolvers.

Within the layers, the first matching rule in this order wins: trusted repo rules, user rules,
untrusted repo rules (tightening only), built-in. A user can therefore override the built-in
table and a trusted repo can override the user, but an untrusted repo can only add severity.

### Trusting repo rules

A repository can ship `.heavy/rules` to describe its own heavy commands (`./scripts/e2e.sh`
needs 3 units and 6 GB). It must not be able to switch enforcement off for itself: an agent
editing the repo could otherwise write `light *` and be done.

- Untrusted (default): a repo rule applies only when it **tightens**: verdict `heavy` or `service`,
  or larger hints than the built-in result. `light` and `quick` lines are ignored, and listed by
  `heavy --check-rules` as "ignored until trusted".
- `heavy --trust` (run by the person, in the repo) records `<absolute path of the rules file>
  <sha256 of its content>` in `$HEAVY_CONFIG_DIR/trusted`. Trusted rules apply in full while the
  file's hash matches. Any edit (by an agent or a merge) silently returns it to untrusted until
  trusted again; the guard's deny message says so when an ignored loosening rule would have
  matched. This is the `direnv allow` model.
- The guard refuses to run `heavy --trust` itself: a Bash call containing `heavy --trust` gets a
  deny with "only a person runs this". It is a speed bump against an agent that read this
  document, not a security boundary (5.2 in heavy-v2.md).
- Cost: `Digest::SHA` (about 5 ms) only when a repo rules file exists, contains loosening lines,
  and the command reached the matching path.

### The prefilter

The guard's fast path needs to decide "cannot be heavy" without parsing JSON. It matches the raw
stdin text against one regex built from every word that can begin a heavy, quick or service
finding: built-in heads, resolver triggers (`npm`, `pnpm`, `yarn`, `bun`, `git`, `make`, `./`,
`.sh`, `bash`, `sh`, `source`, `eval`, `-c`), and the first word of every user and trusted-repo
rule. The regex is compiled into `$HEAVY_CONFIG_DIR/prefilter` (one line) whenever a rules file
is newer than it, so the fast path reads one small file. Untrusted repo rules with new heads are
not in the prefilter; those rules still take effect when the command reaches the matching path
for another reason, and `--check-rules` says so. Words are matched with word boundaries, so a
JSON escape (`\n`) next to a word does not hide it.

## 7. Hard cases, decided

| Case | Decision |
|---|---|
| `cd x && mvn test \| tee log` | heavy (mvn), cwd `x` for resolution; `tee` light |
| `FOO=1 mvn test`, `env FOO=1 mvn test` | heavy |
| `HEAVY_HELD=1 mvn test` | heavy (assignments are dropped, never trusted) |
| `bash -c "cd a; npm test"` | resolved inside the string |
| `ssh host mvn test` | light locally (it runs elsewhere); `unknown` if the host is `localhost` |
| `xargs -P 4 -n 1 pytest` | heavy, width 4 |
| `find . -name '*_test.go' -execdir go test \;` | heavy |
| `time nice -n 5 sudo mvn test` | heavy |
| `npm run check` where `check` is `vitest run && eslint .` | heavy, width 3 |
| `make` with no target | heavy (default target is usually build) |
| `make lint` | heavy width 2 unless a rule says `light make lint` |
| `echo "mvn test"`, `grep mvn pom.xml`, `cat <<EOF ... mvn test ... EOF` (not to a shell) | light: words in arguments are not commands |
| `$(which mvn) test` | heavy: the substitution's text names the tool and the outer head resolves to it |
| `"$MVN" test` | unknown |
| `f() { mvn test; }; f` | heavy |
| a shell alias defined in the person's rc files | unknown (aliases are not visible to the guard); a user rule can name it |
| `docker ps`, `npm view x`, `mvn --version`, `pytest --collect-only` | light |
| `heavy -w 1 600 npm test` where `npm test` resolves to width 3 | wrapped (pass); the log records `width_advice: 3`, and the guard adds a one-line note to the agent through `additionalContext` |
| `heavy 600 sh -c 'mvn test; vitest'` | wrapped |
| `mvn test & heavy 600 vitest run` | denied for `mvn` only; the message names that segment |
| `perl -e 'alarm shift; exec @ARGV' 600 mvn test` | heavy (a time limit is not the queue) |
| `perl -e 'alarm shift; exec @ARGV' 120 pytest tests/test_one.py` | quick with a limit: pass |
| `run_in_background` with `npm run dev` unwrapped | service: deny, suggest `heavy -w 1 3600 npm run dev` in the background |

## 8. Known limits

- Programs that spawn heavy work themselves (Python, Node or Go programs calling `subprocess`,
  a `Makefile` calling `mvn`) are judged by their head only. `make` is heavy anyway; other
  programs are `unknown` and show up in the false-negative report if they run long.
- The Gradle and Kotlin daemons, `mvnd`, the TypeScript server and similar daemons detach and
  outlive the job and its process group. `heavy` cannot stop them without breaking their
  purpose. The deny message for Gradle suggests `--no-daemon` for one-off runs; the
  `--status` top list shows them with the session that started them, as today.
- The guard sees only what the agent sends through its tool interface. Work started by a
  person in a terminal is not guarded (it is not the problem being solved).

## 9. Testing

**The corpus**: `tests/classifier/corpus.tsv`, committed, one row per case:

```
# verdict  width  fixture       command
heavy      3      -             cd x && mvn test | tee log
light      -      -             mvn --version
heavy      3      npm-vitest    npm run check
quick      1      -             pytest tests/test_one.py::test_a
service    -      -             vitest
wrapped    -      -             heavy -w 3 600 npx vitest run --maxWorkers=3
unknown    -      -             "$RUNNER" test
```

`fixture` names a directory under `tests/classifier/fixtures/` that becomes the cwd
(`package.json` files, local scripts, git hooks directories, `.heavy/rules` with and without a
trust entry). The runner (`tests/test_classify.sh`) loads `Heavy::Classify` in a single Perl
process and checks every row, so hundreds of rows run in well under 2 s and need no `heavy`
unit. The initial corpus has every row of the tables in sections 4 and 7, plus the bypass list
in heavy-v2.md 5.2, plus adversarial parser inputs (unbalanced quotes, 64 KiB input, depth 7
nesting, NUL bytes) which must yield `unknown` without dying or taking more than 50 ms.

Which test catches which regression (mutation-check expectations):

| Mutation | Caught by |
|---|---|
| remove `env` from the wrapper list | `env FOO=1 mvn test` row |
| forget to recurse into `-c` strings | `bash -c "cd a; npm test"` row |
| treat heredoc bodies as commands when the reader is not a shell | `cat <<EOF` row |
| sum list widths instead of max | `a && b` width rows |
| loosening rule applied from an untrusted repo | fixture `repo-untrusted-light` row |
| trust not invalidated on edit | fixture `repo-trusted-edited` row |
| package script cycle not stopped | fixture `npm-cycle` row (must end, verdict unknown) |
| `--no-verify` push still resolved | `git push --no-verify` row |

**False-negative measurement over time.** The calls log (decisions-log.md) records every shell
call's duration, and for calls longer than 30 s their redacted command; the decisions log has
the verdict of every call that reached the matching path. `heavy --report fn
[--since 7d]` lists passed calls that ran longer than 30 s, grouped by normalised head, with
counts and total time. The tracked number is:

```
false-negative share = time in passed (light/unknown) calls longer than 30 s
                       / (that time + time in wrapped heavy jobs)
```

over a week. It is printed by `--report fn` and recorded weekly in a `report.summary` event, so a
trend is visible. Each reviewed false negative becomes a corpus row (`--report fn --corpus`
prints candidate rows to paste, with the command redacted as in the log) and, when general, a
built-in rule. False positives are measured the same way from the other side: `--report denies`
lists denied commands whose wrapped retry ran under 10 s; those are candidates for `quick` or
`light`.

Duration is a proxy: a 40-second `curl` download is long but not heavy. The report shows CPU time
for wrapped jobs only (unwrapped calls' CPU is not observable cheaply), so review is a human step.
