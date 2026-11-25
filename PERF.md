# Making forkd fast

Goal: the operations an agent loop repeats (create, fork, run) cost microseconds to low milliseconds, not hundreds of milliseconds.

## Where the time goes today (measured 2026-11-24, M4)

| Operation | Now | Why |
|---|---|---|
| `create` (17,846-file repo) | ~350 ms | Two directory `clonefile()`s (snapshot + workspace). A directory clone costs per file: 18k files ≈ 120 ms each. |
| `fork -n 4` | 0.92 s | Same per-file clone, once per child. |
| `run` via warm pool, tiny command | ~5.3 ms (was ~38) | 3.1 ms is starting and exiting the `forkd` client, now plain C; 1.1 ms is the command in the guest. Per-step table below. |
| Pool refill | ~0.32 s per VM | Boot plus a ~45 ms warm-up. Back-to-back runs: 13.8 runs/s with `--pool 4` (`bench/run.py --burst`). |
| Each `run` | burns a whole VM | `finishVM` stops the VM after one command, so every run needs a freshly booted VM. |

Cloning one 1 GB disk image file took 2.4 ms against 121 ms for an 18k-file folder. Clone cost follows file count, not bytes.

### One `forkd run tiny -- true`, step by step

`make bench-latency`: 200 runs against `forkd daemon --pool 4`, 1-file sandbox, waiting for the pool to refill between runs so every run gets a warm VM. Host steps use `CLOCK_MONOTONIC` (1 µs resolution on macOS). Guest steps are timed inside the VM from the moment init receives the command. "vsock transit" is the host round trip minus the guest's own time. M4. "Cold VM" is before any warm-up, "warm-up" is the warm-up below, "+ entropy" adds the entropy device, "+ C client" makes `forkd` a plain C binary; p99 is for the last column. Guest steps vary by ~0.2–0.3 ms between sessions (e.g. the mount step), so differences that small between columns are noise.

| Step | cold VM p50 µs | warm-up p50 µs | + entropy p50 µs | + C client p50 µs | + C client p99 µs |
|---|---:|---:|---:|---:|---:|
| process start (spawn, exec, dyld, to `main`) | 6,410 | 6,251 | 6,122 | 2,686 | 3,174 |
| client setup (args, meta, lock) | 170 | 166 | 167 | 107 | 147 |
| connect, daemon reads request | 47 | 46 | 46 | 25 | 37 |
| daemon validates request | 15 | 15 | 15 | 23 | 31 |
| wait for a warm VM | 4 | 4 | 4 | 6 | 15 |
| virtio-fs share swap | 59 | 57 | 59 | 66 | 93 |
| proxy attach | 4 | 3 | 4 | 4 | 11 |
| reply + vsock fd to client | 14 | 14 | 14 | 15 | 22 |
| client sends exec | 5 | 5 | 5 | 5 | 8 |
| guest: mount /workspace | 487 | 302 | 508 | 503 | 790 |
| guest: console printf (mounted) | 97 | 65 | 88 | 91 | 136 |
| guest: console printf (exec) | 40 | 48 | 60 | 60 | 92 |
| guest: pipes + fork | 64 | 46 | 61 | 63 | 104 |
| **guest: child execs `true` and exits** | **29,442** | **860** | **1,037** | **1,059** | **1,419** |
| guest: waitpid | 5 | 3 | 3 | 3 | 9 |
| vsock transit, both ways | 236 | 133 | 187 | 191 | 315 |
| client wrap-up (trace frame, network log) | 159 | 118 | 122 | 8 | 29 |
| process exit + reap | 739 | 660 | 686 | 444 | 674 |
| **total** | **38,102** | **8,827** | **9,125** | **5,272** | **6,862** |

The "+ C client" step p50s sum to 5,361 µs. `finishVM` runs after the client has exited and takes ~30 µs on the daemon's main queue.

First run of other commands in a fresh VM (`bench/run.py --latency --runs 20 -- <cmd>`, guest child step p50 / total p50):

| Command | cold VM | warm-up | + entropy |
|---|---:|---:|---:|
| `git --version` | 12.5 / 21.1 ms | 0.4 / 8.3 ms | 0.4 / 8.5 ms |
| `node -e 1` | 1,148 / 1,156 ms | 109 / 117 ms | 112 / 121 ms |
| `python3 -c 0` / `-c 1` | 1,036 ms (child, 10 runs) | 19 ms (child, 10 runs) | 19 / 27 ms |

The entropy device doesn't change first-run times: the warm-up was already paying the random-pool wait at boot. It changes how fast the pool refills (below).

| Pool | cold VM | warm-up | + entropy |
|---|---:|---:|---:|
| daemon start → 1 VM ready (pool of 1, median of 5) | 264 ms | 1,291 ms | 317 ms |
| 40 back-to-back runs, `--pool 4` (`bench/run.py --burst`) | 16.4 runs/s | 3.3 runs/s | 13.8 runs/s (13.7 on a rerun) |
| longest wait for a VM in that burst | 104 ms | 1,302 ms | 290 ms |
| VM RSS | 153 MB | 172 MB | 172 MB |

### Why the first command was slow

Two separate costs, both paid once per freshly booted VM:

- **Cold page cache** (`true`, `git`, every binary). The first exec loads the binary, the musl loader and its shared libraries from the root disk through ext4 and overlayfs. Inside one VM the first `/bin/true` took 13.7 ms and the next 0.6 ms; a first `git --version` spent 3 of 5 ms in virtio-blk reads. Under init the first `true` costs more (29 ms) because nothing had loaded coreutils' five shared libraries (libcrypto among them) yet.
- **The kernel's random pool isn't ready** (`node`, `python3`, anything calling `getrandom()`). Fixed by the entropy device below. Without one, the pool never initialises on its own. The first program that asks for random bytes blocks ~1.1 s while the kernel collects timing jitter (dmesg: `crng init done` right when node finished, in a VM up for 3.4 s). `PYTHONHASHSEED=0 python3 -c 0`, which skips that call, took 25 ms cold instead of 1,036 ms. Step 1's write-up blamed this second on the page cache; that was wrong.

The serial console turned out cheap: both printfs together are ~110–140 µs p50.

Process start depends heavily on how idle the CPU was just before; see "Client start" below.

### Warm-up (candidate 1, done)

Before init starts listening on vsock it calls `getrandom()` once (0 µs now that the VM has an entropy device; it blocked ~1.0 s before that), then runs `true`, `sh -c true`, `bash -c true` and `git --version` with output to /dev/null (~50 ms). The daemon's `connectWarm` already retries until the guest answers, so a VM only joins the pool once it is warm. No host or protocol change.

Measured choices:

- **Run once, not just read.** For `true`, reading the loader, coreutils and its libraries into cache gave a 2,735 µs first run; running `true` once gave 1,113 µs (30 runs each). Running also warms path lookups and symlinks.
- **Node and python are not run at boot.** With the random pool ready, the first `node -e 1` is 109 ms. Warming node too (running it, or reading its ~20 files) brings that to 65–69 ms but adds ~130 MB to every pooled VM (172 → 299–305 MB RSS). Warming python would save ~11 ms (19 → 8 ms). Neither is worth the memory per VM today; add one line to `warm_up()` if node's first run matters more.
- **Cost:** +19 MB RSS per VM (153 → 172 MB). Without an entropy device it also made each VM take 1.29 s to become ready and cut burst throughput to 3.3 runs/s; the entropy device brought those back to 0.32 s and 13.8 runs/s.

### Entropy device (done)

`makeVMConfig`, which both `forkd run` without a daemon and the daemon's pool use (checked: both show `crng init done` at ~0.07 s), adds a `VZVirtioEntropyDeviceConfiguration`. Alpine's `linux-virt` builds the driver as a module (`CONFIG_HW_RANDOM_VIRTIO=m`), so `build-guest.sh` puts `virtio-rng` and its dependency `rng-core` into the initrd and init loads them with the other modules. In a fresh VM, dmesg shows `random: crng init done` at 0.07 s, `virtio_rng.0` is the current hwrng, and the warm-up's `getrandom()` returns in 0 µs; the whole warm-up is 43–51 ms. The boot line in the VM's console log reports the `getrandom()` time, so a VM without the device would show up there as ~1 s.

### Client start (done)

**Where the 6.8 ms went.** Each binary was spawned 200 times from Python, interleaved, timing spawn → `main` (the binary prints `CLOCK_MONOTONIC` first thing) and spawn → reaped. "Busy" means back-to-back spawns; "after idle" means a 300 ms sleep before each spawn, like a user or agent pausing between commands. M4, on battery.

| Binary | to `main`, busy | to `main`, after idle | spawn → reaped, busy |
|---|---:|---:|---:|
| empty C program | 1.39 ms | 6.7 ms | 1.57 ms |
| + Foundation | 2.00 ms | | 2.22 ms |
| + Foundation + Virtualization | 3.71 ms | 16.8 ms | 4.03 ms |
| same, signed with the virtualization entitlement | 3.65 ms | | 3.97 ms |
| forkd.m with `return` at the top of `main`, entitlement-signed | 3.79 ms | 16.8 ms | 4.12 ms |

- **forkd's own code before `main`** (its Objective-C classes, static data, binary size) costs ~0.1 ms. The **entitlement** and its signature check cost nothing measurable.
- **The frameworks are the cost.** dyld runs 2 initializers for the empty program and 433 with Foundation and Virtualization (`DYLD_PRINT_INITIALIZERS`).
- **The "unexplained ~3 ms" was the CPU being idle.** The same launch is 4–5× slower after 300 ms of idle (polling every 10 ms doesn't help), and the frameworks' share grows from 2.3 ms to ~10 ms. bench-latency's 6.1 ms sat between the busy and idle numbers, probably because the daemon booting a replacement VM between runs keeps the cores partly awake (inferred). An agent that pauses between commands pays the idle number.

**Fix.** `forkd` is now a 37 KB C binary that links only libSystem. `run` and `shell` (meta, allow list, lock, daemon socket, fd passing, frame streaming, terminal, network-log check, tracing) live in `run.c`, which both binaries compile, so there is one implementation. Every other command, and `run`/`shell` when no daemon answers, `exec`s `forkd-core` (the Objective-C binary, found next to `forkd` after resolving symlinks). exec beat loading the frameworks with `dlopen` from the C binary: +0.8 ms busy / +2.7 ms idle for exec vs +2.2 / +6.4 ms for dlopen, measured with stand-in binaries.

**Result.** bench-latency: process start 6,122 → 2,686 µs p50, process exit 686 → 444 µs, client wrap-up 122 → 8 µs (no `NSData` read of the network log), client setup 167 → 107 µs; total 9,125 → 5,272 µs. `--burst` 13.7 runs/s (unchanged; refill-bound), burst p50 10.5 → 6.0 ms.

**Cost for every other command.** One extra exec. `forkd list`: 4.96 → 6.17 ms busy, 21.1 → 23.6 ms after idle.

### Candidates for step 3 (not done; measure first, then change one)

1. **node's remaining first run (109–112 ms, vs ~65 ms with its files cached).** Unexplained beyond the page cache: V8 start-up and first-touch of never-used guest memory are guesses. Measure before choosing.
2. **`/workspace` mount per run (0.3–0.5 ms).** Now the biggest fixed cost inside the guest. Goes away with step 2.
3. **Refill is still the burst limit.** 13.8 runs/s vs 16.4 before the warm-up; a VM takes ~0.32 s to become ready and `--pool 4` boots at most 4 at once. Step 2 removes most boots; otherwise a larger pool or faster boot. The ~50 ms between 264 and 317 ms is the warm-up (43–51 ms).
4. **`forkd mcp` doesn't get the fast client.** Its `forkd_run` tool spawns its own executable (`forkd-core run ...`), so every MCP run still pays the framework launch (~4–17 ms). Pointing it at `forkd` is a one-line change; step 4 (persistent connection) removes the spawn entirely.
5. **Launch is slow after the CPU idles** (empty C program 1.4 → 6.7 ms). `forkd` can't make that go away; a persistent connection (step 4) avoids launching at all.
6. **vsock transit (0.13–0.19 ms)** and **client setup (0.11 ms)**: lock, meta read. Small.

## Steps, in order

Each step: measure before, change one thing, measure after, record in README Benchmarks and LIMITS.md.

1. ~~**Measure the 40 ms.**~~ Done: `make bench-latency`, table above.
2. **Keep a sandbox's VM alive between runs.** The daemon keeps the VM it gave to a sandbox and reuses it for the next `run` (stops it after an idle timeout). Removes boot pressure on the pool and the per-run share swap and mount.
3. **Cut the per-run fixed costs the profile shows.** Warm-up is done (38 → 8.8 ms). The entropy device is done too (refill back to 0.32 s), and `forkd` is a plain C client (5.3 ms total). What's left is mostly launching any process at all (~3 ms with an idle CPU) and the guest's mount and exec (~1.6 ms); step 2 and step 4 go after those. Console printfs measured ~0.1 ms and are not a priority. Target: `forkd run -- true` under 5 ms.
4. **Persistent connection for agents.** `forkd mcp` (and later the gym API) holds one open connection per sandbox and sends commands over it, with no process spawn per call. Target: under 1 ms round trip; this is where microseconds become real.
5. **Clone once, not twice, in `create`.** The sandbox records its base snapshot instead of cloning a fresh `.0` snapshot every time. Halves `create`.
6. **Pre-cloned workspace pool.** The daemon keeps a few workspaces already cloned from each base; `create` becomes a `rename()` (tens of µs). Moves clone cost off the critical path; doesn't make the clone itself faster.
7. **Dependencies on a disk image instead of virtio-fs** (design change, decide before building). `node_modules` and build output live in an ext4 image attached as a block device; forking clones one file (~ms regardless of file count), and fixes virtio-fs being 13–17× slower for small files. Cost: `diff`/`merge` can't see inside the image from the host, so it must stay limited to ignored/dependency folders.

Steps 1–4 make `run` fast. Steps 5–7 make `create`/`fork` fast. Full VM memory fork (M12) comes after these.

## Not doing

- Optimizing before step 1's numbers exist.
- Promising µs for `create` from a folder: a directory clone is per file, so only steps 6 and 7 get there.
