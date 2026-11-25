# Making forkd fast

Goal: the operations an agent loop repeats (create, fork, run) cost microseconds to low milliseconds, not hundreds of milliseconds.

## Where the time goes today (measured 2026-11-24, M4)

| Operation | Now | Why |
|---|---|---|
| `create` (17,846-file repo) | ~350 ms | Two directory `clonefile()`s (snapshot + workspace). A directory clone costs per file: 18k files ≈ 120 ms each. |
| `fork -n 4` | 0.92 s | Same per-file clone, once per child. |
| `run` via warm pool, tiny command | ~40 ms | ~14 ms is starting the `forkd` process; the rest is unmeasured (daemon handover, virtio-fs share swap, guest mount, exec, console logging). |
| Each `run` | burns a whole VM | `finishVM` stops the VM after one command, so every run needs a freshly booted VM. |

Cloning one 1 GB disk image file took 2.4 ms against 121 ms for an 18k-file folder. Clone cost follows file count, not bytes.

## Steps, in order

Each step: measure before, change one thing, measure after, record in README Benchmarks and LIMITS.md.

1. **Measure the 40 ms.** Add microsecond timestamps at each hop (CLI start, daemon accept, handover, guest receives, exec, exit) and a `make bench-latency` that prints p50/p99 per phase over 200 runs. Nothing else gets optimized until this exists.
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
