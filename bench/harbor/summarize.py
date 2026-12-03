"""Summarise Harbor job directories: per-phase p50/p95, trials/hour, pass rate.

usage: python3 summarize.py <job_dir> [<job_dir> ...]

"stop" is the time from the verifier's end to the trial's end, which Harbor
doesn't record as a phase. Trials/hour uses the job's wall clock, so it
includes concurrency.
"""
import json
import sys
from datetime import datetime
from pathlib import Path

PHASES = ["environment_setup", "agent_setup", "agent_execution", "verifier", "stop", "total"]


def ts(s):
    return datetime.fromisoformat(s)


def secs(a, b):
    return (ts(b) - ts(a)).total_seconds()


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, round(p / 100 * (len(xs) - 1)))]


def trial_phases(r):
    out = {}
    for k in PHASES[:4]:
        t = r.get(k)
        if t and t.get("started_at") and t.get("finished_at"):
            out[k] = secs(t["started_at"], t["finished_at"])
    v = r.get("verifier")
    if v and v.get("finished_at"):
        out["stop"] = secs(v["finished_at"], r["finished_at"])
    out["total"] = secs(r["started_at"], r["finished_at"])
    return out


def reward(r):
    rewards = (r.get("verifier_result") or {}).get("rewards") or {}
    return rewards.get("reward")


def summarize(job_dir):
    job = json.loads((job_dir / "result.json").read_text())
    trials = [json.loads(p.read_text()) for p in sorted(job_dir.glob("*/result.json"))]
    n = len(trials)
    passed = sum(1 for r in trials if reward(r) == 1)
    errors = sum(1 for r in trials if r.get("exception_info"))
    wall = secs(job["started_at"], job["finished_at"])
    print(f"{job_dir.name}: {n} trials, {passed} passed, {errors} exceptions, "
          f"wall {wall:.1f} s, {n / wall * 3600:.0f} trials/hour")
    phases = [trial_phases(r) for r in trials]
    for k in PHASES:
        xs = [p[k] for p in phases if k in p]
        if xs:
            print(f"  {k:<18} p50 {pct(xs, 50):6.2f} s  p95 {pct(xs, 95):6.2f} s  (n={len(xs)})")
    for r in trials:
        if reward(r) != 1:
            print(f"  not passed: {r['trial_name']} reward={reward(r)} "
                  f"exception={(r.get('exception_info') or {}).get('exception_type')}")


if __name__ == "__main__":
    for d in sys.argv[1:]:
        summarize(Path(d))
