# heavy v2: machine probes, thermal state, memory and reservations

Part of the [heavy v2 design](heavy-v2.md). Features 6 (per-job memory reservation) and 7 (swap-out
rate, thermal state, real free memory). Every number here was measured on the design machine
(heavy-v2.md section 3) unless marked UNVERIFIED.

## 1. The probe layer

### Today

Each gate check in `busy()` spawns `sysctl` once per key (load, pressure, memory size, swap
twice), runs `vm_stat`, and sleeps `HEAVY_SWAP_SAMPLE` (2 s) between two swap readings. A job on
an idle machine starts at least 2 s late; each waiter repeats all of it every `HEAVY_POLL` (5 s).

### v2: one snapshot, cached

`Heavy::Probe::snapshot()` returns one record and stores it in `$HEAVY_DIR/probe` (one line of
`key=value` pairs, written to a temp file and renamed into place, mode 0600). Every reader (a
waiting job, the launch gate, `--status`) uses the stored record when it is younger than its TTL
and refreshes it otherwise. Two processes refreshing at once both write a valid file; the last
rename wins. No locks.

| Field | Source | Cost | TTL |
|---|---|---|---|
| `load1`, `pressure`, `swap_used`, `swapouts`, `memsize`, `mem_level` | one `sysctl` call with keys `vm.loadavg kern.memorystatus_vm_pressure_level vm.swapusage vm.compressor.swapper.swapouts_total hw.memsize kern.memorystatus_level`, in the C locale, parsed in `name: value` form (an unknown key prints an error and the others still print) | 1.6 ms | 5 s |
| page counts | `vm_stat` | 1.4 ms | 5 s |
| `thermal` | `notifyutil -g com.apple.system.thermalpressurelevel` | 1.9 ms | 5 s |
| `power`, `battery_pct` | `pmset -g batt` | 4.8 ms | 60 s |
| `low_power` | `pmset -g` (`lowpowermode`) | 5.1 ms | 60 s |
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
| `osascript -l JavaScript` with `NSProcessInfo.processInfo.thermalState` | 0..3: nominal, fair, serious, critical | 32 ms | cross-check in `--doctor` and once per hour from a waiting job |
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
`--doctor` reports it.

Gate, with hysteresis (state kept in `$HEAVY_DIR/gate` with the launch gate's state):

- level 0 or 1: no effect (level 1 is shown in `--status` and logged on change).
- level 2 or more: no new jobs start (waiters say "thermal pressure heavy"); running jobs are not
  touched (stopping them would waste the work done).
- resume when the level has been 1 or less for 120 s.

Urgent jobs do not pass the thermal gate, as they do not pass the other gates today.

## 4. Battery and low power mode

On battery, a heavy job costs charge, and macOS throttles under low power mode. Proposed default
(open decision 3 in heavy-v2.md): on battery, the effective unit count is halved (rounded up);
below `HEAVY_MIN_BATTERY` (default 20%) on battery, no new jobs start; in low power mode, the
effective unit count is halved. `--status` shows the power state and the effective units. The
setting `HEAVY_ON_BATTERY=halve|wait|ignore` selects the policy.

Effective units are enforced by taking units from the top: a job may only take slots numbered up
to the effective count. Slots above it stay free until power returns, and running jobs keep
theirs.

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

## 6. Per-job memory reservations

### Interface

`heavy [-w N] [-m SIZE] <seconds> <command>`. `SIZE` is a number with `K`, `M` or `G` (binary
units, case-insensitive, decimals allowed: `512M`, `1.5G`); `--mem SIZE` and `--mem=SIZE` are the
long forms. Without `-m`, a job reserves `HEAVY_DEFAULT_MEM` (proposed 1G; open decision 4 in
heavy-v2.md). A reservation above `total - floor` is capped with a note, like `-w` above the unit
count. The fit check is skipped when the memory gate is opened (`HEAVY_MAX_MEM` of 100 or more),
which is how the existing tests already say "ignore memory", so they keep passing unchanged on a
machine whose memory is full.

During design the machine had 4.2 GiB available and a 10% floor of 3.2 GiB, so a 1 GiB default
reservation would not have fitted and every job would have waited. The existing 85% gate would
have held them anyway (86.8% in use), so the default changes little on a full machine; on a
machine with room it is what keeps two large jobs from starting together.

The classifier's memory hint goes into the guard's suggested command, so agents get a sensible
`-m` without having to know it.

### Accounting

Reservations live in the job's lease file (`$HEAVY_DIR/lease/<pid>`, heavy-v2.md 5.3), which the
`heavy` wrapper holds locked for the job's life: `reserved=<bytes> current=<bytes> peak=<bytes>
pgid=<pgid> updated=<epoch>`. A lease whose lock is free belongs to a dead job and is ignored and
removed by the next reader, exactly as dead tickets are today. Nothing has to "release" a
reservation: the kernel drops the lock when the wrapper dies, even on `kill -9`.

Admission: the job first in line takes its units as today and then checks
`reserved <= headroom` (formula above). If it does not fit, it releases the units and waits,
with the reason "this job reserves 4.0 GB and 2.1 GB is free for it (2 running jobs reserve 3.0
GB more than they use)". It stays first in line, so a large job is not starved by small ones
(the same rule as for units).

`headroom` subtracts only the unused part of running reservations, because `used` already
includes what those jobs have allocated. A job that reserved 4 GB and uses 3 GB holds back 1 GB.

### The sampler

While the job runs, the `heavy` wrapper (which today blocks in `waitpid`) instead loops: a
non-blocking `waitpid`, then a 10 s sleep that a `SIGCHLD` handler interrupts, so the end of the
job is still noticed at once. Each wake-up runs one
`ps -Ao pgid=,rss=` (12 ms), sums RSS over the job's process group, and rewrites `current` and
`peak` in its lease file. Cost: 12 ms per 10 s per running job, about 0.1% of one core.

Caveats, stated in `--explain` output:

- RSS does not include compressed or swapped pages, so it can understate a job's demand under
  pressure. `footprint` would include them but costs 12 ms per process; it is used only for the
  single largest process of the group, once per minute.
- Processes that leave the group (daemons that `setsid`, the Gradle daemon, container VMs) are not
  counted. `--explain` lists processes started during the job that left its group, when the
  sampler saw them as children of the group earlier.

`job.end` records `peak_rss`, CPU user and system seconds of waited-for children (Perl's
`times`), wall time and the exit status.

### When a job exceeds its reservation

- `peak > 1.25 * reserved`: log `res.exceeded` once per job with both figures, and print one line
  to the job's stderr at the end ("used 6.2 GB, reserved 4.0 GB: next time -m 7G").
- `--mem-hard` (opt-in per job, or `HEAVY_MEM_HARD=1`): when `current > 1.5 * reserved`, the
  wrapper stops the job's group as for a timeout (TERM, then KILL after `HEAVY_GRACE`) and exits
  with 137 after logging `res.killed`.

What macOS lets a normal user enforce, measured:

| Mechanism | Effect without administrator rights |
|---|---|
| `ulimit -v` (RLIMIT_AS) | bash refuses to set it ("Invalid argument"); allocations proceed |
| `taskpolicy -m <MiB>` | the process it starts is killed with SIGKILL when it exceeds the limit; its children and an `exec`ed program are **not** limited (both measured) |
| JVM `-Xmx` / `-XX:MaxRAMPercentage`, Node `--max-old-space-size` | real per-process heap limits; change program behaviour |
| The sampler's group termination | works for anything in the job's process group, within 10 s of the overrun |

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
- **Sampler**: a stub `ps` returning growing RSS for the job's pgid produces `res.exceeded`, and
  with `--mem-hard` a 137 exit.
- **Real cases** (few, small): one job allocating 200 MB with `-m 100M` reports the overrun, and
  under `--mem-hard` is stopped (uses 200 MB for under 15 s); the existing nice test extended to
  `--background`.

Mutation expectations: using `swap_used` growth instead of the counter fails the rate tests;
dropping the hysteresis window fails the sequence test; counting full reservations instead of
the unused part fails the admission arithmetic test; a probe failure that defaults to "normal"
fails the loud-failure test.
