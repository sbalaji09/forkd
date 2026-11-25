# Making forkd fast

Goal: the operations an agent loop repeats (create, fork, run) cost microseconds to low milliseconds, not hundreds of milliseconds.

## Where the time goes today (measured 2026-11-24, M4)

| Operation | Now | Why |
|---|---|---|
| `create` (17,846-file repo) | ~350 ms | Two directory `clonefile()`s (snapshot + workspace). A directory clone costs per file: 18k files ≈ 120 ms each. |
| `fork -n 4` | 0.92 s | Same per-file clone, once per child. |
| `run` via warm pool, tiny command | ~8.8 ms (was ~38) | 7 ms is starting and exiting the `forkd` client process. Pooled VMs now warm up before they count as ready. Per-step table below. |
| Pool refill | ~1.3 s per VM (was ~0.26 s) | ~1 s of it is the guest kernel's random pool initialising during warm-up. Back-to-back runs outpace the pool: 3.3 runs/s sustained with `--pool 4`. |
| Each `run` | burns a whole VM | `finishVM` stops the VM after one command, so every run needs a freshly booted VM. |

Cloning one 1 GB disk image file took 2.4 ms against 121 ms for an 18k-file folder. Clone cost follows file count, not bytes.

### One `forkd run tiny -- true`, step by step

`make bench-latency`: 200 runs against `forkd daemon --pool 4`, 1-file sandbox, waiting for the pool to refill between runs so every run gets a warm VM. Host steps use `CLOCK_MONOTONIC` (1 µs resolution on macOS). Guest steps are timed inside the VM from the moment init receives the command. "vsock transit" is the host round trip minus the guest's own time. M4. "Before" is 2026-11-24 with a cold VM; "after" is with the warm-up below.

| Step | before p50 µs | after p50 µs | after p99 µs |
|---|---:|---:|---:|
| process start (spawn, exec, dyld, to `main`) | 6,410 | 6,251 | 7,900 |
| client setup (args, meta, lock) | 170 | 166 | 211 |
| connect, daemon reads request | 47 | 46 | 57 |
| daemon validates request | 15 | 15 | 21 |
| wait for a warm VM | 4 | 4 | 9 |
| virtio-fs share swap | 59 | 57 | 74 |
| proxy attach | 4 | 3 | 6 |
| reply + vsock fd to client | 14 | 14 | 21 |
| client sends exec | 5 | 5 | 7 |
| guest: mount /workspace | 487 | 302 | 596 |
| guest: console printf (mounted) | 97 | 65 | 126 |
| guest: console printf (exec) | 40 | 48 | 69 |
| guest: pipes + fork | 64 | 46 | 88 |
| **guest: child execs `true` and exits** | **29,442** | **860** | **1,122** |
| guest: waitpid | 5 | 3 | 9 |
| vsock transit, both ways | 236 | 133 | 222 |
| client wrap-up (trace frame, network log) | 159 | 118 | 146 |
| process exit + reap | 739 | 660 | 816 |
| **total** | **38,102** | **8,827** | **11,402** |

The after-step p50s sum to 8,795 µs. `finishVM` runs after the client has exited and takes ~30 µs on the daemon's main queue.

First run of other commands in a fresh VM (`bench/run.py --latency --runs 20 -- <cmd>`, guest child step p50 / total p50):

| Command | before | after |
|---|---:|---:|
| `git --version` | 12.5 / 21.1 ms | 0.4 / 8.3 ms |
| `node -e 1` | 1,148 / 1,156 ms | 109 / 117 ms |
| `python3 -c 0` (10 runs) | 1,036 ms (child) | 19 ms (child) |

### Why the first command was slow

Two separate costs, both paid once per freshly booted VM:

- **Cold page cache** (`true`, `git`, every binary). The first exec loads the binary, the musl loader and its shared libraries from the root disk through ext4 and overlayfs. Inside one VM the first `/bin/true` took 13.7 ms and the next 0.6 ms; a first `git --version` spent 3 of 5 ms in virtio-blk reads. Under init the first `true` costs more (29 ms) because nothing had loaded coreutils' five shared libraries (libcrypto among them) yet.
- **The kernel's random pool isn't ready** (`node`, `python3`, anything calling `getrandom()`). The VM has no entropy device, so the pool never initialises on its own. The first program that asks for random bytes blocks ~1.1 s while the kernel collects timing jitter (dmesg: `crng init done` right when node finished, in a VM up for 3.4 s). `PYTHONHASHSEED=0 python3 -c 0`, which skips that call, took 25 ms cold instead of 1,036 ms. Step 1's write-up blamed this second on the page cache; that was wrong.

The serial console turned out cheap: both printfs together are ~110–140 µs p50.

Process start here is 6.3 ms + 0.7 ms exit, lower than the ~14 ms measured by hand from a shell. The bench spawns from Python in a tight loop with everything cached; the hand measurement included the shell and was not repeated 200 times. Both are real; the bench number is the floor.

### Warm-up (candidate 1, done)

Before init starts listening on vsock it calls `getrandom()` once, which blocks until the random pool is ready (~1.0 s), then runs `true`, `sh -c true`, `bash -c true` and `git --version` with output to /dev/null (~50 ms). The daemon's `connectWarm` already retries until the guest answers, so a VM only joins the pool once it is warm. No host or protocol change.

Measured choices:

- **Run once, not just read.** For `true`, reading the loader, coreutils and its libraries into cache gave a 2,735 µs first run; running `true` once gave 1,113 µs (30 runs each). Running also warms path lookups and symlinks.
- **Node and python are not run at boot.** With the random pool ready, the first `node -e 1` is 109 ms. Warming node too (running it, or reading its ~20 files) brings that to 65–69 ms but adds ~130 MB to every pooled VM (172 → 299–305 MB RSS). Warming python would save ~11 ms (19 → 8 ms). Neither is worth the memory per VM today; add one line to `warm_up()` if node's first run matters more.
- **Cost:** a VM takes 1.29 s from daemon start to ready instead of 0.26 s (pool of 1, median of 5), and uses 172 MB RSS instead of 153 MB. With `--pool 4`, 40 back-to-back runs went from 16.4 runs/s to 3.3 runs/s: the pool drains and later runs wait up to 1.3 s for a VM. Per-run p50 still dropped (42 → 12 ms) in that burst.

### Candidates for step 3 (not done; measure first, then change one)

1. **Give the VM an entropy device** (`VZVirtioEntropyDeviceConfiguration` plus the guest's virtio-rng module). The random pool would be ready at boot without the ~1 s jitter wait, which would bring refill back near 0.3 s and burst throughput back up. This is the biggest cost the warm-up added.
2. **Client process start and exit (6.9 ms).** Now ~80% of a run. The client links Virtualization.framework and Foundation; a client binary that only speaks the socket protocol, or lazy-loading the framework, should cut most of it.
3. **node's remaining first run (109 ms, vs ~65 ms with its files cached).** Unexplained beyond the page cache: V8 start-up and first-touch of never-used guest memory are guesses. Measure before choosing.
4. **`/workspace` mount per run (0.3 ms).** Goes away with step 2.
5. **vsock transit (0.13 ms)** and **client setup/wrap-up (0.28 ms)**: lock, meta read and network-log `stat`/read. Small.

## Steps, in order

Each step: measure before, change one thing, measure after, record in README Benchmarks and LIMITS.md.

1. ~~**Measure the 40 ms.**~~ Done: `make bench-latency`, table above.
2. **Keep a sandbox's VM alive between runs.** The daemon keeps the VM it gave to a sandbox and reuses it for the next `run` (stops it after an idle timeout). Removes boot pressure on the pool and the per-run share swap and mount.
3. **Cut the per-run fixed costs the profile shows.** Warm-up is done (38 → 8.8 ms). Next by size: the client process (~7 ms; a small client binary or lazy load of Virtualization.framework), then an entropy device to undo the warm-up's slower refill. Console printfs measured ~0.1 ms and are not a priority. Target: `forkd run -- true` under 5 ms.
4. **Persistent connection for agents.** `forkd mcp` (and later the gym API) holds one open connection per sandbox and sends commands over it, with no process spawn per call. Target: under 1 ms round trip; this is where microseconds become real.
5. **Clone once, not twice, in `create`.** The sandbox records its base snapshot instead of cloning a fresh `.0` snapshot every time. Halves `create`.
6. **Pre-cloned workspace pool.** The daemon keeps a few workspaces already cloned from each base; `create` becomes a `rename()` (tens of µs). Moves clone cost off the critical path; doesn't make the clone itself faster.
7. **Dependencies on a disk image instead of virtio-fs** (design change, decide before building). `node_modules` and build output live in an ext4 image attached as a block device; forking clones one file (~ms regardless of file count), and fixes virtio-fs being 13–17× slower for small files. Cost: `diff`/`merge` can't see inside the image from the host, so it must stay limited to ignored/dependency folders.

Steps 1–4 make `run` fast. Steps 5–7 make `create`/`fork` fast. Full VM memory fork (M12) comes after these.

## Not doing

- Optimizing before step 1's numbers exist.
- Promising µs for `create` from a folder: a directory clone is per file, so only steps 6 and 7 get there.
