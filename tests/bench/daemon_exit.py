#!/usr/bin/env python3
"""A bench script that starts a forkd daemon stops it however the script ends: a failure partway, Ctrl-C, SIGTERM.
usage: tests/bench/daemon_exit.py   (from the repo root; needs ./forkd built and guest/)
"""
import os
import signal
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
results = []


def daemons():
    out = subprocess.run(["pgrep", "-f", "daemon --pool"], capture_output=True, text=True).stdout
    return {int(p) for p in out.split()}


def wait_gone(before, timeout=30):
    deadline = time.time() + timeout
    while daemons() - before and time.time() < deadline:
        time.sleep(0.2)
    return daemons() - before


def check(name, left):
    results.append(not left)
    print(f"{'ok  ' if not left else 'FAIL'}  {name}" + (f" (daemons left: {sorted(left)})" if left else ""))
    for pid in left:
        os.kill(pid, signal.SIGTERM)


def wait_for(path, text, timeout=60):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if os.path.exists(path) and text in open(path).read():
            return True
        time.sleep(0.2)
    return False


with tempfile.TemporaryDirectory(prefix="forkd-bench-exit.") as bench:
    env = dict(os.environ, BENCH_DIR=bench)

    # a benchmark repo that bench setup accepts but create refuses (node_modules without a lockfile), so the run fails
    # right after it starts its daemon
    repo = os.path.join(bench, "repo")
    os.makedirs(os.path.join(repo, "node_modules", "next"))
    for path in ("package.json", "node_modules/next/package.json"):
        with open(os.path.join(repo, path), "w") as f:
            f.write('{"name": "x", "version": "1.0.0"}\n')
    before = daemons()
    r = subprocess.run([sys.executable, "bench/nextbuild.py", "--repeat", "--reps", "1"], cwd=ROOT, env=env,
                       capture_output=True, text=True, timeout=300)
    started = os.path.exists(os.path.join(bench, "daemon-repeat.log"))
    print(f"      nextbuild.py --repeat exited {r.returncode}, daemon started: {started}")
    check("a nextbuild run that fails after starting its daemon leaves none running",
          wait_gone(before) if r.returncode != 0 and started else {"run didn't fail as planned"})

    for sig in (signal.SIGINT, signal.SIGTERM):
        before = daemons()
        log = os.path.join(bench, "latency-daemon.log")
        if os.path.exists(log):
            os.unlink(log)
        p = subprocess.Popen([sys.executable, "bench/run.py", "--latency", "--runs", "1000000", "--", "true"], cwd=ROOT,
                             env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        ready = wait_for(log, "ready")
        time.sleep(2)
        p.send_signal(sig)
        p.wait(60)
        check(f"a latency run stopped by {sig.name} leaves no daemon running",
              wait_gone(before) if ready else {"daemon never got ready"})

print(f"\n{sum(results)} passed, {len(results) - sum(results)} failed")
sys.exit(0 if all(results) else 1)
