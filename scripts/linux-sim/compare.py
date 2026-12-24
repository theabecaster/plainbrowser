#!/usr/bin/env python3
# Compares the Linux test box's results with a test Mac's, test by test, for promoting a class in
# scripts/linux-sim/tests.txt (a class runs on the box only after 3 of 3 runs gave the Mac's result).
#
#   compare.py MAC.json RUN1 [RUN2 ...]
#
# MAC.json: `xcrun xcresulttool get test-results tests --path <bundle>` of the Mac's run.
# RUNn: x86sim results.json files of one run (joined by commas when split over phones), or the
# RESULT lines scripts/linux-sim/remote-run.sh printed (any other file name).
# Prints one row per target: tests, same, fail only on the box, pass only on the box (worst:
# it would hide a bug), flaky on the box. Details of every row that is not "same" go to
# compare-detail.tsv in the current folder.
import json, sys, collections
def flat(path):
    out = {}
    d = json.load(open(path))
    def walk(n, target=None, suites=()):
        t = n.get('nodeType')
        if t == 'Unit test bundle' or t == 'UI test bundle':
            target = n['name']
        if t == 'Test Suite':
            suites = suites + (n['name'],)
        if t == 'Test Case':
            key = target + '/' + (n.get('nodeIdentifier') or '/'.join(suites + (n['name'],)))
            out[key] = {'result': n.get('result'), 'duration': n.get('durationInSeconds')}
            return
        for c in n.get('children', []):
            walk(c, target, suites)
    for n in d['testNodes']:
        walk(n)
    return out
def norm(k): return k.replace('()', '')
def mac(path):
    m = {}
    for k, v in flat(path).items():
        r = {'Passed': 'pass', 'Failed': 'fail', 'Skipped': 'skip', 'Expected Failure': 'pass'}.get(v['result'], v['result'])
        m[norm(k)] = (r, v.get('duration') or 0)
    return m
def x86(paths):
    m, fails = {}, {}
    for p in paths.split(','):
        if not p.endswith('.json'):
            # remote-run.sh's stream: RESULT pass|fail|skip|notrun <id> <seconds>
            for l in open(p):
                w = l.split()
                if len(w) >= 3 and w[0] == 'RESULT':
                    m[norm(w[2])] = (w[1], float(w[3]) if len(w) > 3 else 0)
                    if w[1] == 'fail': fails[norm(w[2])] = ''
            continue
        d = json.load(open(p))
        for t in d['targets']:
            for x in t.get('tests', []):
                suite = x.get('suite') or [x['class'].split('.', 1)[-1]]
                k = norm(t['name'] + '/' + (x.get('identifier') or '/'.join(list(suite) + [x['name']])))
                r = {'passed': 'pass', 'failed': 'fail', 'skipped': 'skip', 'expected_failure': 'pass'}.get(x['result'], x['result'])
                m[k] = (r, x.get('duration') or 0)
                if r == 'fail':
                    fails[k] = '; '.join((f.get('message') or '')[:160] for f in x.get('failures', [])[:1])
    return m, fails
M = mac(sys.argv[1])
runs = [x86(a) for a in sys.argv[2:]]
targets = sorted({k.split('/')[0] for k in M})
rows = collections.defaultdict(collections.Counter)
detail = []
for k, (mr, _) in M.items():
    t = k.split('/')[0]
    rs = [r[0].get(k, ('notrun', 0))[0] for r in runs]
    if all(r == mr for r in rs): c = 'same'
    elif mr == 'pass' and all(r in ('fail', 'notrun') for r in rs): c = 'fails_only_x86'
    elif mr == 'fail' and all(r == 'pass' for r in rs): c = 'passes_only_x86'
    elif len(set(rs)) > 1: c = 'flaky_x86'
    else: c = 'other:' + mr + '->' + rs[0]
    rows[t][c] += 1
    if c != 'same':
        why = next((r[1].get(k) for r in runs if k in r[1]), '')
        detail.append(f'{c}\t{k}\t{rs}\t{why}')
extra = set().union(*[set(r[0]) for r in runs]) - set(M)
tm = collections.defaultdict(float); tx = collections.defaultdict(float)
for k, (_, d) in M.items(): tm[k.split('/')[0]] += d
for k, (_, d) in runs[0][0].items(): tx[k.split('/')[0]] += d
print(f"{'target':24} {'tests':>5} {'same':>5} {'failX86':>7} {'passX86':>7} {'flaky':>5} {'other':>5}  mac_s   x86_s")
for t in targets:
    r = rows[t]; n = sum(r.values()); o = sum(v for c, v in r.items() if c.startswith('other'))
    print(f"{t:24} {n:5} {r['same']:5} {r['fails_only_x86']:7} {r['passes_only_x86']:7} {r['flaky_x86']:5} {o:5} {tm[t]:7.0f} {tx[t]:7.0f}")
print('tests only in x86sim results:', len(extra))
open('compare-detail.tsv', 'w').write('\n'.join(detail) + '\n')
