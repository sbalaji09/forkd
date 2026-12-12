#!/usr/bin/env python3
"""Before/after for starting 8 agents, interleaved so drift between runs hits every variant alike.

Usage: bench/interleave.py [--before REV] [--reps N]   (from the repo root; needs ./forkd built and guest/)
Each round runs forkd built from REV (default HEAD), the working tree's ./forkd, and git worktree + one directory
clonefile() of node_modules, rotating which goes first. Both forkd builds run with a warm pool of their own.
"""

import json
import os
import shutil
import statistics
import subprocess
import sys
import time

import run

before_rev = sys.argv[sys.argv.index("--before") + 1] if "--before" in sys.argv else "HEAD"
reps = int(sys.argv[sys.argv.index("--reps") + 1]) if "--reps" in sys.argv else 10


def build(rev):
    sha = subprocess.run(["git", "rev-parse", "--short", rev], cwd=run.ROOT, check=True, capture_output=True,
                         text=True).stdout.strip()
    out = os.path.join(run.BENCH, f"build-{sha}")
    if os.access(os.path.join(out, "forkd-core"), os.X_OK):
        return os.path.join(out, "forkd"), sha
    os.makedirs(out, exist_ok=True)
    for name in ["forkd.c", "forkd.m", "run.c", "run.h", "proto.h", "forkd.entitlements"]:
        with open(os.path.join(out, name), "w") as f:
            f.write(subprocess.run(["git", "show", f"{sha}:{name}"], cwd=run.ROOT, check=True, capture_output=True,
                                   text=True).stdout)
    subprocess.run(["clang", "-O2", "-Wall", "forkd.c", "run.c", "-o", "forkd"], cwd=out, check=True)
    subprocess.run(["clang", "-fobjc-arc", "-Wall", "-framework", "Foundation", "-framework", "Virtualization",
                    "-framework", "Network", "-framework", "Security", "forkd.m", "run.c", "-o", "forkd-core"],
                   cwd=out, check=True)
    subprocess.run(["codesign", "-s", "-", "--entitlements", "forkd.entitlements", "-f", "forkd-core"], cwd=out,
                   check=True, capture_output=True)
    os.symlink(os.path.join(run.ROOT, "guest"), os.path.join(out, "guest"))
    return os.path.join(out, "forkd"), sha


def start(label, binary):
    home = os.path.join(run.BENCH, f"home-{label}")
    shutil.rmtree(home, ignore_errors=True)
    os.makedirs(os.path.join(home, "tmp"))
    env = dict(os.environ, FORKD_HOME=home)
    log = os.path.join(run.BENCH, f"daemon-{label}.log")
    with open(log, "w") as out:
        daemon = subprocess.Popen([binary, "daemon", "--pool", str(run.AGENTS)], stdout=out, stderr=out, env=env)
    return dict(binary=binary, home=home, env=env, log=log, daemon=daemon)


def pool_full(log, timeout=60):
    deadline = time.time() + timeout
    while time.time() < deadline:
        with open(log) as f:
            lines = [l for l in f if "warm VM" in l and "ready" in l]
        if lines and lines[-1].split()[1] == str(run.AGENTS):
            return
        time.sleep(0.2)
    raise RuntimeError(f"warm pool never filled: {log}")


def forkd_round(side):
    run.FORKD, run.HOME, run.ENV = side["binary"], side["home"], side["env"]
    pool_full(side["log"])
    return run.forkd_agents()


def main():
    run.setup()
    old_binary, sha = build(before_rev)
    sides = {f"forkd {sha}": start("before", old_binary), "forkd (working tree)": start("after", run.FORKD)}
    variants = [(name, lambda s=side: forkd_round(s)) for name, side in sides.items()]
    variants.append(("worktree + clonefile", lambda: run.worktree_agents("clonefile", docker=False)))
    times = {name: [] for name, _ in variants}
    try:
        for i in range(reps):
            for name, fn in variants[i % 3:] + variants[:i % 3]:
                total, files, _, _ = fn()
                times[name].append((total, files))
                print(f"round {i + 1} {name}: {total * 1000:.0f} ms (files {files * 1000:.0f})", flush=True)
    finally:
        for side in sides.values():
            side["daemon"].terminate()
            side["daemon"].wait()
    print(f"\nStart {run.AGENTS} agents, interleaved, {reps} rounds\n")
    print("| Variant | p50 | p95 | copying files p50 |")
    print("|---|---:|---:|---:|")
    summary = {}
    for name, rs in times.items():
        ts = [t for t, _ in rs]
        summary[name] = {"p50_ms": round(statistics.median(ts) * 1000), "p95_ms": round(run.pct(ts, 0.95) * 1000),
                         "files_p50_ms": round(statistics.median(f for _, f in rs) * 1000),
                         "times_ms": [round(t * 1000) for t in ts]}
        r = summary[name]
        print(f"| {name} | {r['p50_ms']} ms | {r['p95_ms']} ms | {r['files_p50_ms']} ms |")
    print(json.dumps(summary))


if __name__ == "__main__":
    main()
