"""Where a forkd episode's time goes, for bench/env_throughput.py when FORKD_TRACE is set.

Collects the "forkd trace:" line of every forkd command an Env runs, the line of the run inside each grade (the end of its
race/test.log), the daemon's pool events, and, 4 times a second, what the Mac's CPUs and disk are doing.
"""
import json
import os
import re
import statistics
import subprocess
import threading
import time

import forkd

now = lambda: time.clock_gettime_ns(time.CLOCK_MONOTONIC)
calls = []  # what each forkd command of an Env took: its name, start and end, and its trace lines


def marks(line):
    """A trace line's (name, ns) pairs in order. A name can come twice: grade reads two trees with git."""
    return [(k, int(v)) for k, v in re.findall(r"(\w+)=(\d+)(?= |$)", line)]


def lines(text):
    return [line for line in text.splitlines() if line.startswith("forkd trace:")]


def install():
    """Wraps forkd.py's one way to start a command and its one way to run a step."""
    call, run = forkd._call, forkd._run

    def traced_call(args):
        began = now()
        done = call(args)
        found = lines(done.stderr.decode("utf-8", "replace"))
        inner = []
        if args[0] == "grade":
            with open(os.path.join(os.environ["FORKD_HOME"], "sandboxes", args[1], "race/test.log"), errors="replace") as f:
                inner = lines(f.read())
        calls.append({"what": args[0], "began": began, "ended": now(), "trace": found, "inner": inner})
        return done

    def traced_run(sandbox, cmd, timeout, allow_hosts=()):
        began = now()
        output, code = run(sandbox, cmd, timeout, allow_hosts)
        calls.append({"what": "step", "began": began, "ended": now(), "trace": lines(output), "inner": []})
        return output, code

    forkd._call, forkd._run = traced_call, traced_run


def run_parts(began, ended, line):
    """A forkd run's time in parts. received comes from the daemon's main thread, so ready to received is its queue;
    handover is when a VM was there, so received to handover is the wait for one to boot."""
    t = dict(marks(line))
    guest = [int(n) for n in line.rsplit("guest=", 1)[1].split(",")]
    return {"start client": t["ready"] - began, "daemon queue": t["received"] - t["ready"], "wait for a VM": t["handover"] - t["parsed"],
            "hand the VM over": t["sent"] - t["handover"], "mount in the VM": guest[0], "command": t["exit"] - t["sent"] - guest[0],
            "end client": ended - t["exit"]}


def reward_parts(c):
    t, seen = {}, {}
    for name, at in marks(c["trace"][0]):
        seen[name] = seen.get(name, 0) + 1
        t[name if seen[name] == 1 else f"{name}{seen[name]}"] = at
    parts = {"start, lock, pause": t["paused"] - c["began"], "check the start (git)": t["checked"] - t["paused"],
             "diff (git)": t["diffed"] - t["checked"], ".grade: clone": t["gradecloned"] - t["diffed"],
             ".grade: apply (git)": t["graded"] - t["gradecloned"], ".test: clone": t["testcloned"] - t["graded"]}
    parts |= {f"test: {k}": v for k, v in run_parts(t["testcloned"], t["ran"], c["inner"][0]).items()}
    return parts | {"stop the VM": t["stopped"] - t["ran"], "clean up": c["ended"] - t["stopped"]}


def at_once(spans):
    """The most of these (start, end) spans that overlap."""
    most = open_ = 0
    for _, change in sorted([(a, 1) for a, _ in spans] + [(b, -1) for _, b in spans]):
        open_ += change
        most = max(most, open_)
    return most


class Saturation(threading.Thread):
    """iostat for the whole Mac; ps for what the VM processes and the daemon use of it."""

    def __init__(self, daemon):
        super().__init__(daemon=True)
        self.pid, self.rows, self.cpu, self.stop = daemon, [], [], False
        self.iostat = subprocess.Popen(["iostat", "-w", "1", "disk0"], stdout=subprocess.PIPE, text=True)
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.iostat.stdout:
            f = line.split()
            if len(f) == 9 and f[0][0].isdigit():
                self.rows.append({"at": now(), "tps": float(f[1]), "mb": float(f[2]), "user": int(f[3]), "sys": int(f[4])})

    def run(self):
        while not self.stop:
            used = {}
            for line in subprocess.run(["ps", "-axo", "pid=,time=,comm="], stdout=subprocess.PIPE, text=True).stdout.splitlines():
                pid, spent, name = line.split(None, 2)
                kind = "vms" if "Virtualization.VirtualMachine" in name else "daemon" if int(pid) == self.pid else None
                if kind:
                    minutes, seconds = spent.rsplit(":", 1)
                    used[int(pid)] = (kind, 60 * sum(int(n) * 60 ** i for i, n in enumerate(reversed(minutes.split(":")))) + float(seconds))
            self.cpu.append((now(), used))
            time.sleep(0.25)

    def between(self, began, ended, clients):
        """Cores in use: all, by VMs, by the daemon, and by the forkd commands with their git (clients, in CPU seconds). A VM's last quarter second isn't seen, so its share is a lower bound."""
        rows = [r for r in self.rows if began + 1e9 < r["at"] <= ended] or [r for r in self.rows if began < r["at"]][:1]
        samples = [(at, used) for at, used in self.cpu if began <= at <= ended]
        spent = {"vms": 0.0, "daemon": 0.0}
        for (_, old), (_, new) in zip(samples, samples[1:]):
            for pid, (kind, seconds) in new.items():
                spent[kind] += seconds - (old[pid][1] if pid in old else 0)
        span = (samples[-1][0] - samples[0][0]) / 1e9 if len(samples) > 1 else 1
        cores = os.cpu_count()
        mean = lambda key: statistics.mean(r[key] for r in rows)
        return {"cores_busy": round((mean("user") + mean("sys")) * cores / 100, 1), "vm_cores": round(spent["vms"] / span, 1),
                "client_and_git_cores": round(clients / (ended - began) * 1e9, 1),
                "daemon_cores": round(spent["daemon"] / span, 2), "disk_mb_s": round(mean("mb"), 1), "disk_tps": round(mean("tps"))}


def pool(log, began, ended):
    events = []
    with open(log) as f:
        for line in f:
            if line.startswith("daemon trace:"):
                (event, at), *rest = marks(line)
                if began <= at <= ended:
                    events.append((event, at, dict(rest)))
    of = lambda kind: [e for e in events if e[0] == kind]
    boots = [(at - v["since"]) / 1e6 for _, at, v in of("booted")]
    seconds = (ended - began) / 1e9
    # time-weighted: between two events the pool is as the first left it
    empty = sum(b[1] - a[1] for a, b in zip(events, events[1:]) if a[2]["ready"] == 0) / (ended - began)
    booting = sum((b[1] - a[1]) * a[2]["booting"] for a, b in zip(events, events[1:])) / (ended - began)
    return {"handed_over": len(of("gave")), "waited": len(of("wait")), "boots_per_s": round(len(boots) / seconds, 1),
            "boot_ms": round(statistics.median(boots)) if boots else None, "empty": round(empty, 2), "booting": round(booting, 1)}


def summarize(out, log, jobs, saturation):
    """jobs: (level, round, began, ended, CPU seconds of its commands, episodes) of every timed job."""
    levels = sorted({job[0] for job in jobs})
    inside = lambda job, what: [c for c in calls if c["what"] == what and job[2] <= c["began"] and c["ended"] <= job[3]]
    table, states = {}, {}
    for level in levels:
        mine = [job for job in jobs if job[0] == level]
        rewards = [reward_parts(c) for job in mine for c in inside(job, "grade")]
        # share and handover are one moment for a sandbox that has its VM already, so these are each episode's first step
        firsts = [run_parts(c["began"], c["ended"], c["trace"][0]) for job in mine for c in inside(job, "step")
                  for t in [dict(marks(c["trace"][0]))] if t["share"] > t["handover"]]
        waits = [r["test: wait for a VM"] for r in rewards] + [f["wait for a VM"] for f in firsts]
        creates = [dict(marks(c["trace"][0])) for job in mine for c in inside(job, "create") if c["trace"]]
        table[level] = {"reward": {k: statistics.median(r[k] for r in rewards) / 1e6 for k in rewards[0]},
                        "reward total": statistics.median(sum(r.values()) for r in rewards) / 1e6,
                        "first step": {k: statistics.median(f[k] for f in firsts) / 1e6 for k in firsts[0]},
                        "mean wait for a VM": statistics.mean(waits) / 1e6,
                        "create waits for the store lock": statistics.median(c["locked"] - c["main"] for c in creates) / 1e6}
        states[level] = [{"round": job[1], **saturation.between(*job[2:5]), **pool(log, job[2], job[3])} for job in mine]
        for job, state in zip(mine, states[level]):
            grades = [dict(marks(c["trace"][0])) for c in inside(job, "grade")]
            state["grades_in_git_at_once"] = at_once([(t["paused"], t["diffed"]) for t in grades])
            state["grades_testing_at_once"] = at_once([(t["testcloned"], t["ran"]) for t in grades])
            state["cpu_s_per_episode"] = round(state["cores_busy"] * (job[3] - job[2]) / 1e9 / job[5], 2)
    with open(os.path.join(out, "trace.json"), "w") as f:
        json.dump({"stages_ms": table, "saturation": states}, f, indent=1)
    head = " | ".join(str(level) for level in levels)
    print(f"\nreward(), p50 of each part in ms\n\n| Part | {head} |\n|---|{'---:|' * len(levels)}")
    for part in table[levels[0]]["reward"]:
        print(f"| {part} | " + " | ".join(f"{table[level]['reward'][part]:.0f}" for level in levels) + " |")
    print("| total | " + " | ".join(f"{table[level]['reward total']:.0f}" for level in levels) + " |")
    print(f"\nthe first step of an episode, p50 in ms\n\n| Part | {head} |\n|---|{'---:|' * len(levels)}")
    for part in table[levels[0]]["first step"]:
        print(f"| {part} | " + " | ".join(f"{table[level]['first step'][part]:.0f}" for level in levels) + " |")
    print(f"\nthe Mac and the pool, mean of the rounds\n\n| | {head} |\n|---|{'---:|' * len(levels)}")
    for key in states[levels[0]][0]:
        if key != "round":
            print(f"| {key} | " + " | ".join(f"{statistics.mean(s[key] or 0 for s in states[level]):.2f}" for level in levels) + " |")
    print("| mean wait for a VM, per run that needs one, ms | " + " | ".join(f"{table[level]['mean wait for a VM']:.0f}" for level in levels) + " |")
    print("| create waits for the store lock, ms | " + " | ".join(f"{table[level]['create waits for the store lock']:.1f}" for level in levels) + " |")
