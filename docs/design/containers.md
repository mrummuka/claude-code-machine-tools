# heavy v2: containers

Part of the [heavy v2 design](heavy-v2.md). Feature 9: Docker Desktop, Colima, OrbStack, Podman
and Apple's `container` tool.

## 1. The problem, restated

On macOS every Linux container runs inside a virtual machine. The `docker` (or `podman`) client
process is idle while the VM works, so:

- a classifier that looks at processes sees nothing heavy;
- the job ends when the client exits, which for `docker run -d` and `docker compose up -d` is
  immediately, while the containers keep running with nobody responsible for them and no limit;
- the VM's memory is allocated at start-up or as it grows, and is often not returned to macOS
  when containers stop.

One correction to the premise that VM resources are invisible to the host: the VM's virtual CPUs
are threads of a host process (Hypervisor.framework or Virtualization.framework), so their work is
expected to appear in the host's load average, and touched guest memory appears as that process's
memory, which `heavy`'s memory figure counts (U7 in heavy-v2.md; not measured). What is lost is
**attribution** (which session caused it) and **lifetime** (nothing ends the work), not visibility.
The design therefore concentrates on those two.

One more loss since `heavy` measures each job's tree (8a19dbb): the VM's host process is not in
the tree of a job that runs `docker run` or `docker build`, so such a job measures close to 0
cores whatever the container does, is never throttled, and records no useful memory peak. Its
width can only be held by the container's own `--cpus`, and `--status` marks it "not
measurable" (phase 4). The opposite case is a job that starts the VM itself (`podman machine
start`, `colima start`): the VM host process inherits the job's marker, so the end sweep stops the
VM as soon as the start command returns (read from the code, not run; heavy-v2.md finding F2).

Runtimes found on the design machine: `podman` with a `libkrun` VM of 4 CPUs and 3.7 GiB (stopped),
and Apple's `container` CLI 1.0 (its service not running). Docker Desktop, Colima and OrbStack
were not installed; their details below are UNVERIFIED.

## 2. Classifying container commands

`docker`, `podman` and `nerdctl` share a command shape; `docker compose`, `docker-compose`,
`podman compose` and `podman-compose` share another. Apple's `container` has `run`, `build`,
`images`, `ls`, `stop` and similar.

| Form | Verdict | Hints |
|---|---|---|
| `run` / `create` + `start` in the foreground | heavy | width = `--cpus` rounded up, else 2; mem = `--memory` when given (the container's own cap), else none; limit from the guard default 1800 |
| `run -d` / `--detach`, `compose up -d`, `start` | service (container) | as above; must use `--hold-container` (section 4) or be wrapped with a limit |
| `compose up` (foreground) | service | width 3 |
| `build`, `buildx build`, `compose build`, `container build` | heavy | width 3, limit 1800; `--cpus`/`--memory` are not build flags, so the hint is the queue only |
| `pull`, `compose pull` | install | width 1, limit 600 (download and extraction; the `install` class, classifier.md section 4) |
| `exec` | unknown (it runs whatever is inside; `exec ... mvn test` is classified by the inner command when it is a known tool: heavy) | |
| `ps`, `images`, `logs`, `inspect`, `version`, `info`, `stop`, `kill`, `rm`, `rmi`, `network *`, `volume ls`, `compose ps/logs/down/stop/config` | light | |
| `machine start` (podman), `colima start`, `container system start` | service | width 1; starting a VM is a long-lived, memory-heavy act. Logged as `container.vm_start`. Suggested with `HEAVY_SWEEP=off` until the VM host processes are in `HEAVY_KEEP`'s defaults (heavy-v2.md, proposed issue 6) |

## 3. Limits and labels

**CPU and memory flags.** The deny message for a foreground `run` without `--cpus` or `--memory`
suggests `--cpus` matching the width: `heavy -w 2 1800 docker run --cpus 2 ...`. For containers this
flag is the only thing that holds the width: `heavy`'s sampler cannot see the VM's CPU (section 1). When the command
has `--memory`, the suggestion carries the same `-m`, so the job reserves what the container may
use. Memory figures beyond that come from measured peaks like any class (machine-probes.md
section 6); a container VM's memory is not in the job's process group, so `heavy suggest-memory`
marks container classes "not measurable" rather than proposing a number from the client's RSS. `heavy` itself does not add these flags by
default: some workloads need more, and silently capping a database container causes confusing
failures. `--container-limits` (opt-in) makes `heavy` insert `--cpus=<width>`, and `--memory=<mem>` when the
job has a reservation, after the `run`/`create` subcommand when they are absent.

**Labels.** For `run` and `create` (Docker, Podman, nerdctl), `heavy` inserts labels after the
subcommand, always (they change nothing about how the container runs):

```
--label io.heavy.session=<session key> --label io.heavy.job=<job id> --label io.heavy.until=<epoch>
```

`until` is the job's start plus its limit; the job id is the `HEAVY_JOB` value `heavy` already
exports (`<wrapper pid>.<epoch>`). Insertion is a known argument position, not a shell edit:
`heavy` already has the command as an argument vector.

**Compose projects.** `docker compose` has no command-line label option for its services, and
changing the project name changes container names that scripts rely on. Instead, after a
`compose up`, `heavy` records the project name (the `-p` value, else `COMPOSE_PROJECT_NAME`,
else the directory name, which is what Compose uses) and the compose files in the job's
`job.end` record as `project`. Compose already labels its containers with
`com.docker.compose.project`, so the sweep can find them by that label.

## 4. Detached containers: `--hold-container`

A detached container started through `heavy` releases its units the moment the client exits.
`heavy --hold-container <seconds> docker run -d ...` (and `docker compose up -d`) changes that:

1. `heavy` runs the client as the job and captures its output (the container id for `run -d`;
   for compose, it lists `docker compose -p <project> ps -q` after the client exits).
2. It keeps its units, reservation and lease, and polls every 10 s whether those containers still
   run (`docker inspect -f '{{.State.Running}}' <ids>`, one call for all ids). The poll runs in
   the wrapper's existing sampling loop; the job's tree is empty by then, so the sampler measures
   nothing and the end sweep has nothing to stop. Throttling cannot reach the containers.
3. When all have stopped, the job ends with status 0. When the limit fires, it stops them
   (`docker stop -t <HEAVY_GRACE> <ids>`, or `docker compose -p <project> stop`), logs
   `container.stopped`, and exits 142.
4. When `heavy` is signalled (the session ends, a person presses Ctrl-C), it stops them the same
   way.

The guard accepts a detached `run`/`compose up -d` only in this form (or wrapped with a limit
and backgrounded, for compatibility). This turns a forgotten service into a bounded job that
shows up in `--status` like any other.

Not covered: containers started with `--restart always` or by a runtime's own autostart; they
come back after the VM restarts. The sweep (section 5) lists them; nothing stops them for good
except removing them.

## 5. Finding and stopping leftovers

`mine --containers [--kill]` (in `bin/mine`, which already owns "this session's leftovers"):

- lists containers whose `io.heavy.session` label is this session's key, and compose projects
  recorded by this session's jobs in the decisions log;
- marks those whose `io.heavy.until` has passed as leftovers;
- with `--kill`, stops (not removes) this session's leftovers. Never touches unlabelled containers
  or other sessions' containers, matching `mine`'s existing rule for processes.

`heavy --status` adds a "containers" section when a runtime is reachable: running containers with
`io.heavy.*` labels (session, job, overdue or not), and a count of unlabelled running containers.

**Detecting a runtime without starting it.** The client commands try to connect and can take
seconds to fail, and some auto-start their VM. `--status` therefore first checks for a socket:
`$DOCKER_HOST` (unix sockets only), `/var/run/docker.sock`, `~/.docker/run/docker.sock`,
`~/.colima/default/docker.sock`, `~/.orbstack/run/docker.sock`, and for Podman the socket path
from `podman machine inspect` (only if `podman` exists). No socket: the section says "no container
runtime running" and no client is called. `heavy` never starts a runtime.

## 6. VM-level view

`--status` lists host processes of container VMs with their CPU and memory, by command name:
`com.apple.Virtualization.VirtualMachine` (Virtualization.framework guests), `qemu-system-*`,
`krunkit`, `vfkit`, `limactl`, and Docker Desktop and OrbStack helpers (names UNVERIFIED, U9; to
be confirmed with each runtime in phase 4). This uses the `ps` output `--status` already reads; no
runtime API is called.

Rejected: asking each runtime for its VM's internal load (`docker stats`, SSH into the VM). It
needs the runtime running and responsive, differs per runtime, and the host view already answers
"is the machine busy".

What remains advisory: the VM's configured memory (Docker Desktop and Podman machines take a
fixed size) is outside `heavy`'s control. `heavy doctor` prints the configured VM size where it can
read it cheaply (`podman machine inspect`), next to physical memory, and suggests lowering it
when it exceeds a third of RAM.

## 7. Testing

- Classifier corpus rows for every form in section 2, including `docker exec app mvn test` and
  `podman compose up -d`.
- Label and limit insertion: golden tests over argument vectors (`run`, `create`, with and without
  existing `--cpus`, with `--` separators and image arguments that look like options).
- `--hold-container`: a stub `docker` script that records its calls and simulates a container
  that runs for 2 s, one that never stops (limit fires: the stub must see `stop`), and a signal to
  `heavy` (the stub must see `stop`).
- Sweep: a stub `docker ps --format` output with labelled, overdue, foreign and unlabelled
  containers; `mine --containers --kill` stops exactly the right ids.
- Runtime detection: a temp `HOME` with and without fake socket files; no client call when none
  exists (the stub counts calls).
- Manual, once per runtime available: a real `run -d` under `--hold-container` stops at its
  limit; VM process names recorded for `--status`.
