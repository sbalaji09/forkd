"""Time steps.sh in forkd variants and Docker, interleaved, fresh sandbox/container per round.

usage: python3 -I bench.py <rounds> <variant>...   variant = docker | forkd:<label>[:KEY=VAL,...]
Each forkd variant runs its own daemon (FORKD_HOME=/tmp/fr-<label>) with the KEY=VALs in its
environment, and times create + first command ("start") and rm ("stop") on the host.
Appends TSV rows (round, variant, step, ms) to results.tsv.
"""
import os
from concurrent.futures import ThreadPoolExecutor
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
FORKD = Path(os.environ.get("FORKD_BIN", REPO / "forkd"))
IMAGE = Path.home() / "forkd-bench/images/regex-log-37f0f6eb17a7722ad6af36e24b938bf3.img"
DOCKER_IMAGE = "forkd-tb__regex-log"
STEPS = HERE / os.environ.get("BENCH_STEPS", "steps.sh")


def parse_steps(out):
    rows = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].isdigit():
            rows.append((parts[0], int(parts[1])))
        elif line.startswith("FAILED"):
            rows.append((line, -1))
    return rows


class Forkd:
    def __init__(self, label, extra_env):
        self.label = label
        self.env = {**os.environ, "FORKD_HOME": f"/tmp/fr-{label}", **extra_env}
        subprocess.run(["rm", "-rf", self.env["FORKD_HOME"]], check=True)
        Path(self.env["FORKD_HOME"]).mkdir()
        self.src = Path(self.env["FORKD_HOME"]) / "src"
        self.src.mkdir()
        (self.src / "steps.sh").write_text(STEPS.read_text())
        self.log = open(Path(self.env["FORKD_HOME"]) / "daemon.log", "w")
        self.daemon = subprocess.Popen([FORKD, "daemon", "--pool", "1"], env=self.env, stdout=self.log, stderr=self.log)
        time.sleep(2)

    def round(self, i):
        name = f"r{i}"
        flags = os.environ.get("BENCH_CREATE_FLAGS", "--cpus 1 --memory 2048").split()
        t0 = time.perf_counter()
        subprocess.run([FORKD, "create", self.src, "--name", name, "--image", IMAGE, "--allow-host", "*", *flags],
                       env=self.env, check=True, capture_output=True)
        subprocess.run([FORKD, "run", name, "--", "true"], env=self.env, check=True)
        start = (time.perf_counter() - t0) * 1000
        out = subprocess.run([FORKD, "run", name, "--", "bash", "/workspace/steps.sh"], env=self.env,
                             capture_output=True, text=True).stdout
        sb = Path(self.env["FORKD_HOME"]) / "sandboxes" / name
        keep = Path(os.environ.get("BENCH_KEEP", "/tmp/fr-logs"))
        keep.mkdir(parents=True, exist_ok=True)
        for f in ("network.log", "console.log", "workspace/apt-debug.log"):
            if (sb / f).exists():
                (keep / f"{self.label}-{name}-{Path(f).name}").write_text((sb / f).read_text(errors="replace"))
        t1 = time.perf_counter()
        subprocess.run([FORKD, "rm", "--force", name, f"{name}.0"], env=self.env, capture_output=True)
        stop = (time.perf_counter() - t1) * 1000
        return [("host_start", round(start)), *parse_steps(out), ("host_stop", round(stop))]

    def close(self):
        self.daemon.terminate()
        self.daemon.wait()


def docker_round(i):
    out = subprocess.run(["docker", "run", "--rm", "--cpus", "1", "-m", "2g", "-v", f"{STEPS}:/steps.sh:ro",
                          DOCKER_IMAGE, "bash", "/steps.sh"], capture_output=True, text=True).stdout
    return parse_steps(out)


def main():
    rounds, variants = int(sys.argv[1]), sys.argv[2:]
    runners = {}
    for v in variants:
        if v.startswith("forkd:"):
            label, _, kv = v[6:].partition(":")
            env = dict(p.split("=", 1) for p in kv.split(",") if p)
            runners[v] = Forkd(label, env)
    try:
        with open(HERE / "results.tsv", "a") as f:
            k = int(os.environ.get("BENCH_PARALLEL", "1"))
            for i in range(rounds):
                for v in variants:
                    one = docker_round if v == "docker" else runners[v].round
                    t0 = time.perf_counter()
                    with ThreadPoolExecutor(k) as pool:
                        batches = list(pool.map(one, range(i * k, i * k + k)))
                    batch_ms = round((time.perf_counter() - t0) * 1000)
                    for rows in batches:
                        for step, ms in rows + ([("batch_wall", batch_ms)] if k > 1 else []):
                            f.write(f"{i}\t{v}\t{step}\t{ms}\n")
                            print(f"{i}\t{v}\t{step}\t{ms}", flush=True)
    finally:
        for r in runners.values():
            r.close()


if __name__ == "__main__":
    main()
