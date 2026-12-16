#!/usr/bin/env python3
# Prints each test's outcome on the Mac from scripts/test.sh's result bundles, for
# scripts/linux-ui.sh: "MACRESULT pass|fail|skip <Target/Class/test>", then "MACEND".
# Runs on the test Mac, after test.sh, in the same queued job.
#
#   mac-results.py BUNDLE [RERUN_BUNDLE]
#
# test.sh runs failed tests once more alone (RERUN_BUNDLE); a test that passes there counts as
# passed (FLAKY on the Mac), as in test.sh. A bundle that is missing or unreadable prints nothing
# for its tests: the caller then has no Mac result for them and never treats them as green.
import json, subprocess, sys

def outcomes(bundle):
    try:
        out = subprocess.run(['xcrun', 'xcresulttool', 'get', 'test-results', 'tests', '--path', bundle],
                             capture_output=True, text=True, timeout=300, check=True).stdout
        d = json.loads(out)
    except Exception:
        return {}
    res = {}
    def walk(n, target=None):
        t = n.get('nodeType')
        if t in ('Unit test bundle', 'UI test bundle'):
            target = n['name']
        if t == 'Test Case' and target and n.get('nodeIdentifier'):
            r = {'Passed': 'pass', 'Expected Failure': 'pass', 'Skipped': 'skip'}.get(n.get('result'), 'fail')
            res[target + '/' + n['nodeIdentifier'].replace('()', '')] = r
            return
        for c in n.get('children', []):
            walk(c, target)
    for n in d.get('testNodes', []):
        walk(n)
    return res

first = outcomes(sys.argv[1])
again = outcomes(sys.argv[2]) if len(sys.argv) > 2 else {}
for i in sorted(set(first) | set(again)):
    r = first.get(i)
    if again.get(i) == 'pass' or r is None:
        r = again.get(i, r)
    print('MACRESULT', r, i)
print('MACEND')
