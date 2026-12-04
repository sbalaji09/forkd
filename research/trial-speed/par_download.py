"""8 concurrent downloads of one 19 MB file from the Mac, Docker containers and forkd sandboxes, interleaved.

Tells mirror/network slowness (shows on all three) apart from forkd's relay (shows on forkd only).
usage: python3 -I par_download.py <rounds>   (uses FORKD_BIN, default main checkout's forkd)
"""
import os
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

URL = "http://ports.ubuntu.com/ubuntu-ports/dists/noble/universe/binary-arm64/Packages.xz"
FORKD = os.environ.get("FORKD_BIN", "/Users/siddharthbalaji/Documents/forkd/forkd")
HOME = Path("/tmp/fr-dl")
ENV = {**os.environ, "FORKD_HOME": str(HOME)}
CURL = ["curl", "-so", "/dev/null", "-w", "%{time_total}", URL]


def one(where, i):
    if where == "mac":
        cmd = CURL
    elif where == "docker":
        cmd = ["docker", "run", "--rm", "python:3.13-slim-bookworm", "python3", "-c",
               f"import time,urllib.request as u;s=time.time();u.urlopen('{URL}').read();print(time.time()-s)"]
    else:
        cmd = [FORKD, "run", f"s{i}", "--", *CURL]
    out = subprocess.run(cmd, env=ENV, capture_output=True, text=True, timeout=300).stdout.strip()
    return float(out) if out else -1.0


def main():
    shutil.rmtree(HOME, ignore_errors=True)
    (HOME / "src").mkdir(parents=True)
    daemon = subprocess.Popen([FORKD, "daemon", "--pool", "8"], env=ENV, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        time.sleep(4)
        for i in range(8):
            subprocess.run([FORKD, "create", HOME / "src", "--name", f"s{i}", "--allow-host", "*"], env=ENV, check=True, capture_output=True)
            subprocess.run([FORKD, "run", f"s{i}", "--", "true"], env=ENV, check=True)
        for r in range(int(sys.argv[1])):
            for where in ("mac", "docker", "forkd"):
                with ThreadPoolExecutor(8) as pool:
                    times = sorted(pool.map(lambda i: one(where, i), range(8)))
                print(f"round {r} {where:6}: " + " ".join(f"{t:.1f}" for t in times), flush=True)
    finally:
        daemon.terminate()
        daemon.wait()
        shutil.rmtree(HOME, ignore_errors=True)


if __name__ == "__main__":
    main()
