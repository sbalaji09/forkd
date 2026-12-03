# Running public agent benchmarks on forkd (Terminal-Bench through Harbor)

Goal: run a public agent benchmark with forkd as the sandbox and show, on the same Mac, that it finishes more trials per hour than the harness's default Docker environment, with the same pass rate.

Status: step 1 done (2026-12-02). Read against Harbor 0.27.0 (commit `b394b04`, 2026-12-02) and Terminal-Bench 2.0 at the commit Harbor's registry pins (`laude-institute/terminal-bench-2@69671fb`, 89 tasks). No forkd code written yet.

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

## Steps

Each step ends in something checkable. Revise this file if a step's result changes the plan.

1. ~~**Read Harbor's source.**~~ Done: interface, trial flow, the forkd changes above, and the arm64 build count (86 of 89).
2. **Measure the baseline.** Pick 10 tasks from the 86 that build on arm64, small images first and whose solution doesn't need x86 binaries; build their images once first so image build time is excluded from both sides (report it separately). Run `harbor run -d terminal-bench@2.0 -a oracle --env docker --force-build -t <task> ... -n <k>` at `-n 1` and a few higher values. Record per-phase timings from `result.json`, trials/hour, pass rate, and Docker Desktop's VM CPU and memory settings. Done when the oracle passes all 10 on Docker three runs in a row and the phase split is in this file.
3. **Per-task root images.** A script that turns a built task image into an ext4 image plus its saved `ENV`/`WORKDIR`, and `forkd create --image <path>` that boots a per-sandbox clone read-write. Done when one task's image boots in a forkd VM and `bash -c 'cd /app && python3 --version'` runs with the image's environment.
4. **forkd changes, then the Harbor environment.** exec cwd/env, `--cpus`/`--memory`, plain HTTP and allow-all in the proxy (each with its own test), then a `BaseEnvironment` subclass that calls the `forkd` CLI, modelled on `apple_container.py`. Done when the oracle passes the step-2 subset on forkd.
5. **Compare**: same subset, same oracle agent, Docker vs forkd, 3 runs each, p50/p95 per trial and per phase, trials/hour at the step-2 concurrency levels, pass rate, peak memory (`phys_footprint`). Then Terminus-2 with one model on the same subset for a realistic mix of commands.
6. **Write up** in README Benchmarks and PERF.md, with what was measured, on what machine, which tasks were excluded and why. Add the new limits to LIMITS.md.

## forkd numbers to have in mind (PERF.md, README)

`create` of a 17,846-file repo ~350 ms; first `run` on a sandbox 4.3 ms busy / 13.5 ms after idle; repeat run 2.5 / 11.6 ms; `forkd mcp` repeat 274 µs / 3.1 ms; pool refill ~0.32 s per VM; 8 agents started in 2.9 s against 19.4 s for git worktree + APFS clone + Docker. Kept VM: 123 MB footprint at rest, grows with use, stopped after 5 min idle or under memory pressure.

## Sources

- Harbor source: https://github.com/harbor-framework/harbor (`src/harbor/environments/base.py`, `docker/docker.py`, `apple_container.py`, `definition.py`, `trial/trial.py`, `verifier/verifier.py`, `agents/oracle.py`, `agents/terminus_2/tmux_session.py`)
- Terminal-Bench 2.0 tasks: https://github.com/laude-institute/terminal-bench-2 (commit pinned in Harbor's `registry.json`)
- Harbor on Vercel Sandbox: https://vercel.com/docs/sandbox/ecosystem/harbor
- Tensorlake Harbor provider: https://tensorlake.ai/blog/accelerating-harbor-with-tensorlake
- SWE-bench harness: https://www.swebench.com/SWE-bench/reference/harness/
- Cloud sandbox latency (context only): https://blog.logrocket.com/comparing-ai-agent-sandbox-platforms-e2b-modal-daytona-and-more/ , https://blog.skypilot.co/skypilot-llm-sandbox/
