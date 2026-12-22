# heavy v2: machine probes, thermal state, memory and reservations

Part of the [heavy v2 design](heavy-v2.md). Features 6 (per-job memory reservation) and 7 (swap-out
rate, thermal state, real free memory). Every number here was measured on the design machine
(heavy-v2.md section 3) unless marked UNVERIFIED.

## 1. The probe layer

### Today

Each gate check in `busy()` spawns `sysctl` once per key (load, pressure, memory size, swap
twice), runs `vm_stat`, and sleeps `HEAVY_SWAP_SAMPLE` (2 s) between two swap readings. A job on
an idle machine starts at least 2 s late (a 10 s job took 12.1 s on 2026-12-10); each waiter
repeats all of it every `HEAVY_POLL` (5 s). Unchanged at 8a19dbb (issue #9).

The probe layer covers the machine. The job's own process tree is measured by a different
thing, the sampler that exists since 8a19dbb (heavy-v2.md section 2); section 6 adds memory to
that sampler rather than adding a probe.

### v2: one snapshot, cached

`Heavy::Probe::snapshot()` returns one record and stores it in `$HEAVY_DIR/probe` (one line of
`key=value` pairs, written to a temp file and renamed into place, mode 0600). Every reader (a
waiting job, launch logging, `--status`) uses the stored record when it is younger than its TTL
and refreshes it otherwise. Two processes refreshing at once both write a valid file; the last
rename wins. No locks.

| Field | Source | Cost | TTL |
|---|---|---|---|
| `load1`, `pressure`, `swap_used`, `swapouts`, `memsize`, `mem_level` | one `sysctl` call with keys `vm.loadavg kern.memorystatus_vm_pressure_level vm.swapusage vm.compressor.swapper.swapouts_total hw.memsize kern.memorystatus_level`, in the C locale, parsed in `name: value` form (an unknown key prints an error and the others still print) | 1.6 ms | 5 s |
| page counts | `vm_stat` | 1.4 ms | 5 s |
| `thermal` | `notifyutil -g com.apple.system.thermalpressurelevel` | 1.9 ms | 5 s |
| `power`, `battery_pct` | `pmset -g batt` | 4.8 ms | 60 s |
| `low_power` | `pmset -g` (`lowpowermode`) | 5.1 ms | 60 s |
| `online` (has a default route; used only for `install` messages) | `route -n get default` | under 10 ms | 60 s |
| `ts`, `mono` | wall clock and `CLOCK_MONOTONIC` | none | |

A refresh of the 5-second fields costs about 5 ms; with the 60-second fields about 15 ms. Each
source has a stub variable for tests, following the existing `HEAVY_SYSCTL`: `HEAVY_VM_STAT`,
`HEAVY_NOTIFYUTIL`, `HEAVY_PMSET`, and `HEAVY_PROBE_FILE` to inject a whole snapshot.

Failures: a source that fails or prints something unparseable sets its fields to `?` and adds
the source to `errors=`. A gate whose input is `?` is skipped and reported loudly
(heavy-v2.md 5.1): a stderr line at each `heavy` start, a red line at the top of `--status`, and a
`probe.error` record (deduplicated: at most one per source per hour). If load, pressure and
memory are all `?`, the machine is treated as busy.

## 2. Swap-out rate

`vm.compressor.swapper.swapouts_total` is a monotonically increasing counter; it equals the
"Swapouts" line of `vm_stat`. Its unit (pages or compressor segments) is not documented (U6), so
it is only used as a rate:

```
rate = (swapouts_now - swapouts_prev) / (mono_now - mono_prev)      when 1 s <= dt <= 120 s
```

using the previous snapshot stored in the cache file. Waiters poll every 5 s, so a rate is almost
always available. When no snapshot younger than 120 s exists (the first job after a quiet
period), `heavy` takes a second sample 0.5 s after the first; that is the only sleep left, paid
once instead of 2 s per poll.

Thresholds (to be calibrated from `probe` records in the log during phase 2):
`HEAVY_MAX_SWAPOUT` default 50 per second counts as busy, below 10 per second as calm. Observed
during design: about 875 per second averaged over 15 minutes with memory pressure at "warn" and
13 to 16 GB of swap in use; a machine that is not paging shows 0.

The current "swap grew by more than 16 MB in 2 s" test is replaced, not kept beside it: the
counter sees paging that the swap file size hides (swap space is reused, so the size can stay flat
while pages move out), and it costs no sleep.

## 3. Thermal state

What works without administrator rights on this machine:

| Probe | Result | Cost | Use |
|---|---|---|---|
| `notifyutil -g com.apple.system.thermalpressurelevel` | 0..4: nominal, moderate, heavy, trapping, sleeping (SDK header) | 1.9 ms | **primary** |
| `osascript -l JavaScript` with `NSProcessInfo.processInfo.thermalState` | 0..3: nominal, fair, serious, critical | 32 ms | cross-check in `heavy doctor` and once per hour from a waiting job |
| `pmset -g therm` | prints recorded warning levels on Intel; on Apple Silicon "No thermal warning level has been recorded" | 4.8 ms | secondary, parsed when it prints a level |
| `sysctl machdep.xcpm.*` | not present on Apple Silicon | | not used |
| `powermetrics` | needs root | | excluded |

A compiled helper (a few lines of C calling `notify_get_state`) was built once to confirm the
notify name equals `kOSThermalNotificationPressureLevelName`; it also takes 1.9 ms. It is not
needed: `notifyutil` is part of macOS. Compiling at install time would add a compiler
dependency, an unsigned binary in the user's home and a build step to `install.sh`, for no gain.

One weakness: `notifyutil -g` prints 0 for any name nobody posts, so if Apple renamed the key the
probe would read "nominal" forever. Mitigation: the hourly JXA cross-check logs
`probe.mismatch` when `thermalState` is 2 or more (serious) while the notify level is 0, and
`heavy doctor` reports it.

Gate, with hysteresis (state kept in `$HEAVY_DIR/gate`, which also holds the busy/calm state that launch logging records):

- level 0 or 1: no effect (level 1 is shown in `--status` and logged on change).
- level 2 or more: no new jobs start (waiters say "thermal pressure heavy"); running jobs are not
  touched (stopping them would waste the work done). `heavy` can now throttle a running tree
  (`SIGSTOP`/`SIGCONT`) without losing its work, so throttling running jobs under thermal pressure
  is possible; it is not adopted, because it would slow jobs that are within their width. Revisit
  when `gate.busy` records show thermal trips.
- resume when the level has been 1 or less for 120 s.

Urgent jobs do not pass the thermal gate, as they do not pass the other gates today.

## 4. Battery and low power mode

On battery, a heavy job costs charge and heat in a laptop that may be on a lap, and macOS
throttles under low power mode. Decision (heavy-v2.md, decision 3):

- **`HEAVY_ON_BATTERY=halve` is the default.** On battery the effective unit count is halved,
  rounded up (4 units become 2). Work goes on at half the width.
- **Below `HEAVY_MIN_BATTERY` (default 20%) on battery, no new job starts**; queued jobs wait with
  the reason "on battery at 17%: waiting for AC". They start as soon as AC returns, or give up with
  exit 75 after `HEAVY_MAX_WAIT` as for any other gate. Running jobs are never stopped.
- **`wait`** holds every new job while on battery; **`ignore`** treats battery like AC (the only
  policy that reproduces today's behaviour).
- Low power mode (on battery or AC) also halves the units; with `halve` on battery the two do not
  multiply (still half).
- **The power state is always recorded**: `power` (`ac`, `battery`, `charging`), `battery_pct`
  and `low_power` go into every `job.start`, `job.wait` and gate record and every launch record,
  under any policy. `--status` shows the power state and the effective units.

Rejected: `ignore` as the default, because a full-width suite on battery drains a laptop in a
fraction of its normal time and runs it hot where nobody expects it. Rejected: `wait` as the
default, because it stops all work while unplugged, which is when a person most expects the
machine to just work. `halve` keeps work going at a cost the person can see in `--status`.

Effective units are enforced by taking units from the top: a job may only take slots numbered up
to the effective count. Slots above it stay free until power returns, and running jobs keep
theirs. A job asking for more than the effective count is capped to it, with a note, as `-w`
above the unit count is today, so a `-w 4` job is not stuck until AC returns. The capped width is
what the lease records and what the sampler holds the job to, so on battery a `-w 4` job that
really uses 4 cores is throttled to 2: halving takes effect on CPU, not only on admission. A capped job gets half the
sampler's usual headroom (1.25 times its width, not 1.5): at 1.5 a 3-worker job on 2 units, the common case, was never
throttled. The job is told the units it got in `HEAVY_WIDTH`. Rejected: setting runners' own variables for it, since
vitest applies `VITEST_MAX_WORKERS` after its serial mode, so it would raise a suite that runs one worker on purpose.

## 5. Real free memory

### Three different numbers for the same moment

From one `vm_stat` during design (16 KiB pages, 2,097,152 pages = 32 GiB total):

| vm_stat field | pages | GiB |
|---|---|---|
| free | 8,727 | 0.13 |
| speculative | 202 | 0.00 |
| active | 305,689 | 4.66 |
| inactive | 304,662 | 4.65 |
| wired | 514,035 | 7.84 |
| purgeable | 2 | 0.00 |
| file-backed | 214,153 | 3.27 |
| anonymous | 396,400 | 6.05 |
| occupied by compressor | 909,671 | 13.88 |
| stored in compressor | 1,056,658 | 16.12 |

- **Activity Monitor style "memory used"** (what `heavy` computes today):
  `(anonymous - purgeable) + wired + occupied by compressor` = 1,820,104 pages = 27.8 GiB = **86.8%**.
- **Free pages**: 0.4%. Meaningless on macOS, which keeps free memory near zero by design.
- **`kern.memorystatus_level`** (the "free percentage" of `memory_pressure`): **32 to 36%**. The
  kernel's own figure counts more as available (UNVERIFIED which pages; U8).

### The formula v2 uses

```
used       = (anonymous - purgeable) + wired + compressor_occupied      (unchanged, Activity Monitor)
available  = total - used
           ~ free + speculative + file_backed + purgeable  (+ pages in no vm_stat category)
headroom   = available - floor - sum over running jobs of max(0, reserved_i - current_i)
floor      = HEAVY_MEM_FLOOR, default 10% of total
```

Why `used` stays as it is: it is the conservative figure and matches what a person sees in
Activity Monitor. Its caveats:

- `file_backed` counts as available, but part of it is the code and data files of running
  programs; evicting it costs re-reads. Treating all of it as free overstates headroom slightly.
- Anonymous pages can be compressed further, so the machine can absorb more than `available`
  before swapping. How much depends on the data: during design the compressor held 16.1 GiB in
  13.9 GiB, a ratio of only 1.16, so compression would have bought little.
- Wired memory includes GPU allocations on Apple Silicon (unified memory); it does not shrink.
- On this machine about 0.8 GiB of pages are in none of the categories above, so
  `free + speculative + file_backed + purgeable` (3.4 GiB) is less than `total - used` (4.2 GiB).
  v2 uses `total - used`.
- A container VM's memory appears as the anonymous memory of its host process once touched
  (U7), and usually is not returned promptly after the containers stop.

Memory pressure (`kern.memorystatus_vm_pressure_level`) and the swap-out rate remain the true
signals that the machine is out of memory; `used` and `headroom` are for planning admissions.

## 6. Memory: monitor first, then reserve

Decision (heavy-v2.md, decision 4): no default reservation. Every job's peak memory is measured
and logged per command class; `heavy suggest-memory` turns those measurements into proposed
per-class reservations, which the person writes into a rules file. Rejected: a fixed default
(the earlier draft proposed 1 GiB), because any number picked now is a guess and would make jobs
wait on a full machine for memory they may never use.

### Interface

`heavy [-w N] [-m SIZE] <seconds> <command>`. `SIZE` is a number with `K`, `M` or `G` (binary
units, case-insensitive, decimals allowed: `512M`, `1.5G`); `--mem SIZE` and `--mem=SIZE` are the
long forms. **Without `-m`, a job reserves nothing**, unless a rule for its class sets `-m`
(classifier.md section 6), which only the person adds. A reservation above `total - floor` is
capped with a note, like `-w` above the unit count. The fit check is skipped when the memory gate
is opened (`HEAVY_MAX_MEM` of 100 or more), which is how the existing tests already say "ignore
memory". With no default reservation the existing tests are unaffected in any case.

From phase 2, an explicit `-m` is accounted (lease and measure files, `res.exceeded`); from phase 3 it is also
an admission check (below).

### `heavy suggest-memory`

```
heavy suggest-memory [--since 30d] [--class CLASS] [--json]
```

For each class (classifier verdict plus the rule id that matched, such as `heavy/mvn-lifecycle` or
`install/npm`), from `job.end` records:

| Column | Meaning |
|---|---|
| jobs, days | number of completed jobs and distinct days they ran on |
| median, p90, max | of `peak_rss` (the sampler's sum over the job's tree, see below) |
| proposed | p90 x 1.2, rounded up to a multiple of 256 MiB |
| rule line | the line to paste into the user rules file, e.g. `heavy -m 3.25G mvn test` |

**Enough data**: a class gets a proposal only with at least 10 completed jobs (exit status 0 or
1; timeouts, kills and exit 76 are excluded, their peaks are not typical; jobs with
`measured: false` do not count) on at least 3 distinct days.
Below that, it prints the counts and "not enough data". A class whose max is more than 3 times its
p90 is flagged "spiky": a reservation at p90 would be wrong often enough that the person should
split the class (one rule for the full suite, one for a single module) before setting one.

It never writes a rules file. Proposals are advice: the person reviews, edits and pastes them,
then `heavy check-rules` confirms they parse.

### Accounting

Two files that exist since 8a19dbb carry it; no new file is added:

- **The lease** (`$HEAVY_DIR/lease/<job id>`, heavy-v2.md 5.3), written once at the start and held
  locked by the wrapper for the job's life. Its line gains the reservation:
  `pid <wrapper>, width W, pgid P, mem <bytes>` (`mem 0` without `-m`). A lease whose lock is
  free belongs to a dead job and is removed by the next `heavy` (`clear_stale_leases` does this
  today). Nothing has to "release" a reservation: the kernel drops the lock when the wrapper dies,
  even on `kill -9`.
- **The measure file** (`$HEAVY_DIR/measure/<wrapper pid>`), rewritten by rename at every sample.
  Its line `epoch cores width duty% state` gains `rss=<bytes> peak=<bytes>`. Readers already
  ignore a file older than 30 s; for admission, a missing or stale measure file counts as
  `current = 0`, so the job's whole reservation is held back (the safe side).

Nested jobs reserve nothing of their own: their memory is part of the outer job's tree. A `-m` on a
nested call is ignored with a note.

Admission (phase 3): the job first in line takes its units as today and then checks
`reserved <= headroom` (formula above). If it does not fit, it releases the units and waits,
with the reason "this job reserves 4.0 GB and 2.1 GB is free for it (2 running jobs reserve 3.0
GB more than they use)". It stays first in line, so a large job is not starved by small ones
(for units, small jobs may pass it a limited number of times: the header of `bin/heavy`). A job with `reserved=0` skips the check.

`headroom` subtracts only the unused part of running reservations, because `used` already
includes what those jobs have allocated. A job that reserved 4 GB and uses 3 GB holds back 1 GB.

### The sampler: the one that exists, extended

`heavy` already samples every job (8a19dbb, heavy-v2.md section 2): a non-blocking `waitpid` loop
woken by `SIGCHLD`, one `ps -Ao pid=,ppid=,pgid=,time=,lstart=` every `HEAVY_SAMPLE` seconds
(3), and a tree that covers the process group, the descendants of the first process, members the
sampler saw before they left, and every fifth sample the processes carrying the `HEAVY_JOB`
marker. Memory uses the same walk; the earlier draft's separate 10 s `ps -Ao pgid=,rss=` sampler
over the process group alone is dropped.

- **One more column.** `rss=` is added to that `ps`. Measured at 900 processes: 16 ms with or
  without it (medians of 20). Each sample sums RSS over the same pid set the CPU figure uses, and
  keeps `current` and `peak`, written to the measure file. Marginal cost: a sum over the tree's
  pids, nothing measurable next to the about 1.2 to 1.5% of one core the sampler already costs.
- **First sample after 1 s**, then every `HEAVY_SAMPLE` seconds. Today the first sample comes
  after `HEAVY_SAMPLE` (3 s), so a job under 3 s is never measured; most `install` runs are short.
  This costs one more `ps` per job. The overrun window is unaffected: it needs 10 s of samples
  either way. A job that ends before its first sample records `peak_rss` as unknown and does not
  count toward the "enough data" rule.
- **Not when `HEAVY_ENFORCE=off`**, which keeps its meaning "no measuring" (heavy-v2.md 5.6): such
  jobs log `measured: false`.
- **Throttled jobs** keep sampling; RSS is not changed by stopping, so peaks stay valid.

Caveats, stated in `heavy explain` output and in `suggest-memory`'s header:

- RSS does not include compressed or swapped pages, so it can understate a job's demand under
  pressure. `footprint` would include them but costs 12 ms per process; it is used only for the
  single largest process of the tree, once per minute.
- The tree already follows processes that left the group (seen by the sampler before, or found by
  the marker), so a runner's workers in their own group are counted. Still missed: processes that
  start and end between two samples (a 2-second compiler that peaks at 2 GB), Apple's own
  binaries that left the group before a sample (no environment, so no marker), and container VMs
  (containers.md section 1). A daemon shared with other jobs is excluded once `HEAVY_KEEP`
  applies to it (heavy-v2.md, finding F2), so other jobs' memory in it is not charged here.
- Sampling every 3 s misses short spikes; p90 of peaks over many runs smooths this, which is one
  reason a proposal needs ten jobs.

`job.end` records `peak_rss`, the class and rule id, the tree's CPU seconds (the sampler's sum),
mean and p90 measured cores, throttled seconds, leftovers stopped, wall time and the exit status
(decisions-log.md section 3).

### When a job exceeds its reservation

- `peak > 1.25 * reserved`: log `res.exceeded` once per job with both figures, and print one line
  to the job's stderr at the end ("used 6.2 GB, reserved 4.0 GB: next time -m 7G").
- `--mem-hard` (opt-in per job, or `HEAVY_MEM_HARD=1`): when `current > 1.5 * reserved`, the
  wrapper ends the job's tree through the path `HEAVY_ENFORCE=kill` uses today (TERM, then KILL
  after `HEAVY_GRACE`) and exits 76 after logging `res.killed`. Exit 76 already means "ended for
  exceeding what it declared"; the stderr line names memory. Rejected: 137, which a job killed by
  anything else also returns. `--mem-hard` needs the sampler, so with `HEAVY_ENFORCE=off` it is a
  usage error.

What macOS lets a normal user enforce, measured:

| Mechanism | Effect without administrator rights |
|---|---|
| `ulimit -v` (RLIMIT_AS) | bash refuses to set it ("Invalid argument"); allocations proceed |
| `taskpolicy -m <MiB>` | the process it starts is killed with SIGKILL when it exceeds the limit; its children and an `exec`ed program are **not** limited (both measured) |
| JVM `-Xmx` / `-XX:MaxRAMPercentage`, Node `--max-old-space-size` | real per-process heap limits; change program behaviour |
| The sampler's tree termination (the existing `kill` path) | works for anything in the job's tree, within one sample (3 s) of the overrun |
| The existing throttle (`SIGSTOP`/`SIGCONT`) | does not lower memory in use; not used for memory |

So the honest statement is: reservations are **accounted and advised**; the only enforcement is
the opt-in sampler kill, which acts within one sampling interval and cannot stop a fast
allocation spike before it causes swapping. `taskpolicy -m` is not used: test runners do their
work in child processes, where it has no effect.

## 7. Priority: nice versus QoS

| Run of a CPU-bound loop (single thread) | Wall time |
|---|---|
| plain | 598 ms |
| `nice -n 10` | 585 ms |
| `taskpolicy -c utility` | 594 ms |
| `taskpolicy -b` (darwin background) | 3,371 ms |

Measured with the machine at a load of about 2.5 on 10 cores, two rounds each. With spare cores,
`nice` and the utility clamp change nothing, as expected: they only matter under contention.
`taskpolicy -b` confines the process to efficiency cores and throttles its I/O, and made the loop
5.6 times slower.

Decision: keep `nice 10` as the default. A test suite someone is waiting for must not run 5 times
slower; under contention, nice already gives interactive work priority. Offer `--background`,
which runs the job under `taskpolicy -b`, for work nobody waits on (a long paced download, an
overnight sweep). It is inherited by children (per the man page). Under `--background` the job
takes width 1 by default, since it cannot use the performance cores anyway. Not measured: the
effect of the utility clamp under real contention; worth a measurement in phase 2 before
deciding whether `--background` should use `-c utility` instead.

## 8. Testing

All without load on the machine:

- **Recorded fixtures**: real outputs of `sysctl` (normal, decimal-comma locale, one unknown key),
  `vm_stat` (this machine's 16 KiB pages; a 4 KiB-page Intel sample), `notifyutil` (0..4),
  `pmset -g batt` (AC, battery, charging), `pmset -g` (low power on and off), committed under
  `tests/fixtures/probe/`, served by stub scripts through the `HEAVY_*` stub variables.
- **Snapshot cache**: TTL respected (a second call within 5 s spawns no stub; the stubs count
  their calls into a file); concurrent refreshers leave a parseable file.
- **Swap-out rate**: two stubbed snapshots 5 s apart with counters 0 and 500 give 100 per second
  (busy); dt outside 1..120 s gives "unknown" and triggers the 0.5 s second sample.
- **Thermal hysteresis**: sequences 0,2,1,1(+120 s),0 with a stubbed clock (`HEAVY_NOW` test
  variable) assert busy, busy, busy, calm.
- **Memory formula**: the table in section 5 as a fixture must yield 86.8% used and the given
  headroom; a fixture missing "Pages purgeable" must not crash.
- **Reservations**: stubbed memory plus stub lease files (locked by helper processes) for
  admission arithmetic; a lease whose holder was killed with -9 no longer counts; a job with a
  reservation that never fits gives up with 75.
- **Sampler**: a stub `ps` (`HEAVY_PS`, a new stub variable like `HEAVY_SYSCTL`; the sampler calls
  `/bin/ps` directly today) returning growing RSS for the job's tree produces `res.exceeded`, and
  with `--mem-hard` exit 76; RSS of a member outside the group but in the remembered tree is
  counted; a kept (shared) daemon is not; the existing CPU-throttle tests pass unchanged.
- **Battery policy**: fixtures on AC, on battery at 69% and at 15%, charging, and low power mode,
  under each of `ignore`, `halve`, `wait`: effective units 4, 2, 2 or 0 as specified; a queued job
  starts when the stub flips to AC; every `job.start` carries `power`, `battery_pct`, `low_power`.
- **Memory monitoring**: a job without `-m` has `reserved=0`, never waits on memory, and its
  `job.end` carries `peak_rss` and the class; a job ending within 1 s records it as unknown.
- **`heavy suggest-memory`**: golden output from fixture logs with 9 jobs (not enough), 10 jobs on
  2 days (not enough), 10 jobs on 3 days (proposal), a spiky class, and excluded timeouts; the
  proposal arithmetic (p90 x 1.2, rounded up to 256 MiB) on known numbers.
- **Real cases** (few, small): one job allocating 200 MB with `-m 100M` reports the overrun, and
  under `--mem-hard` is stopped (uses 200 MB for under 15 s); the existing nice test extended to
  `--background`.

Mutation expectations: summing RSS over the process group only (the earlier draft) fails the
outside-member row; using `swap_used` growth instead of the counter fails the rate tests;
dropping the hysteresis window fails the sequence test; counting full reservations instead of
the unused part fails the admission arithmetic test; a probe failure that defaults to "normal"
fails the loud-failure test; a default reservation creeping back in fails the memory-monitoring
test; a battery policy that stops running jobs fails the battery sequence.

## 9. As built in phase 2a (where it differs from the text above)

Built differently (8 points):

1. **Files and stubs:** `lib/Heavy/Probe.pm` (snapshot, parsers, cache), `lib/Heavy/Gate.pm` (the decision, hysteresis state in
   `HEAVY_DIR/gate`), the stubs `HEAVY_SYSCTL`, `HEAVY_VM_STAT`, `HEAVY_NOTIFYUTIL`, `HEAVY_PMSET`, `HEAVY_OSASCRIPT` and
   `HEAVY_PROBE_FILE` (a whole snapshot, read-only). The fixtures (real captures and synthetic variants) are in
   `tests/probe/fixtures/`, described in its README.
2. **Battery setting:** `HEAVY_ON_BATTERY=ignore|halve|wait` (default `halve`), `HEAVY_MIN_BATTERY` (20), not `HEAVY_BATTERY`.
3. **Swap-out rate:** the delta of the counter over a valid span of 0.4 to 120 s (not 1 s, which would make a poll a second apart
   read as unknown). A start with no usable snapshot reads the counter a second time after `HEAVY_SWAP_SAMPLE` (default 0.5 s,
   was 2 s; 0 = at once, no rate). A counter reset, wrap or negative delta gives "no rate", not a failure. Where sysctl lacks
   `vm.compressor.swapper.swapouts_total` the `Swapouts` line of `vm_stat` is the counter.
4. **Cache:** a stubbed command is never cached unless `HEAVY_PROBE_TTL` is given, so the tests that count calls stay valid.
5. **Gates run before the units are taken**, so a job waiting for room holds no unit. A job asking for more than the usable units
   takes them all.
6. **Events:** `gate.busy`/`gate.calm` carry a `gate` field, `why`, the probe values, `units` (and `waited` on calm, left out when
   the busy record is stale); one per change of the machine, with the state in `HEAVY_DIR/gate`. `probe.error` at most once per
   source per hour. The state is stamped and ages out: after about 130 s (the thermal calm period and the stamp) it is not used, nor
   after a reboot. A state that cannot be written is kept in memory for the run, so the change is logged once.
7. **Doctor:** the probes line reads live (through the same stubs, judging the load by heavy's own limit) and writes nothing; thermal
   is cross-checked against NSProcessInfo, once per `heavy doctor`.
8. **A `lowpowermode` value other than 0 or 1** fails the low power probe (it is not guessed at); a probe command that closes its
   output and keeps running is cut off at the time limit (`HEAVY_PROBE_TIMEOUT`), like one that hangs.

Not built in phase 2a:

- The hourly NSProcessInfo cross-check from a waiting job, and the `probe.mismatch` record (section 3): only `heavy doctor` does the
  cross-check, and it reports on screen.
- The `online` probe (section 1 table; only `install` messages would use it).
- The power fields in `job.start`, `job.wait` and the launch records: there are no `job.*` records in this phase (part 2b).
- A rate limit on `gate.busy`/`gate.calm` for a load that hovers at the limit (the load gate has no hysteresis, so each flip logs a
  record); the pair is one per change, which can be many per wait.

One consequence of the battery policy: units are a count, not a reservation, so jobs already running in units 3 and 4 plus new jobs
in units 1 and 2 can mean 4 units in use on battery, when the usable count has just been halved to 2.
