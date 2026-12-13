#!/usr/bin/env python3
"""Where `next build` spends its time in a sandbox, against the Mac.

Usage: bench/nextbuild.py --where [--reps N]   (from the repo root; needs ./forkd built, guest/, the repo from make bench)
       bench/nextbuild.py --sizes [--reps N]   (next build in a default-layout sandbox at 1, 2, 4, 8 vCPUs x 512 MB, 1, 2,
                                               4 GB, rotating order)
       bench/nextbuild.py --parallel CPUSxMB[,CPUSxMB...] [--reps N]   (8 agents building at once: 8 sandboxes at each
                                               size and at the default size, and 8 git worktrees on the Mac; wall time
                                               until all 8 are done, and the forkd VMs' peak phys_footprint)
       bench/nextbuild.py --first OTHER_BIN_DIR [--reps N]   (first command, node requiring next, react-dom and
                                               typescript, with ./forkd and with the forkd in OTHER_BIN_DIR (e.g. one whose
                                               guest/initrd also warms node, or an older build): one agent alone and 8 at
                                               once, host wall and in-guest node time; and each idle pool VM's footprint)
       bench/nextbuild.py --repeat [--reps N]   (repeat commands in a kept VM against the Mac: node requiring next,
                                               react-dom and typescript; node -e 1; tsc --noEmit on the app; git status;
                                               git diff. One warm-up each, then N runs alternating Mac and sandbox; wall
                                               time from the host, as an agent waits for it)
       bench/nextbuild.py --libc NODE_DIR MUSL_IMG GLIBC_IMG [--reps N]   (the CPU gap split: next build, tsc and
                                               node -e 1 with the Mac's node, the Mac with the node in NODE_DIR/bin, the
                                               default guest, and --image sandboxes from MUSL_IMG and GLIBC_IMG with the
                                               project on their root disk; one discarded warm-up round; CPU from `times`)
       bench/nextbuild.py --roots OTHER_BIN_DIR [--reps N]   (./forkd against the forkd in OTHER_BIN_DIR, each with its
                                               own guest/: cold boot (run -- true, no daemon), repeat commands in a kept
                                               VM (node -e 1, node requiring next/react-dom/typescript, tsc), the first
                                               create of a new base (its image build), next build in a fresh sandbox,
                                               and 8 next builds at once; rotating order)
Each round, in rotating order, builds the benchmark repo once per variant, each in a fresh sandbox (no .next cache):
the default sandbox; .next on a tmpfs; .next on the sandbox's ext4 overlay disk; and the Mac, in a git worktree.
(A node_modules-on-virtio-fs variant was dropped once create refused bases with node_modules but no lockfile.) Reports wall, user and sys seconds
(user + sys over wall above 1 means more than one CPU busy) and the "Compiled successfully in" time next prints.
"""

import os
import re
import shutil
import statistics
import subprocess
import sys
import time

import run

BUILD = "NEXT_TELEMETRY_DISABLED=1 ./node_modules/.bin/next build"
TIMED = f"TIMEFORMAT='%R %U %S'; time ( {BUILD} > /tmp/build.log 2>&1 ) 2>&1; grep -o 'Compiled successfully in [0-9.]*m*s' /tmp/build.log"
HOME = os.path.join(run.BENCH, "nextbuild-home")
ENV = dict(os.environ, FORKD_HOME=HOME)

GUEST = {
    "sandbox, default": "",
    ".next on tmpfs": "mkdir -p .next && mount -t tmpfs tmpfs .next && ",
    ".next on the overlay disk": "mkdir -p .next /mnt/deps-own/next && mount --bind /mnt/deps-own/next .next && ",
}


def parse(out):
    lines = out.strip().splitlines()
    wall, user, sys_ = (float(x) for x in next(l for l in lines if re.fullmatch(r"[\d.]+ [\d.]+ [\d.]+", l)).split())
    m = re.search(r"Compiled successfully in ([\d.]+)(m?s)", out)
    compiled = (float(m.group(1)) / (1000 if m.group(2) == "ms" else 1)) if m else float("nan")
    return wall, user, sys_, compiled


def in_sandbox(variant, cpus=None, memory=None):
    args = [run.FORKD, "create", run.REPO, "--name", "nb"]
    if cpus:
        args += ["--cpus", str(cpus)]
    if memory:
        args += ["--memory", str(memory)]
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL, env=ENV)
    try:
        r = subprocess.run([run.FORKD, "run", "nb", "--", "bash", "-c", f"cd /workspace && {GUEST[variant]}{TIMED}"],
                           capture_output=True, text=True, env=ENV, timeout=600)
        if r.returncode != 0:
            sys.exit(f"{variant}: build failed:\n{r.stdout}{r.stderr}")
        return parse(r.stdout)
    finally:
        subprocess.run([run.FORKD, "rm", "nb"], stdout=subprocess.DEVNULL, env=ENV)


def on_mac():
    wt = os.path.join(run.BENCH, "wt", "nextbuild")
    shutil.rmtree(wt, ignore_errors=True)
    subprocess.run(["git", "-C", run.REPO, "worktree", "prune"], check=True)
    subprocess.run(["git", "-C", run.REPO, "worktree", "add", "-q", "--detach", wt], check=True)
    run.clonefile(os.path.join(run.REPO, "node_modules"), os.path.join(wt, "node_modules"))
    try:
        r = subprocess.run(["bash", "-c", TIMED], cwd=wt, capture_output=True, text=True, timeout=600)
        return parse(r.stdout)
    finally:
        shutil.rmtree(wt, ignore_errors=True)
        subprocess.run(["git", "-C", run.REPO, "worktree", "prune"], check=True)


def report(title, results):
    print(f"\n{title}, median of {len(next(iter(results.values())))} rounds\n")
    print("| Variant | wall s | user s | sys s | CPUs busy (user+sys / wall) | next's \"compiled in\" s |")
    print("|---|---:|---:|---:|---:|---:|")
    for name, rs in results.items():
        w, u, s_, c = (statistics.median(x) for x in zip(*rs))
        print(f"| {name} | {w:.2f} | {u:.2f} | {s_:.2f} | {(u + s_) / w:.2f} | {c:.2f} |")


def setup():
    run.setup()
    shutil.rmtree(HOME, ignore_errors=True)
    os.makedirs(HOME)
    # build the dependency image once, outside the timings
    subprocess.run([run.FORKD, "create", run.REPO, "--name", "anchor"], check=True, stdout=subprocess.DEVNULL, env=ENV)


def where(reps):
    setup()
    variants = list(GUEST) + ["Mac (git worktree + clonefile)"]
    results = {v: [] for v in variants}
    for i in range(reps):
        for v in variants[i % len(variants):] + variants[:i % len(variants)]:
            results[v].append(on_mac() if v.startswith("Mac") else in_sandbox(v))
            print(f"round {i + 1} {v}: {results[v][-1][0]:.2f} s wall", flush=True)
    report("next build, one agent, default sandbox unless noted", results)


CPUS = [1, 2, 4, 8]
MEMORY = [512, 1024, 2048, 4096]


def sizes(reps):
    setup()
    grid = [(c, m) for c in CPUS for m in MEMORY]
    results = {g: [] for g in grid}
    for i in range(reps):
        for c, m in grid[i % len(grid):] + grid[:i % len(grid)]:
            results[(c, m)].append(in_sandbox("sandbox, default", c, m))
            print(f"round {i + 1} {c} vCPU {m} MB: {results[(c, m)][-1][0]:.2f} s wall", flush=True)
    print(f"\nnext build, one agent, wall seconds, median of {reps} rounds (CPUs busy in brackets)\n")
    print("| vCPUs | " + " | ".join(f"{m} MB" for m in MEMORY) + " |")
    print("|---:|" + "---:|" * len(MEMORY))
    for c in CPUS:
        cells = []
        for m in MEMORY:
            w, u, s_, _ = (statistics.median(x) for x in zip(*results[(c, m)]))
            cells.append(f"{w:.2f} ({(u + s_) / w:.2f})")
        print(f"| {c} | " + " | ".join(cells) + " |")


def peak_footprint(stop, baseline, peak):
    while not stop.is_set():
        pids = [p for p in run.vm_processes() if p not in baseline]
        peak[0] = max(peak[0], sum(run.footprint_mb(p) for p in pids))
        time.sleep(0.5)


def eight_sandboxes(cpus, memory):
    import threading
    names = [f"p{i}" for i in range(run.AGENTS)]
    for n in names:
        args = [run.FORKD, "create", run.REPO, "--name", n] + (["--cpus", str(cpus), "--memory", str(memory)] if cpus else [])
        subprocess.run(args, check=True, stdout=subprocess.DEVNULL, env=ENV)
    baseline, peak, stop = set(run.vm_processes()), [0.0], threading.Event()
    sampler = threading.Thread(target=peak_footprint, args=(stop, baseline, peak))
    sampler.start()
    start = time.perf_counter()
    try:
        run.parallel(lambda n: subprocess.run([run.FORKD, "run", n, "--", "bash", "-c", f"cd /workspace && {BUILD} >/dev/null 2>&1"],
                                              env=ENV, timeout=900).returncode == 0, names)
        return time.perf_counter() - start, peak[0]
    finally:
        stop.set()
        sampler.join()
        subprocess.run([run.FORKD, "rm", *names], stdout=subprocess.DEVNULL, env=ENV)


def eight_worktrees(cpus=None):
    wts = [os.path.join(run.BENCH, "wt", f"nb{i}") for i in range(run.AGENTS)]
    for wt in wts:
        shutil.rmtree(wt, ignore_errors=True)
    subprocess.run(["git", "-C", run.REPO, "worktree", "prune"], check=True)
    for wt in wts:
        subprocess.run(["git", "-C", run.REPO, "worktree", "add", "-q", "--detach", wt], check=True)
        run.clonefile(os.path.join(run.REPO, "node_modules"), os.path.join(wt, "node_modules"))
        if cpus:
            # next sizes its build workers from the CPUs it sees (all 10 on the Mac, 2 in a sandbox); this caps them
            with open(os.path.join(wt, "next.config.js"), "w") as f:
                f.write(f"module.exports = {{ experimental: {{ cpus: {cpus} }} }};\n")
    start = time.perf_counter()
    try:
        run.parallel(lambda wt: subprocess.run(["bash", "-c", f"{BUILD} >/dev/null 2>&1"], cwd=wt, timeout=900).returncode == 0, wts)
        return time.perf_counter() - start, 0.0
    finally:
        for wt in wts:
            shutil.rmtree(wt, ignore_errors=True)
        subprocess.run(["git", "-C", run.REPO, "worktree", "prune"], check=True)


def parallel_builds(sizes_, reps):
    setup()
    variants = [(f"8 sandboxes, {c} vCPU {m} MB each", lambda c=c, m=m: eight_sandboxes(c, m)) for c, m in sizes_ if (c, m) != (0, 0)]
    variants += [("8 sandboxes, default size", lambda: eight_sandboxes(None, None)),
                 ("8 git worktrees on the Mac", eight_worktrees),
                 ("8 git worktrees on the Mac, next's workers capped at 2 (experimental.cpus)", lambda: eight_worktrees(2)),
                 ("8 git worktrees on the Mac, next's workers capped at 1", lambda: eight_worktrees(1))]
    results = {name: [] for name, _ in variants}
    for i in range(reps):
        for name, fn in variants[i % len(variants):] + variants[:i % len(variants)]:
            results[name].append(fn())
            print(f"round {i + 1} {name}: {results[name][-1][0]:.2f} s, peak {results[name][-1][1]:.0f} MB", flush=True)
    print(f"\n8 next builds at once, median of {reps} rounds\n")
    print("| Variant | wall until all 8 are done | peak phys_footprint of the 8 VMs |")
    print("|---|---:|---:|")
    for name, rs in results.items():
        w, mem = (statistics.median(x) for x in zip(*rs))
        print(f"| {name} | {w:.2f} s | {f'{mem:,.0f} MB' if mem else '-'} |")


FIRST = "cd /workspace && s=$(date +%s%N); node -e \"require('next');require('react-dom');require('typescript')\"; e=$(date +%s%N); echo $(( (e-s)/1000000 ))"


def first_side(label, binary):
    import interleave
    side = interleave.start(f"first-{label}", binary)
    interleave.pool_full(side["log"])
    time.sleep(10)
    vms = [p for p in run.vm_processes() if p not in first_side.seen]
    first_side.seen |= set(vms)
    side["idle_mb"] = statistics.median(run.footprint_mb(p) for p in vms)
    return side


first_side.seen = set()


def first_round(side, count):
    import interleave
    f, env = side["binary"], side["env"]
    run.HOME = side["home"]
    interleave.pool_full(side["log"])
    names = [f"f{i}" for i in range(count)]
    for n in names:
        subprocess.run([f, "create", run.REPO, "--name", n], check=True, stdout=subprocess.DEVNULL, env=env)
    guest = {}
    start = time.perf_counter()
    run.parallel(lambda n: guest.setdefault(n, int(subprocess.run([f, "run", n, "--", "sh", "-c", FIRST], env=env, check=True,
                                                                  capture_output=True, text=True, timeout=300).stdout)) is not None, names)
    wall = time.perf_counter() - start
    subprocess.run([f, "rm", *names], stdout=subprocess.DEVNULL, env=env)
    run.wait_for_deletes()
    return wall, statistics.median(guest.values()) / 1000, max(guest.values()) / 1000


def first_command(warm_dir, reps):
    run.setup()
    first_side.seen = set(run.vm_processes())
    sides = {"today's guest": first_side("default", run.FORKD), os.path.basename(warm_dir.rstrip("/")): first_side("other", os.path.join(warm_dir, "forkd"))}
    variants = [(f"{g}, {n} agent{'s' if n > 1 else ''}", g, n) for g in sides for n in (1, run.AGENTS)]
    results = {v[0]: [] for v in variants}
    try:
        for i in range(reps):
            for name, g, n in variants[i % len(variants):] + variants[:i % len(variants)]:
                results[name].append(first_round(sides[g], n))
                print(f"round {i + 1} {name}: wall {results[name][-1][0]:.2f} s, node {results[name][-1][1]:.2f} s", flush=True)
    finally:
        for side in sides.values():
            side["daemon"].terminate()
            side["daemon"].wait()
    print(f"\nfirst command after create, median of {reps} rounds\n")
    print("| Variant | wall until all done | node in the guest, median VM | slowest VM | idle pool VM phys_footprint |")
    print("|---|---:|---:|---:|---:|")
    for name, g, n in variants:
        w, med, mx = (statistics.median(x) for x in zip(*results[name]))
        print(f"| {name} | {w:.2f} s | {med:.2f} s | {mx:.2f} s | {sides[g]['idle_mb']:.0f} MB |")


REPEAT = {
    "node requiring next, react-dom, typescript": "node -e \"require('next');require('react-dom');require('typescript')\"",
    "node -e 1": "node -e 1",
    "tsc --noEmit (the app, against React's types)": "./node_modules/.bin/tsc --noEmit --jsx preserve --module esnext "
        "--moduleResolution bundler --target es2022 --strict --allowUmdGlobalAccess app/page.tsx app/layout.tsx",
    "git status": "git status --short",
    "git diff (one changed file)": "git diff",
}


def repeat_commands(reps):
    import interleave
    run.setup()
    side = interleave.start("repeat", run.FORKD)
    f, env = side["binary"], side["env"]
    wt = os.path.join(run.BENCH, "wt", "repeat")
    shutil.rmtree(wt, ignore_errors=True)
    subprocess.run(["git", "-C", run.REPO, "worktree", "prune"], check=True)
    subprocess.run(["git", "-C", run.REPO, "worktree", "add", "-q", "--detach", wt], check=True)
    run.clonefile(os.path.join(run.REPO, "node_modules"), os.path.join(wt, "node_modules"))
    edit = "echo '// edited' >> app/page.tsx"
    subprocess.run(["sh", "-c", edit], cwd=wt, check=True)
    subprocess.run([f, "create", run.REPO, "--name", "rep"], check=True, stdout=subprocess.DEVNULL, env=env)
    subprocess.run([f, "run", "rep", "--", "sh", "-c", f"cd /workspace && {edit}"], check=True, env=env)

    def mac(cmd):
        t = time.perf_counter()
        subprocess.run(["sh", "-c", cmd], cwd=wt, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return time.perf_counter() - t

    def sandbox(cmd):
        t = time.perf_counter()
        subprocess.run([f, "run", "rep", "--", "sh", "-c", f"cd /workspace && {cmd}"], check=True, env=env,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return time.perf_counter() - t

    results = {}
    try:
        for name, cmd in REPEAT.items():
            mac(cmd), sandbox(cmd)
            pairs = []
            for i in range(reps):
                pairs.append((mac(cmd), sandbox(cmd)) if i % 2 == 0 else tuple(reversed((sandbox(cmd), mac(cmd)))))
            results[name] = pairs
            print(f"{name}: Mac {statistics.median(p[0] for p in pairs):.3f} s, sandbox {statistics.median(p[1] for p in pairs):.3f} s", flush=True)
    finally:
        side["daemon"].terminate()
        side["daemon"].wait()
        shutil.rmtree(wt, ignore_errors=True)
        subprocess.run(["git", "-C", run.REPO, "worktree", "prune"])
    print(f"\nrepeat commands, one warm-up then {reps} runs each, alternating, median (p95) wall seconds\n")
    print("| Command | Mac | sandbox (kept VM, 2 vCPU 1 GB) | sandbox / Mac |")
    print("|---|---:|---:|---:|")
    for name, pairs in results.items():
        m, b = [p[0] for p in pairs], [p[1] for p in pairs]
        print(f"| {name} | {statistics.median(m):.3f} ({run.pct(m, 0.95):.3f}) | {statistics.median(b):.3f} ({run.pct(b, 0.95):.3f}) "
              f"| {statistics.median(b) / statistics.median(m):.2f}x |")


LIBC_ROUND = ("mv .next .old-next-$$ 2>/dev/null; NEXT_TELEMETRY_DISABLED=1 ./node_modules/.bin/next build >/dev/null 2>&1 || exit 1; "
              "times; echo BUILD; " + REPEAT["tsc --noEmit (the app, against React's types)"] + " >/dev/null || exit 1; times; echo TSC; "
              "node --version")


def child_cpu(out):
    """CPU seconds of children from each `times` block, in the order they were printed."""
    def secs(t):
        m, s_ = t.rstrip("s").split("m")
        return int(m) * 60 + float(s_)
    lines = out.strip().splitlines()
    return [sum(secs(x) for x in lines[i - 1].split()) for i, l in enumerate(lines) if l in ("BUILD", "TSC")]


def libc_split(node_dir, musl_img, glibc_img, reps):
    import interleave
    run.setup()
    side = interleave.start("libc", run.FORKD)
    f, env = side["binary"], side["env"]
    # node_modules was installed on Alpine, so it has only the musl build of next's SWC compiler; on the first build next
    # fetches the native one for any other platform (the Mac keeps it in ~/Library/Caches/next-swc), so glibc may reach npm
    # glibc gets next's -gnu compiler at next's exact version (without it next silently falls back to WASM)
    gnu = ("v=$(node -p \"require('./node_modules/next/package.json').version\") && npm pack -q @next/swc-linux-arm64-gnu@$v >/dev/null && "
           "mkdir -p node_modules/@next/swc-linux-arm64-gnu && tar -xzf next-swc-linux-arm64-gnu-$v.tgz "
           "-C node_modules/@next/swc-linux-arm64-gnu --strip-components=1")
    for name, img in (("musl", musl_img), ("glibc", glibc_img)):
        subprocess.run([f, "create", run.REPO, "--name", name, "--image", img, "--allow-host", "registry.npmjs.org"],
                       check=True, stdout=subprocess.DEVNULL, env=env)
        subprocess.run([f, "run", name, "--", "sh", "-c", "cp -a /workspace /root/p" + (f" && cd /root/p && {gnu}" if name == "glibc" else "")],
                       check=True, env=env)
    subprocess.run([f, "create", run.REPO, "--name", "default"], check=True, stdout=subprocess.DEVNULL, env=env)
    wt = os.path.join(run.BENCH, "wt", "libc")
    shutil.rmtree(wt, ignore_errors=True)
    subprocess.run(["git", "-C", run.REPO, "worktree", "prune"], check=True)
    subprocess.run(["git", "-C", run.REPO, "worktree", "add", "-q", "--detach", wt], check=True)
    run.clonefile(os.path.join(run.REPO, "node_modules"), os.path.join(wt, "node_modules"))

    def timed(args, **kw):
        t = time.perf_counter()
        r = subprocess.run(args, capture_output=True, text=True, timeout=600, **kw)
        if r.returncode != 0:
            sys.exit(f"{args}: failed\n{r.stdout}{r.stderr}")
        return time.perf_counter() - t, r.stdout

    def node1(args, **kw):
        return statistics.median(timed(args, **kw)[0] for _ in range(5))

    mac24 = dict(os.environ, PATH=os.path.join(node_dir, "bin") + ":" + os.environ["PATH"])
    variants = {
        "Mac, Node 23 (Homebrew)": lambda: (timed(["sh", "-c", LIBC_ROUND], cwd=wt), node1(["node", "-e", "1"])),
        "Mac, Node 24.24 (nodejs.org)": lambda: (timed(["sh", "-c", LIBC_ROUND], cwd=wt, env=mac24),
                                                 node1(["node", "-e", "1"], env=mac24)),
        "sandbox, default guest (Alpine's Node 24.24, musl)": lambda: (
            timed([f, "run", "default", "--", "sh", "-c", f"cd /workspace && {LIBC_ROUND}"], env=env),
            node1([f, "run", "default", "--", "node", "-e", "1"], env=env)),
        "sandbox, node:24.24.0-alpine (musl)": lambda: (
            timed([f, "run", "musl", "--", "sh", "-c", f"cd /root/p && {LIBC_ROUND}"], env=env),
            node1([f, "run", "musl", "--", "node", "-e", "1"], env=env)),
        "sandbox, node:24.24.0-bookworm-slim (glibc)": lambda: (
            timed([f, "run", "glibc", "--", "sh", "-c", f"cd /root/p && {LIBC_ROUND}"], env=env),
            node1([f, "run", "glibc", "--", "node", "-e", "1"], env=env)),
    }
    names = list(variants)
    results = {n: [] for n in names}
    wasm = "node -e \"require('next/dist/build/swc').loadBindings().then(b => console.log('isWasm=' + b.isWasm))\""
    checks = {names[0]: (["sh", "-c", wasm], {"cwd": wt}), names[1]: (["sh", "-c", wasm], {"cwd": wt, "env": mac24}),
              names[2]: ([f, "run", "default", "--", "sh", "-c", f"cd /workspace && {wasm}"], {"env": env}),
              names[3]: ([f, "run", "musl", "--", "sh", "-c", f"cd /root/p && {wasm}"], {"env": env}),
              names[4]: ([f, "run", "glibc", "--", "sh", "-c", f"cd /root/p && {wasm}"], {"env": env})}
    try:
        for n, (args, kw) in checks.items():
            out = subprocess.run(args, capture_output=True, text=True, **kw).stdout
            if "isWasm=false" not in out:
                sys.exit(f"{n}: next would use its WASM compiler, not a native one: {out}")
        for n in names:
            variants[n]()
        for i in range(reps):
            for n in names[i % len(names):] + names[:i % len(names)]:
                (wall, out), n1 = variants[n]()
                build_cpu, tsc_cpu = child_cpu(out)
                results[n].append((wall, build_cpu, tsc_cpu, n1))
                print(f"round {i + 1} {n} ({out.strip().splitlines()[-1]}): build+tsc {wall:.2f} s, build CPU {build_cpu:.2f} s, "
                      f"tsc CPU {tsc_cpu - build_cpu:.2f} s, node -e 1 {n1 * 1000:.0f} ms", flush=True)
    finally:
        side["daemon"].terminate()
        side["daemon"].wait()
        shutil.rmtree(wt, ignore_errors=True)
        subprocess.run(["git", "-C", run.REPO, "worktree", "prune"])
    print(f"\nmedian of {reps} rounds; CPU = user + sys of the command and its children\n")
    print("| Variant | next build + tsc, wall | next build CPU | tsc CPU | node -e 1, wall |")
    print("|---|---:|---:|---:|---:|")
    for n in names:
        w, b, t, n1 = (statistics.median(x) for x in zip(*[(r[0], r[1], r[2] - r[1], r[3]) for r in results[n]]))
        print(f"| {n} | {w:.2f} s | {b:.2f} s | {t:.2f} s | {n1 * 1000:.0f} ms |")


def roots(other_dir, reps):
    import interleave
    run.setup()
    sides = {}
    for label, binary in (("this tree", run.FORKD), (os.path.basename(other_dir.rstrip("/")), os.path.join(other_dir, "forkd"))):
        side = interleave.start(f"roots-{len(sides)}", binary)
        cold_env = dict(os.environ, FORKD_HOME=os.path.join(run.BENCH, f"roots-cold-{len(sides)}"))
        shutil.rmtree(cold_env["FORKD_HOME"], ignore_errors=True)
        os.makedirs(cold_env["FORKD_HOME"])
        subprocess.run([binary, "create", run.REPO, "--name", "cold"], check=True, stdout=subprocess.DEVNULL, env=cold_env)
        subprocess.run([binary, "create", run.REPO, "--name", "rep"], check=True, stdout=subprocess.DEVNULL, env=side["env"])
        wasm = "cd /workspace && node -e \"require('next/dist/build/swc').loadBindings().then(b => console.log('isWasm=' + b.isWasm))\""
        out = subprocess.run([binary, "run", "rep", "--", "sh", "-c", wasm], capture_output=True, text=True, env=side["env"]).stdout
        if "isWasm=false" not in out:
            sys.exit(f"{label}: next would use its WASM compiler: {out}")
        side["cold_env"] = cold_env
        sides[label] = side

    def timed(args, env, n=1):
        ts = []
        for _ in range(n):
            t = time.perf_counter()
            subprocess.run(args, check=True, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=600)
            ts.append(time.perf_counter() - t)
        return statistics.median(ts)

    def measure(side):
        f, env = side["binary"], side["env"]
        run.HOME = side["home"]
        r = {"cold boot, run -- true": timed([f, "run", "cold", "--", "true"], side["cold_env"], 3)}
        fresh = dict(os.environ, FORKD_HOME=os.path.join(run.BENCH, "roots-fresh"))
        shutil.rmtree(fresh["FORKD_HOME"], ignore_errors=True)
        os.makedirs(fresh["FORKD_HOME"])
        r["first create of a new base (image build)"] = timed([f, "create", run.REPO, "--name", "x"], fresh)
        shutil.rmtree(fresh["FORKD_HOME"], ignore_errors=True)
        for name, n in (("node -e 1", 5), ("node requiring next, react-dom, typescript", 3), ("tsc --noEmit (the app, against React's types)", 3)):
            r[f"repeat: {name}"] = timed([f, "run", "rep", "--", "sh", "-c", f"cd /workspace && {REPEAT[name]}"], env, n)
        subprocess.run([f, "create", run.REPO, "--name", "nb"], check=True, stdout=subprocess.DEVNULL, env=env)
        r["next build, one agent"] = timed([f, "run", "nb", "--", "sh", "-c", f"cd /workspace && {BUILD}"], env)
        subprocess.run([f, "rm", "nb"], stdout=subprocess.DEVNULL, env=env)
        names = [f"p{i}" for i in range(run.AGENTS)]
        for n in names:
            subprocess.run([f, "create", run.REPO, "--name", n], check=True, stdout=subprocess.DEVNULL, env=env)
        t = time.perf_counter()
        run.parallel(lambda n: subprocess.run([f, "run", n, "--", "sh", "-c", f"cd /workspace && {BUILD} >/dev/null 2>&1"],
                                              env=env, timeout=900).returncode == 0, names)
        r["next build, 8 agents at once"] = time.perf_counter() - t
        subprocess.run([f, "rm", *names], stdout=subprocess.DEVNULL, env=env)
        run.wait_for_deletes()
        return r

    labels = list(sides)
    results = {l: [] for l in labels}
    try:
        for i in range(reps):
            for l in labels[i % 2:] + labels[:i % 2]:
                results[l].append(measure(sides[l]))
                print(f"round {i + 1} {l}: " + ", ".join(f"{k} {v:.3f}" for k, v in results[l][-1].items()), flush=True)
    finally:
        for side in sides.values():
            side["daemon"].terminate()
            side["daemon"].wait()
    print(f"\nmedian of {reps} rounds, seconds\n")
    print("| | " + " | ".join(labels) + " |")
    print("|---|" + "---:|" * len(labels))
    for k in results[labels[0]][0]:
        print(f"| {k} | " + " | ".join(f"{statistics.median(r[k] for r in results[l]):.3f}" for l in labels) + " |")


def main():
    reps = int(sys.argv[sys.argv.index("--reps") + 1]) if "--reps" in sys.argv else 5
    if "--where" in sys.argv:
        return where(reps)
    if "--roots" in sys.argv:
        return roots(sys.argv[sys.argv.index("--roots") + 1], reps)
    if "--libc" in sys.argv:
        i = sys.argv.index("--libc")
        return libc_split(sys.argv[i + 1], sys.argv[i + 2], sys.argv[i + 3], reps)
    if "--repeat" in sys.argv:
        return repeat_commands(reps)
    if "--first" in sys.argv:
        return first_command(sys.argv[sys.argv.index("--first") + 1], reps)
    if "--sizes" in sys.argv:
        return sizes(reps)
    if "--parallel" in sys.argv:
        spec = sys.argv[sys.argv.index("--parallel") + 1]
        return parallel_builds([tuple(int(x) for x in size.split("x")) for size in spec.split(",")], reps)
    sys.exit(__doc__)


if __name__ == "__main__":
    main()
