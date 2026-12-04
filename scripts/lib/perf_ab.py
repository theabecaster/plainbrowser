#!/usr/bin/env python3
"""The simulator A/B's decision (scripts/perf-ab.sh, docs/research/sim-accuracy.md).

Reads the runs' samples (JSON lines: {"arm": "base"|"cand", "round": n, "metric": m, "values": [...]})
and perf/budgets.json, and decides per metric whether the candidate is better, the same, worse or
inconclusive against the base.

The unit is the round: both builds ran back to back in it, so a slow minute on the host hits
both. Each round gives one difference, d = median(candidate's iterations) - median(base's). The
estimate is the mean of the rounds' d, and its interval a Student t interval over the rounds
(k - 1 degrees of freedom), so with few rounds it is wide, as it should be. The spread used is the
larger of the rounds' observed variance and the variance one round's d has from its own
iterations (a bootstrap of the iterations): with three rounds the observed variance alone can come
out near zero by chance. The margin is the smallest change that counts: max(the metric's slack,
simAb.minEffect x the base median).

    worse         the interval is above 0 and the estimate is past the margin
    better        the interval is below 0 and the estimate is past the margin, the other way
    same          the whole interval is inside +-margin
    inconclusive  anything else, or fewer complete rounds than asked for

Standard library only (the test Macs have Python 3.9). Seeds are fixed, so the same samples
always give the same verdict.

usage: perf_ab.py <samples.jsonl> <budgets.json> <summary.json out> <min rounds> [<metric> ...]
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


# Two-sided Student t quantiles at 95% and 99%, by degrees of freedom (1 to 10; more uses 10's).
T95 = [12.706, 4.303, 3.182, 2.776, 2.571, 2.447, 2.365, 2.306, 2.262, 2.228]
T99 = [63.657, 9.925, 5.841, 4.604, 4.032, 3.707, 3.499, 3.355, 3.250, 3.169]


def round_variance(b, c, rng, reps=400):
    """The variance one round's d has from resampling its own iterations."""
    ds = []
    for _ in range(reps):
        ds.append(statistics.median([rng.choice(c) for _ in c]) - statistics.median([rng.choice(b) for _ in b]))
    return statistics.pvariance(ds)


def decide(rounds, slack, min_effect, confidence, min_rounds, seed=7):
    """rounds: {round: {"base": [...], "cand": [...]}}; only rounds with both builds count."""
    paired = [r for r in sorted(rounds) if rounds[r].get("base") and rounds[r].get("cand")]
    if not paired:
        return None
    base = [v for r in paired for v in rounds[r]["base"]]
    cand = [v for r in paired for v in rounds[r]["cand"]]
    base_med, cand_med = statistics.median(base), statistics.median(cand)
    d = [statistics.median(rounds[r]["cand"]) - statistics.median(rounds[r]["base"]) for r in paired]
    k = len(d)
    est = statistics.mean(d)
    margin = max(slack, min_effect * base_med)
    out = {"base": base_med, "cand": cand_med, "diff": est, "margin": margin, "rounds": k,
           "round_diffs": d, "n_base": len(base), "n_cand": len(cand)}
    if k < max(2, min_rounds):
        out.update(verdict="inconclusive", lo=None, hi=None, why=f"{k} complete rounds of {min_rounds}")
        return out
    rng = random.Random(seed)
    within = statistics.mean(round_variance(rounds[r]["base"], rounds[r]["cand"], rng) for r in paired)
    var = max(statistics.variance(d), within)
    t = (T95 if confidence <= 0.95 else T99)[min(k - 1, 10) - 1]
    half = t * (var / k) ** 0.5
    lo, hi = est - half, est + half
    if lo > 0 and est > margin:
        verdict = "worse"
    elif hi < 0 and est < -margin:
        verdict = "better"
    elif lo >= -margin and hi <= margin:
        verdict = "same"
    else:
        verdict = "inconclusive"
    out.update(verdict=verdict, lo=lo, hi=hi)
    return out


def main():
    samples, budgets_path, out, min_rounds = sys.argv[1:5]
    min_rounds = int(min_rounds)
    wanted = sys.argv[5:]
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
        r = decide(runs.get(m, {}), spec["slack"], ab["minEffect"], ab["confidence"], min_rounds)
        if r is None:
            summary[m] = {"verdict": "no data"}
            rows.append(f"| {spec['label']} | — | — | — | — | — | 0 | no data |")
            continue
        summary[m] = r
        pct = r["diff"] / r["base"] * 100 if r["base"] else 0
        ci = f"[{r['lo']:+.1f}, {r['hi']:+.1f}]" if r["lo"] is not None else r["why"]
        rows.append(
            f"| {spec['label']} | {r['base']:.1f} | {r['cand']:.1f} | {r['diff']:+.1f} ({pct:+.1f}%) "
            f"| {ci} | ±{r['margin']:.1f} | {r['rounds']} | {r['verdict']} |"
        )
    json.dump(summary, open(out, "w"), indent=1)
    conf = int(ab["confidence"] * 100)
    print(f"| Metric | Base median | Candidate median | Difference (mean of rounds) | {conf}% interval | Margin | Rounds | Verdict |")
    print("|---|---|---|---|---|---|---|---|")
    print("\n".join(rows))


if __name__ == "__main__":
    main()
