#!/usr/bin/env python3
"""How race behaves with many agents at once, without paying for a model.

The agent is a replay of one recorded Claude Code run (bench/scale-replay.js): the same tool calls, the same model
waits, one request through forkd's proxy per turn, and the agent's recorded memory held for the whole run. The test is
tsc on the bench repo's app plus the lib5 task's node --test. The base is the Next.js bench repo (run.py's) with
bench/tree-tasks/lib5 copied in.

usage: bench/scale.py record OUT_DIR KEYFILE   one real Claude Code run (Haiku, at most 10 turns and $0.40), saved
                                               as OUT_DIR/recording.jsonl and OUT_DIR/trajectory.json
       bench/scale.py sweep OUT_DIR TRAJECTORY N... [--jobs J] [--race-args "..."]
                                               one race per N, in order; --jobs defaults to N (every agent at once),
                                               "--jobs default" leaves race's own default
                                               Writes OUT_DIR/N.json (with a sample per second), each racer's
                                               logs, and prints a table.
       bench/scale.py mcp-sweep OUT_DIR TRAJECTORY N... [--stagger S]
                                               the same, with each agent on the Mac and its tool calls going to its
                                               sandbox through its own forkd mcp; tests 5 at a time (cores / 2);
                                               --stagger spreads the agents' starts evenly over the first S seconds
       bench/scale.py report OUT_DIR N...      the table again, from what sweep saved
Needs ./forkd built, guest/, and run.py's bench repo (bench/run.py sets it up). Keeps the Mac awake with caffeinate.
"""
import ctypes
import json
import os
import re
import shlex
import shutil
import socket
import statistics
import subprocess
import sys
import threading
import time

import psutil

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run  # noqa: E402

ROOT = run.ROOT
SCALE = os.path.join(run.BENCH, "scale")
BASE = os.path.join(SCALE, "base")
HOME = os.path.join(SCALE, "home")
ENV = dict(os.environ, FORKD_HOME=HOME, FORKD_TRACE="1", ANTHROPIC_API_KEY="sk-ant-scale-bench-placeholder-not-a-real-key-0000")
POOL = 4
TEST = ("./node_modules/.bin/tsc --noEmit --jsx preserve --module esnext --moduleResolution bundler --target es2022 "
        "--strict --allowUmdGlobalAccess app/page.tsx app/layout.tsx && node --test test/*.test.js")
PROMPT = "Implement the five modules in src/ as README.md describes, so that node --test passes. Do not change test/."
CC = "@anthropic-ai/claude-code@2.1.346"


def prepare_base():
    if os.path.isdir(BASE):
        shutil.rmtree(BASE)
    os.makedirs(SCALE, exist_ok=True)
    subprocess.run(["cp", "-c", "-R", run.REPO, BASE], check=True)
    lib5 = os.path.join(ROOT, "bench/tree-tasks/lib5")
    for name in ("README.md", "src", "test"):
        subprocess.run(["cp", "-R", os.path.join(lib5, name), BASE], check=True)
    os.makedirs(os.path.join(BASE, ".replay"))
    shutil.copy(os.path.join(ROOT, "bench/scale-replay.js"), os.path.join(BASE, ".replay"))
    with open(os.path.join(BASE, ".gitignore"), "a") as f:
        f.write(".replay/\n")


def start_daemon(log_path):
    log = open(log_path, "w")
    daemon = run.spawn_daemon(run.FORKD, POOL, ENV, log)
    deadline = time.time() + 60
    while time.time() < deadline:
        if open(log_path).read().count("warm VM") >= 1:
            return daemon
        time.sleep(0.2)
    raise RuntimeError("warm pool never filled")


def forkd(*args, check=True):
    return subprocess.run([run.FORKD, *args], env=ENV, capture_output=True, text=True, check=check)


# ---------- the recording ----------

def record(out_dir, keyfile):
    os.makedirs(out_dir)
    prepare_base()
    shutil.rmtree(HOME, ignore_errors=True)
    os.makedirs(HOME)
    start_daemon(os.path.join(out_dir, "daemon.log"))
    agent = ("IS_SANDBOX=1 node .replay/scale-replay.js record .replay/recording.jsonl .replay/cc/node_modules/.bin/claude "
             f"-p {shlex.quote(PROMPT)} --model claude-haiku-5-5 --max-turns 10 --max-budget-usd 0.40 "
             "--output-format stream-json --verbose --dangerously-skip-permissions")
    env = dict(ENV, ANTHROPIC_API_KEY=open(os.path.expanduser(keyfile)).read().strip())
    with open(os.path.join(out_dir, "race.out"), "w") as out:
        subprocess.run([run.FORKD, "race", BASE, "-n", "1", "--name", "rec", "--setup", f"npm install --prefix .replay/cc {CC}",
                        "--agent", agent, "--test", TEST, "--protect", "test", "--secret", "ANTHROPIC_API_KEY",
                        "--allow-host", "api.anthropic.com", "--allow-host", "registry.npmjs.org", "--agent-timeout", "1800"],
                       env=env, stdout=out, stderr=subprocess.STDOUT)
    recording = os.path.join(HOME, "sandboxes/rec-1/workspace/.replay/recording.jsonl")
    shutil.copy(recording, os.path.join(out_dir, "recording.jsonl"))
    trajectory = convert(os.path.join(out_dir, "recording.jsonl"))
    with open(os.path.join(out_dir, "trajectory.json"), "w") as f:
        json.dump(trajectory, f)
    tools = sum(len(t["tools"]) for t in trajectory["turns"])
    print(f"{len(trajectory['turns'])} turns, {tools} tool calls, model time {sum(t['model_ms'] for t in trajectory['turns']) / 1000:.0f} s, "
          f"agent peak {trajectory['rss_mb']} MB, guest peak {trajectory['guest_mb']} MB")
    print(open(os.path.join(out_dir, "race.out")).read()[-1500:])


def convert(path):
    """Turns: each assistant message that called tools, with the time from the previous tool results (or the start)
    to the message's last event, which is how long the model took."""
    turns, by_id, last_result, end = [], {}, 0, {}
    for raw in open(path):
        entry = json.loads(raw)
        if "line" not in entry:
            end = entry
            continue
        try:
            event = json.loads(entry["line"])
        except ValueError:
            continue
        if event.get("type") == "assistant":
            message = event["message"]
            turn = by_id.get(message["id"])
            if not turn:
                turn = by_id[message["id"]] = {"start": last_result, "model_ms": 0, "tools": []}
                turns.append(turn)
            turn["model_ms"] = entry["t"] - turn["start"]
            for block in message.get("content", []):
                if block.get("type") == "tool_use":
                    turn["tools"].append(dict(block["input"], tool=block["name"]))
        elif event.get("type") == "user":
            last_result = entry["t"]
    for turn in turns:
        del turn["start"]
    return {"rss_mb": round(end["peak_agent_kb"] / 1024), "guest_mb": round(end["peak_guest_kb"] / 1024),
            "agent_exit": end["exit"], "seconds": end["t"] / 1000, "turns": turns}


# ---------- sampling ----------

LIBPROC = ctypes.CDLL("/usr/lib/libproc.dylib")


def phys_footprint(pid):
    buf = (ctypes.c_uint64 * 32)()  # rusage_info_v2; ri_phys_footprint is the 10th field (offset 72)
    return buf[9] if LIBPROC.proc_pid_rusage(pid, 2, buf) == 0 else 0


def sysctl(name):
    return subprocess.run(["sysctl", "-n", name], capture_output=True, text=True).stdout.strip()


def swap_used_mb():
    return float(re.search(r"used = ([\d.]+)M", sysctl("vm.swapusage")).group(1))


class Sampler(threading.Thread):
    def __init__(self, daemon_pid):
        super().__init__(daemon=True)
        self.daemon_proc = psutil.Process(daemon_pid)
        self.stop, self.rows, self.vm_pids, self.others = threading.Event(), [], {}, set()
        self.host_roots = []  # pids whose process trees are the agents' side on the Mac (race and its clients, or MCP agents)

    def host_mb(self):
        pids = set()
        for root in list(self.host_roots):
            try:
                proc = psutil.Process(root)
                pids |= {proc.pid, *(c.pid for c in proc.children(recursive=True))}
            except psutil.NoSuchProcess:
                pass
        return round(sum(phys_footprint(p) for p in pids) / 2**20)

    def vms(self):
        found = []
        for p in psutil.process_iter(["name"]):
            if p.info["name"] != "com.apple.Virtualization.VirtualMachine" or p.pid in self.others:
                continue
            if p.pid not in self.vm_pids:
                files = subprocess.run(["lsof", "-p", str(p.pid)], capture_output=True, text=True).stdout
                if HOME not in files:
                    self.others.add(p.pid)
                    continue
                self.vm_pids[p.pid] = p
            found.append(p.pid)
        return found

    def run(self):
        cpu_before, daemon_before, t0 = psutil.cpu_times(), self.daemon_proc.cpu_times(), time.time()
        while not self.stop.wait(1.0):
            vms = self.vms()
            cpu, daemon = psutil.cpu_times(), self.daemon_proc.cpu_times()
            busy = lambda c: c.user + c.system  # noqa: E731
            total = lambda c: c.user + c.system + c.idle + getattr(c, "nice", 0)  # noqa: E731
            vm = psutil.virtual_memory()
            self.rows.append({
                "t": round(time.time() - t0, 1),
                "vms": len(vms),
                "vm_footprint_mb": round(sum(phys_footprint(p) for p in vms) / 2**20),
                "host_agents_mb": self.host_mb(),
                "mac_used_mb": round((vm.total - vm.available) / 2**20),
                "swap_mb": swap_used_mb(),
                "pressure": int(sysctl("kern.memorystatus_vm_pressure_level") or 0),
                "cpu_busy": round((busy(cpu) - busy(cpu_before)) / max(1e-9, total(cpu) - total(cpu_before)), 3),
                "daemon_cpu": round(busy(daemon) - busy(daemon_before), 3),
            })
            cpu_before, daemon_before = cpu, daemon


# ---------- one race ----------

def pct(values, q):
    values = [v for v in values if v is not None]
    return round(run.pct(values, q / 100), 1) if values else None


def vm_wait_ms(log):
    """From the trace line forkd run prints: request sent ("ready") to VM connection received ("fd")."""
    for line in open(log, errors="replace"):
        if line.startswith("forkd trace:"):
            marks = dict(m.split("=", 1) for m in line.split()[2:] if "=" in m)
            return (int(marks["fd"]) - int(marks["ready"])) / 1e6
    return None


def one_race(n, jobs, out_dir, trajectory, daemon, daemon_log, race_args):
    name = f"s{n}"
    shutil.copy(trajectory, os.path.join(BASE, ".replay/trajectory.json"))
    log_offset = os.path.getsize(daemon_log)
    swap0 = swap_used_mb()
    sampler = Sampler(daemon.pid)
    other0 = other_apps_mb(sampler)
    sampler.start()
    start = time.time()
    jobs_args = [] if jobs == "default" else ["--jobs", str(jobs)]
    proc = subprocess.Popen([run.FORKD, "race", BASE, "-n", str(n), "--name", name, *jobs_args, "--setup", "true",
                             "--agent", "node .replay/scale-replay.js .replay/trajectory.json", "--test", TEST,
                             "--secret", "ANTHROPIC_API_KEY", "--allow-host", "api.anthropic.com", *race_args],
                            env=ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    sampler.host_roots.append(proc.pid)
    stdout, stderr = proc.communicate()
    proc.stdout, proc.stderr = stdout, stderr
    wall = time.time() - start
    sampler.stop.set()
    sampler.join()
    with open(os.path.join(out_dir, f"{n}.race.out"), "w") as f:
        f.write(proc.stdout + proc.stderr)
    with open(os.path.join(out_dir, f"{n}.daemon.log"), "w") as f:
        f.write(open(daemon_log, errors="replace").read()[log_offset:])
    names = [f"{name}-{k}" for k in range(1, n + 1)] + [name]
    for sandbox in names:
        logs = os.path.join(HOME, "sandboxes", sandbox, "race")
        if os.path.isdir(logs):
            shutil.copytree(logs, os.path.join(out_dir, f"logs-{n}", sandbox))
    forkd("rm", "--force", *[f"{s}.grade" for s in names[:-1]], *names, check=False)
    raw = {"n": n, "name": name, "jobs": jobs, "race_exit": proc.returncode, "wall_s": round(wall, 1), "swap_start_mb": swap0,
           "other_apps_mb": other0,
           "race_args": race_args, "samples": sampler.rows}
    with open(os.path.join(out_dir, f"{n}.json"), "w") as f:
        json.dump(raw, f, indent=1)
    return summarize(out_dir, n)


def other_apps_mb(sampler):
    """Memory in use on the Mac apart from forkd's VMs (only the warm pool is up between races)."""
    vm = psutil.virtual_memory()
    return round((vm.total - vm.available) / 2**20 - sum(phys_footprint(p) for p in sampler.vms()) / 2**20)


def stop_vm(sandbox):
    """Asks the daemon to stop a sandbox's VM, as race does between the agent and the test."""
    sock = socket.socket(socket.AF_UNIX)
    sock.connect(os.path.join(HOME, "daemon.sock"))
    sock.sendall(f"stop {HOME}/sandboxes/{sandbox}/workspace\n".encode())
    sock.recv(16)
    sock.close()


def one_mcp(n, out_dir, trajectory, daemon, daemon_log, test_jobs, stagger=0):
    """The same work as one_race, with each agent on the Mac sending its tool calls through its own forkd mcp: the
    sandboxes are forks of one created sandbox (race's --setup path), and each test runs in a fresh VM after its agent,
    test_jobs at a time. Every agent starts at once, or with stagger > 0, agent k starts (k - 1) * stagger / n seconds
    in, so the starts spread evenly over the first stagger seconds."""
    name = f"m{n}"
    log_offset = os.path.getsize(daemon_log)
    swap0 = swap_used_mb()
    sampler = Sampler(daemon.pid)
    sampler.start()
    start = time.time()
    forkd("create", BASE, "--name", name)
    forkd("fork", name, "-n", str(n))
    events, lock, tests = [], threading.Lock(), threading.Semaphore(test_jobs)

    def say(line):
        with lock:
            events.append(line)

    def agent(k):
        time.sleep((k - 1) * stagger / n)
        sandbox = f"{name}-{k}"
        logs = os.path.join(HOME, "sandboxes", sandbox, "race")
        os.makedirs(logs, exist_ok=True)
        t = time.time()
        with open(os.path.join(logs, "agent.log"), "w") as log:
            proc = subprocess.Popen(["node", os.path.join(ROOT, "bench/scale-replay.js"), "mcp", run.FORKD, sandbox, trajectory],
                                    env=ENV, stdout=log, stderr=subprocess.STDOUT)
            sampler.host_roots.append(proc.pid)
            rc = proc.wait()
        say(f"{sandbox}: agent done in {time.time() - t:.0f} s (exit {rc})")
        stop_vm(sandbox)
        with tests:
            t = time.time()
            with open(os.path.join(logs, "test.log"), "w") as log:
                rc = subprocess.run([run.FORKD, "run", sandbox, "--", "sh", "-c", TEST], env=ENV, stdout=log, stderr=subprocess.STDOUT).returncode
            say(f"{sandbox}: test {'passed' if rc == 0 else 'failed'} in {time.time() - t:.0f} s")
            stop_vm(sandbox)

    threads = [threading.Thread(target=agent, args=(k,)) for k in range(1, n + 1)]
    for th in threads:
        th.start()
    for th in threads:
        th.join()
    wall = time.time() - start
    sampler.stop.set()
    sampler.join()
    with open(os.path.join(out_dir, f"{n}.race.out"), "w") as f:
        f.write("\n".join(events) + "\n")
    with open(os.path.join(out_dir, f"{n}.daemon.log"), "w") as f:
        f.write(open(daemon_log, errors="replace").read()[log_offset:])
    names = [f"{name}-{k}" for k in range(1, n + 1)] + [name]
    for sandbox in names[:-1]:
        shutil.copytree(os.path.join(HOME, "sandboxes", sandbox, "race"), os.path.join(out_dir, f"logs-{n}", sandbox))
    forkd("rm", "--force", *names, check=False)
    raw = {"n": n, "name": name, "jobs": f"mcp, tests {test_jobs}" + (f", starts over {stagger} s" if stagger else ""), "race_exit": None, "wall_s": round(wall, 1),
           "swap_start_mb": swap0, "samples": sampler.rows}
    with open(os.path.join(out_dir, f"{n}.json"), "w") as f:
        json.dump(raw, f, indent=1)
    return summarize(out_dir, n)


def summarize(out_dir, n):
    """The numbers for one race, from what one_race saved in out_dir."""
    raw = json.load(open(os.path.join(out_dir, f"{n}.json")))
    race_out = open(os.path.join(out_dir, f"{n}.race.out"), errors="replace").read()
    daemon_path = os.path.join(out_dir, f"{n}.daemon.log")
    daemon_new = open(daemon_path, errors="replace").read() if os.path.exists(daemon_path) else ""
    name, rows = raw.get("name", f"s{n}"), raw["samples"]
    agent_wait, test_wait, api_ms, bash_ms, api_fail, agent_fail, tool_fail, tests_completed = [], [], [], [], 0, 0, 0, 0
    for k in range(1, n + 1):
        logs = os.path.join(out_dir, f"logs-{n}", f"{name}-{k}")
        agent_log, test_log = os.path.join(logs, "agent.log"), os.path.join(logs, "test.log")
        if not os.path.exists(agent_log):
            agent_fail += 1
            continue
        agent_wait.append(vm_wait_ms(agent_log))
        if os.path.exists(test_log):
            test_wait.append(vm_wait_ms(test_log))
            # node --test's summary line: the test ran to the end, whatever its verdict
            tests_completed += "\nℹ tests " in open(test_log, errors="replace").read()
        done = False
        for line in open(agent_log, errors="replace"):
            if not line.startswith("{"):
                continue
            entry = json.loads(line)
            if "api" in entry:
                api_ms.append(entry["api"]["ms"])
                api_fail += entry["api"]["status"] == 0
                tool_fail += sum(t["exit"] == -1 for t in entry["tools"])
                bash_ms += [t["ms"] for t in entry["tools"] if t["tool"] == "Bash"]
            done = done or entry.get("done", False)
        agent_fail += not done
    tests = re.findall(rf"^{name}-\d+: test (passed|failed|timed out)", race_out, re.M)
    peak = lambda key: max((r[key] for r in rows), default=0)  # noqa: E731
    return {
        "n": n, "jobs": raw["jobs"], "race_exit": raw["race_exit"], "wall_s": raw["wall_s"],
        "agents_per_min": round(n / raw["wall_s"] * 60, 2),
        "peak_vm_footprint_mb": peak("vm_footprint_mb"), "peak_mac_used_mb": peak("mac_used_mb"),
        "peak_host_agents_mb": max((r.get("host_agents_mb", 0) for r in rows), default=0),
        "peak_total_mb": max((r["vm_footprint_mb"] + r.get("host_agents_mb", 0) for r in rows), default=0),
        "swap_start_mb": raw["swap_start_mb"], "other_apps_mb": raw.get("other_apps_mb"), "peak_swap_mb": peak("swap_mb"), "max_pressure": peak("pressure"),
        "pressure_stops": daemon_new.count("memory pressure"), "quiet_stops": daemon_new.count("with nothing running"), "peak_vms": peak("vms"),
        "cpu_busy_mean": round(statistics.mean(r["cpu_busy"] for r in rows), 3) if rows else None,
        "cpu_busy_p90": pct([r["cpu_busy"] for r in rows], 90),
        "daemon_cpu_s": round(sum(r["daemon_cpu"] for r in rows), 1), "daemon_cpu_peak": peak("daemon_cpu"),
        "agent_vm_wait_ms": {"p50": pct(agent_wait, 50), "max": pct(agent_wait, 100)},
        "test_vm_wait_ms": {"p50": pct(test_wait, 50), "max": pct(test_wait, 100)},
        "api_ms": {"p50": pct(api_ms, 50), "p99": pct(api_ms, 99), "max": pct(api_ms, 100), "count": len(api_ms)},
        "bash_ms": {"p50": pct(bash_ms, 50), "p99": pct(bash_ms, 99), "max": pct(bash_ms, 100), "count": len(bash_ms)},
        "failures": {"agent": agent_fail, "agent_timeouts": len(re.findall(rf"^{name}-\d+: agent timed out", race_out, re.M)),
                     "tests_run": len(tests), "tests_incomplete": len(tests) - tests_completed, "test_failed": sum(t != "passed" for t in tests), "api": api_fail, "tool": tool_fail,
                     "daemon_errors": len(re.findall(r"didn't start|never answered|refused|failed|lost connection", daemon_new))},
    }


def settle(sampler_home_vms_target=POOL, timeout=180):
    """Waits until only the warm pool's VMs are left and memory has stopped falling, so races don't overlap."""
    s = Sampler(os.getpid())
    deadline = time.time() + timeout
    while time.time() < deadline and len(s.vms()) > sampler_home_vms_target:
        time.sleep(2)
    time.sleep(15)


def table(results):
    print("| N | jobs | other apps MB | wall s | agents/min | peak VM footprint MB | peak agents on Mac MB | peak total MB | peak swap MB (start) | max pressure | pressure stops | "
          "CPU busy mean/p90 | daemon CPU s | agent VM wait p50/max ms | test VM wait p50/max ms | API p50/p99 ms | failures |")
    print("|" + "---|" * 17)
    for r in results:
        f = {k: v for k, v in r["failures"].items() if v}
        print(f"| {r['n']} | {r['jobs']} | {r['other_apps_mb']} | {r['wall_s']} | {r['agents_per_min']} | {r['peak_vm_footprint_mb']} | "
              f"{r['peak_host_agents_mb']} | {r['peak_total_mb']} | "
              f"{r['peak_swap_mb']:.0f} ({r['swap_start_mb']:.0f}) | {r['max_pressure']} | {r['pressure_stops']} | {r.get('quiet_stops', 0)} | "
              f"{r['cpu_busy_mean']}/{r['cpu_busy_p90']} | {r['daemon_cpu_s']} | "
              f"{r['agent_vm_wait_ms']['p50']}/{r['agent_vm_wait_ms']['max']} | {r['test_vm_wait_ms']['p50']}/{r['test_vm_wait_ms']['max']} | "
              f"{r['api_ms']['p50']}/{r['api_ms']['p99']} | "
              f"{r['bash_ms']['p50']}/{r['bash_ms']['p99']}/{r['bash_ms']['max']} | {f or 'none'} |")


def sweep(out_dir, trajectory, ns, jobs, race_args, mode="race", stagger=0):
    os.makedirs(out_dir, exist_ok=True)
    prepare_base()
    shutil.rmtree(HOME, ignore_errors=True)
    os.makedirs(HOME)
    daemon_log = os.path.join(out_dir, "daemon.log")
    daemon = start_daemon(daemon_log)
    forkd("create", BASE, "--name", "warm")  # builds the dependency image once, outside the timed races
    forkd("rm", "warm")
    results = []
    for n in ns:
        settle()
        if mode == "mcp":
            r = one_mcp(n, out_dir, os.path.abspath(trajectory), daemon, daemon_log, (os.cpu_count() or 2) // 2, stagger)
        else:
            r = one_race(n, jobs or n, out_dir, trajectory, daemon, daemon_log, race_args)
        results.append(r)
        print(json.dumps(r), flush=True)
    table(results)


if __name__ == "__main__":
    if os.environ.get("SCALE_CAFFEINATED") != "1":
        os.execvp("caffeinate", ["caffeinate", "-dimsu", "env", "SCALE_CAFFEINATED=1", sys.executable, *sys.argv])
    args = sys.argv[1:]
    if len(args) >= 3 and args[0] == "report":
        table([summarize(args[1], int(n)) for n in args[2:]])
    elif len(args) == 3 and args[0] == "record":
        record(args[1], args[2])
    elif len(args) >= 4 and args[0] == "mcp-sweep":
        stagger = 0
        if "--stagger" in args:
            i = args.index("--stagger")
            stagger = float(args[i + 1])
            del args[i:i + 2]
        sweep(args[1], args[2], [int(n) for n in args[3:]], None, [], mode="mcp", stagger=stagger)
    elif len(args) >= 4 and args[0] == "sweep":
        jobs, race_args = None, []
        if "--jobs" in args:
            i = args.index("--jobs")
            jobs = args[i + 1] if args[i + 1] == "default" else int(args[i + 1])
            del args[i:i + 2]
        if "--race-args" in args:
            i = args.index("--race-args")
            race_args = shlex.split(args[i + 1])
            del args[i:i + 2]
        sweep(args[1], args[2], [int(n) for n in args[3:]], jobs, race_args)
    else:
        sys.exit(__doc__)
