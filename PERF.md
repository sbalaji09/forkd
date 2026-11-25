# Making forkd fast

Goal: the operations an agent loop repeats (create, fork, run) cost microseconds to low milliseconds, not hundreds of milliseconds.

## Where the time goes today (measured 2026-11-24, M4)

| Operation | Now | Why |
|---|---|---|
| `create` (17,846-file repo) | ~350 ms | Two directory `clonefile()`s (snapshot + workspace). A directory clone costs per file: 18k files ≈ 120 ms each. |
| `fork -n 4` | 0.92 s | Same per-file clone, once per child. |
| `run` via warm pool, tiny command | ~38 ms | 77% is the guest exec'ing the command for the first time in a freshly booted VM (cold page cache). Per-step table below. |
| Each `run` | burns a whole VM | `finishVM` stops the VM after one command, so every run needs a freshly booted VM. |

Cloning one 1 GB disk image file took 2.4 ms against 121 ms for an 18k-file folder. Clone cost follows file count, not bytes.

### One `forkd run tiny -- true`, step by step

`make bench-latency`: 200 runs against `forkd daemon --pool 4`, 1-file sandbox, waiting for the pool to refill between runs so every run gets a warm VM. Host steps use `CLOCK_MONOTONIC` (1 µs resolution on macOS). Guest steps are timed inside the VM from the moment init receives the command. "vsock transit" is the host round trip minus the guest's own time. Measured 2026-11-24, M4.

| Step | p50 µs | p99 µs |
|---|---:|---:|
| process start (spawn, exec, dyld, to `main`) | 6,410 | 8,264 |
| client setup (args, meta, lock) | 170 | 253 |
| connect, daemon reads request | 47 | 66 |
| daemon validates request | 15 | 30 |
| wait for a warm VM | 4 | 10 |
| virtio-fs share swap | 59 | 96 |
| proxy attach | 4 | 9 |
| reply + vsock fd to client | 14 | 32 |
| client sends exec | 5 | 11 |
| guest: mount /workspace | 487 | 896 |
| guest: console printf (mounted) | 97 | 199 |
| guest: console printf (exec) | 40 | 202 |
| guest: pipes + fork | 64 | 106 |
| **guest: child execs `true` and exits** | **29,442** | **32,965** |
| guest: waitpid | 5 | 14 |
| vsock transit, both ways | 236 | 429 |
| client wrap-up (trace frame, network log) | 159 | 236 |
| process exit + reap | 739 | 960 |
| **total** | **38,102** | **43,162** |

The step p50s sum to 37,996 µs. `finishVM` runs after the client has exited and takes 30 µs on the daemon's main queue.

**The 29 ms is a cold first exec, not exec itself.** Inside one VM, the first `/bin/true` (run from bash) took 13.7 ms and the next two took 0.6 ms each. A first `python3 -c 1` took 1,040 ms and the second 6 ms. A first `git --version` took 5.0 ms, of which 3 ms was virtio-blk read wait (8 reads, 3.9 MB). Every pooled VM is freshly booted and serves one run, so the command always loads its binary, the musl loader and its libraries from the root disk through ext4 and overlayfs into a cold page cache. Under `true` launched by init the cost is higher (29 ms) than under bash (13.7 ms), probably because bash had already pulled in the loader and shared libraries (inferred). Disk wait doesn't cover all of it; first-touch faults on never-used guest memory are a likely remainder (guess, not measured).

The serial console turned out cheap: both printfs together are ~140 µs p50.

Process start here is 6.4 ms + 0.7 ms exit, lower than the ~14 ms measured by hand from a shell. The bench spawns from Python in a tight loop with everything cached; the hand measurement included the shell and was not repeated 200 times. Both are real; the bench number is the floor.

### Candidates for step 3 (not done; measure first, then change one)

1. **Cold page cache in the guest (29 ms).** Step 2 (keep a sandbox's VM) pays it once per sandbox instead of once per run. For the pool itself: have each warm VM run the common binaries (`true`, `sh`, coreutils, `node`, `git`) once before it is marked ready, so the first command finds them cached. Also worth trying: a smaller root image or DAX so reads skip the guest page cache.
2. **Client process start and exit (7.1 ms).** The client links Virtualization.framework and Foundation; a client binary that only speaks the socket protocol, or lazy-loading the framework, should cut most of it.
3. **`/workspace` mount per run (0.5 ms).** Goes away with step 2.
4. **vsock transit (0.24 ms)** and **client setup/wrap-up (0.33 ms)**: lock, meta read and network-log `stat`/read. Small; revisit after 1 and 2.
5. **Console printfs (0.14 ms).** Cheap now; still worth removing from the hot path once the big items are gone.

## Steps, in order

Each step: measure before, change one thing, measure after, record in README Benchmarks and LIMITS.md.

1. ~~**Measure the 40 ms.**~~ Done: `make bench-latency`, table above. Add microsecond timestamps at each hop (CLI start, daemon accept, handover, guest receives, exec, exit) and a `make bench-latency` that prints p50/p99 per phase over 200 runs. Nothing else gets optimized until this exists.
2. **Keep a sandbox's VM alive between runs.** The daemon keeps the VM it gave to a sandbox and reuses it for the next `run` (stops it after an idle timeout). Removes boot pressure on the pool and the per-run share swap and mount.
3. **Cut the per-run fixed costs the profile shows.** Likely candidates: no `printf` to the serial console on the hot path in `init.c`; the client path not loading Virtualization.framework (a small client binary or lazy load); `vfork`/`posix_spawn` in the guest. Target: `forkd run -- true` under 5 ms.
4. **Persistent connection for agents.** `forkd mcp` (and later the gym API) holds one open connection per sandbox and sends commands over it, with no process spawn per call. Target: under 1 ms round trip; this is where microseconds become real.
5. **Clone once, not twice, in `create`.** The sandbox records its base snapshot instead of cloning a fresh `.0` snapshot every time. Halves `create`.
6. **Pre-cloned workspace pool.** The daemon keeps a few workspaces already cloned from each base; `create` becomes a `rename()` (tens of µs). Moves clone cost off the critical path; doesn't make the clone itself faster.
7. **Dependencies on a disk image instead of virtio-fs** (design change, decide before building). `node_modules` and build output live in an ext4 image attached as a block device; forking clones one file (~ms regardless of file count), and fixes virtio-fs being 13–17× slower for small files. Cost: `diff`/`merge` can't see inside the image from the host, so it must stay limited to ignored/dependency folders.

Steps 1–4 make `run` fast. Steps 5–7 make `create`/`fork` fast. Full VM memory fork (M12) comes after these.

## Not doing

- Optimizing before step 1's numbers exist.
- Promising µs for `create` from a folder: a directory clone is per file, so only steps 6 and 7 get there.
