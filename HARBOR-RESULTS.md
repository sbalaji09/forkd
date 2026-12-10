# forkd vs Docker under Harbor: results

Short version of what [HARBOR.md](HARBOR.md) records in full. Goal: run Terminal-Bench through Harbor with forkd as the sandbox and show, on this Mac, that it finishes more trials per hour than Harbor's Docker environment with the same pass rate. **Met** (2026-12-04).

## The result

M4 MacBook Pro, 10 cores, 32 GB, macOS 26.2; Docker Desktop 28.0.4 (VM: 10 CPUs, 8 GB); Harbor 0.27.0; forkd `7dc442f`. Ten Terminal-Bench 2.0 tasks, oracle agent (runs the reference solution, so the pass rate checks the environment), three repetitions per row with the order flipped each time, 10 trials per job at 1 concurrent and 30 at 4/8/16. Docker gets `init: true` (removes the 10 s per trial its shipped setup spends stopping containers); shipped Docker is shown for reference.

| Concurrent | forkd trials/hour | Docker `init: true` | forkd ahead | Docker as shipped | start + stop forkd / Docker | peak VM memory forkd / Docker |
|---|---|---|---|---|---|---|
| 1 | **262** [260-265] | 221 [211-231] | +19% | 139 | 0.28 / 2.4 s | 0.7 / 6.1 GB |
| 4 | **749** [742-758] | 623 [616-629] | +20% | 454 | 0.34 / 3.1 s | 2.1 / 6.1 GB |
| 8 | **1,056** [1,055-1,057] | 821 [813-831] | +29% | — | 0.40 / 5.5 s | 3.9 / 6.1 GB |
| 16 | **1,228** [1,218-1,247] | 972 [953-997] | +26% | — | 0.69 / 10.3 s | 6.5 / 6.2 GB |

- Every forkd job beat every Docker job at the same concurrency (ranges don't overlap).
- 300/300 forkd trials and 340/340 Docker trials passed.
- The gain is the sandbox's own overhead: Docker's compose start/stop grows from ~2.4 s to ~10 s per trial with concurrency, forkd's stays under 0.7 s. The tasks' own work takes the same time on both.
- Raw data: `bench/harbor/results/2026-12-04-compare-run2.txt`. Rerun: `bench/harbor/run_compare.sh`, then `compare.py`.

## What it took

forkd started out unable to run these tasks at all, then slower than Docker. In order:

| Change | Why | Measured effect | Commit |
|---|---|---|---|
| Per-task root images: `image-from-docker.sh`, `forkd create --image` | each task brings its own Dockerfile; forkd booted one fixed Alpine image | a task's filesystem boots read-write; clone per trial ~1 ms | `b855c28`..`c23a367` |
| `run --cwd/--env`, `create --cpus/--memory`, plain HTTP and `--allow-host '*'` in the proxy | Harbor's exec contract; tasks ask 2-8 GB; every test script runs `apt-get` over HTTP | oracle passes 10/10 on forkd | `477721f` |
| Harbor environment `bench/harbor/forkd_env.py` | lets `harbor run --env forkd_env:ForkdEnvironment` drive forkd | — | `f7be509` |
| Proxy keeps the upstream connection across plain-HTTP requests | a new connection per `apt` request paid TCP slow start to a far mirror | `apt-get update` 12.4 → 3.3 s (Docker 2.9 s) | `ebf207a` |
| Root disk in `fsync` sync mode | default `full` mode made each guest flush a full SSD flush (~8 ms); dpkg flushes per package | 200 synced writes 1,614 → 48 ms (Docker 78 ms); apt unpack equal to Docker | `be3588e` |
| `TCP_NODELAY` on the guest relay socket | Nagle held each small TLS handshake write for an ACK | +85-100 ms per new HTTPS connection → equal to Docker | `be3588e` |
| Daemon keeps a handed-over guest connection open until the client is done | closing it could cut the reply of a short command under load | failures at 16 concurrent: 23/672 commands → 0/1,152; Harbor 7/90 → 0/90 | `7dc442f` |
| `create --keep-vm` | an idle trial VM (agent thinking) could be stopped for memory pressure or after 5 min, killing the agent's tmux session | `tests/keep` | `3c43349` |
| `checkpoint`/`fork` of `--image` sandboxes; Harbor plugin `SetupSnapshots` | installed agents (claude-code, mini-swe-agent, ...) install themselves in every trial, 20-110 s | claude-code `agent_setup` 66.6 → 0.1 s p50 on forked trials | `d777dd6`, `40abe56` |

Before the speed fixes forkd did 87 trials/hour at 1 concurrent and 213 at 4 (Docker `init: true`: 136 and 272). Investigation notes for the speed work: `research/trial-speed/REPORT.md` and `NOTEBOOK.md` on branch `research/trial-speed`.

## Model-driven runs

Terminus-2 with Claude Haiku 5.5, 4 concurrent, 3 repetitions, 30 trials per side ($7.78): p50 trial 96 s on forkd vs 101 s on Docker, 25 vs 24 passed. Trials/hour isn't meaningful here: each job's wall clock is set by the few trials where the model loops until its timeout (one forkd trial alone cost $6.25 repeating "the terminal is idle").

Per command, the sandboxes differ a lot: `docker compose exec` (Harbor's path) costs 258 ms p50, plain `docker exec` 121 ms, `forkd run` 3.0 ms (30 runs each, kept VM). But Terminus-2 sleeps the model-chosen duration after sending keys, minus time already spent, so most of Docker's exec cost hides inside that wait. Measured by replaying the 10 longest recorded Terminus-2 trajectories without the model (`bench/harbor/replay_agent.py`, same commands and waits on both sides, 4 concurrent, 3 repetitions): agent time 1,078 s on forkd vs 1,088 s on Docker over 148 commands, **69 ms saved per command** (46-101 ms on every task), about 1% of agent time. Trials/hour 60-61 vs 59 in two repetitions; in the third, Docker lost 3 trials (two hung in `apt-get install` from the mirror until the agent timeout, one couldn't start its tmux session: `docker compose exec` failed with no message) and dropped to 17/hour. Raw data: `bench/harbor/results/2026-12-04-replay.txt`. Most Harbor agents (Claude Code, Codex, mini-swe-agent, OpenHands, ~45 in total) install themselves inside the sandbox and run with one exec, so for them the per-command cost doesn't matter either; their per-trial install does (next section).

## Set up once, reuse it in every trial

Installed agents set themselves up inside the sandbox in every trial. On `regex-log` with no snapshots, claude-code's setup took 69-108 s per trial and mini-swe-agent's 22-38 s, about equal on forkd and Docker (network-bound installs). With `--plugin forkd_env:SetupSnapshots`, the first trial of each (task, agent) pair checkpoints its sandbox after the agent's setup and later trials of the pair start as forks of it, so the installer finds the agent already there. The snapshots are deleted at job end.

claude-code with Haiku 5.5, 5 tasks x 3 samples (`-k 3`), 4 concurrent, 90 s agent cap, 3 interleaved repetitions ($0.45):

| | trials/hour mean [range] | p50 trial | agent setup p50 | agent setup, all 45 trials | passed |
|---|---|---|---|---|---|
| forkd + SetupSnapshots | **220** [206-231] | 43.5 s | 0.1 s | 1,074 s | 41/45 |
| Docker `init: true` | 112 [100-121] | 112.6 s | 66.6 s | 3,154 s | 42/45 |

Every forkd job beat every Docker job: 1.96x the trials per hour. 29 of 45 forkd trials were forks (samples 2 and 3 of each task; one first install failed in `dpkg`, so the next trial of that task installed instead). The gain grows with samples per task (pass@k) and shrinks to zero at `-k 1`. Docker as Harbor runs it has no equivalent. Raw data: `bench/harbor/results/2026-12-04-setup-snapshots.txt`; details in HARBOR.md step 7.

Could Docker do the same? Not in Harbor today, but `docker commit` after the agent's setup would be the equivalent. Measured by hand on `regex-log` after the claude-code install: `docker commit` 29.6, 66.0 and 61.0 s (a 549 MB image over the 139 MB base; Docker pauses the container while it commits), and a container from the committed image starts in 0.6-0.7 s. forkd: `checkpoint` 0.03-0.06 s, `fork` 0.02-0.06 s, first command in the fork 0.55-1.17 s including the VM boot. So most of the 1.96x comes from not reinstalling, which a Docker plugin built on `docker commit` could also get; forkd's own part is that saving the state costs ~50 ms instead of 30-66 s per (task, agent) pair. Estimate, not measured: in the comparison above, 15 commits at 30-66 s would put a Docker+commit run's setup at roughly 1,500-2,000 s against forkd's 1,074 s and plain Docker's 3,154 s, so its trials/hour would land between the two rows. Measured with a Docker version of the plugin (`bench/harbor/docker_snapshot_env.py`): uncontrolled, the two traded wins (forkd ahead in 5 of 9 repetitions across 2026-12-08/09), because installs from the Ubuntu mirror took 60-455 s on either side. The controlled run (2026-12-10) removes that: one apt cache on the Mac for all configs (restricted to the Ubuntu and Debian mirrors; forkd reaches it through the opt-in `FORKD_HTTP_CACHE`), Docker on its fastest commit path (classic image store, `docker commit` 9-10 s instead of 29-32 s with containerd), and later trials waiting for their pair's snapshot in both plugins. With the win criterion written down before the run: forkd **242** [211-277] trials/hour, Docker + `docker commit` 207 [175-227], plain Docker 132 [115-147]. forkd was ahead of Docker + commit in all 6 repetitions (mean +35.7 trials/hour, 95% bootstrap interval [13.0, 60.7]; one repetition was a near tie at +0.3), so 1.17x Docker's best snapshot setup and 1.84x plain Docker. Details in HARBOR.md step 7.

## What limits the claim

- 10 tasks of 89 (86 build natively on arm64). Excluded: tasks whose solutions download large packages from the Ubuntu mirror, whose speed varies 3-10x.
- One Mac. On a Linux server Docker runs without a VM and its overhead is lower; forkd is Mac-only.
- The gain is a fixed saving per trial (~2-10 s): 20-30% on short trials, a few percent on long model-driven ones. Setup snapshots add the agent's install time (20-110 s) on every trial after a task's first, and only when a job runs several samples per task.
- Benchmark sandboxes run with network open to any public host (as Docker's default does); a power loss can lose the last writes to a sandbox's root image (`fsync` mode). Both in LIMITS.md.
- Memory: forkd VMs don't return memory to the Mac once used; kept (`--keep-vm`) VMs are never stopped under pressure.
