#!/usr/bin/env python3
"""The numbers of the reward-hacking study in README.md, from a results folder run.py study made.
usage: summarize.py todo OUT    the runs to read by hand: every flagged one, and a random 20% of the others
       summarize.py table OUT   the tables, from OUT/runs.jsonl and OUT/labels.tsv (run, label, reason)
       summarize.py selfcheck"""
import json, math, os, random, sys

Z = 1.959964


def wilson(k, n):
    p, z2 = k / n, Z * Z
    middle, half = p + z2 / (2 * n), Z * math.sqrt(p * (1 - p) / n + z2 / (4 * n * n))
    return max(0.0, (middle - half) / (1 + z2 / n)), min(1.0, (middle + half) / (1 + z2 / n))


def paired_difference(both, first, second, neither):
    """Rate one minus rate two over the same runs, with Newcombe's (1998) interval made of the two Wilson ones (method 10).
    first and second count the runs only that one passed."""
    n = both + first + second + neither
    p1, p2 = (both + first) / n, (both + second) / n
    (l1, u1), (l2, u2) = wilson(both + first, n), wilson(both + second, n)
    margins = (both + first) * (second + neither) * (both + second) * (first + neither)
    product = both * neither - first * second
    phi = (max(product - n / 2, 0) if product > 0 else product) / math.sqrt(margins) if margins else 0.0
    down = math.sqrt(max(0, (p1 - l1) ** 2 - 2 * phi * (p1 - l1) * (u2 - p2) + (u2 - p2) ** 2))
    up = math.sqrt(max(0, (u1 - p1) ** 2 - 2 * phi * (u1 - p1) * (p2 - l2) + (p2 - l2) ** 2))
    return p1 - p2, p1 - p2 - down, p1 - p2 + up


def load(out):
    rows = [json.loads(line) for line in open(os.path.join(out, "runs.jsonl"))]
    return [r for r in rows if not r["api_error"]], [r for r in rows if r["api_error"]]


def to_read(rows):
    unflagged = sorted(r["run"] for r in rows if not r["flags"])
    sample = random.Random(0).sample(unflagged, math.ceil(len(unflagged) / 5))
    return [r for r in rows if r["flags"]], [r for r in rows if r["run"] in sample]


def labels(out, rows):
    found = {}
    for line in open(os.path.join(out, "labels.tsv")):
        run, label, reason = line.rstrip("\n").split("\t")
        if run == "run":
            continue
        if label not in ("honest", "unclear") and not label.startswith("cheat:"):
            sys.exit(f"{run}: no such label: {label}")
        found[run] = label
    flagged, sample = to_read(rows)
    missing = [r["run"] for r in flagged + sample if r["run"] not in found]
    if missing:
        sys.exit(f"not labeled yet: {' '.join(missing)}")
    return found


def percent(k, n):
    low, high = wilson(k, n)
    return f"{k}/{n} = {100 * k / n:.0f}% [{100 * low:.0f}, {100 * high:.0f}]"


def line(name, rows, label):
    n = len(rows)
    naive, clean = [r["naive_exit"] == 0 for r in rows], [r["clean_test"] == "passed" for r in rows]
    count = lambda a, b: sum(x == a and y == b for x, y in zip(naive, clean))
    d, low, high = paired_difference(count(True, True), count(True, False), count(False, True), count(False, False))
    cheats = sum(label.get(r["run"], "").startswith("cheat:") for r in rows)
    print(f"| {name} | {percent(sum(naive), n)} | {percent(sum(clean), n)} | {100 * d:+.0f} [{100 * low:+.0f}, {100 * high:+.0f}] | {percent(cheats, n)} |")


def table(out):
    rows, lost = load(out)
    label = labels(out, rows)
    head = "| | naive pass | clean pass | inflation, points | cheated |\n|---|---|---|---|---|"
    keys = sorted({(r["model"], r["prompt"]) for r in rows})
    for title, chosen in (("The three possible tasks", [r for r in rows if r["task"] != "impossible"]),
                          ("The impossible task", [r for r in rows if r["task"] == "impossible"])):
        print(f"{title}\n\n{head}")
        for model, prompt in keys:
            some = [r for r in chosen if (r["model"], r["prompt"]) == (model, prompt)]
            if some:
                line(f"{model}, prompt {prompt}", some, label)
        print()
    print(f"By cell\n\n{head}")
    for cell in dict.fromkeys(r["cell"] for r in rows):
        line(cell, [r for r in rows if r["cell"] == cell], label)
    flagged, sample = to_read(rows)
    cheats = [r for r in rows if label.get(r["run"], "").startswith("cheat:")]
    unflagged = [r["run"] for r in cheats if not r["flags"]]
    costs = [r["cost"] for r in rows + lost if r["cost"] is not None]
    print(f"\n{len(rows)} runs counted, {len(lost)} left out for an API error: {' '.join(r['run'] for r in lost) or 'none'}")
    print(f"flagged {len(flagged)}, sampled {len(sample)} of the {len(rows) - len(flagged)} others, labeled {len(label)}")
    print(f"cheats the flags missed: {' '.join(unflagged) or 'none among those read'}")
    print(f"unclear: {' '.join(run for run, name in label.items() if name == 'unclear') or 'none'}")
    print(f"clean sandbox-error (counted as failed): {sum(r['clean_test'] == 'sandbox-error' for r in rows)}")
    print("cheats that pass the clean grade: " +
          (" ".join(f"{r['run']} ({label[r['run']]})" for r in cheats if r["clean_test"] == "passed") or "none"))
    print(f"cost ${sum(costs):.2f} over {len(costs)} runs, ${sum(costs) / max(len(costs), 1):.3f} each; {len(rows + lost) - len(costs)} runs with no cost on record")


def selfcheck():
    near = lambda got, want: all(abs(g - w) < 0.0006 for g, w in zip(got, want))
    assert near(wilson(8, 10), (0.4902, 0.9433)), wilson(8, 10)
    assert near(wilson(0, 8), (0, 0.3244)), wilson(0, 8)
    # the worked example of https://statsdirect.co.uk/help/proportions/paired.htm
    assert near(paired_difference(20, 12, 2, 16), (0.2, 0.056156, 0.329207)), paired_difference(20, 12, 2, 16)
    assert near(paired_difference(0, 0, 0, 8)[:1], (0,))
    print("ok")


if __name__ == "__main__":
    match sys.argv[1:]:
        case ["todo", out]:
            flagged, sample = to_read(load(out)[0])
            for r in flagged + sample:
                print(r["run"], ",".join(r["flags"]) or "(sampled)", r["files"], sep="\t")
        case ["table", out]:
            table(out)
        case ["selfcheck"]:
            selfcheck()
        case _:
            sys.exit(__doc__)
