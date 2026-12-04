#!/usr/bin/env python3
"""The simulator A/B's decision (scripts/perf-ab.sh, docs/research/sim-accuracy.md).

Reads the runs' samples (JSON lines: {"arm": "base"|"cand", "round": n, "metric": m, "values": [...]})
and perf/budgets.json, and decides per metric whether the candidate is better, the same, worse or
inconclusive against the base.

How: the difference is median(candidate) - median(base) over every iteration of every round. Its
confidence interval comes from a two-level bootstrap that keeps the rounds paired (each round ran
the two builds back to back, so a slow minute on the host hits both): resample the rounds, then
the iterations inside each picked round, for each build. The margin is the smallest change that
counts: max(the metric's slack, simAb.minEffect x the base median).

    worse         the interval is above 0 and the difference is past the margin
    better        the interval is below 0 and the difference is past the margin, the other way
    same          the whole interval is inside +-margin
    inconclusive  anything else: the runs are too noisy to tell (more rounds, or a quieter host)

Standard library only (the test Macs have Python 3.9). The bootstrap's seed is fixed, so the same
samples always give the same verdict.

usage: perf_ab.py <samples.jsonl> <budgets.json> <summary.json out> [<metric> ...]
Prints the markdown table; writes the summary (per metric: verdict and numbers) as JSON.
"""
import json
import random
import statistics
import sys


def load(path):
    runs = {}
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            s = json.loads(line)
            if s["values"]:
                runs.setdefault(s["metric"], {}).setdefault(s["round"], {}).setdefault(s["arm"], []).extend(s["values"])
    return runs


def decide(rounds, slack, min_effect, confidence, reps=4000, seed=7):
    """rounds: {round: {"base": [...], "cand": [...]}}, only rounds with both builds count."""
    paired = [r for r in sorted(rounds) if rounds[r].get("base") and rounds[r].get("cand")]
    if not paired:
        return None
    base = [v for r in paired for v in rounds[r]["base"]]
    cand = [v for r in paired for v in rounds[r]["cand"]]
    base_med, cand_med = statistics.median(base), statistics.median(cand)
    diff = cand_med - base_med
    rng = random.Random(seed)
    diffs = []
    for _ in range(reps):
        picked = [rng.choice(paired) for _ in paired]
        b, c = [], []
        for r in picked:
            rb, rc = rounds[r]["base"], rounds[r]["cand"]
            b.extend(rng.choice(rb) for _ in rb)
            c.extend(rng.choice(rc) for _ in rc)
        diffs.append(statistics.median(c) - statistics.median(b))
    diffs.sort()
    tail = (1 - confidence) / 2
    lo = diffs[int(tail * reps)]
    hi = diffs[min(reps - 1, int((1 - tail) * reps))]
    margin = max(slack, min_effect * base_med)
    if lo > 0 and diff > margin:
        verdict = "worse"
    elif hi < 0 and diff < -margin:
        verdict = "better"
    elif lo >= -margin and hi <= margin:
        verdict = "same"
    else:
        verdict = "inconclusive"
    return {
        "verdict": verdict, "base": base_med, "cand": cand_med, "diff": diff, "lo": lo, "hi": hi,
        "margin": margin, "rounds": len(paired), "n_base": len(base), "n_cand": len(cand),
    }


def main():
    samples, budgets_path, out = sys.argv[1:4]
    wanted = sys.argv[4:]
    budgets = json.load(open(budgets_path))
    ab = budgets["simAb"]
    runs = load(samples)
    summary = {}
    rows = []
    for m, spec in budgets["metrics"].items():
        if wanted and m not in wanted:
            continue
        if spec.get("deviceOnly"):
            continue
        r = decide(runs.get(m, {}), spec["slack"], ab["minEffect"], ab["confidence"])
        if r is None:
            summary[m] = {"verdict": "no data"}
            rows.append(f"| {spec['label']} | — | — | — | — | — | no data |")
            continue
        summary[m] = r
        pct = r["diff"] / r["base"] * 100 if r["base"] else 0
        rows.append(
            f"| {spec['label']} | {r['base']:.1f} | {r['cand']:.1f} | {r['diff']:+.1f} ({pct:+.1f}%) "
            f"| [{r['lo']:+.1f}, {r['hi']:+.1f}] | ±{r['margin']:.1f} | {r['verdict']} |"
        )
    json.dump(summary, open(out, "w"), indent=1)
    conf = int(ab["confidence"] * 100)
    print(f"| Metric | Base median | Candidate median | Difference | {conf}% interval | Margin | Verdict |")
    print("|---|---|---|---|---|---|---|")
    print("\n".join(rows))


if __name__ == "__main__":
    main()
