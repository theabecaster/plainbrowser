#!/bin/bash
# Runs one UI test job on the Linux test box (x86sim), split over its phone pool. Copied there and
# started by scripts/linux-ui.sh for each job; never run by hand on a Mac. Tests only (owner,
# 2026-12-16): nothing here builds, signs or publishes anything.
#
#   remote-run.sh LANE PLAN JOBFILE
#
# LANE: the job's lane; its products are in ~/plain-linux-sim/products/LANE (copied from the Mac
#   build), its sources in ~/plain-lanes/LANE (tests read fixtures by #filePath).
# PLAN: the test plan (Check, Smoke): the products' Plain_<PLAN>_*.xctestrun.
# JOBFILE: lines "only <id>", "skip <id>" (the caller's --only / --skip) and the repo's list
#   (scripts/linux-sim/tests.txt) as "linux <id>" / "mac <id>".
#
# Prints, one per line, for the caller to parse:
#   RESULT pass|fail|skip|notrun <id> <seconds>   every test that was meant to run here, by id
#   MAC <id>                                     a test or class that must run on a Mac instead
#   NOTE <text>                                  for the job's log
#   PLANNED                                      every MAC line is out: the Mac's part may start
#   END                                          last line, only when everything above is complete
# The caller trusts nothing without END. Exit 0 with END; 3 when the box could not run the job.
set -uo pipefail
lane=$1 plan=$2 jobfile=$3
R=$HOME/plain-linux-sim
X=$R/bin/x86sim
P=$R/products/$lane
pool=${PLAIN_LINUX_PHONES:-6}
idle=${PLAIN_LINUX_IDLE:-1800}
say() { echo "NOTE $*"; }
fail() { say "$*"; exit 3; }

# One job at a time on the box. The lock also tells the idle reaper a job runs.
exec 8>"$R/job.lock"
flock -n 8 || fail "another job holds the Linux box"
touch "$R/last-job"
# Whatever way this ends, the phones stop after $idle seconds with no job. The reaper must not
# inherit this job's lock (fd 8), or it would hold the box for $idle seconds.
reaper() {
  touch "$R/last-job"
  setsid nohup bash -c '
    sleep "$1"
    exec 8>"$2/job.lock"; flock -n 8 || exit 0
    [ $(( $(date +%s) - $(stat -c %Y "$2/last-job") )) -ge "$1" ] || exit 0
    for p in $("$2/bin/x86sim" aot sim status 2>/dev/null | awk "/^linux-[0-9]+ .*running/ {print \$1}"); do
      "$2/bin/x86sim" stop "$p" >/dev/null 2>&1
    done' idle-reaper "$idle" "$R" </dev/null >/dev/null 2>&1 8>&- &
}
trap reaper EXIT

xr=$(ls "$P"/Plain_"$plan"_iphonesimulator*-arm64.xctestrun 2>/dev/null | head -1)
[ -n "$xr" ] || fail "no $plan xctestrun in $P"
out=$R/runs/$lane/$(date +%Y%m%d-%H%M%S)-$$
mkdir -p "$out"
cp "$jobfile" "$out/job.txt"

# The candidate units: the caller's --only ids, else the plan's own list (OnlyTestIdentifiers),
# else whole targets. Which may run here: a "mac" line wins over a "linux" line; a unit with
# neither runs on a Mac (a class runs here only after it gave the Mac's result 3 of 3 times).
python3 - "$xr" "$out" <<'PY' || fail "could not read the plan"
import os, plistlib, sys
xr, out = sys.argv[1:3]
job = [l.split('#', 1)[0].split() for l in open(os.path.join(out, 'job.txt'))]
job = [j for j in job if len(j) == 2]
only = [v for k, v in job if k == 'only']
units = []
if only:
    units = only
else:
    p = plistlib.load(open(xr, 'rb'))
    for c in p.get('TestConfigurations', []):
        for t in c['TestTargets']:
            ids = t.get('OnlyTestIdentifiers') or []
            units += [t['BlueprintName'] + '/' + i for i in ids] if ids else [t['BlueprintName']]
# One form for every id (no "()"); overlapping selections (a class and one of its tests) are one
# unit: the wider one.
units = sorted({u.replace('()', '') for u in units})
units = [u for u in units if not any(u.startswith(v + '/') for v in units if v != u)]
open(os.path.join(out, 'units.txt'), 'w').write(''.join(u + '\n' for u in units))
PY

# Phones: linux-1 .. linux-N (iPhone 17). Each job restarts every phone, so no state and no memory
# growth carries over (a phone kept up for over an hour of tests reached its 12 GB cap,
# 2026-12-16). A phone counts only when its restart or start succeeded and it reached home.
boot_pool() {
  local p t0=$(date +%s)
  for i in $(seq 1 "$pool"); do
    p=linux-$i
    [ -d "$R/data/var/device-a64-$p" ] || $X device create --model "iPhone 17" "$p" >/dev/null 2>&1 8>&- \
      || fail "could not make phone $p"
  done
  for i in $(seq 1 "$pool"); do
    p=linux-$i
    ( if $X aot sim status 2>/dev/null | awk -v p="$p" '$1 == p && /running/ {f=1} END {exit !f}'; then
        $X restart "$p" >/dev/null 2>&1
      else
        $X start "$p" --wait 300 >/dev/null 2>&1
      fi || exit 1
      timeout 900 $X --phone "$p" wait home 800 >/dev/null 2>&1 || exit 1
      echo "$p" >>"$out/booted" ) 8>&- &
  done
  wait
  [ -s "$out/booted" ] || fail "no phone booted"
  mapfile -t booted < <(sort -V "$out/booted")
  say "pool: ${#booted[@]} of $pool phones at their home screen in $(( $(date +%s) - t0 )) s"
}

# Only boot when some unit may run here.
if ! python3 - "$out" <<'PY'
import os, sys
out = sys.argv[1]
job = [l.split('#', 1)[0].split() for l in open(os.path.join(out, 'job.txt'))]
lin = [v for k, v in (j for j in job if len(j) == 2) if k == 'linux']
units = [l.strip() for l in open(os.path.join(out, 'units.txt')) if l.strip()]
sys.exit(0 if any(u == e or u.startswith(e + '/') or e.startswith(u + '/') for u in units for e in lin) else 1)
PY
then
  while read -r u; do [ -n "$u" ] && echo "MAC $u"; done <"$out/units.txt"
  say "nothing here may run on Linux (scripts/linux-sim/tests.txt)"
  echo END
  exit 0
fi
boot_pool

# The expected tests, one by one: every test of each target a unit names, listed by x86sim on the
# first phone. Results are checked against this list, so a class whose phone stopped after one
# test never counts as run.
python3 - "$xr" "$out" "$X" "${booted[@]}" <<'PY' || fail "could not list the tests"
import json, os, subprocess, sys
xr, out, X, phones = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
units = [l.strip() for l in open(os.path.join(out, 'units.txt')) if l.strip()]
# A unit that names one test (Target/Class/test) needs no listing: it is its own expected test.
# Targets and classes are listed by x86sim, each target on its own phone at the same time.
ids = {u for u in units if u.count('/') >= 2}
targets = sorted({u.split('/')[0] for u in units if u.count('/') < 2})
procs = []
for k, target in enumerate(targets):
    lst = os.path.join(out, 'list-' + target + '.json')
    procs.append((target, lst, subprocess.Popen(
        [X, 'test', phones[k % len(phones)], '--xctestrun', xr, '--only-testing', target, '--enumerate-tests',
         '--enumeration-format', 'json', '--enumeration-style', 'flat', '--enumeration-output', lst,
         '--out', os.path.join(out, 'list-' + target)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)))
for target, lst, p in procs:
    if p.wait(timeout=900) != 0:
        raise SystemExit('listing failed for ' + target)
    found = set()
    def walk(o):
        if isinstance(o, dict):
            if isinstance(o.get('enabledTests'), list):
                for x in o['enabledTests']:
                    i = x.get('identifier') if isinstance(x, dict) else x
                    if isinstance(i, str) and i:
                        i = i.replace('()', '')
                        found.add(i if i.startswith(target + '/') else target + '/' + i)
            for v in o.values(): walk(v)
        elif isinstance(o, list):
            for v in o: walk(v)
    walk(json.load(open(lst)))
    if not found:
        raise SystemExit('no tests listed for ' + target)
    ids |= found
open(os.path.join(out, 'expected-all.txt'), 'w').write(''.join(i + '\n' for i in sorted(ids)))
PY

# Split: what runs here (classes or tests) and what goes to a Mac; the tests expected here.
python3 - "$out" <<'PY' || fail "could not split the tests"
import os, sys
out = sys.argv[1]
job = [l.split('#', 1)[0].split() for l in open(os.path.join(out, 'job.txt'))]
job = [j for j in job if len(j) == 2]
lin = [v for k, v in job if k == 'linux']; mac = [v for k, v in job if k == 'mac']
skip = [v for k, v in job if k == 'skip']
units = [l.strip() for l in open(os.path.join(out, 'units.txt')) if l.strip()]
alltests = [l.strip() for l in open(os.path.join(out, 'expected-all.txt')) if l.strip()]
def within(i, e): return i == e or i.startswith(e + '/')
here_tests, mac_tests = [], []
for t in alltests:
    if not any(within(t, u) for u in units) or any(within(t, s) for s in skip):
        continue
    if any(within(t, e) for e in mac) or not any(within(t, e) for e in lin):
        mac_tests.append(t)
    else:
        here_tests.append(t)
# Run here by the selection's own size: a test the caller or the plan named runs as that test; a
# test of a whole target runs with its class (fewer, larger selections). Inside a class, what must
# not run here is skipped.
def selector(t):
    u = max((u for u in units if within(t, u)), key=len)
    return u if u.count('/') >= 1 else '/'.join(t.split('/')[:2])
here_classes = sorted({selector(t) for t in here_tests})
skips = sorted({t for t in mac_tests if any(within(t, h) for h in here_classes)} |
               {s for s in skip if any(within(s, c) or within(c, s) for c in here_classes)})
open(os.path.join(out, 'here.txt'), 'w').write(''.join(c + '\n' for c in here_classes))
open(os.path.join(out, 'expected.txt'), 'w').write(''.join(t + '\n' for t in here_tests))
open(os.path.join(out, 'skips.txt'), 'w').write(''.join(s + '\n' for s in skips))
# A unit that matches no listed test (a name x86sim does not list) is never dropped: a Mac runs it.
for u in units:
    if not any(within(t, u) for t in alltests):
        print('MAC', u)
# To the Mac: test by test, so it runs exactly what the plan or the caller selected.
for t in sorted(mac_tests):
    print('MAC', t)
PY

# The caller can start the Mac's part now, at the same time as this one.
echo PLANNED
# Each phone gets its own copy of the plan's .xctestrun with its share as OnlyTestIdentifiers and
# what must not run as SkipTestIdentifiers: x86sim does not narrow a plan that already lists its
# tests with --only-testing (every phone ran all of Check's UI tests, 2026-12-16).
n=${#booted[@]}
python3 - "$xr" "$out" "$n" <<'PY' || fail "could not write the phones' test lists"
import os, plistlib, sys
xr, out, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
here = [l.strip() for l in open(os.path.join(out, 'here.txt')) if l.strip()]
skips = [l.strip() for l in open(os.path.join(out, 'skips.txt')) if l.strip()]
base = plistlib.load(open(xr, 'rb'))
# The plan's own spelling of each id ("Class/test()" for Swift Testing), else ours.
spell = {}
for c in base.get('TestConfigurations', []):
    for t in c['TestTargets']:
        for i in (t.get('OnlyTestIdentifiers') or []) + (t.get('SkipTestIdentifiers') or []):
            spell[t['BlueprintName'] + '/' + i.replace('()', '')] = i
def ids(sel, target):
    return [spell.get(x, x.split('/', 1)[1]) for x in sel if x.split('/', 1)[0] == target and '/' in x]
# Biggest selections first, each to the phone with the fewest tests so far (a plain round robin
# left two phones with the heavy classes, 2026-12-16).
expected = [l.strip() for l in open(os.path.join(out, 'expected.txt')) if l.strip()]
size = {h: sum(1 for t in expected if t == h or t.startswith(h + '/')) or 1 for h in here}
shares, load = [[] for _ in range(n)], [0] * n
for h in sorted(here, key=lambda h: -size[h]):
    k = load.index(min(load)); shares[k].append(h); load[k] += size[h]
# Each phone's share runs in chunks of at most CHUNK selections, the phone restarted between
# chunks: a phone's darlingserver can grow past its 12 GB cap during a long run (twice on
# 2026-12-16, after 11 and 45 minutes of UI tests), and a restart lets it start small again. A
# phone lost that way costs one chunk, which then counts as not run (to a Mac).
CHUNK = int(os.environ.get('PLAIN_LINUX_CHUNK', '5'))
for k, j, share in ((k, j, shares[k][j:j + CHUNK]) for k in range(n) for j in range(0, len(shares[k]), CHUNK)):
    p = plistlib.load(open(xr, 'rb'))
    for c in p.get('TestConfigurations', []):
        keep = []
        for t in c['TestTargets']:
            name = t['BlueprintName']
            only = ids(share, name)
            if name in share: only = []          # a whole target: no list, everything
            elif not only: continue              # nothing of this target on this phone
            if only: t['OnlyTestIdentifiers'] = only
            else: t.pop('OnlyTestIdentifiers', None)
            sk = ids(skips, name)
            if sk: t['SkipTestIdentifiers'] = sorted(set((t.get('SkipTestIdentifiers') or []) + sk))
            keep.append(t)
        c['TestTargets'] = keep
    # Beside the original: its __TESTROOT__ paths stay right.
    c = 'p%dc%d' % (k, j // CHUNK)
    plistlib.dump(p, open(os.path.join(os.path.dirname(xr), '.linux-%s-%s' % (c, os.path.basename(xr))), 'wb'))
    open(os.path.join(out, c + '.share'), 'w').write(''.join(x + '\n' for x in share))
    open(os.path.join(out, 'p%d.chunks' % k), 'a').write(c + '\n')
PY
t0=$(date +%s)
for k in $(seq 0 $((n - 1))); do
  [ -f "$out/p$k.chunks" ] || continue
  ( first=1
    while read -r c; do
      if [ $first = 0 ]; then
        # A fresh phone for the next chunk; one that does not come back ends this phone's work
        # (its chunks left have no results: not run).
        $X restart "${booted[$k]}" >/dev/null 2>&1 && timeout 600 $X --phone "${booted[$k]}" wait home 500 >/dev/null 2>&1 || break
      fi
      first=0
      # The hang guard per test: 240 s, not test.sh's 120 s, as a test here takes about 1.6
      # times a Mac's time and up to 4 times with 6 phones busy (2026-12-16); never over the
      # 300 s cap.
      $X test "${booted[$k]}" --xctestrun "$(dirname "$xr")/.linux-$c-$(basename "$xr")" \
        --test-timeouts-enabled YES --default-test-execution-time-allowance 240 \
        --maximum-test-execution-time-allowance 300 --out "$out/$c" >"$out/$c.log" 2>&1
      echo "$?" >"$out/$c.rc"
    done <"$out/p$k.chunks" ) 8>&- &
done
wait
rm -f "$(dirname "$xr")"/.linux-p*c*-"$(basename "$xr")"
say "ran $(wc -l <"$out/here.txt") selections on $n phones in $(( $(date +%s) - t0 )) s"

# Every expected test by result. A phone whose run did not end normally (exit other than 0 or 1,
# no readable results, a target x86sim marked incomplete) counts none of its results; a test with
# no result is "notrun". The caller sends notrun and fail to a Mac and never counts them green.
python3 - "$out" "$n" <<'PY' >"$out/results.txt" || fail "could not read the results"
import json, os, sys
out, n = sys.argv[1], int(sys.argv[2])
expected = [l.strip() for l in open(os.path.join(out, 'expected.txt')) if l.strip()]
got = {}
order = {'pass': 0, 'skip': 1, 'fail': 3}
import glob
for rcf in sorted(glob.glob(os.path.join(out, 'p*c*.rc'))):
    f = os.path.join(rcf[:-3], 'results.json')
    try:
        rc = int(open(rcf).read().strip())
        d = json.load(open(f))
    except Exception:
        continue
    if rc not in (0, 1) or any(t.get('incomplete') or t.get('result') == 'incomplete' for t in d.get('targets', [])):
        continue
    for t in d.get('targets', []):
        for x in t.get('tests', []):
            i = t['name'] + '/' + (x.get('identifier') or x['name']).replace('()', '')
            r = {'passed': 'pass', 'failed': 'fail', 'skipped': 'skip', 'expected_failure': 'pass'}.get(x['result'], 'fail')
            if order[r] >= order.get(got.get(i, ('pass', 0))[0], 0) or i not in got:
                got[i] = (r, round(x.get('duration') or 0, 1))
for i in expected:
    r, s = got.get(i, ('notrun', 0))
    print('RESULT', r, i, s)
PY
cat "$out/results.txt"
echo END
exit 0
