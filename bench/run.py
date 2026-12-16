#!/usr/bin/env python3
"""Benchmark: start 8 isolated agents, each with its own copy of a Next.js repo and its node_modules.

Compares git worktree alone and git worktree + Docker (node_modules copied with cp -R, cloned per file with cp -c, or
cloned as one directory with clonefile(2)) against forkd (cold boot and warm pool).
Usage: bench/run.py [--reps N]   (from the repo root; needs ./forkd, guest/, and Docker running)
       bench/run.py --latency [--runs N] [--gap S] [-- CMD...]   (per-step timing of `forkd run -- CMD`, default
                                          `true`: N first runs, each on a new sandbox from the pool, and N repeat runs
                                          on one sandbox's kept VM, sleeping S seconds (default 0) before each; no Docker)
       bench/run.py --mcp [--runs N] [--gap S] [--trace]   (forkd_run `true` round trips through `forkd mcp` over
                                          stdio: N first calls, each on a new sandbox, and N repeat calls on one; no Docker)
       bench/run.py --memory [--pressure]   (phys_footprint of 8 kept sandboxes at rest and after loading the repo's
                                          dependencies in node; with --pressure, also simulates memory pressure with
                                          `sudo memory_pressure -S` (asks for a password) and times the stops; no Docker)
       bench/run.py --create [--reps N]   (where `forkd create` spends its time: N rounds of 8 creates like the start
                                          benchmark, each traced step's median, first create of a round apart; no Docker)
       bench/run.py --burst [--runs N] [--sandboxes K]   (N back-to-back `forkd run -- true`, default 40, spread
                                          over K sandboxes, default 1, without waiting between runs; no Docker)
"""

import atexit
import ctypes
import json
import os
import platform
import shutil
import signal
import statistics
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FORKD = os.path.join(ROOT, "forkd")
BENCH = os.environ.get("BENCH_DIR", "/tmp/forkd-bench")
REPO = os.path.join(BENCH, "repo")
HOME = os.path.join(BENCH, "home")
AGENTS = 8
IMAGE = "node:24-alpine"
CHECK = "test -d node_modules/next"
ENV = dict(os.environ, FORKD_HOME=HOME)

PACKAGE_JSON = {
    "name": "bench-app",
    "private": True,
    "version": "1.0.0",
    "scripts": {"dev": "next dev", "build": "next build", "lint": "eslint ."},
    "dependencies": {"next": "^15", "react": "^19", "react-dom": "^19"},
    "devDependencies": {
        "typescript": "^5",
        "@types/node": "^22",
        "@types/react": "^19",
        "@types/react-dom": "^19",
        "eslint": "^9",
        "eslint-config-next": "^15",
    },
}


def sh(*args, check=True, quiet=True, **kwargs):
    out = subprocess.DEVNULL if quiet else None
    return subprocess.run(args, check=check, stdout=out, stderr=out, env=ENV, **kwargs)


def free_mb():
    st = os.statvfs(BENCH)
    return st.f_bavail * st.f_frsize / 1024 / 1024


def disk_used_since(before):
    subprocess.run(["sync"])
    return max(0.0, before - free_mb())


def parallel(fn, items):
    with ThreadPoolExecutor(max_workers=len(items)) as pool:
        results = list(pool.map(fn, items))
    if not all(results):
        raise RuntimeError("an agent failed to start")


def setup():
    os.makedirs(BENCH, exist_ok=True)
    if os.path.isfile(os.path.join(REPO, "package.json")) and os.path.isfile(os.path.join(REPO, "node_modules", "next", "package.json")):
        return
    # macOS deletes old files under /tmp but leaves the folders, so a half-deleted repo is rebuilt from scratch
    shutil.rmtree(REPO, ignore_errors=True)
    print("setting up the benchmark repo (npm install in Docker, needs network)...", flush=True)
    os.makedirs(os.path.join(REPO, "app"), exist_ok=True)
    with open(os.path.join(REPO, "package.json"), "w") as f:
        json.dump(PACKAGE_JSON, f, indent=2)
    with open(os.path.join(REPO, ".gitignore"), "w") as f:
        f.write("node_modules/\n.next/\n")
    with open(os.path.join(REPO, "app", "page.tsx"), "w") as f:
        f.write("export default function Page() {\n  return <h1>bench</h1>;\n}\n")
    with open(os.path.join(REPO, "app", "layout.tsx"), "w") as f:
        f.write("export default function RootLayout({ children }: { children: React.ReactNode }) {\n"
                "  return <html lang=\"en\"><body>{children}</body></html>;\n}\n")
    sh("docker", "pull", "-q", IMAGE)
    sh("docker", "run", "--rm", "-v", f"{REPO}:/app", "-w", "/app", IMAGE,
       "npm", "install", "--no-audit", "--no-fund", quiet=False)
    sh("git", "-C", REPO, "init", "-q")
    sh("git", "-C", REPO, "add", "-A")
    sh("git", "-C", REPO, "-c", "user.name=bench", "-c", "user.email=bench@localhost", "commit", "-qm", "bench app")


def repo_facts():
    size = subprocess.run(["du", "-sk", os.path.join(REPO, "node_modules")], capture_output=True, text=True)
    files = subprocess.run(["find", os.path.join(REPO, "node_modules"), "-type", "f"], capture_output=True, text=True)
    with open(os.path.join(REPO, "node_modules", "next", "package.json")) as f:
        next_version = json.load(f)["version"]
    return {
        "node_modules_mb": round(int(size.stdout.split()[0]) / 1024),
        "node_modules_files": len(files.stdout.splitlines()),
        "next_version": next_version,
    }


# ---------- git worktree (+ Docker) ----------

LIBC = ctypes.CDLL(None, use_errno=True)


def clonefile(src, dst):
    if LIBC.clonefile(src.encode(), dst.encode(), 0) != 0:
        raise OSError(ctypes.get_errno(), f"clonefile {src}")
    return True


def worktree_agents(copy, docker):
    worktrees = [os.path.join(BENCH, "wt", f"agent{i}") for i in range(AGENTS)]
    before = free_mb()
    start = time.perf_counter()
    for wt in worktrees:
        sh("git", "-C", REPO, "worktree", "add", "-q", "--detach", wt)
    src = os.path.join(REPO, "node_modules")
    if copy == "clonefile":
        parallel(lambda wt: clonefile(src, os.path.join(wt, "node_modules")), worktrees)
    else:
        cp = {"cp -c": ["cp", "-c", "-R"], "cp": ["cp", "-R"]}[copy]
        parallel(lambda wt: sh(*cp, src, os.path.join(wt, "node_modules")).returncode == 0, worktrees)
    prepared = time.perf_counter()
    if docker:
        parallel(lambda wt: sh("docker", "run", "--rm", "-v", f"{wt}:/app", "-w", "/app", IMAGE, "sh", "-c", CHECK,
                               check=False).returncode == 0, worktrees)
    else:
        parallel(lambda wt: sh("sh", "-c", CHECK, check=False, cwd=wt).returncode == 0, worktrees)
    end = time.perf_counter()
    disk = disk_used_since(before)
    for wt in worktrees:
        shutil.rmtree(wt, ignore_errors=True)
    sh("git", "-C", REPO, "worktree", "prune")
    return end - start, prepared - start, end - prepared, disk


# ---------- forkd ----------

def forkd_agents():
    names = [f"agent{i}" for i in range(AGENTS)]
    before = free_mb()
    start = time.perf_counter()
    for name in names:
        sh(FORKD, "create", REPO, "--name", name)
    prepared = time.perf_counter()
    parallel(lambda n: sh(FORKD, "run", n, "--", "sh", "-c", CHECK, check=False).returncode == 0, names)
    end = time.perf_counter()
    disk = disk_used_since(before)
    sh(FORKD, "rm", *names)
    sh(FORKD, "gc")
    wait_for_deletes()
    return end - start, prepared - start, end - prepared, disk


def wait_for_deletes(timeout=120):
    # rm finishes deleting in the background; the worktree rows delete before their next rep, so forkd's must too
    deadline = time.time() + timeout
    while os.listdir(os.path.join(HOME, "tmp")):
        if time.time() > deadline:
            raise RuntimeError("forkd rm's background deletes never finished")
        time.sleep(0.1)


DAEMONS = []


def spawn_daemon(binary, pool, env, out):
    daemon = subprocess.Popen([binary, "daemon", "--pool", str(pool)], stdout=out, stderr=out, env=env)
    DAEMONS.append(daemon)
    return daemon


@atexit.register
def stop_daemons():
    for daemon in DAEMONS:
        if daemon.poll() is None:
            daemon.terminate()
            try:
                daemon.wait(30)
            except subprocess.TimeoutExpired:
                daemon.kill()
                daemon.wait()


# atexit runs on a normal exit, an exception and Ctrl-C, but not when a signal kills the process; these become exits
for _sig in (signal.SIGTERM, signal.SIGHUP):
    signal.signal(_sig, lambda sig, frame: sys.exit(128 + sig))


def start_daemon(pool):
    log = open(os.path.join(BENCH, "daemon.log"), "w")
    daemon = spawn_daemon(FORKD, pool, ENV, log)
    wait_for_pool(pool)
    return daemon


def wait_for_pool(pool, timeout=60):
    deadline = time.time() + timeout
    while time.time() < deadline:
        with open(os.path.join(BENCH, "daemon.log")) as f:
            lines = [l for l in f if "warm VM" in l and "ready" in l]
        if lines and lines[-1].split()[1] == str(pool):
            return
        time.sleep(0.2)
    raise RuntimeError("warm pool never filled")


# ---------- memory ----------

def vm_processes():
    out = subprocess.run(["ps", "-axo", "pid=,rss=,comm="], capture_output=True, text=True).stdout
    procs = {}
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[2].endswith("com.apple.Virtualization.VirtualMachine"):
            procs[int(parts[0])] = int(parts[1]) / 1024
    return procs


def memory_forkd(warm):
    names = [f"mem{i}" for i in range(AGENTS)]
    for name in names:
        sh(FORKD, "create", REPO, "--name", name)
    baseline = set(vm_processes())
    daemon = start_daemon(AGENTS) if warm else None
    pool_pids = set(vm_processes()) - baseline
    idle_pool = sum(vm_processes()[p] for p in pool_pids)
    runners = [subprocess.Popen([FORKD, "run", n, "--", "sleep", "12"], env=ENV,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for n in names]
    time.sleep(6)
    now = vm_processes()
    agent_pids = pool_pids if warm else set(now) - baseline
    agents = sum(now.get(p, 0) for p in agent_pids)
    refill = sum(rss for p, rss in now.items() if p not in baseline and p not in agent_pids)
    for r in runners:
        r.wait()
    if daemon:
        daemon.terminate()
        daemon.wait()
    sh(FORKD, "rm", *names)
    sh(FORKD, "gc")
    return {"agents_mb": round(agents), "idle_pool_mb": round(idle_pool), "pool_refill_mb": round(refill)}


def memory_docker():
    names = [f"forkd-bench-mem{i}" for i in range(AGENTS)]
    before = sum(vm_processes().values())
    for name in names:
        sh("docker", "run", "-d", "--rm", "--name", name, "-v", f"{REPO}:/app:ro", IMAGE, "sleep", "30")
    time.sleep(4)
    stats = subprocess.run(["docker", "stats", "--no-stream", "--format", "{{.MemUsage}}", *names],
                           capture_output=True, text=True).stdout.split("\n")
    containers = 0.0
    for line in filter(None, stats):
        used = line.split("/")[0].strip()
        value, unit = float(used[:-3]), used[-3:]
        containers += value / 1024 if unit == "KiB" else value * 1024 if unit == "GiB" else value
    vm_growth = sum(vm_processes().values()) - before
    for name in names:
        sh("docker", "rm", "-f", name, check=False)
    docker_vm = max(vm_processes().values(), default=0)
    return {"containers_mb": round(containers), "docker_vm_growth_mb": round(max(0, vm_growth)),
            "docker_vm_rss_mb": round(docker_vm)}


# ---------- main ----------

def pct(values, q):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, max(0, round(q * len(ordered) + 0.5) - 1))]


def measure(name, fn, reps):
    times, preps, starts, disks = [], [], [], []
    for i in range(reps):
        t, p, s, d = fn()
        times.append(t)
        preps.append(p)
        starts.append(s)
        disks.append(d)
        print(f"  {name} run {i + 1}/{reps}: {t * 1000:.0f} ms (files {p * 1000:.0f} + start {s * 1000:.0f}), {d:.0f} MB",
              flush=True)
    return {"reps": reps, "p50_ms": round(statistics.median(times) * 1000), "p95_ms": round(pct(times, 0.95) * 1000),
            "files_p50_ms": round(statistics.median(preps) * 1000), "start_p50_ms": round(statistics.median(starts) * 1000),
            "disk_mb_p50": round(statistics.median(disks)), "times_ms": [round(t * 1000) for t in times]}


# ---------- per-step latency of one run ----------

LATENCY_POOL = 4
GUEST_STEPS = ["mounted", "mount_logged", "exec_logged", "forked", "drained", "reaped"]


def ready_lines(log):
    with open(log) as f:
        return sum(1 for l in f if "warm VM" in l and "ready" in l)


def wait_for_ready_lines(log, count, timeout=60):
    deadline = time.time() + timeout
    while ready_lines(log) < count:
        if time.time() > deadline:
            raise RuntimeError("warm pool never refilled")
        time.sleep(0.01)


def traced_run(env, command, sandbox="tiny"):
    spawn = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
    r = subprocess.run([FORKD, "run", sandbox, "--", *command], env=dict(env, FORKD_TRACE=str(spawn)),
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    end = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
    line = next((l for l in r.stderr.splitlines() if l.startswith("forkd trace: ")), None)
    if r.returncode != 0 or line is None:
        sys.exit(f"traced run failed (exit {r.returncode}); rebuild the guest with make guest if it predates tracing:\n{r.stderr}")
    m = dict(kv.split("=", 1) for kv in line[len("forkd trace: "):].split())
    t = {k: int(v) for k, v in m.items() if k != "guest"}
    g = dict(zip(GUEST_STEPS, (int(v) for v in m["guest"].split(","))))
    if len(g) != len(GUEST_STEPS):
        sys.exit(f"guest sent {len(g)} marks, expected {len(GUEST_STEPS)}; rebuild with make guest")
    guest_total = g["reaped"]
    return {
        "process start (spawn, exec, dyld, to main)": t["main"] - t["spawn"],
        "client setup (args, meta, lock)": t["ready"] - t["main"],
        "connect, daemon reads request": t["received"] - t["ready"],
        "daemon validates request": t["parsed"] - t["received"],
        "wait for a warm VM": t["handover"] - t["parsed"],
        "virtio-fs share swap": t["share"] - t["handover"],
        "proxy attach": t["proxy"] - t["share"],
        "vsock connect to guest": t["connected"] - t["proxy"],
        "reply + vsock fd to client": t["fd"] - t["connected"],
        "client sends exec": t["sent"] - t["fd"],
        "guest: mount /workspace": g["mounted"],
        "guest: console printf (mounted)": g["mount_logged"] - g["mounted"],
        "guest: console printf (exec)": g["exec_logged"] - g["mount_logged"],
        "guest: pipes + fork": g["forked"] - g["exec_logged"],
        "guest: child execs, runs, exits": g["drained"] - g["forked"],
        "guest: waitpid": g["reaped"] - g["drained"],
        "vsock transit, both ways": (t["exit"] - t["sent"]) - guest_total,
        "client wrap-up (trace frame, net log)": t["done"] - t["exit"],
        "process exit + reap": end - t["done"],
        "total": end - t["spawn"],
    }


def create_tiny(env, name):
    subprocess.run([FORKD, "create", os.path.join(BENCH, "tiny"), "--name", name], check=True,
                   stdout=subprocess.DEVNULL, env=env)


def start_tiny_daemon(names=("tiny",)):
    home = os.path.join(BENCH, "latency-home")
    tiny = os.path.join(BENCH, "tiny")
    log = os.path.join(BENCH, "latency-daemon.log")
    env = dict(os.environ, FORKD_HOME=home)
    shutil.rmtree(home, ignore_errors=True)
    os.makedirs(tiny, exist_ok=True)
    with open(os.path.join(tiny, "README"), "w") as f:
        f.write("one file\n")
    for name in names:
        create_tiny(env, name)
    with open(log, "w") as out:
        start = time.monotonic()
        daemon = spawn_daemon(FORKD, LATENCY_POOL, env, out)
    try:
        wait_for_ready_lines(log, LATENCY_POOL)
    except BaseException:
        daemon.terminate()
        raise
    return env, log, daemon, time.monotonic() - start


def burst(runs, sandboxes):
    names = [f"tiny-{i}" for i in range(sandboxes)]
    env, log, daemon, fill = start_tiny_daemon(names)
    try:
        start = time.monotonic()
        samples = [traced_run(env, ["true"], names[i % sandboxes]) for i in range(runs)]
        elapsed = time.monotonic() - start
    finally:
        daemon.terminate()
        daemon.wait()
    ms = lambda key: [s[key] / 1e6 for s in samples]
    total, wait = ms("total"), ms("wait for a warm VM")
    print(f"\n{runs} back-to-back `forkd run -- true` across {sandboxes} sandbox(es), --pool {LATENCY_POOL} "
          f"(filled in {fill:.2f} s)\n")
    print(f"runs/s: {runs / elapsed:.1f} ({elapsed:.1f} s)")
    print(f"total ms: p50 {statistics.median(total):.1f}, max {max(total):.0f}")
    print(f"waited for a VM (> 1 ms): {sum(1 for w in wait if w > 1)} of {runs} runs, max {max(wait):.0f} ms")


def latency(runs, command, gap):
    env, log, daemon, _ = start_tiny_daemon()
    try:
        first = []
        for i in range(runs):
            name = f"first-{i}"
            create_tiny(env, name)
            # the same idle gap before every traced run in both series: launch and wake-up costs depend on it
            time.sleep(gap)
            first.append(traced_run(env, command, name))
            subprocess.run([FORKD, "rm", name], check=True, stdout=subprocess.DEVNULL, env=env)
            # each first run takes a pool VM; wait for its replacement so every first run gets a warm one
            wait_for_ready_lines(log, LATENCY_POOL + i + 1)
        subprocess.run([FORKD, "run", "tiny", "--", *command], check=True, stdout=subprocess.DEVNULL, env=env)
        time.sleep(1)
        repeat = []
        for _ in range(runs):
            time.sleep(gap)
            repeat.append(traced_run(env, command))
    finally:
        daemon.terminate()
        daemon.wait()

    us = lambda ns: f"{ns / 1000:,.0f}"
    print(f"\n`forkd run <sandbox> -- {' '.join(command)}`, {runs} first runs (each on a new sandbox, from the pool) "
          f"and {runs} repeat runs (one sandbox's kept VM), --pool {LATENCY_POOL}, {gap} s idle before each, times in µs, clock resolution 1 µs\n")
    print("| Step | first p50 | first p99 | repeat p50 | repeat p99 |")
    print("|---|---:|---:|---:|---:|")
    sums = [0, 0]
    for step in first[0]:
        cells = []
        for k, samples in enumerate((first, repeat)):
            values = [s[step] for s in samples]
            p50 = statistics.median(values)
            if step != "total":
                sums[k] += p50
            cells += [us(p50), us(pct(values, 0.99))]
        print(f"| {'**total**' if step == 'total' else step} | " + " | ".join(cells) + " |")
    print(f"\nsum of step p50s: first {us(sums[0])} µs, repeat {us(sums[1])} µs")


class McpServer:
    def __init__(self, env):
        self.proc = subprocess.Popen([FORKD, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=env, text=True, bufsize=1)
        self.next_id = 0
        self.request("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                    "clientInfo": {"name": "bench", "version": "1"}})

    def request(self, method, params):
        self.next_id += 1
        self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params}) + "\n")
        self.proc.stdin.flush()
        reply = json.loads(self.proc.stdout.readline())
        if "result" not in reply:
            raise RuntimeError(f"mcp error: {reply}")
        return reply["result"]

    def run(self, sandbox, command, **extra):
        """Returns (result, sent_ns, answered_ns), both on CLOCK_MONOTONIC."""
        sent = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
        result = self.request("tools/call", {"name": "forkd_run",
                                             "arguments": {"sandbox": sandbox, "command": command, **extra}})
        return result, sent, time.clock_gettime_ns(time.CLOCK_MONOTONIC)

    def trace(self):
        line = self.proc.stderr.readline()
        while not line.startswith("forkd trace: "):
            line = self.proc.stderr.readline()
        m = dict(kv.split("=", 1) for kv in line[len("forkd trace: "):].split())
        return {k: int(v) for k, v in m.items() if k not in ("guest", "spawn")}, \
            dict(zip(GUEST_STEPS, (int(v) for v in m["guest"].split(","))))

    def close(self):
        self.proc.stdin.close()
        self.proc.wait()


def mcp_steps(sent, answered, t, g):
    return {
        "request reaches the server": t["main"] - sent,
        "parse, args, meta, lock": t["ready"] - t["main"],
        "daemon round trip (allow list, VM check)": t["fd"] - t["ready"],
        "send exec": t["sent"] - t["fd"],
        "guest: until fork": g["forked"],
        "guest: child execs, runs, exits": g["drained"] - g["forked"],
        "guest: waitpid": g["reaped"] - g["drained"],
        "vsock transit, both ways": (t["exit"] - t["sent"]) - g["reaped"],
        "after exit (trace frame, network log)": t["done"] - t["exit"],
        "format and send the response": answered - t["done"],
        "total": answered - sent,
    }


def mcp_bench(runs, gap, trace):
    env, log, daemon, _ = start_tiny_daemon()
    if trace:
        env = dict(env, FORKD_TRACE="1")
    server = McpServer(env)
    series = {"first": [], "repeat": []}
    try:
        for i in range(runs):
            name = f"first-{i}"
            create_tiny(env, name)
            time.sleep(gap)
            series["first"].append(server.run(name, "true"))
            if trace:
                series["first"][-1] += server.trace()
            subprocess.run([FORKD, "rm", name], check=True, stdout=subprocess.DEVNULL, env=env)
            wait_for_ready_lines(log, LATENCY_POOL + i + 1)
        server.run("tiny", "true")
        if trace:
            server.trace()
        for _ in range(runs):
            time.sleep(gap)
            series["repeat"].append(server.run("tiny", "true"))
            if trace:
                series["repeat"][-1] += server.trace()
    finally:
        server.close()
        daemon.terminate()
        daemon.wait()
    for name, calls in series.items():
        bad = [c[0] for c in calls if c[0].get("isError") or not c[0]["content"][0]["text"].startswith("exit code: 0")]
        if bad:
            sys.exit(f"{len(bad)} {name} calls failed, e.g. {bad[0]}")

    us = lambda ns: f"{ns / 1000:,.0f}"
    print(f"\nforkd_run `true` through `forkd mcp` stdio, {runs} first calls (new sandbox each) and {runs} repeat calls "
          f"(one sandbox), {gap} s idle before each, times in µs\n")
    if not trace:
        print("| | p50 | p99 |\n|---|---:|---:|")
        for name, calls in series.items():
            values = [c[2] - c[1] for c in calls]
            print(f"| {name} | {us(statistics.median(values))} | {us(pct(values, 0.99))} |")
        return
    print("| Step | first p50 | first p99 | repeat p50 | repeat p99 |\n|---|---:|---:|---:|---:|")
    steps = {name: [mcp_steps(c[1], c[2], c[3], c[4]) for c in calls] for name, calls in series.items()}
    for step in steps["first"][0]:
        cells = []
        for name in series:
            values = [s[step] for s in steps[name]]
            cells += [us(statistics.median(values)), us(pct(values, 0.99))]
        print(f"| {'**total**' if step == 'total' else step} | " + " | ".join(cells) + " |")


# ---------- memory of kept sandboxes ----------

WORKLOAD = "node -e \"require('typescript'); require('eslint'); require('next/dist/server/next'); require('react-dom/server')\""


def footprint_mb(pid):
    out = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if "Footprint:" in line:
            value, unit = line.split("Footprint:")[1].split()[:2]
            return float(value) / (1024 if unit == "KB" else 1) * (1024 if unit == "GB" else 1)
    return 0.0


def kept_vms(home):
    """pid -> sandbox name for each VM process holding a console log that a bench command tagged.

    Found by the log file, not the process name: Docker Desktop's VM has the same name."""
    vms = {}
    for log in os.listdir(os.path.join(home, "pool")):
        path = os.path.join(home, "pool", log)
        with open(path, errors="replace") as f:
            tags = [l.split("forkd-bench-agent=")[1].split()[0] for l in f if "forkd-bench-agent=" in l]
        pids = subprocess.run(["lsof", "-t", path], capture_output=True, text=True).stdout.split()
        for pid in pids:
            comm = subprocess.run(["ps", "-o", "comm=", "-p", pid], capture_output=True, text=True).stdout
            if tags and comm.strip().endswith("com.apple.Virtualization.VirtualMachine"):
                vms[int(pid)] = tags[-1]
    return vms


def memory_bench(pressure):
    setup()
    home = os.path.join(BENCH, "memory-home")
    env = dict(os.environ, FORKD_HOME=home)
    shutil.rmtree(home, ignore_errors=True)
    names = [f"agent{i}" for i in range(AGENTS)]
    for name in names:
        subprocess.run([FORKD, "create", REPO, "--name", name], check=True, stdout=subprocess.DEVNULL, env=env)
    log = os.path.join(BENCH, "memory-daemon.log")
    with open(log, "w") as out:
        daemon = spawn_daemon(FORKD, AGENTS, env, out)
    rows = {}
    try:
        wait_for_ready_lines(log, AGENTS)

        def run_all(command):
            for name in names:
                r = subprocess.run([FORKD, "run", name, "--", "sh", "-c", f"echo forkd-bench-agent={name} > /dev/console; {command}"],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, env=env)
                if r.returncode != 0:
                    sys.exit(f"{name}: `{command}` failed (exit {r.returncode}): {r.stderr.strip()}")

        def sample():
            time.sleep(5)
            vms = kept_vms(home)
            if sorted(vms.values()) != sorted(names):
                sys.exit(f"expected one VM per agent, found {sorted(vms.values())}")
            return [footprint_mb(pid) for pid in vms]

        run_all("true")
        rows["at rest, after one `true`"] = sample()
        run_all(WORKLOAD)
        rows["after loading typescript, eslint, next, react-dom in node"] = sample()

        stops = None
        if pressure:
            seconds = 10 * AGENTS + 30
            print(f"simulating a memory pressure warning for {seconds} s (sudo asks for your password)...", flush=True)
            with open(log) as f:
                seen = len(f.readlines())
            sim = subprocess.Popen(["sudo", "memory_pressure", "-S", "-l", "warn", "-s", str(seconds)], stdout=subprocess.DEVNULL)
            start = None
            stops = []
            while sim.poll() is None and len(stops) < AGENTS:
                if start is None and subprocess.run(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"],
                                                    capture_output=True, text=True).stdout.strip() != "1":
                    start = time.monotonic()
                with open(log) as f:
                    new = f.readlines()[seen:]
                for line in new:
                    if "memory pressure" in line and start is not None:
                        stops.append(time.monotonic() - start)
                seen += len(new)
                time.sleep(0.1)
            sim.wait()
            time.sleep(2)
            left = [footprint_mb(pid) for pid in kept_vms(home)]
            rows["after a simulated pressure warning"] = left
    finally:
        daemon.terminate()
        daemon.wait()

    print(f"\n{AGENTS} kept sandboxes (default-size VMs), phys_footprint of their VM processes, --pool {AGENTS} (pool VMs not counted)\n")
    print("| State | VMs running | total | per VM, min / median / max |")
    print("|---|---:|---:|---|")
    for label, mbs in rows.items():
        spread = f"{min(mbs):.0f} / {statistics.median(mbs):.0f} / {max(mbs):.0f} MB" if mbs else "-"
        print(f"| {label} | {len(mbs)} | {sum(mbs):,.0f} MB | {spread} |")
    if stops is None:
        print("\nmemory pressure: not measured (run with --pressure; needs sudo)")
    else:
        print(f"\nmemory pressure warning: {len(stops)} of {AGENTS} VMs stopped; seconds after the level changed: "
              + ", ".join(f"{s:.1f}" for s in stops))



CREATE_STEPS = [("process start, exec forkd-core", "main"), ("store lock", "locked"), ("parse, checks", "setup"),
                ("dependency image (build once, then a lockfile hash)", "depsimage"), ("clone -> workspace", "clone"),
                ("find snapshot, copy index", "findsnapshot"), ("git add -A", "add"), ("git write-tree", "writetree"),
                ("clone workspace -> snapshot (first only)", "clonesnapshot"), ("save index", "saveindex"),
                ("upper, write meta", "meta"), ("print, exit, reap", "end")]
STEP_LABEL = {key: label for label, key in CREATE_STEPS}


def create_trace(reps):
    setup()
    names = [f"agent{i}" for i in range(AGENTS)]
    first, later = {}, {}
    for rep in range(reps):
        shutil.rmtree(HOME, ignore_errors=True)
        os.makedirs(os.path.join(HOME, "tmp"))
        for i, name in enumerate(names):
            spawn = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
            r = subprocess.run([FORKD, "create", REPO, "--name", name], env=dict(ENV, FORKD_TRACE=str(spawn)),
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, check=True)
            end = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
            line = next(l for l in r.stderr.splitlines() if l.startswith("forkd trace: "))
            marks, seen = {}, {}
            for kv in line[len("forkd trace: "):].split():
                k, v = kv.split("=")
                seen[k] = seen.get(k, 0) + 1
                marks[k if seen[k] == 1 else f"{k}#{seen[k]}"] = int(v)
            marks["end"] = end
            prev = spawn
            into = first if i == 0 else later
            for key, t in marks.items():
                into.setdefault(STEP_LABEL[key], []).append((t - prev) / 1e6)
                prev = t
            into.setdefault("total", []).append((end - spawn) / 1e6)
        sh(FORKD, "rm", *names)
        wait_for_deletes()
    print(f"\n`forkd create` of the benchmark repo, {reps} rounds of {AGENTS}, median ms per step\n")
    print("| Step | first create of a round | each later create |")
    print("|---|---:|---:|")
    for label in [l for l, _ in CREATE_STEPS] + ["total"]:
        cell = lambda d: f"{statistics.median(d[label]):.1f}" if label in d else "-"
        print(f"| {label} | {cell(first)} | {cell(later)} |")


def main():
    if "--create" in sys.argv:
        if not os.access(FORKD, os.X_OK):
            sys.exit("build forkd first: make && make guest")
        return create_trace(int(sys.argv[sys.argv.index("--reps") + 1]) if "--reps" in sys.argv else 10)
    if "--latency" in sys.argv:
        if not os.access(FORKD, os.X_OK):
            sys.exit("build forkd first: make && make guest")
        runs = int(sys.argv[sys.argv.index("--runs") + 1]) if "--runs" in sys.argv else 200
        command = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else ["true"]
        gap = float(sys.argv[sys.argv.index("--gap") + 1]) if "--gap" in sys.argv else 0
        return latency(runs, command, gap)
    if "--mcp" in sys.argv:
        if not os.access(FORKD, os.X_OK):
            sys.exit("build forkd first: make && make guest")
        runs = int(sys.argv[sys.argv.index("--runs") + 1]) if "--runs" in sys.argv else 200
        gap = float(sys.argv[sys.argv.index("--gap") + 1]) if "--gap" in sys.argv else 0
        return mcp_bench(runs, gap, "--trace" in sys.argv)
    if "--memory" in sys.argv:
        if not os.access(FORKD, os.X_OK):
            sys.exit("build forkd first: make && make guest")
        return memory_bench("--pressure" in sys.argv)
    if "--burst" in sys.argv:
        if not os.access(FORKD, os.X_OK):
            sys.exit("build forkd first: make && make guest")
        runs = int(sys.argv[sys.argv.index("--runs") + 1]) if "--runs" in sys.argv else 40
        sandboxes = int(sys.argv[sys.argv.index("--sandboxes") + 1]) if "--sandboxes" in sys.argv else 1
        return burst(runs, sandboxes)
    reps = int(sys.argv[sys.argv.index("--reps") + 1]) if "--reps" in sys.argv else 10
    if not os.access(FORKD, os.X_OK):
        sys.exit("build forkd first: make && make guest")
    setup()
    shutil.rmtree(HOME, ignore_errors=True)
    facts = repo_facts()
    print(f"repo: Next.js {facts['next_version']}, node_modules {facts['node_modules_mb']} MB "
          f"in {facts['node_modules_files']} files; {AGENTS} agents; {reps} reps (copy baseline: {max(3, reps // 2)})",
          flush=True)

    results = {}
    results["worktree + cp -c"] = measure("wt-cp-c", lambda: worktree_agents("cp -c", docker=False), reps)
    results["worktree + clonefile"] = measure("wt-clonefile", lambda: worktree_agents("clonefile", docker=False), reps)
    results["worktree + copy + Docker"] = measure("docker-copy", lambda: worktree_agents("cp", docker=True), max(3, reps // 2))
    results["worktree + APFS clone + Docker"] = measure("docker-clone", lambda: worktree_agents("cp -c", docker=True), reps)
    results["worktree + clonefile + Docker"] = measure("docker-clonefile", lambda: worktree_agents("clonefile", docker=True), reps)
    results["forkd (cold boot)"] = measure("forkd-cold", forkd_agents, reps)
    daemon = start_daemon(AGENTS)

    def warm_run():
        result = forkd_agents()
        wait_for_pool(AGENTS)
        return result

    results["forkd (warm pool)"] = measure("forkd-warm", warm_run, reps)
    daemon.terminate()
    daemon.wait()

    print("measuring memory with 8 agents alive...", flush=True)
    memory = {
        "forkd (cold boot)": memory_forkd(warm=False),
        "forkd (warm pool)": memory_forkd(warm=True),
        "Docker": memory_docker(),
    }

    report = {
        "date": time.strftime("%Y-%m-%d"),
        "machine": subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip(),
        "memory_gb": round(int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout) / 2**30),
        "macos": platform.mac_ver()[0],
        "docker": subprocess.run(["docker", "version", "--format", "{{.Server.Version}}"], capture_output=True, text=True).stdout.strip(),
        "power": subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True).stdout.splitlines()[0],
        "page_cache": "warm (cold-cache runs need sudo purge; not measured)",
        "repo": facts,
        "agents": AGENTS,
        "start": results,
        "memory": memory,
    }
    os.makedirs(os.path.join(ROOT, "bench", "results"), exist_ok=True)
    path = os.path.join(ROOT, "bench", "results", f"{report['date']}.json")
    with open(path, "w") as f:
        json.dump(report, f, indent=2)

    print(f"\nStart {AGENTS} isolated agents ({report['machine']}, {report['memory_gb']} GB, warm page cache)\n")
    print("| Approach | p50 | p95 | of which: copying files | starting environments | Extra disk |")
    print("|---|---|---|---|---|---|")
    for name, r in results.items():
        print(f"| {name} | {r['p50_ms']} ms | {r['p95_ms']} ms | {r['files_p50_ms']} ms | {r['start_p50_ms']} ms "
              f"| {r['disk_mb_p50']} MB |")
    print(f"\nmemory: {json.dumps(memory, indent=2)}")
    print(f"\nwrote {os.path.relpath(path, ROOT)}")


if __name__ == "__main__":
    main()
