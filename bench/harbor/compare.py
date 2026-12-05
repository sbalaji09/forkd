"""Aggregate a run_compare.sh output directory into one table per (configuration, concurrency).

Trials/hour is per job (mean and range over reps); trial and phase times are pooled over all trials of the
configuration; peak memory is the highest sampler reading inside any of its jobs' time windows.
usage: python3 -I compare.py <compare-dir>
"""
import collections
import json
import statistics
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from summarize import pct, reward, secs, trial_phases  # noqa: E402

out = Path(sys.argv[1])
windows = {}
for line in (out / "jobs.log").read_text().splitlines():
    t, what, name = line.split()
    windows.setdefault(name, [0, 0])[0 if what == "start" else 1] = int(t)
memory = [tuple(map(float, l.split("\t"))) for l in (out / "memory.tsv").read_text().splitlines() if l.strip()]

groups = collections.defaultdict(lambda: {"tph": [], "trials": [], "passed": 0, "n": 0, "mem": 0.0})
for job_dir in sorted(p for p in out.iterdir() if p.is_dir() and not p.name.startswith(("warmup", "smoke"))):
    config, _, rest = job_dir.name.rpartition("-n")
    n = int(rest.split("-")[0])
    job = json.loads((job_dir / "result.json").read_text())
    trials = [json.loads(p.read_text()) for p in job_dir.glob("*/result.json")]
    g = groups[(config, n)]
    g["tph"].append(len(trials) / secs(job["started_at"], job["finished_at"]) * 3600)
    g["trials"] += [trial_phases(r) for r in trials]
    g["passed"] += sum(1 for r in trials if reward(r) == 1)
    g["n"] += len(trials)
    start, end = windows.get(job_dir.name, (0, 0))
    col = 2 if config.startswith("docker") else 1
    g["mem"] = max([g["mem"], *(m[col] for m in memory if start <= m[0] <= end)])

print("| config | concurrent | trials/hour mean [range] (jobs) | trial p50 / p95 | start p50 | agent setup p50 / sum | verifier p50 | stop p50 | passed | peak VM memory |")
print("|---|---|---|---|---|---|---|---|---|---|")
for (config, n), g in sorted(groups.items(), key=lambda kv: (kv[0][1], kv[0][0])):
    med = lambda k: statistics.median(t[k] for t in g["trials"] if k in t)
    totals = [t["total"] for t in g["trials"]]
    print(f"| {config} | {n} | {statistics.mean(g['tph']):.0f} [{min(g['tph']):.0f}-{max(g['tph']):.0f}] ({len(g['tph'])}) "
          f"| {pct(totals, 50):.1f} / {pct(totals, 95):.1f} s | {med('environment_setup'):.2f} s "
          f"| {med('agent_setup'):.1f} / {sum(t.get('agent_setup', 0) for t in g['trials']):,.0f} s | {med('verifier'):.1f} s "
          f"| {med('stop'):.2f} s | {g['passed']}/{g['n']} | {g['mem']:,.0f} MB |")
