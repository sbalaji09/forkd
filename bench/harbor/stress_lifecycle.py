"""Reproduce Harbor's sandbox lifecycle under concurrency: N workers, each repeatedly creates an image sandbox, runs
a few short commands the way Harbor's environment does, and removes it. Prints every failed command's exit code
and stderr, then a count.
usage: python3 -I stress_lifecycle.py <workers> <rounds> [forkd binary]
"""
import os
import shutil
import signal
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

FORKD = sys.argv[3] if len(sys.argv) > 3 else "/Users/siddharthbalaji/Documents/forkd/forkd"
IMAGE = Path.home() / "forkd-bench/images/regex-log-37f0f6eb17a7722ad6af36e24b938bf3.img"
HOME = Path("/tmp/fr-st")
ENV = {**os.environ, "FORKD_HOME": str(HOME)}
COMMANDS = [
    "mkdir -p /logs/agent /logs/verifier /logs/artifacts",
    "mkdir -p /solution && echo 'echo solved > /logs/agent/oracle.txt' > /solution/solve.sh",
    "chmod +x /solution/solve.sh",
    "bash /solution/solve.sh",
    "cat /logs/agent/oracle.txt",
    "rm -f /logs/verifier/reward.txt",
]


def run(*args):
    return subprocess.run([FORKD, *map(str, args)], env=ENV, capture_output=True, text=True)


def lifecycle(i):
    name = f"w{i}"
    failures = []
    created = run("create", HOME / "src", "--name", name, "--image", IMAGE, "--cpus", "1", "--memory", "2048",
                  "--allow-host", "*")
    if created.returncode:
        return [(name, "create", created.returncode, created.stderr.strip())]
    for cmd in COMMANDS:
        t0 = time.perf_counter()
        r = run("run", name, "--", "bash", "-c", cmd)
        if r.returncode:
            failures.append((name, cmd, r.returncode, f"{r.stderr.strip()} ({time.perf_counter() - t0:.2f} s)"))
    if failures:
        log = (HOME / "sandboxes" / name / "console.log")
        failures.append((name, "console.log tail", 0, log.read_text(errors="replace")[-1500:] if log.exists() else "(none)"))
    else:
        run("rm", "--force", name, f"{name}.0")
    return failures


def main():
    workers, rounds = int(sys.argv[1]), int(sys.argv[2])
    shutil.rmtree(HOME, ignore_errors=True)
    (HOME / "src").mkdir(parents=True)
    signal.signal(signal.SIGTERM, lambda sig, frame: sys.exit(143))  # so the finally below stops the daemon
    daemon = subprocess.Popen([FORKD, "daemon", "--pool", "1"], env=ENV,
                              stdout=open(HOME / "daemon.log", "w"), stderr=subprocess.STDOUT)
    try:
        time.sleep(2)
        failures = []
        with ThreadPoolExecutor(workers) as pool:
            for batch in pool.map(lifecycle, range(workers * rounds)):
                failures += batch
        for f in failures:
            print("FAIL", *f)
        print(f"{len(failures)} failed commands in {workers * rounds} lifecycles x {len(COMMANDS)} commands")
    finally:
        daemon.terminate()
        daemon.wait()


if __name__ == "__main__":
    main()
