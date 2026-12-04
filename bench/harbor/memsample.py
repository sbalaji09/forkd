"""Sample phys_footprint of forkd's VMs and Docker Desktop's VM every few seconds until killed.

Both are com.apple.Virtualization.VirtualMachine processes, so each new one is classified once by its open
files: forkd's hold a log under FORKD_HOME, Docker's holds Docker.raw. Anything else (e.g. another app's VM)
is ignored. Writes "<unix time>\t<forkd MB>\t<docker MB>\t<forkd VMs>" lines to stdout.
usage: python3 -I memsample.py <forkd_home> [interval_s]
"""
import subprocess
import sys
import time

FORKD_HOME = sys.argv[1]
INTERVAL = float(sys.argv[2]) if len(sys.argv) > 2 else 5.0
kinds: dict[int, str | None] = {}


def classify(pid):
    files = subprocess.run(["lsof", "-p", str(pid)], capture_output=True, text=True).stdout
    return "forkd" if FORKD_HOME in files else "docker" if "Docker.raw" in files else None


def footprint_mb(pid):
    out = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if "Footprint:" in line:
            value, unit = line.split("Footprint:")[1].split()[:2]
            return float(value) / (1024 if unit == "KB" else 1) * (1024 if unit == "GB" else 1)
    return 0.0


while True:
    pids = [int(p) for p in subprocess.run(["pgrep", "-f", "com.apple.Virtualization.VirtualMachine"],
                                           capture_output=True, text=True).stdout.split()]
    totals = {"forkd": 0.0, "docker": 0.0}
    count = 0
    for pid in pids:
        if pid not in kinds:
            kinds[pid] = classify(pid)
        if kinds[pid]:
            totals[kinds[pid]] += footprint_mb(pid)
            count += kinds[pid] == "forkd"
    print(f"{time.time():.0f}\t{totals['forkd']:.0f}\t{totals['docker']:.0f}\t{count}", flush=True)
    time.sleep(INTERVAL)
