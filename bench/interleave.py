#!/usr/bin/env python3
"""Start 8 agents and run their first commands, interleaved so drift between runs hits every variant alike.

Usage: bench/interleave.py [--before REV] [--reps N] [--quick]   (from the repo root; needs ./forkd built and guest/)
--quick runs only worktree + clonefile and the two forkd builds, without next build, for a change to create itself.
Each round runs, in a rotating order: git worktree + cp -c, + one directory clonefile(), + a symlink to one shared
node_modules; forkd built from REV (default HEAD); the working tree's ./forkd; and the working tree's forkd for the first
create of a new base (its dependency image is deleted first, so the build is counted). Each forkd has a warm pool of 8
and an "anchor" sandbox that keeps its base in use between rounds, as a real base would be.

Three numbers per variant and round: seconds until 8 agents are created; until all 8 have finished the first command
(node requiring next, react-dom and typescript: on the Mac for worktrees, in the sandbox for forkd); and one `next build`
(on the Mac for worktrees, in a default sandbox for forkd).
"""

import json
import os
import shutil
import statistics
import subprocess
import sys
import time

import run

FIRST = "node -e \"require('next');require('react-dom');require('typescript')\""
BUILD = "NEXT_TELEMETRY_DISABLED=1 ./node_modules/.bin/next build"

before_rev = sys.argv[sys.argv.index("--before") + 1] if "--before" in sys.argv else "HEAD"
reps = int(sys.argv[sys.argv.index("--reps") + 1]) if "--reps" in sys.argv else 10
quick = "--quick" in sys.argv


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


def quiet(args, **kwargs):
    # a hang should stop the run with the command that hung, not stall it
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300, **kwargs)


def start(label, binary):
    home = os.path.join(run.BENCH, f"home-{label}")
    shutil.rmtree(home, ignore_errors=True)
    os.makedirs(os.path.join(home, "tmp"))
    env = dict(os.environ, FORKD_HOME=home)
    log = os.path.join(run.BENCH, f"daemon-{label}.log")
    with open(log, "w") as out:
        daemon = subprocess.Popen([binary, "daemon", "--pool", str(run.AGENTS)], stdout=out, stderr=out, env=env)
    quiet([binary, "create", run.REPO, "--name", "anchor"], env=env)
    return dict(binary=binary, home=home, env=env, log=log, daemon=daemon)


def pool_full(log, timeout=120):
    deadline = time.time() + timeout
    while time.time() < deadline:
        with open(log) as f:
            lines = [l for l in f if "warm VM" in l and "ready" in l]
        if lines and lines[-1].split()[1] == str(run.AGENTS):
            return
        time.sleep(0.2)
    raise RuntimeError(f"warm pool never filled: {log}")


def worktree_round(mode):
    worktrees = [os.path.join(run.BENCH, "wt", f"agent{i}") for i in range(run.AGENTS)]
    src = os.path.join(run.REPO, "node_modules")
    for wt in worktrees:
        shutil.rmtree(wt, ignore_errors=True)
    quiet(["git", "-C", run.REPO, "worktree", "prune"])
    start_t = time.perf_counter()
    for wt in worktrees:
        quiet(["git", "-C", run.REPO, "worktree", "add", "-q", "--detach", wt])
    if mode == "symlink":
        run.parallel(lambda wt: os.symlink(src, os.path.join(wt, "node_modules")) or True, worktrees)
    elif mode == "clonefile":
        run.parallel(lambda wt: run.clonefile(src, os.path.join(wt, "node_modules")), worktrees)
    else:
        run.parallel(lambda wt: quiet(["cp", "-c", "-R", src, os.path.join(wt, "node_modules")]) or True, worktrees)
    created = time.perf_counter()
    run.parallel(lambda wt: quiet(["sh", "-c", FIRST], cwd=wt) or True, worktrees)
    first = time.perf_counter()
    if not quick:
        quiet(["sh", "-c", BUILD], cwd=worktrees[0])
    built = time.perf_counter()
    for wt in worktrees:
        shutil.rmtree(wt, ignore_errors=True)
    quiet(["git", "-C", run.REPO, "worktree", "prune"])
    return created - start_t, first - start_t, built - first


def forkd_round(side, new_base=False):
    f, env = side["binary"], side["env"]
    run.HOME = side["home"]
    pool_full(side["log"])
    if new_base:
        quiet([f, "rm", "anchor"], env=env)
        quiet([f, "gc"], env=env)
        run.wait_for_deletes()
    names = [f"agent{i}" for i in range(run.AGENTS)]
    start_t = time.perf_counter()
    for name in names:
        quiet([f, "create", run.REPO, "--name", name], env=env)
    created = time.perf_counter()
    run.parallel(lambda n: quiet([f, "run", n, "--", "sh", "-c", f"cd /workspace && {FIRST}"], env=env) or True, names)
    first = time.perf_counter()
    if not quick:
        quiet([f, "run", names[0], "--", "sh", "-c", f"cd /workspace && {BUILD}"], env=env)
    built = time.perf_counter()
    if new_base:
        quiet([f, "create", run.REPO, "--name", "anchor"], env=env)
    quiet([f, "rm", *names], env=env)
    quiet([f, "gc"], env=env)
    run.wait_for_deletes()
    return created - start_t, first - start_t, built - first


def main():
    run.setup()
    old_binary, sha = build(before_rev)
    before, after = start("before", old_binary), start("after", run.FORKD)
    variants = [
        ("git worktree + cp -c", lambda: worktree_round("cp -c")),
        ("git worktree + clonefile", lambda: worktree_round("clonefile")),
        ("git worktree + symlink (not isolated)", lambda: worktree_round("symlink")),
        (f"forkd {sha} (before)", lambda: forkd_round(before)),
        ("forkd (after)", lambda: forkd_round(after)),
        ("forkd (after), first create of a new base", lambda: forkd_round(after, new_base=True)),
    ]
    if quick:
        keep = {"git worktree + clonefile", f"forkd {sha} (before)", "forkd (after)"}
        variants = [v for v in variants if v[0] in keep]
    rounds = []
    try:
        for i in range(reps):
            k = i % len(variants)
            result = {}
            for name, fn in variants[k:] + variants[:k]:
                result[name] = fn()
                c, fst, b = result[name]
                print(f"round {i + 1} {name}: created {c:.2f} s, first command done {fst:.2f} s, next build {b:.2f} s",
                      flush=True)
            rounds.append(result)
    finally:
        for side in (before, after):
            side["daemon"].terminate()
            side["daemon"].wait()

    summary = {}
    for name, _ in variants:
        cols = list(zip(*[r[name] for r in rounds]))
        summary[name] = {metric: {"p50_s": round(statistics.median(v), 3), "p95_s": round(run.pct(v, 0.95), 3),
                                  "runs_s": [round(x, 3) for x in v]}
                         for metric, v in zip(["created", "first_command_done", "next_build"], cols)}
    base, ours = "git worktree + clonefile", "forkd (after)"
    wins = {m: sum(1 for r in rounds if r[ours][j] < r[base][j]) for j, m in enumerate(["created", "first_command_done"])}
    print(f"\n8 agents, interleaved, {reps} rounds, p50 (p95) in seconds\n")
    print("| Variant | created | first command done | next build (one agent) |")
    print("|---|---:|---:|---:|")
    for name, m in summary.items():
        cell = lambda k: f"{m[k]['p50_s']:.2f} ({m[k]['p95_s']:.2f})"
        print(f"| {name} | {cell('created')} | {cell('first_command_done')} | {cell('next_build')} |")
    print(f"\nrounds where {ours} beat {base}: created {wins['created']}/{reps}, "
          f"first command done {wins['first_command_done']}/{reps}")
    report = {"date": time.strftime("%Y-%m-%d"), "before": sha, "reps": reps,
              "power": subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True).stdout.splitlines()[0],
              "mac_node": subprocess.run(["node", "--version"], capture_output=True, text=True).stdout.strip(),
              "summary": summary, "rounds_won": wins}
    path = os.path.join(run.ROOT, "bench", "results", f"{report['date']}-{'create-vs-' + sha if quick else 'deps-image'}.json")
    with open(path, "w") as f:
        json.dump(report, f, indent=2)
    print(f"wrote {os.path.relpath(path, run.ROOT)}")


if __name__ == "__main__":
    main()
