# What makes Terminal-Bench trials on forkd faster than on Docker?

## Answer

Two configuration defaults were the whole reason forkd lost to Docker on per-trial work, and changing them makes forkd faster than Harbor's Docker environment on the 10-task oracle subset: **198 vs 131 trials/hour at 1 concurrent and 469 vs 392 at 4** (p50 trial 12.1 vs 20.5 s and 12.2 vs 18.2 s), 10/10 passing on both sides. Before the changes forkd did 87 and 213 trials/hour on the same subset. The two changes:

1. **Disk sync mode `fsync`** for a sandbox's own root disk (Apple's default `full` turns every guest flush into a full flush to the SSD, ~9 ms each). Brings disk-bound steps to parity with Docker.
2. **`TCP_NODELAY` on the guest relay socket** between a program and forkd's proxy inside the VM. Removes an ~85-100 ms stall on every new HTTPS connection.

The dependable part of forkd's lead is its fixed cost: start + stop ~0.3 s vs Docker's ~2.6 s per trial, the same on every task. The rest of the lead in the confirmation run comes from network-heavy steps (apt), which went faster through forkd's proxy than through Docker Desktop's network in every run here but are noisy. The confirmation is n=1 job per configuration, forkd always first in each pair. One open risk: an unexplained forkd-only `apt-get update` stall (30-40 s) hit 5 of 16 trials in one 8-concurrent run and 0 of 16 in a rerun.

Recommendation: ship (1) and (2) now; investigate the tail before making any concurrency claim; then run step 5 as planned.

Evidence level: numerical evidence (measured, repeated where stated, independent referee pass applied).

## Results

Harness: `steps.sh` (verifier-shaped steps split by network / disk / CPU) in the `regex-log` image, forkd (`--cpus 1 --memory 2048`, daemon, fresh sandbox per round) vs Docker (`--cpus 1 -m 2g`), interleaved. ms, median [range], n per row. Docker numbers are from the same rounds unless noted.

| # | change | key metric | Docker | forkd before | forkd after | verdict |
|---|---|---|---|---|---|---|
| E1 | baseline | apt unpack / 200 synced writes | 1533 / 78 (n=3) | 5349 / 1614 | — | gap is disk |
| E2 | sync mode `fsync` | unpack / synced writes | (E4: 1229 / 72) | 5945 / 1615 | **1688 / 50** (n=3) | supported |
| E2 | sync mode `none` | unpack / synced writes | | | 1862 / 65 | no gain over fsync |
| E3 | caching cached / uncached | unpack | | 1297 (fsync) | 1177 / 1241 | inconclusive (inside spread) |
| E3 | NVMe controller | — | | | no output | invalid (guest has no NVMe driver, didn't boot the task disk) |
| E4 | `nobarrier` on top of fsync | unpack | 1229 | 1247 | 1207 | refuted (inside spread) |
| E4 | skip init's per-command `sync()` | — | | | | untested (sync falls outside every timed step) |
| E5 | — | 20 fresh HTTPS connections | 2263 (n=5) | 3995 | — | +87 ms per connection |
| E6 | host upstream `TCP_NODELAY` | 20 fresh | 2127 | 4074 | 3824 | inside spread |
| E6 | + guest relay `TCP_NODELAY` | 20 fresh / TLS done | 2127 / 40 | 4074 / 82 | **2119 / 38** (n=5) | supported |
| E7 | guest `TCP_NODELAY` only | 20 fresh | | | 2244 (n=3) | supported (ablation) |
| E7 | both fixes, whole workload | per-round total | 13,205-13,434 | — | 9,201-11,808 (n=3) | non-apt steps equal (4,689 vs 4,548); lead is apt |
| E8 | 4 concurrent | batch wall | 13,631 / 17,804 | — | 14,705 / 15,011 | inconclusive (n=2) |
| E9 | 8 concurrent | batch wall | 20,194 / 30,161 | — | **47,514 / 51,284** | forkd worse: apt tail in 5/16 trials |
| E10 | 8 concurrent, rerun | batch wall | 21,957 / 23,569 | — | 21,982 / 23,157 | equal; tail 0/16 |
| C | Harbor oracle, `-n 1` | trials/hour, p50 trial | 131, 20.5 s | 87, 33.0 s (step 4) | **198, 12.1 s** | 10/10 both |
| C | Harbor oracle, `-n 4` | trials/hour, p50 trial | 392, 18.2 s | 213, 35.7 s (step 4) | **469, 12.2 s** | 10/10 both |

## What worked and why

- **fsync sync mode.** `VZDiskImageStorageDeviceAttachment` defaults to `VZDiskImageSynchronizationModeFull`: a guest flush becomes a full flush to the drive's stable storage, ~8 ms each here (200 synced 4 KB writes: 1.6 s). `apt`/`dpkg` flush after every package, so unpacking curl spent ~4 s waiting. `fsync` mode issues a plain `fsync` (data reaches the drive, its write cache isn't forced): 200 synced writes in ~50 ms, unpack equal to Docker. `none` gave nothing more, so there is no reason to go further. Ablation: knob off in the same run brings the gap back (E2 base2). Trade-off: a power cut or kernel panic on the Mac can lose the last writes to a sandbox's root disk; the workspace is on the Mac's own filesystem and unaffected.
- **Guest relay `TCP_NODELAY`.** Inside the VM, programs reach forkd's proxy through `init`'s relay on 127.0.0.1:3128. Without `TCP_NODELAY` on the relay's socket, a small write waits for the previous one's ACK, and a TLS handshake is several small writes: ~40-50 ms lost per handshake, ~85-100 ms per fresh request. With it, 20 fresh HTTPS requests take the same time as in Docker. The host-side socket made no difference (E6); the guest side alone is the whole effect (E7a).

## What didn't work and why

- Sync mode `none`: no gain over `fsync` (flush cost is already gone).
- Caching modes: inside run-to-run spread.
- `nobarrier`: inside spread once fsync is on.
- Host-side `TCP_NODELAY`: inside spread; the stall is in the guest.
- NVMe: not a test of the idea (invalid); low value now that virtio-blk with fsync matches Docker.
- Skipping `init`'s per-command `sync()`: untested by this harness (the sync falls outside every timed step). Earlier measurement (step 3): free for commands that write nothing, +31 ms p50 after 50 MB.

## Threats to validity

- Confirmation is one Harbor job per configuration and concurrency, forkd always first; network-heavy steps vary 2-10x between runs (e.g. Docker's `code-from-image` verifier 22.8 s vs forkd's 5.7 s in the same pair).
- forkd's apt lead depends on Docker Desktop's network path and the Ubuntu mirror; it was there before the fixes (E1) and may not hold elsewhere.
- The forkd-only apt tail (E9: 5/16 trials at 27-44 s, Docker worst 11 s; E10: 0/16) is unexplained; a forkd-side cause (the keep-alive relay's 30 s drain, or its unbounded wait on the non-refused path) is not ruled out. Its network logs were deleted with the sandboxes.
- One task image (`regex-log`, Ubuntu) for the microbenchmarks; Debian-based images not measured separately (they were in the Harbor runs).
- Microbenchmark Docker numbers use `docker run`, not Harbor's compose; Docker's fixed cost comes from the Harbor runs only.
- One machine (M4, 32 GB, macOS 26.2, Docker Desktop 28.0.4).

## Reproduce

Branch `research/trial-speed` (worktree `../forkd-research`): experiment knobs `FORKD_DISK_SYNC`, `FORKD_DISK_CACHE`, `FORKD_DISK_NVME`, `FORKD_NODELAY`, `FORKD_CMDLINE` (guest flags `forkd.nosync`, `forkd.nobarrier`, `forkd.nodelay`). `make && ./build-guest.sh`, then in `research/trial-speed/`: `python3 -I bench.py 3 docker "forkd:best:FORKD_DISK_SYNC=fsync,FORKD_CMDLINE=forkd.nodelay"`, `BENCH_STEPS=steps_net.sh ...`, `BENCH_PARALLEL=8 ...`; `python3 -I summary.py`. Raw data `results.tsv`; Harbor confirmation `/tmp/fr-confirm.sh`, output `confirm.txt`, jobs `~/forkd-bench/jobs/20261204-*-research-*`.

## Next, ranked

1. **Ship fsync mode and guest `TCP_NODELAY`** (two small changes, no knobs; LIMITS.md note on durability). Cost: ~1 hour with tests. Proven above.
2. **Find the apt tail before any concurrency claim.** Timestamp each proxied request in network.log, keep logs, run 8 and 16 concurrent Harbor jobs until it recurs. Cost: ~2 hours. Without this, "faster at 8+ concurrent" can't be claimed.
3. **Step 5 as planned**, with the fixes: interleaved, 3+ jobs each, 1/4/8/16 concurrent, download-heavy tasks swapped out. Cost: ~3 hours of runs.
4. **Caching proxy for plain HTTP in forkd** (apt indexes and .debs served from a local cache across trials). Upper bound, estimated from E7 numbers (untested): apt update + download are ~4.8 s of forkd's ~9.4 s workload. Must be reported as a forkd feature Docker doesn't have; a fair comparison would also run Docker against a local apt cache. Cost: a day, plus security review.
5. **Small CPU gaps**: `uvx pytest` +18% and sha256 +20% on forkd (n=3, inside some ranges). Check guest kernel config / vCPU setup. Cost: an hour; expected gain <0.3 s per trial.
