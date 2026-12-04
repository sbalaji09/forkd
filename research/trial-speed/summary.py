"""Median and range per (variant, step) from results.tsv. usage: python3 -I summary.py [variant-substring...]"""
import collections
import statistics
import sys
from pathlib import Path

rows = collections.defaultdict(list)
order = []
for line in (Path(__file__).resolve().parent / "results.tsv").read_text().splitlines():
    _, variant, step, ms = line.split("\t")
    if sys.argv[1:] and not any(s in variant for s in sys.argv[1:]):
        continue
    if (variant, step) not in rows:
        order.append((variant, step))
    rows[(variant, step)].append(int(ms))
steps = list(dict.fromkeys(s for _, s in order))
variants = list(dict.fromkeys(v for v, _ in order))
print("step".ljust(18) + "".join(v[:26].rjust(28) for v in variants))
for s in steps:
    cells = []
    for v in variants:
        xs = rows.get((v, s))
        cells.append((f"{statistics.median(xs):.0f} [{min(xs)}-{max(xs)}] n={len(xs)}" if xs else "-").rjust(28))
    print(s.ljust(18) + "".join(cells))
