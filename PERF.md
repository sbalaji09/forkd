# Making forkd fast

Goal: the operations an agent loop repeats (create, fork, run) cost microseconds to low milliseconds, not hundreds of milliseconds.

## Where the time goes today (measured 2026-11-24, M4)

| Operation | Now | Why |
|---|---|---|
| `create` (17,846-file repo) | ~350 ms | Two directory `clonefile()`s (snapshot + workspace). A directory clone costs per file: 18k files ≈ 120 ms each. |
| `fork -n 4` | 0.92 s | Same per-file clone, once per child. |
| `run`, tiny command, CPU busy | 4.3 ms first run on a sandbox, 2.5 ms after (was ~38) | Mostly starting and exiting the `forkd` client. Tables below. |
| `run`, tiny command, after 0.3 s idle | 13.5 ms first, 11.6 ms after | Waking an idle CPU slows every step ~3×; launching the client alone is ~7.5 ms. |
| Back-to-back runs | 369 runs/s on one sandbox, 229 across 4 (was 13.8) | A sandbox keeps its VM, so runs don't wait for boots. |
| `forkd_run` through `forkd mcp`, repeat call | 274 µs busy, 3.1 ms after 0.3 s idle (was 1.5 / 8.3 ms) | No process per call; the MCP server keeps a connection to the sandbox's VM. Idle cost is spread over four processes waking up. |
| Pool refill | ~0.32 s per VM | Boot plus a ~45 ms warm-up; only a sandbox's first command takes a pool VM. |

Cloning one 1 GB disk image file took 2.4 ms against 121 ms for an 18k-file folder. Clone cost follows file count, not bytes.

### One `forkd run tiny -- true`, step by step (history, one fresh VM per run)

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

### Keeping a sandbox's VM (step 2, done)

With the daemon running, a sandbox's first `run`/`shell` takes a pool VM and keeps it; later commands open a new vsock connection to the same VM. The VM stops after 5 minutes with no client connected, on `forkd rm`, or when the daemon exits. Rules for the allow list, background writes and concurrency are in LIMITS.md.

`make bench-latency` now measures two series of 200: **first** runs (a new sandbox each time, removed afterwards, so each takes a pool VM) and **repeat** runs (one sandbox's kept VM). `--gap S` sleeps before every traced run in both series. Gap 0 matches how the earlier tables were measured (right after a pool refill, CPU busy); gap 0.3 s is closer to an agent pausing between commands.

| Step (µs) | first p50 | first p99 | repeat p50 | repeat p99 | first p50, 0.3 s gap | repeat p50, 0.3 s gap |
|---|---:|---:|---:|---:|---:|---:|
| process start (spawn, exec, dyld, to `main`) | 1,978 | 2,605 | 1,591 | 4,508 | 7,443 | 7,646 |
| client setup (args, meta, lock) | 98 | 142 | 48 | 169 | 392 | 307 |
| connect, daemon reads request | 27 | 38 | 12 | 31 | 75 | 78 |
| daemon validates request | 19 | 28 | 7 | 24 | 70 | 72 |
| wait for a warm VM | 3 | 6 | 2 | 10 | 13 | 14 |
| virtio-fs share swap | 68 | 84 | 0 | 0 | 232 | 0 |
| proxy attach (first) / allow-list update (repeat) | 10 | 16 | 1 | 3 | 39 | 9 |
| vsock connect to guest | 3 | 5 | 60 | 152 | 9 | 472 |
| reply + vsock fd to client | 12 | 38 | 7 | 19 | 28 | 34 |
| client sends exec | 4 | 17 | 2 | 5 | 13 | 7 |
| guest: mount /workspace | 417 | 653 | **0** | **0** | 728 | **0** |
| guest: console printf (mounted) | 74 | 122 | 0 | 0 | 179 | 0 |
| guest: console printf (exec) | 51 | 102 | 32 | 70 | 112 | 163 |
| guest: pipes + fork | 57 | 86 | 13 | 46 | 134 | 126 |
| guest: child execs, runs, exits | 969 | 1,186 | 401 | 874 | 2,181 | 1,503 |
| guest: waitpid | 3 | 14 | 3 | 10 | 12 | 10 |
| vsock transit, both ways | 170 | 268 | 34 | 85 | 386 | 127 |
| client wrap-up (trace frame, network log) | 8 | 21 | 5 | 13 | 28 | 24 |
| process exit + reap | 318 | 475 | 248 | 496 | 996 | 935 |
| **total** | **4,302** | **5,274** | **2,467** | **6,482** | **13,450** | **11,562** |

- **Against the 5,272 µs before this step:** first runs 4,302 µs, repeat runs 2,467 µs. Part of the first-run gain is the bench, not forkd: the `forkd rm` before each first run keeps the CPU busier than the old bench did. The repeat-run gain is real: no share swap, no mount (0 µs, confirmed), and the guest's caches are warm from earlier commands.
- **A repeat run pays for a new vsock connection** (60 µs busy, 472 µs idle). It replaces the share swap and mount that first runs pay.
- **The idle CPU now dominates.** With a 0.3 s pause before each run, the same work takes 11.6–13.5 ms. Launching the client alone is ~7.5 ms of that.

Back-to-back runs (`bench/run.py --burst`, 40 runs, `--pool 4`):

| | before | one sandbox | across 4 sandboxes |
|---|---:|---:|---:|
| runs/s | 13.7–13.8 | 369 | 229 |
| total p50 | 10.5 ms | 2.6 ms | 4.3 ms |
| runs that waited for a VM | 16–18 of 40 | 0 | 0 |

Memory (RSS of the VM process on the host): an idle kept VM after a few `true` runs is 172 MB, the same as a pool VM. It grows with what the sandbox runs and doesn't shrink: 304 MB after one `node -e 1`, 604 MB after a program allocated and freed 300 MB (the guest itself reported 32 MB used). Freed guest memory comes back only when the VM stops.

Idle stop, checked with a 5 s test build: the VM stopped 5 s after a run; a second run at 3 s pushed the stop to 5 s after it; an 8 s command didn't count as idle and the VM stopped 5 s after it finished.

`forkd mcp`'s `forkd_run` now spawns the C client instead of `forkd-core`, so MCP runs skip the framework launch too.

### Returning kept-VM memory to the Mac (tried; nothing worked, so no policy was built)

A kept VM's memory only grows: whatever its programs touched stays resident on the host after the guest frees it. Measured on one kept VM (512 MB guest), identifying the VM's process by the console log it holds open (Docker Desktop's VM also shows up as `com.apple.Virtualization.VirtualMachine`, so matching by name is wrong). Two numbers per step: `ps` RSS, and `phys_footprint` from `footprint`, which is what macOS charges the process (RSS drifts down as macOS compresses pages; footprint doesn't).

| Step | RSS | footprint |
|---|---:|---:|
| kept VM at rest | 172 MB | 123 MB |
| after a program allocated and freed 300 MB | 486 MB | 432 MB |
| 20 s later | 439 MB | 432 MB |
| after `drop_caches` + `compact_memory` in the guest | 443 MB | 432 MB |
| virtio balloon inflated to a 128 MB target, after 3 s | 507 MB | **495 MB** |
| same, after 23 s | 398 MB | 495 MB |
| balloon deflated back to 512 MB | 398 MB | 495 MB |

- **The balloon (`VZVirtioTraditionalMemoryBalloonDeviceConfiguration`, guest `virtio_balloon` module) doesn't give memory back.** The guest inflates it (its `free` shows the memory taken), but the host's footprint goes *up*, because inflating makes the guest hand over pages it had never touched, and the host never releases them. A 64 MB target in an earlier run gave the same result (607 MB RSS).
- **Free page reporting isn't available.** The kernel has `CONFIG_PAGE_REPORTING=y`, but the device only offers `MUST_TELL_HOST` and `DEFLATE_ON_OOM` (feature bits 0 and 2; reporting is bit 5).
- **A smaller VM caps growth but breaks real work.** With 256 MB: at rest 117 MB footprint, 276 MB after allocating and freeing 150 MB, and a 220 MB allocation failed with `MemoryError`.
- **Guest memory after a balloon cycle still worked:** a 400 MB allocation right after deflating succeeded. That was the only part of the plan that behaved.

Baseline for later work: 8 pool VMs with nothing run use 1,373 MB RSS / 984 MB footprint; the same 8 as kept sandboxes after each ran `node -e 1` use 2,419 MB RSS / 1,577 MB footprint.

### Stopping idle kept VMs under memory pressure (candidate 4, done)

The daemon watches macOS memory pressure (a `DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` source, plus reading `kern.memorystatus_vm_pressure_level` every 10 s while any kept VM is idle). On "warning" it stops the longest-idle kept VM, then one more each 10 s while the level is still warning; on "critical" it stops every idle kept VM at once. VMs running a command, paused for checkpoint/fork/merge, or unclaimed in the pool are left alone. The 5-minute idle stop is unchanged.

Test (scratch harness, `--pool 2`, 512 MB VMs, simulated with `sudo memory_pressure -S -l <level> -s <seconds>`): kept sandboxes `m` (used through `forkd mcp`, 123 MB footprint), `a`, `b`, `c` (431 MB each after allocating and freeing 300 MB), idle in that order; `busy` mid-command; two pool VMs. VMs found by the console log file they hold open, footprint from `footprint`.

| Level | Stopped, in order (idle when stopped) | Left running |
|---|---|---|
| warning, 60 s | m (91 s), a (98 s), b (108 s), c (117 s) | busy, 2 pool VMs |
| critical, 30 s | m, a, b, c in the same second | busy, 2 pool VMs |

About 1.4 GB of footprint came back each time. `make bench-memory` (2026-12-02, 8 sandboxes after `node` loaded typescript, eslint, next and react-dom: 1,976 MB) stopped all 8 under a 110 s simulated warning, at 1.7, 12.2, 22.6, 33.1, 43.5, 54.0, 64.5 and 75.0 s after the level changed. `busy` was still running afterwards and finished with exit 0. The next `forkd run` on `a`, `b`, `c` and the next `forkd_run` on `m` through the same `forkd mcp` process all succeeded, each taking a fresh pool VM (4 handed out per phase); the MCP server's held connection had closed with the VM, so it went straight to a normal `run` request.

- **The notification alone isn't enough.** A small listener process never received a single notification across a 60 s warning and a 30 s critical, and the daemon missed a 30 s critical entirely before the 10 s poll was added (the system level read 4 the whole time). macOS appears to notify processes largest first; the daemon is ~4 MB among ~600 processes, because the VMs' memory is charged to their own processes.
- **Simulation needs root and holds the level only for `-s` seconds** (default 1 s, too short for the daemon to be notified).
- **Real pressure wasn't reached.** `memory_pressure -l warn` allocated for 240 s on this 32 GB Mac without the system reaching warning (its pages compress). Filling ~20 GB with incompressible data would have pushed everything else into swap, so it wasn't tried.

### Candidates (not done; measure first, then change one)

1. **Idle wake-up across the MCP path (2.3–3.1 ms after 0.3 s idle vs 0.3 ms busy).** Ideas to measure: a higher QoS class (user-interactive) for the MCP server and the daemon's main thread, so they're scheduled on a fast core sooner; skipping the `begin` round trip when the allow list and VM are unchanged (needs a cheap way to know no other command changed the list); fewer hops in the guest (no console printf before exec, `vfork`/`posix_spawn` instead of `fork`).
2. **Launching a process after the CPU idles** (~7.5 ms of an 11.6 ms CLI repeat run with a 0.3 s gap). The MCP path avoids it; the CLI can't.
3. **Open the next vsock connection ahead of time** for CLI runs (60 µs busy, 472 µs idle). MCP calls already skip it.
4. **Return freed guest memory to the host.** Done 2026-11-28: idle kept VMs stop under memory pressure (section above). The balloon and the other options above don't work (section above). Untried: booting the guest with `init_on_free=1` so freed pages are zeroed, which macOS's memory compressor may store almost for free under memory pressure (needs a way to create pressure reproducibly); stopping kept VMs sooner when the Mac is short of memory (stopping is the only reclaim that works today); saving an idle VM's state to disk and restoring it on the next command (macOS 14 save/restore, related to M12). Re-test the balloon on new macOS releases.
5. **Measure memory as `phys_footprint`, not RSS.** RSS overstates a VM's cost and drifts as pages are compressed; the README memory table and earlier PERF numbers are RSS.
6. **node's first run in a sandbox (~110 ms).** Paid once per sandbox.
7. **`/workspace` mount (0.4 ms)**, only on a sandbox's first run.
8. **`shell` and `run` at the same time on one sandbox** are refused (the sandbox lock).

### Persistent MCP connection (step 4, done; target met only on a busy CPU)

`forkd mcp` keeps one vsock connection per sandbox it has used and sends each `forkd_run` command over it; no process is spawned per call. Per command it takes the sandbox lock (run.c's `prepareRun`, so the same argument checks and messages), sends the daemon a `begin` request, then `MSG_EXEC` over the held connection. Without a daemon it still spawns `forkd run`. How each of the four requirements was met:

1. **Allow list per command:** `begin` carries the command's hosts and the daemon replaces the VM's list before answering (latest command wins for the whole VM, enforced in the proxy as before).
2. **Idle timer counts commands:** the `begin` socket stays open for the command's duration and the daemon counts it like a CLI client. A held vsock connection counts for nothing, so the VM stops 5 minutes after the last command. `begin` also carries the id of the VM the connection belongs to; if the sandbox's VM was stopped or replaced, the daemon answers `none` and the MCP server gets a fresh connection through the normal `run` request.
3. **Lock per command:** taken by `prepareRun` and released when the command ends, so the CLI works between MCP calls and gets "busy" during one.
4. **checkpoint/fork/merge** now wait for whatever holds the sandbox lock (printing "waiting for forkd run, pid N to finish..."), and `run`/`shell`/MCP commands wait instead of failing when one of those three holds it. A command sent while the VM is paused is simply delayed (measured: 1.5 s, the length of the pause).

init needed one change: it served one connection until it closed, so a held MCP connection would have blocked every CLI run on the sandbox. It now polls up to 32 connections and runs a command from whichever sends one (commands still run one at a time).

`bench/run.py --mcp` drives `forkd mcp` over stdio with `tools/call` requests and times from writing the request to reading the reply. 200 calls each; first calls are on a new sandbox each time (pool handover), repeat calls on one sandbox.

| forkd_run `true` (µs) | before p50 | before p99 | after p50 | after p99 |
|---|---:|---:|---:|---:|
| repeat, busy | 1,484 | 2,214 | **274** | **475** |
| first, busy | 2,806 | 3,977 | 1,670 | 2,457 |
| repeat, 0.3 s idle before each | 8,302 | 11,079 | **3,126** | 3,502 |
| first, 0.3 s idle before each | 9,806 | 12,862 | 4,590 | 7,205 |

Where a repeat call goes (`--mcp --trace`, separate 200-call runs, so totals differ a little from the table):

| Step (µs) | busy p50 | 0.3 s idle p50 |
|---|---:|---:|
| request reaches the server | 5 | 102 |
| JSON parse, args, meta, lock | 47 | 466 |
| daemon round trip (`begin`) | 26 | 162 |
| send exec | 2 | 12 |
| guest: until fork (incl. console printf) | 42 | 316 |
| guest: `sh -c true` execs, runs, exits | 102 | 549 |
| guest: waitpid | 2 | 14 |
| vsock transit, both ways | 29 | 292 |
| after exit (network log) | 4 | 26 |
| format and send the response | 32 | 346 |
| **total** | **295** | **2,352** |

**Why idle misses 1 ms:** every hop gets slower together, from the MCP server's JSON parsing to the guest's exec: four processes (MCP server, daemon, the VM's vCPU thread, the guest command) each wake on an idle core. No single step is worth more than a quarter of it.

### Where `create` spends its time (measured 2026-12-11, M4, on AC power)

`bench/run.py --create` runs 10 rounds of 8 creates of the benchmark repo (17,851 files in `node_modules`), each with `FORKD_TRACE` set so `create` prints a timestamp after every step. Median ms per step:

| Step | first create of a round | each later create |
|---|---:|---:|
| process start (client execs `forkd-core`) | 7.4 | 6.4 |
| store lock, parse, checks | 0.1 | 0.1 |
| `git init` of a temp repo | 11.6 | 11.0 |
| find the shared snapshot, copy its index | 0.1 | 1.9 |
| `git add -A` + `write-tree` of the base, before the clone | 20.3 | 14.9 |
| clone base → snapshot (first create only) | 220.1 | - |
| clone base → workspace | 226.6 | 203.9 |
| `git add -A` + `write-tree` again, after the clone | 16.9 | 16.6 |
| remove temp, write meta, exit | 8.8 | 2.3 |
| **total** | **514.3** | **259.2** |

For 8 agents: 1.87 s of cloning (9 directory clones), 0.36 s of git (44 ms × 8, plus the first create's 49 ms), 0.05 s of process starts. Handing each sandbox a warm VM isn't part of `create`; it's the benchmark's "starting environments" phase, 0.03 s for all 8 (per-step breakdown: `make bench-latency`).

Interleaved on the same day (`bench/interleave.py --before 202bb24`, 10 rounds): forkd 2.47 s p50, git worktree + one `clonefile()` 1.91 s. The 0.56 s gap is the first create's extra clone (0.22 s), git (0.36 s) and process starts; the clone forkd shares with the worktree baseline is 80% of its time, so cutting git alone can at best tie.

### Dependencies on a disk image: spike (2026-12-11, M4, on AC power)

By hand, with a scratch build of forkd (extra disks and USB attach from environment variables) and a scratch initrd with the loop and USB storage modules added; nothing here is in forkd yet. Benchmark repo, 17,851 files in `node_modules`.

- **Build (1a).** `mke2fs -t ext4 -O ^has_journal -d node_modules` in an Alpine container: 4.3–5.9 s reading through Docker's file share, 1.0–1.1 s from a Linux disk. 640 MB image, 418 MB allocated.
- **Works (1b).** Image attached read-only, `overlay` on `/workspace/node_modules` with an ext4 upper: `require('next')` and `next build` work; writes and deletes land in the upper (deletes as whiteouts); writing to the lower fails with "Read-only file system"; the image's hash on the Mac is unchanged and nothing appears in the Mac's copy of the workspace.
- **First command (1c).** `node` requiring next, react-dom and typescript, in a fresh 1-vCPU VM, mounts included, 6 rounds rotated, median: overlay on a virtio-blk image 261 ms (mounts 16 ms), overlay on a virtio-fs lower 272 ms, today's virtio-fs workspace 258 ms. No read speedup: the command is parsing, not reading, and the Mac's page cache is warm. The same command with the Mac's own node takes 110 ms.
- **Heavier command.** `next build` in a 2-vCPU, 2 GB VM, 3 rounds rotated, median: image on virtio-blk 8.62 s, image loop-mounted from virtio-fs 8.50 s, virtio-fs workspace 9.67 s (13% slower).
- **USB hot-plug (1d).** Works on macOS 26.2: `attachDevice` returns in under 4 ms; the guest starts enumerating ~230–270 ms after the call (upper bound: guest and host clocks don't share an origin) and has `/dev/sda` 18–23 ms later once `usb_storage.delay_use=0` (1.07 s with the default 1 s).
- **Overlay over a virtio-fs lower (1e).** Mounts and works; 16 ms to mount.
- **Images loop-mounted from virtio-fs (not in the plan).** Both the read-only image and a per-sandbox upper image as files on a virtio-fs share, `mount -o loop`: 8 ms to mount, first command 254 ms, `next build` 8.50 s. Needs no disk attached at boot and no USB, so the generic warm pool and the existing runtime share swap keep working.

Every option has the same unsolved part the plan didn't mention: the per-sandbox writable upper has to reach a VM that booted before it knew its sandbox, so a per-base pool (option 1) still needs a runtime attach for the upper. Loop-mounting files from a virtio-fs share covers both the image and the upper.

### Where `next build` spends its time in a sandbox (measured 2026-12-12, M4, on AC power)

`bench/nextbuild.py --where`: the benchmark repo built once per variant per round, each in a fresh sandbox, 5 rounds in rotating order. Times from bash's `time` around `next build` in the guest (on the Mac for the last row). Median seconds:

| Variant | wall | user | sys | CPUs busy | next's "compiled in" |
|---|---:|---:|---:|---:|---:|
| default sandbox (1 vCPU, 512 MB; source and `.next` on virtio-fs, `node_modules` on the image) | 12.30 | 10.84 | 1.30 | 0.99 | 3.60 |
| `.next` on a tmpfs | 12.34 | 10.89 | 1.28 | 0.99 | 3.60 |
| `.next` on the sandbox's ext4 overlay disk | 12.41 | 10.93 | 1.27 | 0.98 | 3.70 |
| `node_modules` on virtio-fs instead of the image | 13.39 | 11.05 | 1.52 | 0.94 | 3.70 |
| Mac, git worktree (10 cores) | 7.09 | 9.05 | 0.99 | 1.42 | 1.24 |

- **The one vCPU is the limit.** It's busy for the whole build (0.99); the Mac keeps 1.42 cores busy, mostly in webpack's compile (1.24 s vs 3.6 s).
- **Writing `.next` over virtio-fs costs nothing measurable** here (the build writes a few hundred files, not thousands), so moving it isn't worth hiding the build output from the Mac.
- **The dependency image already saved 1.1 s** (8%) over `node_modules` on virtio-fs.
- **The same build takes 21% more CPU time in the guest** (12.1 s vs 10.0 s). Not broken down: the guest runs Node 24.24 under virtualization, the Mac Node 23.11 natively.

### `next build` by VM size, and 8 at once (measured 2026-12-12, M4 with 10 cores, on AC power)

`bench/nextbuild.py --sizes`, 3 rounds in rotating order, one agent, median wall seconds (CPUs busy in brackets). The Mac: 7.09 s.

| vCPUs | 512 MB | 1 GB | 2 GB | 4 GB |
|---:|---:|---:|---:|---:|
| 1 | 12.30 (0.98) | 10.83 (0.99) | 10.60 (0.99) | 10.30 (0.98) |
| 2 | 9.26 (1.47) | 8.27 (1.46) | 8.05 (1.45) | 7.95 (1.45) |
| 4 | 8.49 (1.80) | 7.50 (1.85) | 7.33 (1.82) | 7.33 (1.79) |
| 8 | 34.64 (0.74) | 7.81 (2.07) | 7.76 (2.04) | 7.70 (1.99) |

- **512 MB costs time at every CPU count** (1.5 s at 1 vCPU) and collapses at 8 vCPUs (34.6 s, presumably more build workers than fit; inferred, not traced).
- **Past 2 vCPUs the gain is small**: next keeps about 1.5 CPUs busy at 2 and 1.8 at 4, near the Mac's 1.42.

`bench/nextbuild.py --parallel 2x1024,4x1024`, 8 builds at once (8 sandboxes, or 8 git worktrees on the Mac), 5 rounds in rotating order, median:

| 8 at once | wall until all 8 are done | peak phys_footprint of the 8 VMs |
|---|---:|---:|
| 2 vCPU, 1 GB each | 22.67 s | 6,113 MB |
| 4 vCPU, 1 GB each | 24.99 s | 6,471 MB |
| 1 vCPU, 512 MB each (default) | 24.23 s | 4,440 MB |
| 8 git worktrees on the Mac | 21.11 s | - |

With 8 builds the 10 cores are the limit on both sides; 4 vCPUs each (32 on 10 cores) is slower than 2. 2 vCPU / 1 GB is the best of the three: 7% behind the Mac for 8 at once, 17% behind for one (8.27 vs 7.09 s), for 1.7 GB more peak memory across 8 building agents.

### First command after create: warming node, and 8 at once (measured 2026-12-12, M4, on AC power)

`bench/nextbuild.py --first DIR`: node requiring next, react-dom and typescript as each sandbox's first command, one agent alone and 8 at once, in rotating order, against a second forkd build in DIR. Median wall (from the host) and node's time inside the guest:

| | 1 agent: wall / node | 8 at once: wall / node per VM | idle pool VM phys_footprint |
|---|---:|---:|---:|
| default guest, 2 vCPU 1 GB (10 rounds) | 0.27 / 0.25 s | 0.83 / 0.74 s | 140 MB |
| node run once at boot by `warm_up()` (10 rounds) | 0.22 / 0.20 s | 0.87 / 0.77 s | 214 MB |
| previous default, 1 vCPU 512 MB (5 rounds, against the default) | 0.26 / 0.25 s | 0.73 / 0.67 s | 124 MB |
| the Mac (5 runs, one at a time) | 0.12 s (0.14 s the very first time) | 0.24 s (`bench/interleave.py`) | - |

- **Keep node out of `warm_up()`.** It saves 0.05 s for one agent and nothing for 8 at once, and costs 74 MB per idle pool VM (590 MB for `--pool 8`). A pool VM can't warm the project's own dependencies: it doesn't know its base until handoff.
- **The 0.83 s for 8 is contention, not per-VM cost.** Alone, a VM runs the command in 0.25 s. With 8 at once, node's CPU time in each guest goes from 0.24 to 0.54 s (2.2×) and its wall time from 0.27 to 0.73 s (2.7×), so most of it is the host's cores doing the same work more slowly, plus ~0.2 s of waiting. Which cores the vCPUs landed on (the M4 has 4 performance and 6 efficiency cores) wasn't measured. The Mac slows down too, 0.12 → 0.24 s.
- **The 2-vCPU default costs ~0.1 s here** (0.73 → 0.83 s for 8 at once): 16 vCPUs share 10 cores instead of 8.

### Repeat commands in a kept VM (measured 2026-12-12, M4, on AC power)

An agent runs one first command and then hundreds more in the same kept VM. `bench/nextbuild.py --repeat`: one warm-up of each command, then 10 runs alternating between a git worktree on the Mac and `forkd run` into a kept sandbox (default 2 vCPU, 1 GB); wall time from the host, `forkd run`'s own cost included. The bench repo has no jest or vitest tests and no eslint config, so `tsc` (compiler options on the command line, no tsconfig) stands in for checks.

| Command | Mac | sandbox | sandbox / Mac |
|---|---:|---:|---:|
| `node` requiring next, react-dom, typescript | 0.112 s | 0.172 s | 1.53× |
| `node -e 1` | 0.020 s | 0.062 s | 3.12× |
| `tsc --noEmit` on the app against React's types | 0.856 s | 1.653 s | 1.93× |
| `git status` | 0.011 s | 0.007 s | 0.62× |
| `git diff` (one changed file) | 0.010 s | 0.005 s | 0.44× |

Repeat commands are not close to the Mac for anything that runs node: starting node costs 42 ms more and `tsc` takes almost twice as long. git, which reads a small tree, is faster in the sandbox even with `forkd run`'s overhead.

### The CPU gap split: Node version, libc, virtualization (measured 2026-12-12, M4, on AC power)

**Corrected the same day:** the first run of this split (kept below for the record) built the glibc row with next's WASM compiler: node_modules held only the musl SWC binary, which glibc can't load, and next fell back to WASM. Re-run with `@next/swc-linux-arm64-gnu` (next's exact version) installed in the glibc sandbox, and with the bench checking that every variant loads native bindings, 5 rounds, medians:

| Variant | `next build` CPU | `tsc` CPU | `node -e 1` wall | `next build` + `tsc` wall |
|---|---:|---:|---:|---:|
| Mac, Node 23.11 (Homebrew) | 10.23 s | 2.26 s | 18 ms | 6.24 s |
| Mac, Node 24.24.0 (nodejs.org) | 9.64 s | 2.04 s | 20 ms | 6.03 s |
| sandbox, default guest (Alpine's `nodejs` 24.24, musl) | 12.10 s | 2.87 s | 61 ms | 9.84 s |
| sandbox, `node:24.24.0-alpine` (official build, musl) | 11.81 s | 2.85 s | 36 ms | 9.51 s |
| sandbox, `node:24.24.0-bookworm-slim` (official build, glibc, native `-gnu` SWC) | 9.72 s | 2.28 s | 26 ms | 8.28 s |

- **glibc is faster on everything measured**: 18% less CPU for `next build`, 20% less for `tsc`, node starts in 26 ms vs 36 ms.
- **What's left is virtualization and the OS** (official glibc Node in the VM vs the official Mac build): ~1% more CPU for `next build`, 12% for `tsc`, ~6 ms per node start. The wall-time gap that remains (8.28 vs 6.03 s) is mostly the VM's 2 vCPUs against the Mac's 10 cores.

First run, with the glibc row on WASM (superseded):

`bench/nextbuild.py --libc`: one `next build`, one `tsc --noEmit` and 5 `node -e 1` per variant per round, 5 rounds in rotating order after one discarded warm-up round (which also lets next fetch the native SWC compiler for each platform: node_modules was installed on Alpine and holds only the musl one). The two `--image` sandboxes are the official Docker images converted with `image-from-docker.sh`, with the project copied onto their root disk. All sandboxes are 2 vCPU, 1 GB. CPU is user + sys of the command and its children, from `times`. Medians:

| Variant | `next build` CPU | `tsc` CPU | `node -e 1` wall | `next build` + `tsc` wall |
|---|---:|---:|---:|---:|
| Mac, Node 23.11 (Homebrew) | 10.39 s | 2.29 s | 18 ms | 6.37 s |
| Mac, Node 24.24.0 (nodejs.org) | 9.68 s | 2.06 s | 20 ms | 6.04 s |
| sandbox, default guest (Alpine's `nodejs` 24.24, musl) | 12.21 s | 2.86 s | 62 ms | 9.90 s |
| sandbox, `node:24.24.0-alpine` (official build, musl) | 12.07 s | 2.91 s | 36 ms | 9.70 s |
| sandbox, `node:24.24.0-bookworm-slim` (official build, glibc) | 12.89 s | 2.29 s | 26 ms | 10.09 s |

The sandbox `node -e 1` times include `forkd run` (a few ms); the Mac's don't.

- **Node version: not the gap.** Node 24.24 uses 7% less CPU than the Mac's Node 23.11 for the build and 10% less for `tsc`; the guest already runs 24.24.
- **Alpine's own Node package vs the official musl build:** the same CPU, but 26 ms more to start node (62 vs 36 ms).
- **musl vs glibc (same official Node 24.24.0, same VM):** glibc takes 21% less CPU for `tsc` and 10 ms less to start node. The "7% more for `next build`" here was WASM against native; see the correction above.
- **What's left is virtualization and the OS (official glibc build in the VM vs the official Mac build):** 11% more CPU for `tsc`, ~6 ms more per node start, 33% more for `next build` (which also swaps the darwin SWC binary for the Linux one). Not tuned further: the obvious levers weaken isolation (e.g. `mitigations=off`).

### Debian root with the official Node, dependency images installed in the guest (done 2026-12-12)

The CPU-gap split (above, after its correction) showed the Alpine root's Node package and musl were most of the gap. The default root is now Debian 12 slim with the official Node 24.24.0 (pinned by digest, snapshot date and checksum in `build-guest.sh`), and dependency images are installed with `npm ci` from `package-lock.json` in the guest, so native packages are glibc builds (copying the base's `node_modules` would give glibc next's WASM compiler). `bench/nextbuild.py --roots` against 9023b35 with the Alpine root, 5 rounds in rotating order; `--first` 5 rounds; `bench/interleave.py --quick` 10 rounds. Medians:

| | Alpine root (9023b35) | Debian root |
|---|---:|---:|
| cold boot, `forkd run -- true` | 0.387 s | 0.348 s |
| idle pool VM `phys_footprint` | 140 MB | 134 MB |
| first create of a new base (image build) | 20.7 s (copy) | 6.7 s (`npm ci`) |
| repeat `node -e 1` | 73 ms | 37 ms |
| repeat node requiring next, react-dom, typescript | 0.185 s | 0.127 s |
| repeat `tsc --noEmit` | 1.70 s | 1.45 s |
| first command, one agent / 8 at once | 0.27 / 0.82 s | 0.22 / 0.76 s |
| 8 agents created / first commands done | 0.31 / 1.17 s | 0.32 / 1.12 s |
| `next build`, one agent | 8.25 s | 7.19 s |
| `next build`, 8 at once | 20.96 s | 17.40 s |

Against the Mac in the same runs: one `next build` 7.31 vs 7.28 s (`--where`), 8 at once 19.45 vs 22.83 s (`--parallel 2x1024`), repeat `tsc` 1.39 vs 0.86 s and `node -e 1` 26 vs 21 ms (`--repeat`). The `--roots` and `--repeat` numbers differ a little for the same command because `--roots` times `forkd run` from a fresh process per call over 3–5 calls, `--repeat` over 10.

### 8 builds at once: sandboxes against the Mac with next's workers capped (measured 2026-12-13, M4, on AC power)

8 sandboxes finished 8 `next build`s in 19.45 s against 22.83 s for 8 git worktrees on the Mac. To test whether that's 8 Mac builds each starting workers for all 10 cores, `bench/nextbuild.py --parallel 0x0` adds Mac variants with next's `experimental.cpus` set in each worktree's `next.config.js` (next prints "Experiments: cpus: 2"). 5 rounds in rotating order, median wall until all 8 are done:

| 8 builds at once | wall |
|---|---:|
| 8 sandboxes, 2 vCPU / 1 GB | 19.37 s |
| 8 git worktrees on the Mac | 21.67 s |
| ...with next's workers capped at 2 | 21.38 s |
| ...capped at 1 | 20.92 s |

Capped Mac builds don't catch up, so next's worker count isn't the explanation. Not tested: threads that `experimental.cpus` doesn't cap (next's native SWC compiler and Node's libuv pool size themselves from the CPU count), or the Mac's scheduler placing 8 processes differently from 16 vCPU threads. The gap stays unexplained.

### Terminal-Bench trials (done 2026-12-04)

Under Harbor, forkd started out slower per trial than Docker even though its start and stop were ~2 s cheaper. Three causes, each measured and fixed (details and data in HARBOR.md step 4 and `research/trial-speed/` on branch `research/trial-speed`):

| Cause | Measured | Fix | After |
|---|---|---|---|
| Plain-HTTP proxy opened a new upstream connection per request | `apt-get update` 12.4 s vs Docker 2.9 s | keep the upstream connection while requests stay on one host (`ebf207a`) | 3.3 s |
| Root disk in `full` sync mode: every guest flush a full flush to the SSD (~8 ms) | 200 synced 4 KB writes 1,614 ms vs Docker 78 ms; apt unpack 3.5× slower | `fsync` mode (`be3588e`) | 48 ms; unpack equal |
| Nagle on the guest relay socket stalled TLS handshakes | +85–100 ms per new HTTPS connection | `TCP_NODELAY` (`be3588e`) | equal to Docker |

Tried and no measurable effect: disk caching modes, `nobarrier`, sync mode `none` beyond `fsync`, `TCP_NODELAY` on the host side. A daemon bug found at 16 concurrent (closing a handed-over guest connection cut short commands' replies) was fixed in `7dc442f`. Result: 19–29% more trials per hour than Docker with `init: true` at 1–16 concurrent (README Benchmarks).

### Many agents at once: race at 8 to 64 (measured 2026-12-17/18, M4 with 10 cores and 32 GB, mostly on battery)

`bench/scale.py sweep` runs one race per N, `--setup true` then N racers, and samples every 2–3 s: the forkd VMs' `phys_footprint` (from `proc_pid_rusage`), swap, the memory pressure level, host CPU, the daemon's CPU, and each `forkd run`'s wait for a VM (`FORKD_TRACE`, request sent to VM connection received). The agent is `bench/scale-replay.js`: it holds the agent's memory (random bytes, so the Mac can't compress it; a worst case), and for each turn makes one request to api.anthropic.com through forkd's proxy with secret substitution (a placeholder key, so a 401 and no cost), waits out the rest of the turn's model time, then repeats its tool calls. The test is `tsc` on the bench repo's app plus lib5's `node --test`. **Correction (2026-12-18):** in these sweeps it was `node --test test/`, which Node 24 reads as a module path, so it failed in a few ms and lib5's tests never ran; the test phase was `tsc` only. The memory peak is in the agent phase and unchanged by this; the test phase's CPU is understated. `scale.py` now runs `node --test test/*.test.js` (161 tests).

**The trajectory is synthetic.** The plan was to record one real Claude Code run (`scale.py record`) and replay it, but the trial key was rejected (HTTP 401 from the Mac too). The stand-in (`bench/results/scale-2026-12-17/synthetic-trajectory.json`) has the shape of the 2026-12-18 lib5 Haiku runs, which took 160–340 s for 6–11 turns: 10 turns, 200 s of model time, reading every file, writing each module, `node --test` after each, and 300 MB of agent memory, which is a guess. A real Claude Code started and failed in 126 MB in the same run, so a working one likely holds more. Re-run with `scale.py record` once a key works; the per-agent numbers below scale with that one input.

One race per N in each sweep. Other apps were mostly closed; swap started 3.4–7.9 GB used from before the runs and macOS doesn't shrink it, so read swap as growth from the start column.

**Before** (forkd at e7b1e9a, every agent at once with `--jobs N`):

| N | wall | agents/min | peak VM footprint | swap (start) | pressure | VM wait, agent p50/max | VM wait, test max | failures |
|---:|---:|---:|---:|---:|---|---:|---:|---|
| 8 | 208 s | 2.3 | 5.7 GB | 3.4 (3.4) GB | normal | 0.3 / 0.7 s | 0.3 s | none |
| 16 | 213 s | 4.5 | 10.7 GB | 3.4 (3.4) | normal | 0.7 / 1.4 s | 0.4 s | none |
| 32 | 216 s | 8.9 | 17.8 GB | 3.4 (3.4) | normal | 0.8 / 3.2 s | 3.2 s | **14 agents, 1 test** refused by the daemon |
| 48 | 231 s | 12.5 | 27.8 GB | 9.1 (3.4) | critical | 1.6 / 7.8 s | 7.6 s | **10 agents** refused |
| 64 | 245 s | 15.7 | 35.7 GB | 17.0 (7.9) | critical | 2.4 / 12.7 s | 5.6 s | **12 agents** refused |

**After** the three changes below, every agent at once (`--jobs N`, tests at the new default of 5):

| N | wall | agents/min | peak VM footprint | swap (start) | pressure | VM wait, agent p50/max | VM wait, test max | failures |
|---:|---:|---:|---:|---:|---|---:|---:|---|
| 8 | 209 s | 2.3 | 5.8 GB | 5.6 (5.6) GB | normal | 0.5 / 0.6 s | 0.001 s | none |
| 16 | 215 s | 4.5 | 10.9 GB | 5.4 (5.4) | normal | 0.8 / 1.0 s | 0.002 s | none |
| 32 | 226 s | 8.5 | 20.8 GB | 5.3 (5.3) | normal | 1.7 / 2.4 s | 0.003 s | none |
| 40 | 233 s | 10.3 | 25.6 GB | 5.8 (5.4) | warning | 2.3 / 2.8 s | 0.003 s | none |
| 48 | 240 s | 12.0 | 30.7 GB | 10.3 (5.3) | critical | 2.8 / 3.2 s | 0.003 s | none |
| 64 | 254 s | 15.1 | 40.6 GB | 18.8 (6.3) | critical | 3.4 / 4.5 s | 0.5 s | none |

**After, with race's new defaults** (no `--jobs`: 24 agents and 5 tests at once on this Mac):

| N | wall | agents/min | peak VM footprint | swap (start) | pressure | failures |
|---:|---:|---:|---:|---:|---|---|
| 8 | 209 s | 2.3 | 5.8 GB | 6.8 (6.8) GB | normal | none |
| 16 | 215 s | 4.5 | 10.9 GB | 6.6 (6.6) | normal | none |
| 32 | 412 s | 4.7 | 17.5 GB | 6.5 (6.5) | normal | none |
| 48 | 424 s | 6.8 | 17.9 GB | 5.9 (5.9) | normal | none |
| 64 | 623 s | 6.2 | 17.2 GB | 5.7 (5.7) | normal | none |

Largest N that runs cleanly (no failures, no swap growth, pressure normal): **before 16** (32 lost 14 agents); **after 32** with every agent at once, and **every N up to race's cap of 64** with the defaults, which run in waves of 24.

What didn't limit anything: the daemon used 6.6 s of CPU in a 254 s race of 64 (at most 0.24 CPU-seconds in any 2–3 s sample, a tenth of a core), and the proxy's request time stayed at 0.29–0.35 s p50 at every N, about what the Mac gets going direct (0.18–0.29 s); its p99 rose from 0.4–0.5 s to 1–2.8 s only at 48 and 64, while the Mac was swapping. The CPU was busy 20–40% on average; it was saturated only during the test burst at the end, for about 45 s at N=64.

The three changes, one at a time, each re-measured with a full sweep (results under `bench/results/scale-2026-12-17/`):

1. **The daemon's listen backlog was 16** (2965764). A race starts every `forkd run` client at once; the daemon accepts one connection at a time and reads its request before the next, so connections past the 16th were refused, and a run whose sandbox has secrets then fails with "need the daemon". Now `SOMAXCONN` (128). Failures went from 14 of 32 (and 10–12 at 48 and 64) to none.
2. **The warm pool refilled `--pool` VMs at a time** (dc2b000). It now also boots one VM per client already waiting. Longest wait at 64: agents 10.9 → 4.8 s, tests 15.3 → 2.6 s. The median wait rose (2.8 → 3.5 s at 64) because more VMs boot together, and wall time didn't change.
3. **One `--jobs` for both phases** (68cb4a9). `--jobs` now limits agents and `--test-jobs` tests. Defaults: agents by memory, every agent VM at its full 1 GB with 8 GB left (24 on this Mac); tests by cores, one 2-vCPU VM per two cores (5). With every agent at once, the test limit cost no wall time at 64 (254 s, same as before) and cut the longest test VM wait to 0.5 s. The agent default trades time for safety: 64 agents take 623 s in waves against 254 s all at once, with no swap.

Measured and not changed:

- **Smaller agent VMs save little memory.** The same replay in one sandbox: footprint 636–640 MB at 768 MB, 638–639 MB at 640 MB, 554 MB at 512 MB (2 runs each). The VM holds what the guest touched, the agent's own memory plus node and page cache, not its size. A smaller agent VM only helps by capping that, and whether Claude Code is reliable at 512 MB wasn't testable without a key. So there is no `--agent-vm` flag.
- **Pressure stops don't help a race.** Under critical pressure the daemon stopped only the idle setup sandbox's VM; agent VMs are running a command while their agent waits on the model, so they never count as idle.

**What limits it now: memory, about 620 MB per agent of this kind.** Peak VM footprint fits 0.62 GB × N + 0.9 GB (the warm pool and setup VM) in all three after-sweeps (620–626 MB per agent), and the N=40 run, predicted at 25.7 GB, measured 25.6 GB and was the first to reach "warning". Of the 620 MB, 300 MB is the agent's own memory, about 135 MB an idle VM, and the rest node and page cache. CPU comes much later: an agent used about 14 CPU-seconds over its 210 s (the extra CPU from 32 to 64 agents), so 10 cores would keep up with roughly 10 × 210 / 14 ≈ 150 such agents.

Approximate largest clean N for other Macs, for this agent (per agent = the agent's memory + ~0.32 GB, ~8 GB left for macOS and other apps; a guess from one Mac):

| RAM | agent holds 300 MB (as measured) | agent holds 600 MB |
|---:|---:|---:|
| 16 GB | ~11 | ~7 |
| 32 GB | ~37 (measured: 32 clean, 40 warning) | ~25 |
| 64 GB | ~88 | ~60 |
| 128 GB | ~190 (past the CPU limit of ~150 on 10 cores) | ~130 |

`race -n` is capped at 64, so past that it takes more than one race (or a tree).

### Many agents through `forkd mcp` instead of inside race (measured 2026-12-18, same Mac, on battery)

`bench/scale.py mcp-sweep` runs the same replayed agents, but each is a process on the Mac (Homebrew Node 23.11) whose tool calls go to its sandbox through its own `forkd mcp`: Bash as `forkd_run`, Read/Write/Edit as `forkd_read_file`/`forkd_write_file`, and its API request goes straight from the Mac. Sandboxes are forks of one created sandbox (race's `--setup` path), every agent starts at once, and each test runs in a fresh VM after its agent, 5 at a time like race's default. Both sweeps also sample the agents' side on the Mac (race and its `forkd run` clients, or each agent with its MCP server), and were run back to back on 424ae70, race first. Same synthetic trajectory as above; one run per N.

| N | race: wall | race: peak memory (VMs + Mac) | race: swap (start), pressure | mcp: wall | mcp: peak memory (VMs + Mac) | mcp: swap (start), pressure | failures |
|---:|---:|---:|---|---:|---:|---|---|
| 8 | 208 s | 5.8 GB (5.8 + 0.0) | 3.6 (3.6) GB, normal | 207 s | 5.7 GB (3.1 + 2.7) | 8.2 (8.2), normal | none |
| 16 | 214 s | 10.8 (10.8 + 0.0) | 3.6 (3.6), normal | 213 s | 10.4 (5.1 + 5.5) | 8.0 (8.0), normal | none |
| 32 | 225 s | 20.6 (20.6 + 0.0) | 6.0 (3.6), warning | 224 s | 20.8 (10.0 + 11.0) | 7.6 (7.6), normal | none |
| 48 | 239 s | 30.8 (30.7 + 0.1) | 13.5 (5.7), critical | 234 s | 29.5 (13.2 + 16.3) | 11.5 (7.3), warning | none |
| 64 | 252 s | 40.8 (40.7 + 0.1) | 21.0 (8.0), critical | 245 s | 40.8 (19.1 + 21.7) | 20.7 (7.8), critical | none |

- **Memory per agent is the same.** Fitted over 8–32: race 618 MB per agent, all in the VM; MCP 633 MB, 288 MB in the VM and 342 MB on the Mac (the agent's 300 MB, Node, and its MCP server). Running the agent on the Mac moves its memory out of the guest; it doesn't shrink it. A real agent's heap may compress on the Mac where this one's random bytes can't, which this replay can't show.
- **MCP gives memory back under pressure; race doesn't.** Between commands an MCP agent's VM is idle, so the daemon's pressure stops pick it: 19 agent VMs stopped at 48 and at 64, each agent's next command took a fresh VM (115 handovers at 48), and nothing failed. That's why 48 stayed at "warning" with 4.2 GB of swap growth against race's "critical" and 7.8 GB. What a stopped VM had outside `/workspace` (`/tmp`, background processes, installed packages) was gone, which a real agent may notice. Since 2026-12-21 only background processes are; files stay on the sandbox's root image. At 64 both went critical.
- **Largest clean N:** 32 for MCP; 16 for race in this run (at 32 it reached "warning" and swap grew 2.4 GB; the day before, 32 was clean, so 32 sits at the edge for both).
- **Smaller costs:** the daemon used 0.9 s of CPU at 64 against race's 6.3 s, because API requests no longer go through its proxy; the agents' request time was 0.20–0.27 s p50 against 0.29–0.32 s. The median wait for a VM was higher at 48 and 64 (5.7 s at 64 against 3.7 s), from agents whose VM was stopped and re-handed.

Not clearly better, so race stays the way to run many agents. What would make MCP the better path is real agents whose memory compresses on the Mac, which needs the recorded trajectory.

### Many agents, with a recorded Claude Code run (measured 2026-12-18, same Mac, on AC power)

`bench/scale.py record` ran Claude Code 2.1.346 with Haiku 5.5 once on lib5 inside the bench repo (`race -n 1`, at most 10 turns, $0.118): 12 turns by Claude Code's count, 8 messages with tool calls in the replay (11 tool calls: Bash 6, Write 5), 322 s of model time, of which one turn writing all five modules took 310 s. Its code passes all 161 lib5 tests. The trajectory is `bench/results/scale-2026-12-18-real/recording/trajectory.json`; the sweep below replays it with the corrected test (`tsc` plus `node --test test/*.test.js`, which now passes, since the replay writes the same files).

**The real agent's memory against the 300 MB guess:** Claude Code's process tree peaked at 243 MB resident (sampled every 250 ms in the guest), and the guest's memory in use at 236 MB. So the guess was 57 MB high; the replay holds 243 MB.

**Claude Code in a 512 MB agent VM:** three more real runs at once, each in a sandbox created with `--memory 512 --cpus 2` (installing Claude Code in it too; $0.250 together). All three finished: one with success, two at the 10-turn cap (`error_max_turns`, Claude Code's exit 1); none was killed for memory (no OOM line in the guest's kernel log), and all three left code that passes 161 of 161. Claude Code peaked at 187–236 MB and the guest used at most 314 of its 466 MB. Three runs is a small sample, but nothing came close to the limit.

**Sweep with the real trajectory** (every agent at once, tests at race's default of 5, one run per N):

| N | wall | agents/min | peak VM footprint | swap (start) | pressure | VM wait, agent p50/max | failures |
|---:|---:|---:|---:|---:|---|---:|---|
| 16 | 337 s | 2.9 | 9.2 GB | 6.0 (5.8) GB | warning, once at 196 s | 0.9 / 1.1 s | none; 16 of 16 tests passed |
| 32 | 359 s | 5.4 | 17.7 GB | 9.8 (5.9) | critical | 1.9 / 2.3 s | none; 32 of 32 |
| 48 | 370 s | 7.8 | 25.5 GB | 14.0 (8.9) | warning | 3.1 / 3.7 s | none; 48 of 48 |

- **Memory per agent: about 510–530 MB** (533 MB from 16 to 32, 510 MB fitted over all three), against 620 MB with the synthetic agent: the agent's 243 MB plus ~270–290 MB of VM, node and page cache.
- **Largest clean N today: none of these.** 16 touched "warning" once and swap grew 0.24 GB; 32 and 48 swapped 3.9 and 5.1 GB. The Mac had more else running than on 2026-12-17 (other apps used ~10.5 GB at the start of the N=16 race against ~7.3 GB then; Aside, Notion and several Claude sessions were open), and the clean limit moves with that. On the quieter Mac of 2026-12-17, where 20.8 GB of VMs ran clean and 25.6 GB reached warning, this agent would fit about 36–40 at once (20.8 GB / 0.52 GB, less the pool).
- **Every N finished with no failures,** including through critical pressure at 32: as with the synthetic agent, memory pressure slows nothing that matters here, it pushes the rest of the Mac into swap.

The estimate for other Macs above holds with the measured agent instead of the guess: per agent ≈ the agent's memory + ~0.28 GB, so ~0.52 GB for this one: ~13 on 16 GB, ~44 on 32 GB with ~8 GB for everything else, ~105 on 64 GB, ~230 on 128 GB, where the CPU (~150 on 10 cores) and race's cap of 64 come first.

### 512 MB agent VMs, on a quiet Mac (measured 2026-12-21, same Mac, on AC power)

The same replay and test, with every agent at once, run twice back to back: first with 1 GB agent VMs, then with race giving each agent a 512 MB VM (`AGENT_VM_MB`; the test still gets a fresh 1 GB VM). Other Claude Code sessions, Docker and most apps were quit. Swap at the start was 1.4–3.1 GB, left over from earlier, and didn't need to shrink. One run per row. Results are in `bench/results/scale-2026-12-21-quiet-1g/` and `-512/`.

| N | `--test-jobs` | wall, 1 GB / 512 MB | peak VM footprint, 1 GB / 512 MB | swap growth, 1 GB / 512 MB | pressure (both) | failures (both) |
|---:|---:|---:|---:|---:|---|---|
| 32 | 5 | 347 / 349 s | 18.8 / 18.0 GB | 0 / 0 | normal | none; 32 of 32 tests passed |
| 40 | 5 | 354 / 355 s | 23.3 / 22.2 GB | 0 / 0 | normal | none; 40 of 40 |
| 48 | 5 | 362 / 363 s | 25.5 / 24.9 GB | 0.97 / 0 GB | warning | none; 48 of 48 |
| 48 | 3 | 369 / 370 s | 25.6 / 24.0 GB | 0 / 0 | warning | none |
| 48 | 5 | 363 / 362 s | 25.3 / 24.9 GB | 0.80 / 0 GB | warning | none |
| 48 | 10 | 361 / 361 s | 25.7 / 24.9 GB | 0 / 0 | warning | none |

- **Largest clean N: 40** at either size. At 48 every run reached "warning" with one pressure stop, which picked the idle setup sandbox each time, never a racer.
- **512 MB agent VMs: no failures** in 264 agents. Every agent exited 0, every test passed, and no guest logged an OOM kill. They save little memory: 0.4–1.6 GB at 32–48 agents, 10–35 MB per agent. That's the same thing the single-sandbox measurement above found. A VM holds what its guest touched, and this agent touches less than 512 MB. What 512 MB buys is a cap on an agent that would touch more.
- **The 512 MB VM boots on demand rather than coming from the pool**, because a sandbox whose size isn't the default needs a VM of its own. It cost nothing measurable in a burst: agent VM wait was 1.6–2.5 s median, against 1.7–2.7 s for pool handovers.
- **`--test-jobs` 5 (cores / 2) is right.** 3 costs about 7 s at 48 (369–370 s against 361–363 s), and 10 gains nothing over 5 (within 2 s). These tests take 2–12 s each and the agents end within a few seconds of each other. A test that takes minutes would make this limit matter more than it does here.
- **The "other apps" figure isn't reliable.** It's memory in use less the VMs' footprint, and it moved between 5.1 and 14.0 GB from race to race with nothing else started, because it counts file cache. Swap at the start and pressure are the better measures of how busy the Mac was.

### Root writes on a per-sandbox image (measured 2026-12-21, same Mac, on battery)

What a command writes outside `/workspace` used to go to a tmpfs inside the VM. Now it goes to the sandbox's own ext4 image, `deps/root-upper.img`, loop-mounted from the sandbox's share when its VM gets its first command. `init` mounts a second overlay of the root disk over that image and chroots into it. The point is that those files survive a VM stop. The question here is what the image costs while the VM runs.

`bench/idlemem.py`: one sandbox per case on a fresh daemon, its first command, 10 s idle, then the VM's `phys_footprint`. Three rounds per build, medians. Results are in `bench/results/rootimg-2026-12-21/`.

| idle VM after | tmpfs (before) | image, cached loop | image, direct I/O loop (shipped) |
|---|---:|---:|---:|
| nothing written | 136 MB | 138 MB | 134 MB |
| 200 MB written to `/var/tmp`, kept | 335 MB | 543 MB | 342 MB |
| 200 MB written, then deleted | 337 MB | 455 MB | 344 MB |
| first command, nothing written | 4 ms | 13 ms | 19 ms |

- **The first try cached everything twice:** once in the page cache of the ext4 on the loop device, and once as pages of the image file read through virtio-fs. With the loop in direct I/O mode only the ext4 above caches, and the cost matches the tmpfs within 7 MB.
- **An image saves no idle memory.** The VM keeps every page its guest touched, tmpfs or page cache, deleted or not. What it changes is that stopping the VM no longer loses the files, so stopping becomes free to do.
- **The switch costs about 15 ms on a sandbox's first command** (mounting the image and the overlay, moving the mounts). Every command after that pays one `syncfs` of the image before reporting its exit, so a VM stopped right after a command loses nothing.
- **`/tmp` is on the image, not a tmpfs.** Agents write scratch files to `/tmp` in one tool call and read them in the next. Once VMs stop between commands (the next change), a tmpfs `/tmp` would empty itself mid-task.
- **`node_modules`' own images still used cached loops then;** they're direct I/O too since the section "node_modules images with direct I/O" below.

### Stopping VMs with nothing running (measured 2026-12-22, same Mac, on AC power)

After each command `init` tells the daemon, on vsock port 1026, whether anything a command started is still running. It counts every process except itself, its proxy relay and the relay's connections, kernel threads and zombies. While something runs it checks once a second and reports again when the last one ends. When the last report says nothing is running, the daemon stops the VM after `QUIET_IDLE_SECONDS` (3 s). Otherwise the old rules hold: 5 minutes idle, memory pressure, `--keep-vm`. Files outside `/workspace` survive the stop (the section above), so a stop costs only the next command's fresh VM.

`bench/scale.py mcp-sweep` with the recorded Claude Code trajectory: every agent at once, each on the Mac with its own `forkd mcp`, tests 5 at a time. "Before" is 093f6c4, without either change, built in a separate worktree. One run per row. Other apps were quit, and swap started at 1.6–3.6 GB, left from earlier runs. Results are in `bench/results/idle-2026-12-22/`. "Mean VM" is the VMs' footprint averaged over the race's 1 s samples.

| | N | wall | VMs, peak / mean | VM memory, peak / mean | peak total (VMs + agents on Mac) | swap growth | pressure, stops for pressure | quiet stops | Bash call p50 / p99 |
|---|---:|---:|---:|---:|---:|---:|---|---:|---:|
| before | 32 | 346 s | 36 / 34 | 10.7 / 4.7 GB | 18.7 GB | 0 | normal, 0 | 0 | 30 ms / 5.1 s |
| before | 48 | 361 s | 52 / 34 | 13.8 / 4.9 GB | 24.6 GB | 1.9 GB | warning, 30 | 0 | 260 ms / 9.9 s |
| before | 64 | 379 s | 68 / 46 | 18.2 / 5.1 GB | 32.3 GB | 5.3 GB | warning, 33 | 0 | 403 ms / 14.4 s |
| 3 s | 32 | 346 s | 36 / 5 | 10.9 / 0.9 GB | 18.9 GB | 0 | normal, 0 | 32 | 31 ms / 5.1 s |
| 3 s | 48 | 362 s | 52 / 6 | 15.0 / 1.0 GB | 26.5 GB | 0.2 GB | warning, 1 | 48 | 80 ms / 11.1 s |
| 3 s | 64 | 376 s | 68 / 6 | 16.4 / 1.2 GB | 29.0 GB | 3.7 GB | warning, 3 | 63 | 506 ms / 12.1 s |
| 1 s | 48 | 367 s | 52 / 5 | 14.2 / 0.9 GB | 27.5 GB | 0.5 GB | warning, 1 | 239 | 1.8 s / 11.2 s |
| 10 s | 48 | 362 s | 52 / 7 | 14.6 / 1.2 GB | 26.8 GB | 0.5 GB | warning, 1 | 48 | 151 ms / 11.5 s |

No failures in any row: every agent finished and every test ran.

- **VM memory over a race falls about 80%,** from 4.7–5.1 GB to 0.9–1.2 GB on average. Before, every agent's VM stayed up until the end or until pressure stopped it. After, only the warm pool's 4 are up for most of the race.
- **The peak doesn't fall, because this replay runs everyone in lockstep.** Every agent replays the same recording from the same start, so all of them run their tool calls in the same second, about 260 s in. 50 VMs come up for a few seconds and the peak matches the before case. Real agents wouldn't line up like this, so the peak here is the worst case. Staggered starts show the usual case (below).
- **Largest clean N in MCP mode: 32 before and after.** 48 still touches "warning", from that burst on top of 13.6 GB of agents on the Mac (about 285 MB each), which stopping VMs can't touch. It came much closer: 1 pressure stop and 0.2 GB of swap growth, against 30 stops and 1.9 GB.
- **3 s is the right idle.** At 1 s nearly every Bash call needs a fresh VM, so the median goes to 1.8 s. At 10 s the median is no better (151 ms) and the VMs hold a little more. The p99 of 5–14 s is the lockstep `tsc` burst on 10 cores and is the same before and after.
- **Race doesn't change.** A race agent runs inside its VM for the whole turn, model waits included, so its VM is never idle. Race sweep at 32: 349 s, 17.6 GB peak, clean (18.0 GB on 2026-12-21). The one quiet stop was the setup sandbox. Tree is the same: its agents run inside their VMs.


**With staggered starts** (measured 2026-12-28, same Mac, on AC power, the 3 s idle and the direct I/O loops of the next section). `mcp-sweep --stagger 60` starts agent k at (k − 1) × 60 / N seconds, so the 48 or 64 starts spread evenly over the first minute. Everything else is as above. The Mac was busier than on 2026-12-22 (Aside and Notion open, swap at 6.5–7.0 GB from earlier runs). Results are in `bench/results/depsdio-2026-12-28/mcp-stagger60/`.

| | N | wall | VMs, peak / mean | VM memory, peak / mean | agents on Mac, peak | peak total | swap growth | pressure, stops for pressure | quiet stops | Bash call p50 / p99 |
|---|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|
| all at once (2026-12-22) | 48 | 362 s | 52 / 6 | 15.0 / 1.0 GB | 13.6 GB | 26.5 GB | 0.2 GB | warning, 1 | 48 | 80 ms / 11.1 s |
| over 60 s | 48 | 384 s | 11 / 6 | 3.0 / 0.9 GB | 13.2 GB | 15.2 GB | 0 | normal, 0 | 48 | 27 ms / 0.76 s |
| all at once (2026-12-22) | 64 | 376 s | 68 / 6 | 16.4 / 1.2 GB | 18.2 GB | 29.0 GB | 3.7 GB | warning, 3 | 63 | 506 ms / 12.1 s |
| over 60 s | 64 | 385 s | 15 / 7 | 4.1 / 1.1 GB | 17.6 GB | 20.0 GB | 0 | warning, 3 | 63 | 36 ms / 1.06 s |

- **Spread over a minute, at most 11–15 VMs are up at once instead of 52–68,** and peak VM memory falls from 15–16 GB to 3–4 GB. The mean barely moves: the stagger removes the burst, and the 3 s idle had already removed the rest.
- **Largest clean N in MCP mode, staggered: 48.** At 64 there was no swap growth, but pressure touched "warning" and the daemon stopped 3 VMs. By then the agents on the Mac hold 17.6 of the 20.0 GB, so they are what limits MCP mode now, at about 280 MB each, not the VMs.
- **The Bash p99 falls from 11–12 s to 0.8–1.1 s** with no lockstep `tsc` burst, and the median wait for a VM is about 1 ms. Wall time rises 8–22 s, about the 60 s of spread start averaged over the agents.

**What moving race agents to MCP mode would take** (not built). Race would start each agent as a process on the Mac rather than as a command in its sandbox, with its tools pointed at the sandbox through its own `forkd mcp`. That only works for agents race knows how to configure. For Claude Code that's `--mcp-config` naming forkd and its built-in Bash, Read, Write and Edit turned off, so nothing it does touches the Mac. `--agent` is an arbitrary command today, so this would be a separate mode. The agent process would sit outside the VM: it reads the Mac's files if it wants to, and its API key has to reach it some other way than the proxy's placeholder swap. `--setup` and the test phase would stay as they are. It would bring race's memory per agent from about 520 MB to about 285 MB plus a short-lived VM.

### `node_modules` images with direct I/O (measured 2026-12-28, same Mac, on AC power)

The root image's loop went to direct I/O on 2026-12-21. The two `node_modules` loops, the dependency image (read-only) and the sandbox's upper, were still cached, so a page read from `node_modules` was presumably held twice: once in the page cache of the ext4 on the loop, and once as a page of the image file read through virtio-fs. That would apply in race and tree agent VMs as well as in MCP sandboxes.

`bench/depsmem.py`: each round makes a fresh sandbox of run.py's Next.js bench repo on a fresh daemon (`--keep-vm`, so the VM outlasts the wait). It times the first command, `node` loading next, react-dom and typescript, and the same load again. Then it reads the VM's `phys_footprint` after 10 s, and times `tsc` on the app and `next build`. Four guest builds, with direct I/O off or on for each of the two loops, 3 rounds each, medians. Results are in `bench/results/depsdio-2026-12-28/`.

| direct I/O on | footprint after the load (3 rounds) | first command | load | load again | `tsc` | `next build` |
|---|---:|---:|---:|---:|---:|---:|
| neither (before) | 352 MB (335–355) | 22 ms | 0.21 s | 0.13 s | 1.42 s | 6.7 s |
| the base image | 339 MB (319–342) | 24 ms | 0.21 s | 0.13 s | 1.50 s | 7.1 s |
| the upper | 357 MB (322–357) | 23 ms | 0.20 s | 0.13 s | 1.44 s | 6.8 s |
| both (shipped) | 344 MB (341–350) | 23 ms | 0.21 s | 0.13 s | 1.47 s | 6.9 s |

The same rounds with the load replaced by reading every file in `node_modules` (`tar -cf - node_modules | cat`, about 420 MB; `tar` straight to `/dev/null` skips reading file contents), 2 rounds each:

| direct I/O on | footprint after the read | read | read again |
|---|---:|---:|---:|
| neither | 1,064 MB (both rounds) | 1.22 s | 0.28 s |
| the base image | 622–635 MB | 1.44 s | 0.19 s |

- **The double caching is real, and its size is whatever a VM reads from `node_modules`.** Reading all of it held 1,064 MB with the cached loop, against about 630 MB with direct I/O. The difference is about the size of `node_modules`, so the guest was keeping a second copy until the 1 GB VM ran out.
- **Loading next, react-dom and typescript reads too little to see it.** The spread between rounds (up to 35 MB) is larger than any difference between the builds. `typescript.js`, the biggest file, is about 9 MB.
- **Direct I/O costs nothing measurable here,** except about 0.2 s on the first full cold read of 420 MB. After that, reads come from the ext4 page cache either way. First command, loads, `tsc` and `next build` all fall within round-to-round noise.
- **Both loops now use direct I/O, like the root image's.** The upper wasn't measured on its own for writes. It's the same mechanism the root image showed (543 MB against 342 MB after 200 MB of writes), so it's direct too.

**Race sweep, before and after** (recorded trajectory, every agent at once, 512 MB agent VMs, 3 s idle). "Before" is 78aa37c's guest, "after" this one. Same `forkd`, only the `initrd` swapped. The two sweeps ran back to back, then N = 32 and 40 again in the same order. The Mac was busier than on 2026-12-21 (Aside and Notion open, swap at 1.6–7.2 GB from earlier runs). Results are in `bench/results/depsdio-2026-12-28/race-*`.

| N | run | wall | peak VM footprint | swap growth (start) | pressure | failures |
|---:|---|---:|---:|---:|---|---|
| 32 | before, 1st | 349 s | 16.4 GB | 0 (1.6 GB) | warning | none |
| 32 | after, 1st | 350 s | 17.5 GB | 0 (7.2 GB) | normal | none |
| 32 | before, 2nd | 350 s | 17.5 GB | 0 (5.3 GB) | normal | none |
| 32 | after, 2nd | 350 s | 17.5 GB | 0 (4.5 GB) | normal | none |
| 40 | before, 1st | 357 s | 20.4 GB | 3.3 GB (1.6 GB) | warning | none |
| 40 | after, 1st | 356 s | 21.6 GB | 0 (6.4 GB) | warning | none |
| 40 | before, 2nd | 614 s | 21.7 GB | 0 (5.1 GB) | warning | 114 API calls (network; p99 141 s) |
| 40 | after, 2nd | 356 s | 20.2 GB | 0 (4.5 GB) | warning | none |
| 48 | before | 365 s | 24.2 GB | 2.8 GB (4.7 GB) | warning | none |
| 48 | after | 366 s | 24.2 GB | 2.3 GB (5.1 GB) | warning | none |

- **No change for race.** Peak VM footprint is the same within run-to-run noise at every N (about ±1 GB), and so are wall times. A race agent's VM reads little of `node_modules` (`tsc` on two files and `node --test`), so it had little to cache twice.
- **Largest clean race N: 32 before and after** on this busier Mac (40 on the quiet Mac of 2026-12-21). 32 was clean in 3 of 4 runs; its one warning was before, with no swap growth. 40 touched warning in all four. The differences in swap growth follow how much swap was already in use, not the build.
- **Where it helps:** sandboxes that read a lot of `node_modules`, like a full `next build` of a big app, a bundler, or a test run that loads most packages. There the second copy could reach the size of what was read.

### What clean-room grading costs a race (measured 2026-12-30, M4 on battery)

A race of 8 whose agents and test run `true`, ae572e6 (the test ran in the agent's own sandbox) against the build that grades on a clean copy, alternating, medians of 5 rounds, sandboxes kept (`bench/grade_cost.py`, results in `bench/results/grade-cost-2026-12-30/`). The step is from the agent's end to its test's end, in a race of 1. Disk is the change in the volume's free space, so other programs' writes are in it (single rounds came out negative).

| Base | race of 8, before | after | step, before | after | disk, before | after |
|---|---:|---:|---:|---:|---:|---:|
| one file | 1.41 s | 1.89 s | 0.02 s | 0.10 s | 2 MB | 2 MB |
| bench repo (5 tracked files, `node_modules` image) | 1.50 s | 1.95 s | 0.03 s | 0.10 s | 4 MB | 4 MB |
| 5,000 files | 25.2 s | 17.0 s | 0.02 s | 1.26 s | 33 MB | 61 MB |

- **On a small base it adds about 0.45 s.** About 0.2 s of that was one more diff and two more clones per racer; the rest came with running git over a VM's files in a macOS sandbox, in more steps than before (`before-git-sandbox.jsonl` has the same table without it: 1.71, 1.74 and 15.0 s). `create` pays for it too: 150 ms before, 166 ms after on the 5,000-file base (p50 of 20, alternating).
- **On 5,000 files it first took the race to 47.1 s** (`5000-files-before-alternates.jsonl`; its step times are too high, because the sandboxes of the race before were still being deleted). Every diff started from an empty git repository, so `git add` wrote all 5,000 files into it as objects: 2.0 s, against 0.3 s when they are there already. The diff's repository now borrows the objects `create` keeps in `~/.forkd/git`. The report's own diffs had the same cost, so the race is faster than before grading.
- **What's left is hashing.** Both trees are read in full for each diff. Trusting file times instead would skip it, but an agent can set a file's times and hide a change.

### What the disk watch costs (measured 2026-12-30, M4 on battery)

6e65907 (no watch) against 1d4fe8d (free space checked 4 times a second, a count of each sandbox when its VM starts and whenever 256 MB went), taking turns. The race is 8 agents and a test that run `true` (`bench/grade_cost.py`, medians of 5 rounds). `create` is `bench/run.py --create` on the bench repo, 5 rounds of 8 each, medians of the rounds. Results: `bench/results/disk-watch-2026-12-30/`.

| | before | after |
|---|---:|---:|
| race of 8, one file | 1.92 s | 1.90 s |
| race of 8, bench repo | 1.96 s | 1.99 s |
| race of 8, 5,000 files | 16.7 s | 17.0 s |
| agent's end to test's end, 5,000 files | 1.22 s | 1.21 s |
| later creates | 45.2 ms | 45.0 ms |
| first create, with its `npm ci` | 18.8 s | 18.7 s |

- **No difference you can see.** The 5,000-file rounds overlap (15.9-17.0 s before, 15.6-17.3 s after). `create` runs no VM, so there was nothing for the watch to add; the first one's time is the registry's.
- **A count** took 57 ms for 18,000 files with a warm cache and 283 ms the first time, on a thread of its own, plus 1.4 ms to look through the VM processes' open files. It runs while something writes, so it competes with that writer and not with an idle sandbox.
- **Not measured:** a race whose agents write enough to be counted over and over.

### `reset()` in the Python API (measured 2026-12-30, M4 on battery)

`bench/gym_reset.py`: 20 resets each with and without `setup`, taking turns, on a daemon with 4 warm VMs. Every episode had run one command, so a reset also removes a sandbox whose VM is up. 0.5 s of sleep before each reset. Results: `bench/results/gym-reset-2026-12-30/`.

| Repo | setup | reset p50 | p95 | first step after it, p50 |
|---|---|---:|---:|---:|
| one file | no | 92 ms | 95 ms | 17 ms |
| one file | yes | 48 ms | 50 ms | 25 ms |
| bench repo | no | 94 ms | 97 ms | 21 ms |
| bench repo | yes | 47 ms | 51 ms | 29 ms |

- **Where it goes**, each command alone and back to back (15 runs, medians): `rm` with a VM up 12 ms, `fork` of a checkpoint 9 ms, `create` 62 ms. That is 21 ms with setup and 74 ms without; that the rest comes from the idle half second (slower process starts, as in the latency section) is a guess.
- **`create` is slower than `fork`** because it checks the base for changes with git; a checkpoint can't have changed.
- **The 10 ms target isn't met.** Two `forkd` processes that each load the Objective-C core take about that on their own. One command that does both, or a daemon that does it, would be the next thing to try.

### Episodes per hour against Docker (measured 2027-01-01, M4 on AC power)

`bench/env_throughput.py`, no model: each episode is a fresh environment for the cel-js task, its reference fix in four commands, then the task's test for the reward. Three rounds, every level on every side in each round, the order flipped each round; 16 to 128 episodes a job after a warm-up, 2,160 timed in all, every one with reward 1. Peak memory comes from a fourth round that isn't timed. Docker Desktop 28.0.4 (VM: 10 CPUs, 8 GB), with the same root image, commands and limits (2 CPUs, 1 GB, no network). Median [range] of the rounds, p50 over all episodes. Results: `bench/results/env-throughput-2027-01-01b/`.

- **Docker**: one fresh container per episode. The reward runs the test in that container, where the agent worked, after putting the protected test file back.
- **Docker, clean grade**: the reward applies the diff in a second fresh container and runs the test there, which is closer to what forkd's reward does.

| Concurrent | Side | Episodes/hour | reset p50 | 4 steps p50 | reward p50 | Peak VM memory |
|---|---|---:|---:|---:|---:|---:|
| 1 | forkd | 5,102 [4,894-5,187] | 79 ms | 0.20 s | 0.41 s | 0.9 GB |
| 1 | Docker | **6,329** [6,272-6,515] | 166 ms | 0.27 s | 0.12 s | 2.7 GB |
| 1 | Docker, clean grade | 4,954 [4,912-4,990] | 181 ms | 0.27 s | 0.27 s | 2.7 GB |
| 4 | forkd | 12,315 [11,757-12,358] | 143 ms | 0.37 s | 0.63 s | 2.0 GB |
| 4 | Docker | **17,391** [17,343-17,619] | 324 ms | 0.32 s | 0.15 s | 2.7 GB |
| 4 | Docker, clean grade | 11,357 [11,243-11,593] | 402 ms | 0.33 s | 0.48 s | 2.7 GB |
| 8 | forkd | 12,840 [11,382-13,523] | 178 ms | 0.80 s | 1.15 s | 2.4 GB |
| 8 | Docker | **20,138** [19,678-20,330] | 593 ms | 0.55 s | 0.26 s | 2.7 GB |
| 8 | Docker, clean grade | 12,276 [12,253-12,570] | 765 ms | 0.60 s | 0.90 s | 2.7 GB |
| 16 | forkd | 11,737 [10,845-12,200] | 221 ms | 2.08 s | 2.45 s | 1.6 GB |
| 16 | Docker | **18,446** [17,634-18,990] | 1,436 ms | 1.05 s | 0.57 s | 2.8 GB |
| 16 | Docker, clean grade | 11,690 [11,420-12,398] | 1,779 ms | 0.98 s | 1.89 s | 2.8 GB |

- **Docker with one container per episode is faster**: forkd does 19% fewer episodes an hour at 1 concurrent, 29% fewer at 4 and 36% fewer at 8 and 16. No ranges overlap.
- **The clean grade is most of that.** When Docker grades in a clean container too, the two are about level: forkd +3%, +8%, +5% and +0.4% at 1, 4, 8 and 16. Only at 4 do the ranges not overlap.
- **forkd's reset is faster at every level** (79-221 ms against 166-1,436 ms), and its reward is slower than either Docker's, since it boots a VM for the test.
- **These episodes are as short as they get**, under a second of work, so the sandbox is nearly all of the time. With a model in the loop an episode takes minutes and this difference disappears in it. The Terminal-Bench comparison, where forkd is ahead, goes through Harbor, whose Docker environment starts and stops with compose.
- **This table replaces a first run of the same day** (`bench/results/env-throughput-2027-01-01/`: forkd 5,033, 11,745, 11,271 and 11,094), which sampled memory during the timed rounds. The sampler uses the CPU that every side is short of. Memory now has a round of its own; in it, forkd was 3-14% slower than its medians here and Docker 0-12%. Sampled peaks are still a lower bound for forkd, with its many short-lived VMs.

### Why forkd's episodes per hour stop growing: the CPU (measured 2027-01-01, M4 on AC power)

The same benchmark with `FORKD_TRACE=1`, forkd only, 3 rounds: 5,195, 12,060, 13,219 and 13,000 episodes an hour at 1, 4, 8 and 16. Results: `bench/results/env-trace-2027-01-01/`.

**Where a `reward()` goes**, p50 of each part in ms (the parts' medians don't add up exactly):

| Part | 1 | 4 | 8 | 16 |
|---|---:|---:|---:|---:|
| start `forkd grade`, lock the sandbox, pause its VM | 8 | 10 | 14 | 15 |
| check that the start can be graded (git) | 57 | 76 | 113 | 116 |
| the agent's diff (git) | 106 | 146 | 214 | 222 |
| build `.grade`: clone | 12 | 18 | 25 | 25 |
| build `.grade`: apply the diff (git) | 24 | 36 | 51 | 54 |
| build `.test`: clone | 2 | 3 | 3 | 3 |
| wait for a VM from the pool | 0 | 0 | 0 | 475 |
| hand the VM over, mount the workspace | 0 | 0 | 1 | 1 |
| the test itself | 181 | 336 | 641 | 1,298 |
| start and end of the test's client | 6 | 9 | 9 | 9 |
| stop the VM | 4 | 5 | 6 | 6 |
| clean up | 2 | 3 | 4 | 4 |
| **total** | **404** | **643** | **1,150** | **2,221** |

**What the Mac was doing**, mean of the rounds:

| | 1 | 4 | 8 | 16 |
|---|---:|---:|---:|---:|
| CPU cores busy, of 10 (4 fast, 6 efficient) | 3.0 | 8.0 | 9.8 | 10.0 |
| of those: the VMs (a lower bound) | 0.9 | 3.4 | 4.9 | 5.3 |
| of those: forkd commands and their git | 0.5 | 1.4 | 1.8 | 1.9 |
| of those: the daemon | 0.01 | 0.06 | 0.07 | 0.08 |
| CPU seconds per episode | 2.1 | 2.4 | 2.7 | 2.8 |
| VMs booted per second | 2.9 | 6.8 | 7.3 | 7.2 |
| a pool VM's boot, p50 | 281 ms | 343 ms | 519 ms | 974 ms |
| share of the time the pool was empty | 0% | 9% | 60% | 89% |
| runs that had to wait for a VM | 0 of 32 | 0 of 64 | 61 of 128 | 229 of 256 |
| disk | 288 MB/s | 680 MB/s | 745 MB/s | 734 MB/s |

- **The cause is the Mac's CPU.** 4 episodes at once already keep 8 of 10 cores busy, and 8 use all of them. An episode costs 2.1 to 2.8 CPU seconds, so 10 cores can't do many more than 13,000 an hour. The test, the git steps and the boots all take longer together as the level goes up, which is what a shared CPU looks like.
- **The empty pool is a symptom.** Given 16 warm VMs instead of 4, in turns, 3 rounds, no run waited for a VM any more, and episodes per hour stayed the same: 13,182 against 12,894 at 8, and 12,752 against 13,113 at 16. The time moved from waiting into a slower test.
- **No global lock.** `create` waits 0.1 to 0.3 ms for the store lock, and `grade` doesn't take it.
- **No job limit.** Up to 11 grades ran their test at once at level 16. `race`'s test slots don't apply to `forkd grade`.
- **Git doesn't run one at a time.** Up to 7 grades were in their git steps at once.
- **Not the daemon's one main thread.** It used 0.08 of a core, and requests waited under 1 ms for it.
- **Not the disk, as far as this shows.** The same SSD read 8,950 MB/s in 156,000 pieces a second in a separate test, against 745 MB/s and 13,400 here. Part of that test may have come from memory, so it is an upper bound. With no CPU idle, little can have been waiting for the disk.
- **Nothing was changed.** The limit is the machine. What would raise the number is less CPU work per episode, and that is a separate piece of work: two VM boots per episode, and git reading the starting files twice in every grade.
- **Not attributed:** about a third of the CPU at 8 concurrent, which neither the VM processes, the daemon nor the commands account for. The kernel, launching processes, deleting files and the benchmark itself are in it, and so is each VM's last quarter second.

## Steps, in order

Each step: measure before, change one thing, measure after, record in README Benchmarks and LIMITS.md.

1. ~~**Measure the 40 ms.**~~ Done: `make bench-latency`, table above.
2. ~~**Keep a sandbox's VM alive between runs.**~~ Done: one VM per sandbox, stopped after 5 minutes idle (section above).
3. **Cut the per-run fixed costs the profile shows.** Warm-up is done (38 → 8.8 ms). The entropy device is done too (refill back to 0.32 s), and `forkd` is a plain C client (5.3 ms total). What's left is mostly launching any process at all (~3 ms with an idle CPU) and the guest's mount and exec (~1.6 ms); step 2 and step 4 go after those. Console printfs measured ~0.1 ms and are not a priority. Target: `forkd run -- true` under 5 ms.
4. ~~**Persistent connection for agents.**~~ Done for `forkd mcp`: 274 µs per call on a busy CPU, 3.1 ms after 0.3 s idle (target under 1 ms met only when busy). The gym API will need the same.
5. ~~**Clone once, not twice, in `create`.**~~ Done 2026-12-11: sandboxes from a base whose non-ignored tree is unchanged share one snapshot, checked with git through an index kept in the snapshot. 8 creates: 3.34 s → 2.31 s p50, interleaved (not halved: the first create still clones twice, and each create runs git five times, ~75 ms). Still 0.6 s slower than git worktree + one `clonefile()` (1.70 s), which clones just as often; only step 7 can change that.
6. ~~**Pre-cloned workspace pool.**~~ Dropped (decided 2026-11-25): step 7 makes the clone itself cheap, so hiding it behind a pool isn't needed.
7. ~~**Dependencies on a disk image instead of virtio-fs.**~~ Done 2026-12-12, as loop-mounted images rather than block devices (spike above): `node_modules` comes from a read-only ext4 image per lockfile hash, with an overlay whose upper is a per-sandbox 4 GB ext4 image, both loop-mounted in the guest from a second virtio-fs share swapped in at handoff. 8 agents created in 0.63 s vs 2.32 s before and 1.69 s for git worktree + one `clonefile()`; first commands done at 1.46 s vs 3.19 s and 1.93 s (10 interleaved rounds). Then the git check was cut to one pass (later creates 53 → 26 ms; 8 agents 0.60 → 0.33 s). Results and trade-offs: README Benchmarks.

Steps 1–4 make `run` fast. Steps 5–7 make `create`/`fork` fast. Full VM memory fork (M12) comes after these.

## Not doing

- Optimizing before step 1's numbers exist.
- Promising µs for `create` from a folder: a directory clone is per file, so only steps 6 and 7 get there.
