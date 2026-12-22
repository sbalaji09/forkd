#!/usr/bin/env python3
"""Memory of one idle sandbox VM, after what a command left outside /workspace.

For each case, a fresh sandbox runs the case's command, sits idle for 10 s, and its VM's phys_footprint is read
(the VM found by the sandbox path its process holds open). Cases: nothing written; 200 MB written to /var/tmp and
kept; 200 MB written and deleted again. Also times that first command. Run once per guest build to compare.

usage: bench/idlemem.py OUT.json [ROUNDS]   (needs ./forkd built and guest/)
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

import psutil

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from scale import phys_footprint  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FORKD = os.path.join(ROOT, "forkd")
CASES = {
    "nothing": "true",
    "200 MB kept": "dd if=/dev/urandom of=/var/tmp/big bs=1M count=200 status=none",
    "200 MB deleted": "dd if=/dev/urandom of=/var/tmp/big bs=1M count=200 status=none && rm /var/tmp/big",
}


def vm_of(sandbox_dir):
    for p in psutil.process_iter(["name"]):
        if p.info["name"] != "com.apple.Virtualization.VirtualMachine":
            continue
        files = subprocess.run(["lsof", "-p", str(p.pid)], capture_output=True, text=True).stdout
        if sandbox_dir + "/" in files:
            return p.pid
    return None


def main(out, rounds):
    work = tempfile.mkdtemp(prefix="forkd-idlemem.", dir="/tmp")
    env = dict(os.environ, FORKD_HOME=os.path.join(work, "home"))
    base = os.path.join(work, "base")
    os.makedirs(base)
    open(os.path.join(base, "a.txt"), "w").write("a\n")
    subprocess.run(["git", "init", "-q"], cwd=base, check=True)
    subprocess.run(["git", "add", "-A"], cwd=base, check=True)
    subprocess.run(["git", "-c", "user.name=b", "-c", "user.email=b@localhost", "commit", "-qm", "b"], cwd=base, check=True)
    daemon = subprocess.Popen([FORKD, "daemon", "--pool", "1"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    results = {case: [] for case in CASES}
    try:
        time.sleep(3)
        for r in range(rounds):
            for case, command in CASES.items():
                name = f"m{r}-{len(results[case])}-{list(CASES).index(case)}"
                subprocess.run([FORKD, "create", base, "--name", name], env=env, check=True, capture_output=True)
                start = time.time()
                subprocess.run([FORKD, "run", name, "--", "sh", "-c", command], env=env, check=True)
                first_s = round(time.time() - start, 3)
                time.sleep(10)
                pid = vm_of(os.path.join(env["FORKD_HOME"], "sandboxes", name))
                mb = round(phys_footprint(pid) / 2**20) if pid else None
                results[case].append({"footprint_mb": mb, "first_command_s": first_s})
                print(f"{case}: {mb} MB, first command {first_s} s", flush=True)
                subprocess.run([FORKD, "rm", "--force", name], env=env, check=True, capture_output=True)
    finally:
        daemon.terminate()
        daemon.wait()
        shutil.rmtree(work, ignore_errors=True)
    with open(out, "w") as f:
        json.dump(results, f, indent=1)


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    main(sys.argv[1], int(sys.argv[2]) if len(sys.argv) == 3 else 3)
