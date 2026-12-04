# Frame

**Question.** What changes make a Terminal-Bench oracle trial on forkd (Harbor, 10-task subset) faster than on Docker Desktop on this Mac, and by how much?

**Metric.** Primary: wall time of a verifier-shaped workload (`steps.sh`) plus forkd start/stop, per step, median of n rounds, lower is better. Steps are split by what they wait on (network, disk, CPU), so one change can be attributed to one step. Confirmation metric: Harbor p50 trial time and trials/hour on the 10-task subset.

**Guardrails.** All `make` test suites still pass (escape, image, mcp, proto); oracle still 10/10; isolation unchanged; durability trade-offs stated, never hidden.

**Success threshold** (decided before data). An idea "works" if it moves its target step by more than the baseline spread across rounds and doesn't regress any other step beyond spread. The overall question is "yes" if the stack of working ideas makes forkd's per-trial time lower than Docker's by more than the noise of the Harbor confirmation run.

**Budget.** ~10–12 experiments, each a few minutes; one Harbor confirmation run at the end.

**Assumptions.** Same image (`regex-log`, ubuntu:24.04) for both sides; Docker gets `--cpus 1 -m 2g`, forkd `--cpus 1 --memory 2048` (what the task asks for). Network steps share the same upstream and drift together, so variants are interleaved within each round. Experimental knobs live behind environment variables on branch `research/trial-speed`; none ship as-is.

# Baseline

(see E1)

# Approach queue

| # | approach | hypothesis | cheapest test | cost | prior | status |
|---|---|---|---|---|---|---|
| A1 | VZ disk sync mode `fsync` | each guest flush is a full flush to the SSD (`F_FULLFSYNC`, ~9 ms); plain `fsync` is cheaper, unpack drops ~3 s | env knob in `makeVMConfig`, bench | 20 min | high | |
| A2 | VZ sync mode `none` (upper bound) | removes host flushes entirely; bounds what any flush fix can gain | same knob | 5 min | high (as a bound) | |
| A3 | VZ caching mode (`cached`/`uncached`) | host page-cache behaviour changes write cost | env knob | 10 min | low | |
| A4 | NVMe controller instead of virtio-blk | different flush path in VZ | env knob, `VZNVMExpressControllerDeviceConfiguration` | 15 min | low | |
| A5 | drop `init`'s `sync()` after each command | costs on write-heavy commands; daemon stops VMs hard | kernel cmdline flag read by init | 15 min | medium (small effect) | |
| A6 | guest ext4 `nobarrier` / `commit=` | guest stops issuing flushes, same as A2 from inside | init mount option | 15 min | medium | |
| A7 | forkd caching proxy for plain HTTP (apt) | removes repeated apt downloads across trials; network steps are most of the verifier | upper bound from baseline numbers first | design only | medium | |
| A8 | concurrency: 4 trials at once | Docker shares one 8 GB VM; forkd scales per VM | 4 parallel rounds of each | 15 min | medium | |
| A9 | dumb baseline: nothing but start/stop | how much of the gap is fixed cost at all | from E1 numbers | 0 | — | |

# Experiments

# Reflections

## E1 - Baseline and noise floor
Hypothesis: forkd loses on disk steps only; network steps equal within noise.
Change: none (Docker `--cpus 1 -m 2g` vs forkd `--cpus 1 --memory 2048`, regex-log image, daemon, fresh sandbox per round).
Prediction: unpack ~5 s vs ~1.2 s; fsync probe ~1.8 s vs ~0.07 s; network about equal.
Command: `python3 -I bench.py 3 docker forkd:base` (branch research/trial-speed, knobs unset = main's behaviour).
Result (median [min-max], n=3, ms): apt update 5493 [3312-6224] vs 3963 [3286-29636]; apt download 4063 [1874-22352] vs 2010 [1795-3065]; **unpack 1533 [1467-1568] vs 5349 [5213-5604]**; **fsync x200 78 [69-94] vs 1614 [1601-1647]**; sha256 300 MB 174 vs 200; uv install 1114 vs 1342; uv python 1209 vs 1336; uvx pytest 838 vs 1028; forkd start 336 [266-386], stop 26.
Verdict: supported.
Learned: disk steps are tight (spread <10%) and 3.5x / 20x worse on forkd. Network steps have 5-10x outliers on both sides from the mirror, so they can't judge small changes; judge disk ideas on disk steps. uv steps are ~0.1-0.2 s slower on forkd (inside network spread; watch it).

## E2 - VZ disk sync mode (A1, A2)
Hypothesis: the default `VZDiskImageSynchronizationModeFull` makes each guest flush an `F_FULLFSYNC` on the host; `fsync` mode removes most of the unpack gap; `none` bounds it.
Change: `FORKD_DISK_SYNC=fsync|none` on the daemon (one knob), base re-run interleaved.
Prediction: unpack 5.3 s -> ~2 s with fsync, ~1.5 s with none; probe 1.6 s -> <0.2 s.
Command: `python3 -I bench.py 3 forkd:base2 forkd:fsync:FORKD_DISK_SYNC=fsync forkd:none:FORKD_DISK_SYNC=none`
Result (median [min-max], n=3, ms; base / fsync / none): unpack 5945 [5187-6210] / **1688 [1671-2666]** / 1862 [1841-2529]; probe 1615 [1512-1715] / **50 [47-67]** / 65 [48-66]; CPU and uv steps unchanged within spread; start 352 / 260 / 257.
Guardrails: not yet run (E-final).
Verdict: supported, larger than predicted. Docker reference from E1: unpack 1533, probe 78.
Learned: the whole disk gap is the full flush. `none` gains nothing over `fsync`, so the safer of the two is the right choice: flushes still reach the drive, only the drive's own write cache isn't forced. Ablation is base2 itself (knob off -> gap back).
Follow-ups: does anything on top of fsync help (E3)? Is init's per-command sync() still costing (E4)?

## E3 - Caching mode and NVMe, on top of fsync (A3, A4)
Hypothesis: host caching mode or an NVMe controller changes write cost further.
Change: `FORKD_DISK_CACHE=cached|uncached`, `FORKD_DISK_NVME=1`, each with `FORKD_DISK_SYNC=fsync`.
Prediction: small or no effect (fsync already near Docker).
Result (median [min-max], n=3, ms; fsync / +cached / +uncached): unpack 1297 [1262-2290] / 1177 [1175-2205] / 1241 [1231-1242]; probe 47 / 51 / 47. NVMe: no step output at all.
Verdict: A3 inconclusive (inside spread; drop). A4 **invalid**: init mounts `/dev/vda` and the initrd has no NVMe driver, so the VM came up without the task disk and `bash` was missing. Not a test of the idea. Not pursued: fsync already reaches Docker's disk numbers, so NVMe's headroom is at most the remaining ~0.1 s.
Learned: same config (fsync) measured 1688 in E2 and 1297 here: run-to-run drift ~25% even on disk steps. From now on keep a Docker reference in the same run.

## E4 - init's per-command sync() and ext4 nobarrier, on top of fsync (A5, A6)
Hypothesis: with fsync mode the guest-side flushes are cheap, so neither matters at step level.
Change: kernel cmdline `forkd.nosync` (init skips sync() after commands) or `forkd.nobarrier` (root mounted nobarrier), each with fsync. Docker in the same rounds.
Prediction: no effect beyond spread.
Result (median, n=3, ms; Docker n=6 incl. E1 / fsync / +nosync / +nobarrier): unpack 1366 [1197-1568] / 1247 / 1254 / 1207; probe 73 / 48 / 46 / 40.
Verdict: refuted as speedups (inside spread). nobarrier's mount option was not separately verified to apply; irrelevant given no effect.
Learned: **with fsync mode forkd's disk steps match or beat Docker's** (unpack 1.25 vs 1.37 s, probe 48 vs 73 ms). Keep init's sync() (safety, no measurable cost). New consistent gap seen in E1 and E4: HTTPS-heavy uv steps are 0.2-0.25 s slower on forkd (uv install 1326 vs 1098, uvx pytest 1048 vs 801). Hypothesis: fixed per-connection cost in forkd's proxy path (guest relay fork, vsock, host getaddrinfo + connect).

## E5 - Per-connection HTTPS cost
Hypothesis: the 0.2-0.25 s uv gap is a fixed cost per new HTTPS connection in forkd's proxy path.
Change: workload only (`steps_net.sh`: 20 fresh `curl https://pypi.org/simple/pytest/`, one handshake breakdown, one 20 MB download), fsync forkd vs Docker, n=5.
Prediction: +20-50 ms per connection on forkd, throughput equal.
Result (median [min-max], n=5, ms; Docker / forkd): 20 fresh 2263 [1980-2665] / 3995 [3876-4342] (+87 ms/conn); tls 43 / 75; first byte 58 / 108; 20 MB 76 / 121 (noisy).
Verdict: supported, larger than predicted.
Learned: not DNS or IPv6: on the Mac, getaddrinfo + connect to pypi.org is 1.5 + 16 ms with AF_UNSPEC and 0.6 + 16 ms with AF_INET (first family AF_INET either way). Next suspect: Nagle + delayed ACK on a proxy socket (TLS handshakes are several small writes; curl sets TCP_NODELAY on its own socket in Docker). No TCP_NODELAY anywhere in forkd.m or init.c.

## E6 - TCP_NODELAY, host upstream vs guest relay
Hypothesis: Nagle on one of the proxy's TCP sockets adds ~40 ms per handshake.
Change: `FORKD_NODELAY=1` (host: upstream socket) and kernel cmdline `forkd.nodelay` (guest: relay's accepted loopback socket from curl). Two variants: host only; host + guest.
Prediction: ~40 ms less per connection.
Result (median, n=5, ms; fsync / +host / +host+guest; Docker same rounds): 20 fresh 4074 / 3824 / **2119** (Docker 2127); tls 82 / 84 / **38** (Docker 40); first byte 113 / 104 / **57** (Docker 56).
Verdict: supported for the guest socket; host alone inside spread.
Learned: the stall is on the guest's loopback socket between curl and init's relay. Needs the guest-only ablation (E7).

## E7 - Guest-only TCP_NODELAY ablation; full workload with fsync + guest nodelay
Hypothesis: the guest socket alone explains E6; with both fixes forkd matches Docker on every step.
Change: (a) `forkd.nodelay` without `FORKD_NODELAY`; (b) full `steps.sh`, Docker vs fsync + `forkd.nodelay`, same rounds.
Prediction: (a) ~2.1 s for 20 fresh; (b) every step within spread of Docker.
Result (median, n=3, ms): (a) 20 fresh 2244 [2038-2390], tls 39. (b) Docker / forkd: apt update 5279-5606 / 3053; apt download ~3192 / 1785; unpack ~1186 / 1210; probe ~73 / 47; sha256 ~147 / 181; uv install ~1305 / 1144; uv python ~1255 / 1110; uvx pytest ~723 / 856; forkd start 256, stop 22.
Verdict: (a) supported: the guest socket is the whole effect. (b) supported, and forkd is faster than Docker on apt.
Learned: Docker's apt network steps are consistently slower than forkd's (E1 and E7), plausibly Docker Desktop's userspace network path; not investigated. sha256 is ~20% slower on forkd (181 vs 147, n=3; E1 had 200 vs 174): a small CPU gap worth one look.

# Reflections
## After E7
Beliefs updated: the forkd-vs-Docker gap was two plain configuration defaults, not architecture: VZ's full-sync disk mode (~9 ms per guest flush) and Nagle on the guest relay socket (~40-90 ms per new connection). With both changed, the verifier-shaped workload is ~9.4 s on forkd vs ~13.9 s on Docker in the same rounds, plus fixed cost ~0.28 s vs ~2.5 s.
Surprises: Docker's apt is slower than forkd's; host-side TCP_NODELAY did nothing.
New approaches: A8 concurrency now matters most for trials/hour (Harbor runs 4-16 at once). A7 (caching plain HTTP in forkd's proxy) has the largest remaining headroom: apt update + download are ~4.8 s of forkd's ~9.4 s. CPU: sha256 gap (A10, cheap look). Confirmation: Harbor oracle with both fixes, interleaved with Docker.
Re-ranked queue: E8 concurrency (A8) > Harbor confirmation > A10 CPU look > A7 (design, estimate only).

## E8 - Concurrency: 4 trials at once (A8)
Hypothesis: Docker degrades more under 4 concurrent trials (one shared 10-CPU / 8 GB VM) than forkd (one VM per trial).
Change: `BENCH_PARALLEL=4` (4 containers or 4 sandboxes on one daemon start together), 2 rounds, alternating Docker / forkd (fsync + nodelay).
Prediction: forkd batch wall clock 10-20% lower.
Result (median [min-max], n=8 trials, ms; Docker / forkd): batch wall 13,631 and 17,804 / 14,705 and 15,011 (n=2 batches each); apt update 4498 / 4027; unpack 1626 / 1654; probe 144 / 70; sha256 194 / 188; uv install 1288 [899-2934] / 1780 [1027-3987]; uv python 1122 [1034-1983] / 1596 [951-3316]; uvx pytest 786 / 818; forkd start 349, stop 31.
Verdict: inconclusive (2 batches; inside spread).
Learned: at 4 concurrent nothing saturates Docker's VM. forkd's large HTTPS downloads look slower under concurrency (medians +40-50%, huge spread): possible relay throughput limit (one thread per connection, 16 KB buffers, guest relay forks) or just network noise. Needs a throughput test under load.

## E9 - Concurrency: 8 trials at once (A8)
Hypothesis: at 8 concurrent Docker's shared VM starts to saturate; forkd's batch wall clock is lower.
Change: `BENCH_PARALLEL=8`, 2 rounds, Docker / forkd (fsync + nodelay).
Prediction: forkd batch wall 15-25% lower.
Result (median [min-max], n=16 trials, ms; Docker / forkd): batch wall 20,194 and 30,161 / **47,514 and 51,284**; but per-step medians favour forkd: apt update 7472 / 7940 [7554-**44023**]; apt download 2700 / 2287; unpack 2386 / 2177; probe 174 / 112; sha256 240 / 213; uv install 2264 / 1745; uv python 1998 / 1512; uvx 971 / 871; forkd start 491, stop 32.
Verdict: refuted for this run: forkd's batches were twice as long.
Learned: the batch time is set by its slowest trial. 4 of 16 forkd trials had `apt-get update` at 27.6-44.0 s against 7.5-8 s for the rest; Docker's slowest was 11.2 s. The ~30 s excess matches the keep-alive relay's 30 s drain after a refused request, which would explain it if requests were refused. Network logs were deleted with the sandboxes; can't check.

## E9b - Reproduce the apt tail, logs kept
Change: 8 sandboxes created one by one, then 8 concurrent `apt-get update`, network.log kept.
Result: 7.1-12.7 s, no `blocked` lines, one plain-HTTP connection per sandbox. (Harness mistake: the shell's `wait` also waited on the daemon; stopped by hand, no data lost.)
Verdict: not reproduced.

## E10 - Rerun E9 exactly, network logs copied before rm
Change: bench copies each sandbox's network.log to /tmp/fr-logs before `rm`; same as E9 otherwise (forkd first this time).
Result (ms): forkd batches 23,157 and 21,982, all apt updates 4,942-7,353; Docker batches 21,957 and 23,569. No `blocked` lines; at most 2 plain-HTTP connections per sandbox.
Verdict: E9's tail not reproduced (0 of 16 trials, after 4 of 16 in E9). Cause unknown. Candidates: mirror throttling a burst (Docker also had an 11 s update and a 16 s download in E9), or a proxy path the logs would show; the refused-request theory is unsupported by E9b and E10 (no refusals).
Learned: at 4 and 8 concurrent, this workload doesn't separate forkd and Docker (batches within ~5%). Caveat: `docker run` here skips Harbor's `docker compose` start/stop, which grew to ~3.8 s + 2.2 s per trial at 16 concurrent in step 2; that overhead is not in E8-E10.

# Reflections
## After E10
Beliefs: the two config fixes make forkd equal or better per step, solo and under load. Concurrency gives no extra win on this workload at 4-8; the remaining structural win is Harbor's own Docker overhead (compose up/down), which only a Harbor run measures. Open risk: E9's unexplained 30-40 s apt tail.
Next: Harbor confirmation with both fixes, interleaved with Docker `init: true`, at -n 1 and -n 4; watch for the tail in network logs.

## Correction - referee pass (independent subagent, read-only, re-derived medians from results.tsv by row range)
Corrects E4, E7, E9 and the "After E7" reflection; earlier entries left as written.
- E4: the Docker unpack figure (1366) pooled E1 and E4. Same-rounds Docker in E4 is 1229 vs forkd fsync 1247; E7b 1186 vs 1210. **Unpack is equal, not faster.** Only the O_DSYNC probe is faster (47-48 vs 72-73 ms).
- E4 `forkd.nosync`: **untested, not refuted.** init's sync() runs once after the whole `steps.sh` exits, outside every timed step. (The referee also could not confirm E4's initrd had the flags; it did: the first `build-guest.sh` run, before E1, built them in, and its log was overwritten by the E6 rebuild. Irrelevant given the design flaw.)
- E5/E6: per-connection gap is +85-100 ms (E6 is +97), not +50-90.
- E7b: Docker per-round totals 13,205 / 13,210 / 13,434 ms (not ~13.9 s); forkd 11,808 / 9,201 / 9,321. **The lead is apt networking**: apt update + download is ~8.5-9.0 s on Docker vs ~4.8-7.1 s on forkd; all other steps sum to 4,689 vs 4,548 (equal). forkd's apt advantage predates both fixes (E1: 3,963 + 2,010 vs 5,493 + 4,063). Images checked identical (empty apt lists, same sources); order effect ruled out (forkd-only runs in E2/E3 had apt update 3.2-4.2 s). uvx pytest still 856 vs 723 (+18%, n=3) on forkd.
- "Fixed cost 0.28 vs 2.5 s" is not from this harness: `docker run` start/stop were never timed. The 2.5 s is Harbor's compose overhead from step 2.
- E9: **5** of 16 forkd trials had the apt tail (44.0, 27.6, 40.6, 36.3, 35.8 s), none of 16 Docker trials (worst 11.2 s). 5/16 vs 0/16 in E10 is a real difference (Fisher p ~ 0.04). A forkd-side cause is **not** ruled out: the ~30 s excess matches the keep-alive relay's 30 s drain (forkd.m:971), and the non-refused path waits without limit.
- Confirmation script gives Docker `--force-build` (a cached compose build, as in step 2) and runs it after forkd in each pair; read only, not measured.
Revised claims: (1) fsync mode brings disk to parity (unpack equal, flush probe faster); `none` no further gain at n=3. (2) guest relay TCP_NODELAY removes a +85-100 ms per-connection HTTPS cost in the curl microbenchmark. (3) With both, non-apt steps are at parity; forkd's overall lead in this workload is its faster apt path, which depends on Docker Desktop's network and the mirror. (4) Concurrency: 4 concurrent indistinguishable (n=2 batches); 8 concurrent, one run equal, one run 2x worse on forkd because of an unexplained forkd-only apt tail.

## Shipped
Both fixes landed on main as plain code, no knobs (`be3588e`): fsync sync mode for a sandbox's own root disk, TCP_NODELAY on the guest relay's accepted socket. Checked on main's build: 200 synced writes 48 ms (was 1,614), 20 fresh HTTPS 1,769 ms (was ~4,000; Docker ~2,100-2,300). All suites pass (proto, image 32/32, escape 35/35, mcp 9/9).

## T1 - Hunt the apt tail, debug logs kept (main's binary)
Hypothesis: the E9 tail is forkd's keep-alive relay (30 s drain or unbounded wait), visible as refused requests or a stall in apt's HTTP debug log.
Change: `steps_tail.sh` (apt-get update with `Debug::Acquire::http`, every line timestamped, saved in the workspace), `BENCH_PARALLEL=8`, 4 rounds, network/console/apt logs kept in ~/forkd-bench/tail-logs.
Prediction: tail recurs in some trials; logs show a refused request then a ~30 s gap.
Result: 30 timings (2 batches lost a result line; not investigated): 5.3-8.4 s for 27, then 10.7, 19.9, 24.8 s. The two slow ones (r17, r18) have one gap each, 11.4 s and 17.2 s, both during the 19 MB `noble/universe` Packages download; network.log shows 2 allowed connections each and no blocked lines.
Verdict: refuted: no refusal, no drain. The tail is one slow download.

## T2 - Is it the mirror or forkd's relay? (8 concurrent downloads of the same 19 MB file)
Change: `par_download.py 3`: 8 simultaneous downloads of `.../noble/universe/binary-arm64/Packages.xz` from the Mac (curl), from 8 Docker containers (python urllib) and from 8 forkd sandboxes (curl through the proxy), interleaved.
Prediction: if forkd's relay, slow streams on forkd only; if the mirror, on all three.
Result (seconds per stream, sorted): Mac 3.1-5.3 / 3.2-11.9 / 2.7-3.2; Docker 2.8-8.4 / 3.6-10.2 / 2.8-4.4; forkd 3.0-8.5 / 2.2-2.5 / 2.4-2.8.
Verdict: supported for the mirror: slow streams happen everywhere, including on the Mac with no sandbox at all; forkd's relay carried 8 streams at full speed.
Learned: the E9 tail was mirror variance landing on forkd's trials in that run. Not a forkd defect. For step 5 this is noise that hits both sides, so it needs repetitions, not a fix.
