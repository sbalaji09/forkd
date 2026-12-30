#!/usr/bin/env python3
"""A sandbox VM's memory and speed with node_modules from the dependency image, for one guest build.

Each round makes a fresh sandbox of run.py's bench repo (Next.js, React, TypeScript) on a fresh daemon, with
--keep-vm so its VM outlasts the idle wait, and times,
in order: its first command (`true`); node loading next, react-dom and typescript; the same load again; then
reads the VM's phys_footprint after 10 s idle; then times tsc on the app and `next build`.

DEPSMEM_LOAD replaces the load command (say, reading all of node_modules).

usage: bench/depsmem.py OUT.json [ROUNDS]   (needs ./forkd built, guest/, and bench/run.py's bench repo)
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run  # noqa: E402
from idlemem import vm_of  # noqa: E402
from scale import phys_footprint  # noqa: E402

LOAD = os.environ.get("DEPSMEM_LOAD", "node -e \"require('next'); require('react-dom'); require('typescript')\"")
TSC = ("./node_modules/.bin/tsc --noEmit --jsx preserve --module esnext --moduleResolution bundler --target es2022 "
       "--strict --allowUmdGlobalAccess app/page.tsx app/layout.tsx")
BUILD = "./node_modules/.bin/next build"


def timed(env, name, command):
    start = time.time()
    subprocess.run([run.FORKD, "run", name, "--", "sh", "-c", command], env=env, check=True, capture_output=True)
    return round(time.time() - start, 3)


def main(out, rounds):
    work = tempfile.mkdtemp(prefix="forkd-depsmem.", dir="/tmp")
    env = dict(os.environ, FORKD_HOME=os.path.join(work, "home"))
    daemon = subprocess.Popen([run.FORKD, "daemon", "--pool", "1"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    rows = []
    try:
        time.sleep(3)
        subprocess.run([run.FORKD, "create", run.REPO, "--name", "warm"], env=env, check=True, capture_output=True)
        subprocess.run([run.FORKD, "rm", "--force", "warm"], env=env, check=True, capture_output=True)
        for r in range(rounds):
            name = f"d{r}"
            subprocess.run([run.FORKD, "create", run.REPO, "--name", name, "--keep-vm"], env=env, check=True, capture_output=True)
            row = {"first_command_s": timed(env, name, "true"), "load_s": timed(env, name, LOAD), "load_again_s": timed(env, name, LOAD)}
            time.sleep(10)
            pid = vm_of(os.path.join(env["FORKD_HOME"], "sandboxes", name))
            row["footprint_mb"] = round(phys_footprint(pid) / 2**20) if pid else None
            row["tsc_s"] = timed(env, name, TSC)
            row["next_build_s"] = timed(env, name, BUILD)
            rows.append(row)
            print(json.dumps(row), flush=True)
            subprocess.run([run.FORKD, "rm", "--force", name], env=env, check=True, capture_output=True)
    finally:
        daemon.terminate()
        daemon.wait()
        shutil.rmtree(work, ignore_errors=True)
    with open(out, "w") as f:
        json.dump(rows, f, indent=1)


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    main(sys.argv[1], int(sys.argv[2]) if len(sys.argv) == 3 else 3)
