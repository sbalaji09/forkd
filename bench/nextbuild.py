#!/usr/bin/env python3
"""Where `next build` spends its time in a sandbox, against the Mac.

Usage: bench/nextbuild.py --where [--reps N]   (from the repo root; needs ./forkd built, guest/, the repo from make bench)
Each round, in rotating order, builds the benchmark repo once per variant, each in a fresh sandbox (no .next cache):
the default sandbox; .next on a tmpfs; .next on the sandbox's ext4 overlay disk; node_modules on virtio-fs instead of the
image (a copy of the base without package-lock.json); and the Mac, in a git worktree. Reports wall, user and sys seconds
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
NOLOCK = os.path.join(run.BENCH, "repo-nolock")
HOME = os.path.join(run.BENCH, "nextbuild-home")
ENV = dict(os.environ, FORKD_HOME=HOME)

GUEST = {
    "sandbox, default": "",
    ".next on tmpfs": "mkdir -p .next && mount -t tmpfs tmpfs .next && ",
    ".next on the overlay disk": "mkdir -p .next /mnt/deps-own/next && mount --bind /mnt/deps-own/next .next && ",
    "node_modules on virtio-fs": "",
}


def parse(out):
    lines = out.strip().splitlines()
    wall, user, sys_ = (float(x) for x in next(l for l in lines if re.fullmatch(r"[\d.]+ [\d.]+ [\d.]+", l)).split())
    m = re.search(r"Compiled successfully in ([\d.]+)(m?s)", out)
    compiled = (float(m.group(1)) / (1000 if m.group(2) == "ms" else 1)) if m else float("nan")
    return wall, user, sys_, compiled


def in_sandbox(variant, cpus=None, memory=None):
    base = NOLOCK if variant == "node_modules on virtio-fs" else run.REPO
    args = [run.FORKD, "create", base, "--name", "nb"]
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
    if not os.path.isdir(NOLOCK):
        subprocess.run(["cp", "-c", "-R", run.REPO, NOLOCK], check=True)
        os.remove(os.path.join(NOLOCK, "package-lock.json"))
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
    report("next build, one agent, default sandbox (1 vCPU, 512 MB) unless noted", results)


def main():
    reps = int(sys.argv[sys.argv.index("--reps") + 1]) if "--reps" in sys.argv else 5
    if "--where" in sys.argv:
        return where(reps)
    sys.exit(__doc__)


if __name__ == "__main__":
    main()
