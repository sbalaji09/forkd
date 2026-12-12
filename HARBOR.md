# Running public agent benchmarks on forkd (Terminal-Bench through Harbor)

Goal: run a public agent benchmark with forkd as the sandbox and show, on the same Mac, that it finishes more trials per hour than the harness's default Docker environment, with the same pass rate.

Status: steps 1–5 done (2026-12-04). Read against Harbor 0.27.0 (commit `b394b04`) and Terminal-Bench 2.0 at the commit Harbor's registry pins (`laude-institute/terminal-bench-2@69671fb`, 89 tasks). On 10 tasks with the oracle agent, forkd completes 19-29% more trials per hour than Harbor's Docker environment with `init: true` (1.6-1.9x more than Docker as shipped) at 1, 4, 8 and 16 concurrent, with every trial passing on both (step 5). All six steps are done.

## Why Terminal-Bench through Harbor

- Harbor is the harness Terminal-Bench runs on, and its sandbox is a swappable backend: 40-odd environments ship in `src/harbor/environments/` (Docker, Podman, Apple `container`, E2B, Modal, Daytona, Vercel, Tensorlake, ...). A third-party one is loaded with `harbor run --env my_module:MyEnvironment` (`--environment-import-path` still works but is deprecated).
- The fair claim is local against local: Harbor's Docker environment and forkd, same Mac, same tasks, same agent. Cloud sandbox numbers (E2B, Modal, Daytona) include a network round trip and are not comparable; report them only as labelled context.
- SWE-bench comes later. Its official harness is Docker-based, x86-first (arm64 experimental), and has no sandbox plug-in point; Harbor can run SWE-bench-style tasks itself.

## What Harbor asks of an environment

### The interface (`src/harbor/environments/base.py`)

A subclass of `BaseEnvironment` must implement:

| Method | What it does |
|---|---|
| `type() -> str` (static) | Name of the environment, e.g. `"forkd"`. |
| `_validate_definition()` | Called from `__init__`; raise if the task has no usable definition. Docker and Apple `container` call `require_agent_environment_definition()`, which accepts a `docker_image`, an `environment/Dockerfile` or an `environment/docker-compose.yaml`. |
| `async start(force_build: bool)` | Build or pull the task image and start the container. |
| `async stop(delete: bool)` | Stop it; with `delete`, also remove the image. |
| `async exec(command, cwd=None, env=None, timeout_sec=None, user=None) -> ExecResult` | Run `command` (a shell string) and return `stdout`, `stderr`, `return_code`. |
| `async upload_file(source_path, target_path)` / `upload_dir(source_dir, target_dir)` | Copy host → sandbox. `upload_dir` copies the folder's contents into `target_dir`. |
| `async download_file(source_path, target_path)` / `download_dir(source_dir, target_dir)` | Copy sandbox → host. |

Optional overrides: `capabilities` (an `EnvironmentCapabilities`; every flag defaults to false), `resource_capabilities()` (whether cpu/memory limits are enforced), `preflight()` (check the CLI is installed before queueing trials), `options_model` (typed `--ek key=value` options), `attach()`. Everything else the trial uses is built on `exec`: `is_dir`/`is_file` (`test -d`), `ensure_dirs`/`empty_dirs` (`mkdir -p`, `rm -rf`), healthchecks, and the filtered downloads (tar via `exec`, then `download_file`).

The constructor hands over what the environment needs to know about the task: `environment_dir` (the task's `environment/`), `environment_name` (task name), `session_id` (e.g. `hello-world__bZZeEkw__env`), `trial_paths` (host folders for logs), `task_env_config` (`docker_image`, `cpus`, `memory_mb`, `storage_mb`, `workdir`, `env`, `healthcheck`), `persistent_env`, and a `network_policy` that defaults to `public`.

Two flags decide how much forkd must do:
- `mounted = False` (default): Harbor doesn't expect `/logs/agent`, `/logs/verifier`, `/logs/artifacts` to be bind-mounted from the host, so it downloads them with `download_dir` after each phase. One less thing to build; `mounted = True` is an optimisation for later.
- `docker_compose = False`: no task in Terminal-Bench 2.0 has a `docker-compose.yaml`, so sidecar services aren't needed.

### What one trial does to the environment

Traced through `trial/trial.py`, `agents/oracle.py` and `verifier/verifier.py`:

1. `start(force_build)`. Docker: `docker compose build` (serialised per task by a lock, so concurrent trials of one task build once), `compose down` to clear a stale container, `compose up` with `sleep infinity` as the command, then `exec mkdir -p /logs/agent /logs/verifier /logs/artifacts`.
2. Healthcheck, if the task has one (none in Terminal-Bench 2.0).
3. Agent. The oracle agent uploads `solution/` to `/solution`, `chmod +x` as root, and runs `bash /solution/solve.sh` with output redirected to `/logs/agent/oracle.txt`. Terminus-2 (the reference model-driven agent) first installs `tmux` (and optionally `asciinema`) with whatever package manager the image has, then drives the task through `tmux send-keys` / `capture-pane`, i.e. many short `exec` calls; that is where per-command latency shows up.
4. Verifier: `exec rm -f /logs/verifier/reward.*` as root, `upload_dir tests/ → /tests`, `chmod +x`, `exec /tests/test.sh > /logs/verifier/test-stdout.txt 2>&1`, `download_dir /logs/verifier`, read `reward.txt` (or `reward.json`) on the host.
5. `stop(delete)`. Docker: `compose down` (`--rmi local --volumes` with `delete`).

Docker's `exec` semantics, which forkd has to reproduce: the command runs as `bash -c <command>`; cwd is the argument, else the task's `workdir`, else the image's `WORKDIR`; the environment is the image's `ENV` plus `persistent_env` plus the call's `env`; the user is the call's `user`, else the image's `USER`, else root; on timeout Harbor kills the client process and raises `RuntimeError("Command timed out ...")`.

Harbor writes per-phase timings into each trial's `result.json` (`environment_setup`, `agent_setup`, `agent_execution`, `verifier`), so steps 2 and 5 can split trial time without extra instrumentation.

The closest existing environment to copy is `apple_container.py` (442 lines): a VM per container on Apple silicon, driven by shelling out to the `container` CLI, files moved as tar streams through `exec -i`. It is also a second local baseline worth measuring if `container` is installed.

## Terminal-Bench 2.0 on this Mac

From the 89 tasks' `task.toml`, `environment/Dockerfile` and `tests/test.sh`:

- Every task has one `environment/Dockerfile`, no compose file, no GPU, no `USER` line and no `user` setting, so everything runs as root. No task sets a network mode, so all run with `public` network.
- Resources asked for: 1 CPU (84 tasks), 2 (3), 4 (2); memory 2 GB (71), 4 GB (16), 8 GB (2); storage 10 GB (all).
- Base images: `python:3.13-slim-bookworm` (41), `ubuntu:24.04` (40), and a few other Debian/Python tags. All are official multi-arch images, so `FROM` is never what stops an arm64 build; `RUN` steps that fetch x86 binaries are.
- **Every task also names a prebuilt image** (`docker_image = "alexgshaw/<task>:20251031"`), and Harbor runs that image instead of building unless `--force-build` is passed. The 53 of these I could inspect are all amd64-only (the other 36 hit Docker Hub's anonymous rate limit, see below). On this Mac Docker Desktop would run them under emulation. So both sides of the comparison must use `--force-build`, building each task's Dockerfile natively for arm64.
- **86 of 89 tasks build natively for linux/arm64** (`docker build --platform linux/arm64` of each `environment/Dockerfile`, 2026-12-02; per-task results in `bench/harbor/tb2-arm64-builds.tsv`). The other 3 don't build on any architecture any more: `fix-git` clones a GitHub repo that no longer exists, and `qemu-startup` / `qemu-alpine-ssh` install Debian bullseye-security qemu packages that now return 404 for amd64 too. Those three can only run from their old prebuilt amd64 images, so they're out of both sides of the comparison.
- Image sizes: median 131 MB, 90th percentile 483 MB, but `mteb-leaderboard` and `mteb-retrieve` are 7 GB each. Building all 86 took about an hour in total; most build in under 15 s, the slowest in 558 s. (Times are rough: some builds reused cache from an earlier attempt.) Every built image reports `aarch64` from `uname -m`.
- **The verifier needs the network on every trial.** 82 of 89 `test.sh` scripts run `apt-get update && apt-get install -y curl`, and 84 then install `uv` from `astral.sh` and fetch Python 3.13, pytest and the task's test dependencies through `uvx` (PyPI and GitHub). On arm64, `apt` talks plain HTTP to `ports.ubuntu.com` or `deb.debian.org`. Solutions add more hosts (GitHub, `cloud.r-project.org`, `download.pytorch.org`, a dozen others).
- Building is not passing: a few `solve.sh` scripts download x86 binaries or toolchains (`caffe-cifar-10`, `compile-compcert`, `make-doom-for-mips`, `qemu-startup`, `qemu-alpine-ssh` mention x86 in their solution). Step 2's oracle run on Docker finds those.

Docker Hub limits anonymous pulls; this machine isn't logged in and hit `429 Too Many Requests` after ~60 manifest lookups. Base images were pulled from Google's public mirror (`mirror.gcr.io/library/<image>`) and tagged locally. Either `docker login` or the mirror is needed for steps 2–5.

Disk: building many task images fills the disk through BuildKit's build cache, which `docker rmi` doesn't free, and Docker Desktop's `Docker.raw` gives space back to macOS only later. The first bulk build filled the 460 GB disk and left Docker's storage returning I/O errors until Docker was restarted and the cache pruned. Build one image at a time, prune the build cache after each, and keep 20 GB or more free. Never prune while another build is running: that broke two builds with "Internal: not found".

## What forkd must add

| Harbor needs | forkd today | Change |
|---|---|---|
| Boot the task's own root filesystem (Debian/Ubuntu, glibc) | One fixed Alpine `guest/rootfs.img`, read-only, RAM overlay | Per-task ext4 image: `docker build` → `docker export` → `mke2fs -d` in a container (as `build-guest.sh` already does for `rootfs.img`). `init` is static and runs from the initrd, then `chroot`s into whatever ext4 is on `/dev/vda`, so it should not care about the distro; it needs `/dev`, `/proc`, `/sys` to exist in the image (they do in `docker export` output). |
| A writable root with room to `apt-get install` (10 GB asked) | Writes outside `/workspace` go to a RAM overlay inside a 512 MB VM | Clone the task image per trial (`clonefile()`, ~2 ms for 1 GB per PERF.md) and mount it read-write, no overlay. A sparse 10 GB image costs only what's written. The 7 GB mteb images make the ext4 conversion slow once per task; clones stay cheap. |
| Image `ENV` and `WORKDIR` | Lost by `docker export` | Save `docker image inspect` `Config.Env` and `Config.WorkingDir` next to the ext4 image; apply them on every exec. |
| `exec` with `cwd`, `env`, `timeout_sec`, shell string | `MSG_EXEC` carries argv only; cwd is always `/workspace`; fixed env (`PATH`, `HOME`, proxy vars) | Add cwd and env to `MSG_EXEC`. Run `bash -c <command>`. Timeout on the host side: kill the `forkd run` client (`init` already kills the command's process group when the host side goes away). |
| `user` | Root only | Terminal-Bench 2.0 only ever asks for root or nothing. Accept `None`, `"root"`, `0`; raise on anything else. |
| 1–4 CPUs, 2–8 GB per task | Hard-coded 1 CPU, 512 MB | `--cpus` / `--memory` on `create` (already a LIMITS.md item). VZ allocates guest memory lazily, so asking for 2 GB doesn't cost 2 GB. |
| Public network, including plain HTTP for `apt` | HTTPS `CONNECT` to allowlisted hosts only; `http_proxy` is set in the guest, so `apt` sends absolute-URI `GET`s to the proxy and is refused | Two proxy changes: forward plain-HTTP requests, and an allow-all mode for benchmark runs (say so in the results; Docker's default is also allow-all). Without them 82 of 89 verifiers fail on `apt-get update`. |
| `upload_*` / `download_*` to `/tests`, `/solution`, `/logs/...` | Only the workspace folder is shared in | Go through the shared workspace: copy on the host into the sandbox's workspace, then `cp -a` inside the guest (and the reverse for downloads). No tar over pipes. |
| `start` / `stop` | `create` / `rm` | `start`: convert the image if not cached, clone it, `forkd create`, first command boots the VM. `stop`: `forkd rm`. |
| One command at a time per sandbox | `init` runs one command to completion before serving the next connection | Fine for the oracle and Terminus-2, which call `exec` sequentially. Revisit if an agent runs execs in parallel. |

The warm pool doesn't help here: its VMs are booted from the fixed Alpine image. Cold boot is ~0.3 s per VM, small next to Docker's `compose up`; measure before building a pool per task image.

## What forkd can and can't speed up

Per trial, forkd can only shorten environment start and stop, file copies and per-`exec` overhead. The verifier's `apt-get update`, `uv` install and Python/pytest download happen on both sides and take the same network time, and so does the work in `solve.sh`. If those dominate an oracle trial, trials/hour will barely move on oracle runs even if forkd's start is 10× faster. Step 2 measures the phase split first, so the target is known before forkd code is written. Model-driven runs (Terminus-2: many short `exec`s, minutes of agent time) are where per-command latency counts, but there the model's response time dominates.

## Docker baseline (step 2, measured 2026-12-02)

M4 MacBook Pro, 10 cores, 32 GB, macOS 26.2, Docker Desktop 28.0.4 (VM: 10 CPUs, 8 GB). Harbor 0.27.0, oracle agent, `--force-build` with images already built (so `environment_setup` is a cached `compose build` plus `compose up`). Tasks: `regex-log`, `sparql-university`, `cancel-async-tasks`, `code-from-image`, `sqlite-db-truncate`, `schemelike-metacircular-eval`, `merge-diff-arc-agi-task`, `dna-insert`, `openssl-selfsigned-cert`, `sqlite-with-gcov` (small images, light test dependencies). Scripts: `bench/harbor/run_docker_baseline.sh`, `bench/harbor/summarize.py`; raw output in `bench/harbor/results/2026-12-02-docker.txt`; job directories in `~/forkd-bench/jobs`.

**All 182 trials passed** (oracle; every job above plus a warm-up job and two single-trial smoke runs), so the pass-rate half of the claim is "forkd also passes all of them".

**Docker as Harbor ships it wastes 10 s per trial on stop.** The container's PID 1 is `sh -c "sleep infinity"`, which ignores SIGTERM, so `compose down` waits for Docker's 10 s timeout and then kills it. Confirmed outside Harbor: `docker stop` takes 10.13 s, and 0.09 s with `--init`. One compose override (`bench/harbor/docker-init.yaml`, `init: true`, passed with `--extra-docker-compose`) removes it. Beating the shipped Docker would mostly mean beating that timeout, so **the claim is made against Docker with `init: true`**, with the shipped numbers reported next to it.

| Docker, 10 tasks | Trials | Wall | Trials/hour | p50 trial | Start p50 | Stop p50 |
|---|---|---|---|---|---|---|
| as shipped, `-n 1` (3 jobs) | 10 each | 305 / 397 / 444 s | 118 / 91 / 81 | 22.5–26.5 s | 1.5–1.7 s | 10.8–10.9 s |
| as shipped, `-n 4` (3 jobs) | 10 each | 111 / 139 / 113 s | 323 / 260 / 318 | 24–34 s | 1.8–2.0 s | 11.0–11.1 s |
| `init: true`, `-n 1` | 10 | 265 s | 136 | 17.5 s | 1.7 s | 0.9 s |
| `init: true`, `-n 4` | 10 | 132 s | 272 | 22.2 s | 1.9 s | 1.2 s |
| `init: true`, `-n 4`, `-k 3` | 30 | 266 s | 406 | 24.1 s | 1.8 s | 1.1 s |
| `init: true`, `-n 8`, `-k 3` | 30 | 443 s | 244 | 30.4 s | 2.5 s | 1.8 s |
| `init: true`, `-n 16`, `-k 3` | 30 | 214 s | 504 | 41.1 s | 3.8 s | 2.2 s |

What the numbers say:

- **Docker's fixed cost per trial is ~2.5 s at low concurrency and ~6 s at 16 concurrent** (start + stop p50 with `init: true`). That is everything forkd can save on an oracle run. The rest is `solve.sh` and `test.sh`, which cost the same in both.
- **Per-task times (`-n 1`, 4 jobs):** start 1.3–2.2 s for every task; solution 0.3 s for six tasks, 5–28 s for `merge-diff-arc-agi-task` and `dna-insert`, 25–106 s for `sqlite-with-gcov`; verifier 4–10 s for most, 18 s for `cancel-async-tasks`, 53 s for `schemelike-metacircular-eval` (CPU-bound tests).
- **The network is the main source of noise, and it's larger than forkd's likely gain.** Every `test.sh` runs `apt-get update` and installs `uv` and Python, and `sqlite-with-gcov` and `dna-insert` also `apt-get install` packages in their solutions. Identical `-n 1` jobs ranged from 305 to 444 s, one `regex-log` verifier took 68 s instead of ~10 s, and the `-n 8` job (443 s) was slower than the `-n 4` one (266 s) only because one `sqlite-with-gcov` solution spent 354 s in `apt-get`. The wall clock of a 30-trial job is set by its slowest trial.
- **Trial time grows with concurrency.** The same 27 trials (excluding `sqlite-with-gcov`) summed to 808 s at `-n 4`, 974 s at `-n 8` and 1,670 s at `-n 16`. Start and stop roughly double from 4 to 16; the rest is CPU and mirror contention. This hasn't been split further.
- **Memory:** Docker's VM process (`com.apple.Virtualization.VirtualMachine` with `Docker.raw` open) grew from 3,955 MB to 5,733 MB `phys_footprint` over the sweep and didn't shrink afterwards.

What this changes for step 5:

- At `-n 1` forkd can win at most ~2 s of a ~17.5 s p50 trial (~10%), less than run-to-run noise. A trials/hour claim needs either many interleaved repetitions (Docker, forkd, Docker, forkd...) or the network noise removed from both sides.
- The cleanest fix is one caching HTTP proxy on the Mac (e.g. apt-cacher-ng for `apt`, plus a shared `uv` cache or a PyPI mirror) used by both sides, so package downloads hit a local cache. That needs forkd's host proxy to forward to it, which ties into the plain-HTTP change in step 4. Decide before step 5.
- Where forkd may actually win is concurrency: start + stop grows to ~6 s per trial at 16 concurrent in Docker's single 8 GB VM, while forkd boots a separate VM per trial. Measure forkd's start/stop at 4, 8 and 16 first, since that's the number that matters.
- Swap `sqlite-with-gcov` and `dna-insert` for tasks whose solutions don't download, so `agent_execution` stays fixed and only the verifier's downloads remain.

## Steps

Each step ends in something checkable. Revise this file if a step's result changes the plan.

1. ~~**Read Harbor's source.**~~ Done: interface, trial flow, the forkd changes above, and the arm64 build count (86 of 89).
2. ~~**Measure the baseline.**~~ Done: see "Docker baseline" above. 182 of 182 oracle trials passed; the tuned Docker baseline (`init: true`) is the one to beat.
3. ~~**Per-task root images.**~~ Done 2026-12-03. `image-from-docker.sh <docker-image> <out.img>` exports a built image into a sparse 10 GB ext4 file and stores the image's `ENV` and `WORKDIR` inside it (`/etc/forkd/env`, `/etc/forkd/workdir`). `forkd create <dir> --image <out.img>` clones it to `<sandbox>/root.img`; a VM for that sandbox attaches it read-write and `init` mounts it as `/` without the RAM overlay, applies the saved environment and starts commands in the working directory. With the daemon, such a sandbox gets its own VM instead of an Alpine pool VM and keeps it between commands. `make image-test` covers it (18 checks, cold and through the daemon). Measured on `cancel-async-tasks` (`python:3.13-slim-bookworm`): conversion 4.8 s, image 129 MB on disk; `bash -c 'cd /app && python3 --version'` prints `Python 3.13.18` in 0.37 s cold and 0.27 s for the daemon's first run (it boots the VM); a repeat `true` on the kept VM is 2.1 ms p50 (2.3 ms for an Alpine sandbox). `init` calls `sync()` after each command on a writable root, because the daemon stops idle VMs hard: free for a command that writes nothing, +31 ms p50 / +125 ms p90 after writing 50 MB. `regex-log`'s image has no Python at all (Terminal-Bench installs it in `test.sh`), so the acceptance check used `cancel-async-tasks`. Not done, in LIMITS.md: fork/checkpoint of such a sandbox (refused), memory still 512 MB.
4. ~~**forkd changes, then the Harbor environment.**~~ Done 2026-12-03. forkd gained `run --cwd/--env`, `create --cpus/--memory`, plain HTTP (port 80) in the proxy and `--allow-host '*'` (escape tests 29/29, image tests 32/32, MCP 9/9). `bench/harbor/forkd_env.py` is the Harbor environment (`PYTHONPATH=bench/harbor harbor run --env forkd_env:ForkdEnvironment`, needs `forkd daemon` running); `bench/harbor/run_forkd.sh` runs the subset. Task images are converted once and cached by content hash in `~/forkd-bench/images` (4.4 s p50 per task in the warm-up job). **The oracle passes 10/10 at `-n 1` and `-n 4`** (`bench/harbor/results/2026-12-03-forkd.txt`).

   | 10 tasks, oracle | Trials/hour | p50 trial | Start p50 | Verifier p50 | Stop p50 |
   |---|---|---|---|---|---|
   | Docker `init: true`, `-n 1` | 136 | 17.5 s | 1.68 s | 7.9 s | 0.86 s |
   | forkd, `-n 1` | 87 | 33.0 s | 0.27 s | 16.3 s | 0.03 s |
   | Docker `init: true`, `-n 4` | 272 | 22.2 s | 1.86 s | 8.0 s | 1.17 s |
   | forkd, `-n 4` | 213 | 35.7 s | 0.33 s | 14.4 s | 0.04 s |

   forkd's fixed cost per trial is ~0.3 s against Docker's ~2.5 s, as hoped, but the verifier is about twice as slow, which outweighs it. Measured cause: plain-HTTP `apt`. The verifier's steps timed one by one in the same `regex-log` image (1 CPU, 2 GB), forkd vs Docker: `apt-get update` 13.8 vs 6.2 s, `apt-get install curl` 14.7 vs 3.5 s, installing `uv` 1.4 vs 1.3 s, `uv python install 3.13` 1.1 vs 1.5 s, `uvx pytest` 1.1 vs 0.8 s, CPU and a 200 MB disk write equal. Only plain HTTP is slower. forkd's proxy sends `Connection: close` and opens a fresh connection to the mirror for every request (41 connections in that run); `ports.ubuntu.com` is 80–180 ms away, so each fresh connection spends 0.5–1.2 s in TCP slow start on a 256 KB file. Docker's `apt` keeps one warm connection. Not pipelining: with `Acquire::http::Pipeline-Depth=0` forkd still took 12.1 / 14.7 s and Docker 7.2 / 6.9 s. Fix: keep the upstream connection open across requests in the proxy (parse each request, check its host, reuse the connection while the host stays the same, reconnect otherwise). The `uv`/PyPI traffic is HTTPS, one long tunnel per connection, and is already as fast on forkd.

   **Fixed 2026-12-03 (`ebf207a`):** the proxy keeps the upstream connection across plain-HTTP requests to one host. Each request is parsed and checked as before, and a request for a different host, or a smuggling shape (`Transfer-Encoding`, repeated `Content-Length`, `Name :`, stray CR/LF), ends the connection and makes the client reconnect. Escape tests 35/35. Same method, 3 interleaved rounds, ms:

   | | forkd before | forkd after | Docker |
   |---|---|---|---|
   | `apt-get update` | 12,297–15,605 | 3,207–3,311 | 2,923–3,127 |
   | `apt-get install curl` | 14,875–15,088 | 6,448–6,569 | 2,337–2,395 |

   Harbor oracle at `-n 1` after the fix: 10/10 passed, p50 trial 17.3 s (was 33.0 s; Docker `init: true` 17.5 s), verifier p50 10.9 s (was 16.3 s). Trials/hour was 76 because one `dna-insert` solution spent 3 min 33 s downloading 74 MB from the mirror (349 kB/s, no errors); the same 61 MB file through the proxy and directly from the Mac both ran at ~26 MB/s, so that is put down to mirror variance (inferred).

   **Still open: disk flushes.** `apt-get install` remains ~2.7× Docker's time. Its download now matches Docker's (1.9 vs 1.75 s); the unpack spends ~4 s waiting, not computing (5.46 s real for 1.44 s CPU, Docker 1.20 s real for 1.05 s CPU). 200 synced 4 KB writes (`dd oflag=dsync`) take 1.85 s on forkd and 0.07 s in Docker, ~9 ms per flush. The root disk is attached with `VZDiskImageStorageDeviceAttachment`'s default synchronization mode (full), which turns each guest flush into a full flush to the Mac's SSD; `VZDiskImageSynchronizationModeFsync` would make it a plain `fsync`. Untested.

   **Speed research, 2026-12-04** (branch `research/trial-speed`, `research/trial-speed/REPORT.md` and `NOTEBOOK.md`: 10 experiments, an independent referee pass, a Harbor confirmation). Two defaults explained every per-step loss, and both are fixed on main (`be3588e`): the root disk now uses `fsync` synchronization mode (200 synced writes 1,614 → 48 ms; apt unpack level with Docker), and the guest relay socket sets `TCP_NODELAY` (Nagle cost ~85–100 ms per new HTTPS connection; 20 fresh requests 4.0 → 1.8 s, Docker ~2.1 s). Caching modes, `nobarrier`, sync mode `none` and host-side `TCP_NODELAY` made no measurable difference. Harbor oracle, one job each, forkd always first: forkd 198 trials/hour (p50 trial 12.1 s) vs Docker `init: true` 131 (20.5 s) at `-n 1`; 469 (12.2 s) vs 392 (18.2 s) at `-n 4`; 10/10 everywhere. Every task was faster on forkd; the dependable part is start + stop (~0.3 s vs ~2.6 s per trial), and on CPU- or disk-bound verifiers the two are now equal. forkd's apt traffic was also faster than Docker Desktop's in every run, which depends on Docker's network path and the mirror. A 30–40 s `apt-get update` tail seen once at 8 concurrent turned out to be the mirror: 8 simultaneous downloads of the same 19 MB index show the same slow streams from the Mac itself, from Docker and from forkd.
5. ~~**Compare.**~~ Done 2026-12-04. `bench/harbor/run_compare.sh` (oracle) and `run_terminus.sh` (Terminus-2); tables from `compare.py`; raw output in `bench/harbor/results/2026-12-04-*.txt`.

   **Setup.** M4 MacBook Pro, 10 cores, 32 GB, macOS 26.2, Docker Desktop 28.0.4 (VM 10 CPUs, 8 GB), Harbor 0.27.0, forkd `7dc442f`. Ten Terminal-Bench 2.0 tasks: `regex-log`, `sparql-university`, `cancel-async-tasks`, `code-from-image`, `sqlite-db-truncate`, `schemelike-metacircular-eval`, `merge-diff-arc-agi-task`, `openssl-selfsigned-cert`, `llm-inference-batching-scheduler`, `raman-fitting` (`dna-insert` and `sqlite-with-gcov` from step 2 swapped out: their solutions `apt-get install` large packages, and the Ubuntu mirror's speed swings 3-10x). Each side builds or converts its images in a warm-up job first, not counted. Docker runs with `--force-build` (a cached compose build, as Harbor's Docker users do for arm64) and with the `init: true` override; Harbor's shipped Docker is shown for reference. Three repetitions per concurrency, order flipped each repetition; 10 trials per job at 1 concurrent, 30 (`-k 3`) at 4, 8 and 16. Memory is the peak `phys_footprint` of each side's VM processes during its jobs (`memsample.py`).

   **Oracle agent** (runs the reference solution, so pass rate measures the environment):

   | Concurrent | forkd trials/hour mean [range] | Docker `init: true` | forkd vs Docker | p50 trial forkd / Docker | start p50 | stop p50 | passed forkd / Docker | peak VM memory forkd / Docker |
   |---|---|---|---|---|---|---|---|---|
   | 1 | **262** [260-265] | 221 [211-231] | +19% | 9.5 / 12.1 s | 0.25 / 1.44 s | 0.03 / 0.96 s | 30/30 / 30/30 | 0.7 / 6.1 GB |
   | 4 | **749** [742-758] | 623 [616-629] | +20% | 10.0 / 14.1 s | 0.30 / 1.78 s | 0.04 / 1.36 s | 90/90 / 90/90 | 2.1 / 6.1 GB |
   | 8 | **1,056** [1,055-1,057] | 821 [813-831] | +29% | 12.0 / 20.6 s | 0.34 / 2.62 s | 0.06 / 2.91 s | 90/90 / 90/90 | 3.9 / 6.1 GB |
   | 16 | **1,228** [1,218-1,247] | 972 [953-997] | +26% | 17.7 / 30.9 s | 0.62 / 4.78 s | 0.07 / 5.49 s | 90/90 / 90/90 | 6.5 / 6.2 GB |

   Shipped Docker (no `init`): 139 trials/hour at 1 concurrent and 454 at 4 (one job each), so forkd is 1.9x and 1.6x faster than Harbor's Docker environment as it ships. Every forkd job beats every Docker job at the same concurrency (the ranges don't overlap). 300/300 forkd trials and 340/340 Docker trials passed.

   What makes the difference: Docker's start + stop grows from ~2.4 s per trial at 1 concurrent to ~10 s at 16 (compose up/down through one shared VM); forkd's stays under 0.7 s. The verifier takes about the same time on both (5.1 / 5.0 s p50 at 1 concurrent). Memory: forkd uses memory per running VM, from 0.7 GB at 1 concurrent to 6.5 GB at 16; Docker Desktop's VM held ~6.1 GB throughout and doesn't give it back.

   **A bug the first run found.** The first full run (`results/2026-12-04-compare-run1.txt`, build `be3588e`) had forkd fail 1/90 trials at 8 concurrent and 7/90 at 16, all with exit 255 "lost connection to guest". The daemon closed its `VZVirtioSocketConnection` right after passing the descriptor to the client, which could end the guest's side under load. `bench/harbor/stress_lifecycle.py` reproduces it without Harbor (23/672 commands failed before, 0/1,152 after); fixed in `7dc442f`, and run 2 above is on the fixed build.

   **Terminus-2** (model-driven: `anthropic/claude-haiku-5-5`, `-n 4`, 3 repetitions, 30 trials per side, $7.78 in total):

   | | trials/hour mean [range] | p50 trial | start p50 | stop p50 | passed |
   |---|---|---|---|---|---|
   | forkd | 23 [14-35] | 96 s | 0.26 s | 0.05 s | 25/30 |
   | Docker `init: true` | 37 [14-53] | 101 s | 1.69 s | 1.05 s | 24/30 |

   Trials/hour here measures the model, not the sandbox: each job's wall clock is set by its slowest trial, and 4 trials ran to the agent timeout (forkd: `llm-inference-batching-scheduler` 30 min, `schemelike-metacircular-eval` 40 min; Docker: `schemelike-metacircular-eval` 40 min, `raman-fitting` 15 min). In the forkd `llm-inference` trial the task was done after a few minutes and Haiku repeated "the terminal is idle, both plan files are written and validated" for ~800 steps; that one trial cost $6.25 of the $7.78. Per trial the sides are close (p50 96 vs 101 s; short tasks a little faster on forkd, e.g. `sqlite-db-truncate` agent time 26-33 s vs 40-43 s), and pass rates match (25 vs 24 of 30). A sandbox comparison with a model needs many more trials, or a step cap per trial, before trials/hour means anything.

   **Differences seen but not fixed:** the guest has no hostname (`root@(none)` in Terminus's prompt; Docker sets one). Not a problem in these tasks.
6. ~~**Write up.**~~ Done 2026-12-04: README Benchmarks ("Terminal-Bench through Harbor"), PERF.md ("Terminal-Bench trials"), LIMITS.md (sections for per-task root images and the Harbor environment, plus the hostname gap).

7. ~~**Set up once, reuse it in every trial.**~~ Done 2026-12-04. Most Harbor agents install themselves in every trial; their installers skip when the agent is already there. Measured first, `regex-log`, `-n 1`, 3 trials per row, no snapshots: claude-code's `agent_setup` was 68.6-87.9 s on forkd and 70.8-107.6 s on Docker (`apt-get install curl nodejs npm`, then the Claude Code bootstrap); mini-swe-agent's 22.4-37.8 s and 24.0-37.3 s (build-essential, git, uv, Python). Setup is network-bound, about equal on both sides, and a large share of a short trial.

   `forkd checkpoint` and `fork` now work on `--image` sandboxes: the snapshot clones `root.img` and records `allow`, `cpus`, `memory` and `keep`, and each fork clones its own disk (`d777dd6`, `make image-test` 41/41). `bench/harbor/forkd_env.py` gains a job plugin, `--plugin forkd_env:SetupSnapshots`: a `START` hook records each trial's agent identity (Harbor's `concurrency_key`), the `AGENT_START` hook (after install and `configure()`, before the run) checkpoints the first trial of each (task image, agent) pair as `setup-<job tag>-<hash>`, `start()` forks later trials of that pair from it and empties `/logs/*`, and the job's end removes the snapshots, because a setup can leave credentials on disk (`40abe56`). Harbor queues trials sample by sample, so with more tasks than concurrent slots, samples 2..k of every task fork.

   With the plugin, claude-code on `regex-log`, `-k 3 -n 1`: `agent_setup` 107.9 s, then 0.1 s and 0.1 s (`is_requested_version_installed` finds the binary); 3/3 passed, oracle 2/2, store empty afterwards. Comparison (`AGENT=claude-code K=3 AGENT_TIMEOUT=0.1 TASKS="regex-log sqlite-db-truncate openssl-selfsigned-cert cancel-async-tasks sparql-university" bench/harbor/run_terminus.sh`, Haiku 5.5, 5 tasks x 3 samples, `-n 4`, 3 interleaved reps, $0.45):

   | claude-code, `-n 4` | trials/hour mean [range] | p50 trial | agent setup p50 | agent setup, all 45 trials | start p50 | passed |
   |---|---|---|---|---|---|---|
   | forkd + SetupSnapshots | **220** [206-231] | 43.5 s | 0.1 s | 1,074 s | 0.43 s | 41/45 |
   | Docker `init: true` | 112 [100-121] | 112.6 s | 66.6 s | 3,154 s | 1.86 s | 42/45 |

   Every forkd job beat every Docker job. On forkd 29 of 45 trials forked; the 16 that installed are the first sample of each task in each rep, plus one: in rep 2 the first `regex-log` install failed in `dpkg` configuring `fakeroot` (exit 100, the rest of the message truncated by Harbor; a fresh sandbox, not a fork, and the only such failure in 21 forkd installs this session), so the next `regex-log` trial installed and checkpointed instead. Other misses were agent timeouts at the 90 s cap (forkd 1, Docker 4) and failed verifiers. Raw data: `bench/harbor/results/2026-12-04-setup-snapshots.txt`. Limits in LIMITS.md, "Setup snapshots".

   Could Docker do the same? Not in Harbor today, but `docker commit` after the agent's setup would be the equivalent. Measured by hand on `regex-log` after the claude-code install: `docker commit` 29.6, 66.0 and 61.0 s (a 549 MB image over the 139 MB base; Docker pauses the container while it commits), and a container from the committed image starts in 0.6-0.7 s. forkd: `checkpoint` 0.03-0.06 s, `fork` 0.02-0.06 s, first command in the fork 0.55-1.17 s including the VM boot. So most of the 1.96x comes from not reinstalling, which a Docker plugin built on `docker commit` could also get; forkd's own part is that saving the state costs ~50 ms instead of 30-66 s per (task, agent) pair. Estimate, not measured: in the comparison above, 15 commits at 30-66 s would put a Docker+commit run's setup at roughly 1,500-2,000 s against forkd's 1,074 s and plain Docker's 3,154 s, so its trials/hour would land between the two rows. Measured 2026-12-05 with `docker commit`/`docker run` and `forkd checkpoint`/`fork`/`run` directly (no Harbor, no model); the install times from that night aren't usable (the Ubuntu mirror was slow: one Docker install hung for 17 min, forkd's took 8-40 min), only the snapshot steps are.

   The Docker side now exists: `bench/harbor/docker_snapshot_env.py` (`DockerSnapshotEnvironment` + `DockerSetupSnapshots`) runs `docker commit` on the first trial's container after agent setup and starts later trials of that (task, agent) pair from the image. Three-way comparison: `SIDES="forkd docker docker-commit" AGENT=claude-code K=3 AGENT_TIMEOUT=0.1 TASKS="regex-log sqlite-db-truncate openssl-selfsigned-cert cancel-async-tasks sparql-university" bench/harbor/run_terminus.sh`

   Run 2026-12-08 ($0.65; other Docker containers stopped):

   | claude-code, `-n 4` | trials/hour mean [range] | agent setup, all 45 trials | installs per job | passed |
   |---|---|---|---|---|
   | Docker + `docker commit` | **185** [177-189] | 1,263 s (+ 27-38 s commit per first trial) | 6/6/6 | 43/45 |
   | forkd + SetupSnapshots | 156 [147-163] | 1,990 s | 5/7/6 | 44/45 |
   | Docker `init: true` | 102 [97-110] | 3,855 s | 15/15/15 | 42/45 |

   Both snapshot approaches beat plain Docker by 1.5-1.8x. The order of the two is not settled: forkd's jobs drew the slow installs (regex-log 135-195 s and sparql-university up to 236 s, against 43-98 s for docker-commit), and a slow first install also lets the task's next sample start before the snapshot exists, so forkd did up to 7 installs per job. Not forkd's proxy: 4 concurrent regex-log installs, two rounds each, took 57-455 s on forkd and 62-397 s on Docker, with `apt-get update` 6-9 s on forkd and 6-120 s on Docker; it's the Ubuntu mirror. A local apt cache would remove that noise, but forkd's proxy refuses private and local destinations by design, so a cache on the Mac is unreachable from a sandbox without weakening that rule. Settled with more repetitions instead.

   Six more reps, 2026-12-09 (run in three pieces because the laptop sleeps between work windows; a first attempt's reps 3-4 ran across a sleep and were dropped for every config; $1.66 for the three attempts):

   | claude-code, `-n 4`, 6 reps | trials/hour mean [range] | median | agent setup, all 90 trials | installs per job | passed |
   |---|---|---|---|---|---|
   | forkd + SetupSnapshots | **197** [136-234] | 198 | 2,924 s | 5-7 | 85/90 |
   | Docker + `docker commit` | 155 [142-171] | 158 | 2,831 s (+ commit stall per first trial) | 5-6 | 85/90 |
   | Docker `init: true` | 107 [93-119] | 107 | 6,955 s | 15 | 86/90 |

   forkd was ahead of Docker + commit in 5 of the 6 reps (by 17-84 trials/hour; behind by 22 in rep 6, which had 7 installs after slow first installs). Counting the 12-08 run, forkd leads in 5 of 9 reps, and the pooled means are 183 vs 165. The dependable part of the difference is the snapshot itself: `docker commit` holds each pair's first trial for 27-38 s, forkd's checkpoint takes ~50 ms, and forkd's start + stop is ~1 s less per trial. Installs from the Ubuntu mirror swing 60-455 s per install on both sides and decide individual reps. Both snapshot approaches beat plain Docker in every rep: forkd by 1.8x, Docker + commit by 1.45x (means). Raw data in `bench/harbor/results/2026-12-04-setup-snapshots.txt`; merged run in `~/forkd-bench/jobs/three-way-6reps`.

   **Clean-win run, criterion fixed before measuring (2026-12-09).** Changes: Docker on its fastest commit path (classic overlay2 image store: `docker commit` after the claude-code install 9.1-9.6 s, against 29.0-32.4 s with the containerd store used above); one apt-cacher-ng cache on the Mac for all three configs, restricted to the Ubuntu and Debian mirrors (`APT_CACHE=1`; forkd reaches it through the opt-in `FORKD_HTTP_CACHE`), warmed before the run so installs stop depending on the mirror; and later trials of a pair wait for its snapshot instead of installing again, in both plugins. Same 5 tasks, claude-code, `-k 3 -n 4`, 90 s agent cap, 6 reps with the order rotated. forkd counts as a clean win over Docker + commit only if it is ahead in all 6 reps and the 95% bootstrap interval of the per-rep difference in trials/hour excludes zero; otherwise the result is reported as measured.

   Result (2026-12-10, $1.37; a first attempt on 2026-12-09 was invalid for both Docker configs because the cache override set `http_proxy`, which Claude Code's installer applied to its HTTPS download; fixed by an apt-only config file, matching forkd's plain-HTTP-only forwarding):

   | claude-code, `-n 4`, 6 reps, cached installs | trials/hour mean [range] | p50 trial | agent setup, all 90 trials | installs per job | passed |
   |---|---|---|---|---|---|
   | forkd + SetupSnapshots | **242** [211-277] | 48.0 s | 1,509 s | 5 | 88/90 |
   | Docker + `docker commit` (classic store) | 207 [175-227] | 44.8 s | 1,679 s | 5 | 86/90 |
   | Docker `init: true` (classic store) | 132 [115-147] | 91.1 s | 5,220 s | 15 | 88/90 |

   **Criterion met.** forkd was ahead of Docker + commit in all 6 reps (+0.3, +55.7, +87.8, +44.4, +16.4, +9.4 trials/hour; rep 1 is a near tie, 0.4 s of wall time); mean difference +35.7 trials/hour, 95% bootstrap interval [13.0, 60.7]; 6 of 6 has p = 1/64 under a sign test. forkd does 1.17x the trials/hour of Docker with its fastest commit path and 1.84x plain Docker. With the cache, every install took 33-77 s on both snapshot configs and each did exactly 5 installs per job, so what is left is the snapshot and the sandbox: a 9-10 s `docker commit` that holds each pair's first trial against a ~50 ms checkpoint, while start + stop per trial is about equal (forkd 0.69 + 0.77 s p50, Docker + commit 1.01 + 0.50 s; plain Docker 1.58 + 0.92 s). The commit wait, about 9-10 s for each of 5 pairs per job, accounts for most of the gap.

   **Faster stop (2026-12-10).** forkd's stop in those trials was 0.77 s p50, behind Docker + commit's 0.50 s. Timed per call inside a claude-code job: the daemon's VM stop 4 ms, the store lock contended once in 15 trials, and the rest `forkd rm` deleting the trial's root image, a copy-on-write clone the trial had fragmented with scattered writes (APFS took 0.2-1.3 s to free it; an unwritten clone frees in ~25 ms). `rm` now moves the sandbox into `tmp/` and deletes it from a detached process (`fc18041`, `f24bbfd`): `forkd rm` 12-22 ms in the same job, Harbor's stop window 21 ms p50 (was 0.77 s). Not rerun as a full comparison; at ~0.75 s per trial it is worth about 1.5% trials/hour in the claude-code runs.

   **Across jobs (2026-12-11).** With M9 secret substitution the guest never holds the API key, so a setup snapshot can outlive its job. `SetupSnapshots` keeps it only when the agent version is pinned (`--ak version=...`), names it by the image file (name, size, mtime), the agent's `concurrency_key` and that version, and keeps it only if the agent received no raw credential during setup: any credential-looking value from Harbor's environment that is not a forkd `--secret`, seen in a command's text, cwd, environment or an uploaded file, makes it a one-job snapshot. Right after the checkpoint the plugin byte-scans the snapshot for the registered secrets and every such value and keeps it (`scanned-clean`) only if none appears. Forks register fresh secrets (`forkd fork --secret`), since the source sandbox is gone by then; a per-name lock keeps concurrent jobs from colliding. Two jobs of claude-code 2.1.346 on `regex-log`, `-k 3`: job 1 installed once (77 s) and forked twice (0.1 s setup), job 2 installed zero times and forked three times, 6/6 passed. A final run of the merged code (`-k 2`): build 116 s, fork 0.1 s, both passed, snapshot kept, and a byte scan of the snapshot, the forkd home, the daemon log and the job output found 0 copies of the key. Two adversarial review rounds on this change: `fork --secret` held; the first version marked a snapshot clean without scanning when no Anthropic key was set and ignored other credentials (fixed as above), plus three Low findings (orphan snapshot after a failed fork, concurrent-job collisions, a rebuilt image reusing an old setup), all fixed with tests.

## forkd numbers to have in mind (PERF.md, README)

`create` of a 17,846-file repo ~350 ms; first `run` on a sandbox 4.3 ms busy / 13.5 ms after idle; repeat run 2.5 / 11.6 ms; `forkd mcp` repeat 274 µs / 3.1 ms; pool refill ~0.32 s per VM; 8 agents started in 2.9 s against 19.4 s for git worktree + APFS clone + Docker. Kept VM: 123 MB footprint at rest, grows with use, stopped after 5 min idle or under memory pressure.

## Sources

- Harbor source: https://github.com/harbor-framework/harbor (`src/harbor/environments/base.py`, `docker/docker.py`, `apple_container.py`, `definition.py`, `trial/trial.py`, `verifier/verifier.py`, `agents/oracle.py`, `agents/terminus_2/tmux_session.py`)
- Terminal-Bench 2.0 tasks: https://github.com/laude-institute/terminal-bench-2 (commit pinned in Harbor's `registry.json`)
- Harbor on Vercel Sandbox: https://vercel.com/docs/sandbox/ecosystem/harbor
- Tensorlake Harbor provider: https://tensorlake.ai/blog/accelerating-harbor-with-tensorlake
- SWE-bench harness: https://www.swebench.com/SWE-bench/reference/harness/
- Cloud sandbox latency (context only): https://blog.logrocket.com/comparing-ai-agent-sandbox-platforms-e2b-modal-daytona-and-more/ , https://blog.skypilot.co/skypilot-llm-sandbox/
