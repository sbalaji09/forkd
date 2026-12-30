#!/usr/bin/env python3
"""What clean-room grading adds to a race: two forkd builds, alternating, with agents and a test that do nothing.

usage: bench/grade_cost.py OLD_FORKD NEW_FORKD [ROUNDS]   (default 5; each a built ./forkd with guest/ beside it)
Per build and base (repos of 1 and of 5,000 files, and run.py's bench repo when it exists): the time of a race of 8,
the time from an agent's end to its test's end in a race of 1 (no queueing), and how much free space a race of 8 took
with its sandboxes kept. Medians, with every round listed; the free space is the volume's, so other programs' writes are in it.
"""
import glob
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run


def free_kb(path):
    os.sync()
    time.sleep(1)
    s = os.statvfs(path)
    return s.f_bavail * s.f_frsize / 1024


def race(forkd, home, base, n):
    """seconds for the whole race, median seconds from agent end to test end, and KB of free space used"""
    env = dict(os.environ, FORKD_HOME=home)
    before = free_kb(home)
    start = time.monotonic()
    proc = subprocess.Popen([forkd, "race", base, "-n", str(n), "--agent", "true", "--test", "true"], env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    ended, steps, out = {}, [], ""
    for line in proc.stdout:
        out += line
        if m := re.match(r"(race-\d+): agent done", line):
            ended[m[1]] = time.monotonic()
        elif m := re.match(r"(race-\d+): test passed", line):
            steps.append(time.monotonic() - ended[m[1]])
    if proc.wait() != 0 or len(steps) != n:
        sys.exit(f"race failed:\n{out}")
    wall = time.monotonic() - start
    used = before - free_kb(home)
    names = re.search(r"forkd rm ([^(]*)", out)[1].split()
    subprocess.run([forkd, "rm", *names], env=env, check=True, stdout=subprocess.DEVNULL)
    while glob.glob(os.path.join(home, "tmp", "rm-*")):  # rm deletes in the background, which would slow the next race
        time.sleep(0.1)
    return wall, statistics.median(steps), used


def main():
    builds = {"old": os.path.abspath(sys.argv[1]), "new": os.path.abspath(sys.argv[2])}
    rounds = int(sys.argv[3]) if len(sys.argv) > 3 else 5
    work = tempfile.mkdtemp(prefix="forkd-grade-cost.", dir="/tmp")
    bases = {}
    for name, count in (("one file", 1), ("5,000 files", 5000)):
        base = bases[name] = os.path.join(work, f"base-{count}")
        for i in range(count):
            os.makedirs(os.path.join(base, f"d{i // 100}"), exist_ok=True)
            with open(os.path.join(base, f"d{i // 100}", f"f{i}"), "w") as f:
                f.write(f"line of file {i}\n" * 200)
        subprocess.run("git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base", shell=True, cwd=base, check=True)
    if os.path.isdir(os.path.join(run.BENCH, "repo")):
        bases["bench repo"] = os.path.join(run.BENCH, "repo")
    daemons, rows = [], {}
    try:
        for build, forkd in builds.items():
            home = os.path.join(work, build)
            os.mkdir(home)
            log = open(os.path.join(work, build + ".log"), "w+")
            daemons.append(subprocess.Popen([forkd, "daemon", "--pool", "8"], env=dict(os.environ, FORKD_HOME=home), stdout=log, stderr=log))
            deadline = time.monotonic() + 60
            while "8 warm VMs ready" not in open(log.name).read():
                if time.monotonic() > deadline:
                    sys.exit(f"the {build} daemon's pool isn't ready")
                time.sleep(0.1)
            for base in bases.values():
                race(forkd, home, base, 1)  # builds the dependency image, outside the timed rounds
        for k in range(rounds):
            for name, base in bases.items():
                for build in ("old", "new") if k % 2 == 0 else ("new", "old"):
                    home = os.path.join(work, build)
                    time.sleep(2)  # the pool refills
                    wall, _, used = race(builds[build], home, base, 8)
                    time.sleep(1)
                    _, step, _ = race(builds[build], home, base, 1)
                    rows.setdefault((name, build), []).append((round(wall, 2), round(step, 2), round(used / 1024, 1)))
    finally:
        for d in daemons:
            d.terminate()
            d.wait()
        shutil.rmtree(work, ignore_errors=True)
    for (name, build), r in rows.items():
        wall, step, used = (statistics.median(c) for c in zip(*r))
        print(json.dumps({"base": name, "build": build, "race_of_8_s": round(wall, 2), "test_step_s": round(step, 2), "disk_mb": round(used, 1), "rounds": r}))


main()
