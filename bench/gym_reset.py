#!/usr/bin/env python3
"""Seconds that Env.reset() takes in python/forkd.py, with and without setup, taking turns.

usage: bench/gym_reset.py [RUNS]   (default 20; needs ./forkd built and guest/, and run.py's bench repo if it exists)
Each episode before a reset ran one command, so a reset removes a sandbox with a VM. The first reset of an Env isn't
counted: with setup it runs the setup. first_step is the first command after a reset, which takes a VM from the pool.
"""
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path[:0] = [os.path.join(ROOT, "python"), os.path.join(ROOT, "bench")]
import forkd
import run


def timed(call):
    start = time.perf_counter()
    call()
    return (time.perf_counter() - start) * 1000


runs = int(sys.argv[1]) if len(sys.argv) > 1 else 20
work = tempfile.mkdtemp(prefix="forkd-gym.", dir="/tmp")
os.environ["FORKD_HOME"] = os.path.join(work, "home")
os.mkdir(os.environ["FORKD_HOME"])
tiny = os.path.join(work, "tiny")
os.mkdir(tiny)
with open(os.path.join(tiny, "README"), "w") as f:
    f.write("one file\n")
repos = {"one file": tiny}
if os.path.isdir(run.REPO):
    repos["bench repo"] = run.REPO
log = open(os.path.join(work, "daemon.log"), "w+")
daemon = subprocess.Popen([forkd.FORKD, "daemon", "--pool", "4"], stdout=log, stderr=log)
try:
    while "4 warm VMs ready" not in open(log.name).read():
        if daemon.poll() is not None:
            sys.exit("the daemon stopped")
        time.sleep(0.1)
    for name, repo in repos.items():
        with forkd.Env(repo, "true") as plain, forkd.Env(repo, "true", setup="echo ready > from-setup") as after_setup:
            envs = {"no": plain, "yes": after_setup}
            times = {k: ([], []) for k in envs}
            for env in envs.values():
                env.reset()
                env.step("true")
            for i in range(runs):
                for k in ("no", "yes") if i % 2 == 0 else ("yes", "no"):
                    time.sleep(0.5)  # the pool refills
                    times[k][0].append(timed(envs[k].reset))
                    times[k][1].append(timed(lambda: envs[k].step("true")))
        for k, (reset, step) in times.items():
            print(json.dumps({"repo": name, "setup": k, "runs": runs, "reset_p50_ms": round(statistics.median(reset), 1),
                              "reset_p95_ms": round(run.pct(reset, 0.95), 1), "first_step_p50_ms": round(statistics.median(step), 1),
                              "resets_ms": [round(x, 1) for x in reset]}), flush=True)
finally:
    daemon.terminate()
    daemon.wait()
    shutil.rmtree(work, ignore_errors=True)
