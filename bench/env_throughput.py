#!/usr/bin/env python3
"""Episodes per hour of the Python API against Docker, with a scripted policy and no model.

usage: bench/env_throughput.py OUT [--levels 1,4,8,16] [--rounds 3] [--sides forkd,docker,docker-clean] [--battery]
Needs ./forkd built, guest/, and a running Docker with the guest's root image (`make guest` builds it). OUT must not exist.

An episode is the cel-js task: a fresh environment, the reference fix in four commands, then the task's test for the reward.
forkd:  Env.reset(), four env.step(), env.reward().
Docker: `docker run -d` of an image with the same root and repo, four `docker exec`, and for the reward one more, which
        puts the protected test file back and runs the test in that same container.
        That is less work than forkd's reward, which applies only the diff to a clean copy of the start and boots another
        VM for the test.
docker-clean: the same, but the reward does what forkd's does: `docker run --rm` of the image again, the diff applied and
        the protected file put back in it, and the test there.
All run the same commands with 2 CPUs, 1 GB and no network. Removing the last environment counts as part of a
reset on every side. Jobs take turns: in each round, every level runs on every side, and the order flips each round.
With FORKD_TRACE=1 it says where forkd's time goes instead (env_trace.py), and doesn't sample memory.
"""
import argparse
import base64
import json
import os
import resource
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "python"))
import env_trace
import forkd

TRACE = "FORKD_TRACE" in os.environ
TASK = os.path.join(ROOT, "bench/trace-tasks/cel-js-106")
IMAGE = "forkd-env-throughput"
with open(os.path.join(TASK, "fix.patch"), "rb") as patch:
    FIX = base64.b64encode(patch.read()).decode()
with open(os.path.join(TASK, "task")) as task:
    FIELDS = dict(line.rstrip("\n").split("=", 1) for line in task)
STEPS = ["git log --oneline | head -3; ls",
         "sed -n 225,265p lib/operators.js",
         f"echo {FIX} | base64 -d | git apply",
         f"{FIELDS['test']} > /tmp/test.log 2>&1; tail -8 /tmp/test.log"]


def call(*args, input=""):
    done = subprocess.run(args, input=input, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if done.returncode != 0:
        raise RuntimeError(f"{' '.join(args)[:200]}: exit {done.returncode}: {done.stderr[-500:]}{done.stdout[-500:]}")
    return done.stdout


class ForkdSide:
    def __init__(self):
        self.env = forkd.Env.from_task(TASK)

    def reset(self):
        self.env.reset()

    def step(self, command):
        output, code = self.env.step(command)
        if code != 0:
            raise RuntimeError(f"{command[:80]}: exit {code}: {output[-500:]}")

    def reward(self):
        return self.env.reward()

    def close(self):
        self.env.close()


LIMITS = ["--init", "--network", "none", "--cpus", "2", "--memory", "1g"]
TEST = f"git checkout -q HEAD -- {FIELDS['protect']} && {FIELDS['test']}"


def passed(output):
    return float(f"pass {FIELDS['expect_passes']}\n" in output and "fail 0\n" in output)


class DockerSide:
    container = None

    def reset(self):
        self.close()
        self.container = call("docker", "run", "-d", *LIMITS, IMAGE, "sleep", "infinity").strip()

    def step(self, command):
        return call("docker", "exec", self.container, "sh", "-c", command)

    def reward(self):
        return passed(self.step(TEST))

    def close(self):
        if self.container:
            call("docker", "rm", "-f", self.container)
            self.container = None


class DockerCleanSide(DockerSide):
    def reward(self):
        diff = self.step("git add -A && git diff --cached --binary HEAD")
        return passed(call("docker", "run", "--rm", "-i", *LIMITS, IMAGE, "sh", "-c", f"git apply && {TEST}", input=diff))


SIDES = {"forkd": ForkdSide, "docker": DockerSide, "docker-clean": DockerCleanSide}


def worker(side, left, lock, times):
    while True:
        with lock:
            if left[0] == 0:
                return
            left[0] -= 1
        marks = [time.perf_counter()]
        side.reset()
        marks.append(time.perf_counter())
        for command in STEPS:
            side.step(command)
        marks.append(time.perf_counter())
        reward = side.reward()
        marks.append(time.perf_counter())
        if reward != 1.0:
            raise RuntimeError(f"{type(side).__name__}: reward {reward}")
        times.append([round(b - a, 4) for a, b in zip(marks, marks[1:])])


def job(name, level, episodes):
    """One side at one level: a warm-up episode per worker, then the timed ones, whose last environments are removed too."""
    sides = [SIDES[name]() for _ in range(level)]
    try:
        with ThreadPoolExecutor(level) as pool:
            def run(total, times):
                left, lock = [total], threading.Lock()
                for done in [pool.submit(worker, side, left, lock, times) for side in sides]:
                    done.result()
            run(level, [])
            times, start, began, mono = [], time.perf_counter(), time.time(), env_trace.now()
            used = resource.getrusage(resource.RUSAGE_CHILDREN)
            run(episodes, times)
            list(pool.map(lambda side: side.close(), sides))
            wall = time.perf_counter() - start
            after = resource.getrusage(resource.RUSAGE_CHILDREN)
    finally:
        for side in sides:
            side.close()
    reset, steps, reward = zip(*times)
    return {"side": name, "level": level, "episodes": episodes, "wall_s": round(wall, 2), "mono": [mono, env_trace.now()],
            "commands_cpu_s": round(after.ru_utime + after.ru_stime - used.ru_utime - used.ru_stime, 2), "began": began, "ended": time.time(),
            "per_hour": round(3600 * episodes / wall), "reset_s": reset, "steps_s": steps, "reward_s": reward}


def power():
    return "AC" if "AC Power" in call("pmset", "-g", "batt") else "battery"


def build_image(work):
    with open(os.path.join(ROOT, "guest/rootfs.key")) as f:
        root = f"forkd-guest-root:{f.read().strip()}"
    if not call("docker", "images", "-q", root):
        sys.exit(f"no {root} in Docker, the image guest/rootfs.img was made from: rebuild it with make guest")
    context = os.path.join(work, "image")
    os.mkdir(context)
    call("git", "clone", "-q", os.path.join(TASK, "base.bundle"), os.path.join(context, "repo"))
    with open(os.path.join(context, "Dockerfile"), "w") as f:
        f.write(f"FROM {root}\nCOPY repo /workspace\nWORKDIR /workspace\nRUN git config --system --add safe.directory /workspace\n")
    call("docker", "build", "-q", "-t", IMAGE, context)


def peak(samples, run):
    column = 1 if run["side"] == "forkd" else 2
    seen = [float(s[column]) for s in samples if run["began"] <= float(s[0]) <= run["ended"]]
    return round(max(seen)) if seen else None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("out")
    parser.add_argument("--levels", default="1,4,8,16")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--sides", default="forkd,docker,docker-clean")
    parser.add_argument("--pool", default="4", help="the daemon's warm VMs")
    parser.add_argument("--battery", action="store_true", help="run on battery; the results say so")
    args = parser.parse_args()
    levels, names, source = [int(n) for n in args.levels.split(",")], args.sides.split(","), power()
    if source != "AC" and not args.battery:
        sys.exit("on battery: plug in, or pass --battery")
    os.makedirs(args.out)
    work = tempfile.mkdtemp(prefix="forkd-throughput.", dir="/tmp")
    home = os.environ["FORKD_HOME"] = os.path.join(work, "home")
    os.mkdir(home)
    awake = subprocess.Popen(["caffeinate", "-i", "-w", str(os.getpid())])
    runs, log = [], open(os.path.join(args.out, "daemon.log"), "w+")
    daemon = sampler = None
    try:
        if names != ["forkd"]:
            build_image(work)
        daemon = subprocess.Popen([forkd.FORKD, "daemon", "--pool", args.pool], stdout=log, stderr=log)
        while f"{args.pool} warm VM" not in open(log.name).read():
            if daemon.poll() is not None:
                sys.exit("the daemon stopped")
            time.sleep(0.1)
        if TRACE:
            env_trace.install()
            saturation = env_trace.Saturation(daemon.pid)
            saturation.start()
        for number in range(args.rounds):
            for level in levels:
                for name in names if number % 2 == 0 else names[::-1]:
                    runs.append({"round": number + 1, **job(name, level, max(16, 8 * level))})
                    print(f"round {number + 1}  {name:12} at {level:2}: {runs[-1]['per_hour']:5} episodes/hour", flush=True)
        # memory has a round of its own: the sampler takes CPU time, which is what every side runs out of
        sampled = []
        if not TRACE:
            memory = open(os.path.join(args.out, "memory.tsv"), "w")
            sampler = subprocess.Popen([sys.executable, "-I", os.path.join(ROOT, "bench/harbor/memsample.py"), home, "0.5"], stdout=memory)
            for level in levels:
                for name in names:
                    sampled.append(job(name, level, max(16, 8 * level)))
                    print(f"memory   {name:12} at {level:2}: {sampled[-1]['per_hour']:5} episodes/hour, not counted", flush=True)
        if power() != source:
            sys.exit(f"the power source changed from {source} during the run: not comparable, nothing written")
        if sampled:
            with open(os.path.join(args.out, "memory.tsv")) as f:
                samples = [line.split("\t") for line in f.read().splitlines() if line.count("\t") == 3]
            for run in sampled:
                run["peak_mb"] = peak(samples, run)
        with open(os.path.join(args.out, "runs.json"), "w") as f:
            json.dump({"power": source, "date": time.strftime("%Y-%m-%d"), "steps": len(STEPS), "pool": args.pool, "runs": runs, "memory_runs": sampled}, f, indent=1)
        print(f"\non {source}, {args.rounds} rounds, median [range] of the rounds; p50 over all episodes\n")
        print("| Concurrent | Side | Episodes/hour | reset p50 | 4 steps p50 | reward p50 | Peak VM memory |\n|---|---|---|---|---|---|---|")
        for level in levels:
            for name in names:
                mine = [r for r in runs if (r["level"], r["side"]) == (level, name)]
                rates = [r["per_hour"] for r in mine]
                memories = [r["peak_mb"] for r in sampled if (r["level"], r["side"]) == (level, name) and r["peak_mb"] is not None]
                p50 = [statistics.median(x for r in mine for x in r[key]) for key in ("reset_s", "steps_s", "reward_s")]
                print(f"| {level} | {name} | {statistics.median(rates):,.0f} [{min(rates):,}-{max(rates):,}] | {p50[0] * 1000:.0f} ms | "
                      f"{p50[1]:.2f} s | {p50[2]:.2f} s | {f'{max(memories) / 1024:.1f} GB' if memories else 'not sampled'} |")
        if TRACE:
            saturation.stop = True
            saturation.iostat.terminate()
            env_trace.summarize(args.out, log.name, [(r["level"], r["round"], *r["mono"], r["commands_cpu_s"], r["episodes"]) for r in runs if r["side"] == "forkd"], saturation)
    finally:
        for process in (sampler, daemon, awake):
            if process:
                process.terminate()
                process.wait()
        log.close()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
