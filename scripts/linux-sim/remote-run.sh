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
#   RESULT pass|fail|skip|notrun <id> <seconds>   a test that was meant to run here
#   MAC <id>                                     a test or class that must run on a Mac instead
#   NOTE <text>                                  for the job's log
# Exit 0 when the run itself worked (whatever the tests did); 3 when the box could not run it.
set -uo pipefail
lane=$1 plan=$2 jobfile=$3
R=$HOME/plain-linux-sim
X=$R/bin/x86sim
P=$R/products/$lane
pool=${PLAIN_LINUX_PHONES:-6}
idle=${PLAIN_LINUX_IDLE:-1800}
say() { echo "NOTE $*"; }

# One job at a time on the box. The lock also tells the idle reaper (below) a job runs.
exec 8>"$R/job.lock"
flock -n 8 || { say "another job holds the Linux box"; exit 3; }
touch "$R/last-job"

xr=$(ls "$P"/Plain_"$plan"_iphonesimulator*-arm64.xctestrun 2>/dev/null | head -1)
[ -n "$xr" ] || { say "no $plan xctestrun in $P"; exit 3; }
out=$R/runs/$lane/$(date +%Y%m%d-%H%M%S)
mkdir -p "$out"
cp "$jobfile" "$out/job.txt"

# The pool: phones linux-1 .. linux-N (iPhone 17), made the first time from linux-1's saved boot.
# Every job restarts each phone, so no state and no memory growth carries from one job to the next
# (a phone kept up for over an hour of tests reached its 12 GB cap, 2026-12-16).
phones=()
for i in $(seq 1 "$pool"); do phones+=("linux-$i"); done
for p in "${phones[@]}"; do
  [ -d "$R/data/var/device-a64-$p" ] || $X device create --model "iPhone 17" "$p" >/dev/null 2>&1 8>&- \
    || { say "could not make phone $p"; exit 3; }
done
t0=$(date +%s)
for p in "${phones[@]}"; do
  ( if $X aot sim status 2>/dev/null | awk -v p="$p" '$1 == p && /running/ {f=1} END {exit !f}'; then
      $X restart "$p" >/dev/null 2>&1
    else
      $X start "$p" --wait 300 >/dev/null 2>&1
    fi
    timeout 900 $X --phone "$p" wait home 800 >/dev/null 2>&1 || echo "$p" >>"$out/boot-failed" ) 8>&- &
done
wait
booted=()
for p in "${phones[@]}"; do grep -qx "$p" "$out/boot-failed" 2>/dev/null || booted+=("$p"); done
say "pool: ${#booted[@]} of ${#phones[@]} phones at their home screen in $(( $(date +%s) - t0 )) s"
[ ${#booted[@]} -gt 0 ] || { say "no phone booted"; exit 3; }

# The units to run: the caller's --only ids, else the plan's own list (an .xctestrun with
# OnlyTestIdentifiers), else every class of each target (listed by x86sim on the first phone).
python3 - "$xr" "$out" "$X" "${booted[0]}" <<'PY' || { say "could not list the tests"; exit 3; }
import json, plistlib, subprocess, sys, os
xr, out, X, phone = sys.argv[1:5]
job = [l.split(None, 1) for l in open(os.path.join(out, 'job.txt')) if l.strip() and not l.startswith('#')]
only = [v.strip() for k, v in job if k == 'only']
units = []
if only:
    units = only
else:
    p = plistlib.load(open(xr, 'rb'))
    for c in p.get('TestConfigurations', []):
        for t in c['TestTargets']:
            ids = t.get('OnlyTestIdentifiers') or []
            if ids:
                units += [t['BlueprintName'] + '/' + i for i in ids]
                continue
            lst = os.path.join(out, 'list-' + t['BlueprintName'] + '.json')
            subprocess.run([X, 'test', phone, '--xctestrun', xr, '--only-testing', t['BlueprintName'],
                            '--enumerate-tests', '--enumeration-format', 'json', '--enumeration-style', 'flat',
                            '--enumeration-output', lst, '--out', os.path.join(out, 'list-' + t['BlueprintName'])],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=900)
            names = set()
            def walk(o):
                if isinstance(o, dict):
                    for k, v in o.items():
                        if k in ('enabledTests', 'tests') and isinstance(v, list):
                            for x in v:
                                i = x.get('identifier') if isinstance(x, dict) else x
                                if isinstance(i, str) and '/' in i:
                                    names.add(i.split('/')[0])
                        walk(v)
                elif isinstance(o, list):
                    for v in o: walk(v)
            walk(json.load(open(lst)))
            if not names:
                raise SystemExit('no tests listed for ' + t['BlueprintName'])
            units += [t['BlueprintName'] + '/' + n for n in sorted(names)]
open(os.path.join(out, 'units.txt'), 'w').write('\n'.join(units) + '\n')
PY

# Which units may run here: a "mac" line in the list wins over a "linux" line; a unit with neither
# runs on a Mac (a class runs here only after it gave the Mac's result 3 of 3 times).
python3 - "$out" <<'PY'
import os, sys
out = sys.argv[1]
job = [l.split('#', 1)[0].split() for l in open(os.path.join(out, 'job.txt'))]
job = [j for j in job if len(j) == 2]
lin = [v for k, v in job if k == 'linux']; mac = [v for k, v in job if k == 'mac']
skip = [v for k, v in job if k == 'skip']
def under(u, e): return u == e or u.startswith(e + '/') or e.startswith(u + '/')
here, there = [], []
for u in (l.strip() for l in open(os.path.join(out, 'units.txt'))):
    if not u or any(u == s or u.startswith(s + '/') for s in skip): continue
    m = [e for e in mac if under(u, e)]
    if any(u == e or u.startswith(e + '/') for e in m) or not any(u == e or u.startswith(e + '/') for e in lin):
        there.append(u)             # all of it to a Mac
    else:
        here.append(u)
        there += [e for e in m if e.startswith(u + '/')]   # a Mac-only test inside a class run here
skips = sorted(set(s for s in skip) | set(e for e in there if any(e.startswith(h + '/') for h in here)))
open(os.path.join(out, 'here.txt'), 'w').write(''.join(u + '\n' for u in here))
open(os.path.join(out, 'skips.txt'), 'w').write(''.join(u + '\n' for u in skips))
for u in sorted(set(there)): print('MAC', u)
PY

mapfile -t here <"$out/here.txt"
[ ${#here[@]} -gt 0 ] || { say "nothing here may run on Linux"; exit 0; }
skipargs=(); while read -r s; do [ -n "$s" ] && skipargs+=(--skip-testing "$s"); done <"$out/skips.txt"

# Deal the units over the booted phones, round robin.
n=${#booted[@]}
pids=()
for k in $(seq 0 $((n - 1))); do
  args=()
  for j in $(seq "$k" "$n" $(( ${#here[@]} - 1 ))); do args+=(--only-testing "${here[$j]}"); done
  [ ${#args[@]} -gt 0 ] || continue
  ( $X test "${booted[$k]}" --xctestrun "$xr" "${args[@]}" "${skipargs[@]}" \
      --test-timeouts-enabled YES --default-test-execution-time-allowance 120 \
      --maximum-test-execution-time-allowance 300 --out "$out/p$k" >"$out/p$k.log" 2>&1
    echo "$?" >"$out/p$k.rc" ) 8>&- &
  pids+=($!)
done
wait "${pids[@]}"
say "ran on ${#pids[@]} phones in $(( $(date +%s) - t0 )) s"

# Every test meant to run here, by result. A unit with no result (a phone that stopped, a runner
# that never started) is "notrun": the caller sends it to a Mac, never counts it as passed.
python3 - "$out" "$n" <<'PY'
import json, os, sys
out, n = sys.argv[1], int(sys.argv[2])
here = [l.strip() for l in open(os.path.join(out, 'here.txt')) if l.strip()]
seen = set()
for k in range(n):
    f = os.path.join(out, 'p%d' % k, 'results.json')
    if not os.path.exists(f): continue
    for t in json.load(open(f)).get('targets', []):
        for x in t.get('tests', []):
            i = t['name'] + '/' + (x.get('identifier') or x['name']).replace('()', '')
            r = {'passed': 'pass', 'failed': 'fail', 'skipped': 'skip', 'expected_failure': 'pass'}.get(x['result'], 'fail')
            seen.add(i)
            print('RESULT', r, i, round(x.get('duration') or 0, 1))
for u in here:
    if not any(s == u or s.startswith(u + '/') for s in seen):
        print('RESULT notrun', u, 0)
PY

# Phones stay up for the next job; they go when no job used the box for $idle seconds. The reaper
# must not inherit this job's lock (fd 8), or it would hold the box for $idle seconds.
touch "$R/last-job"
setsid nohup bash -c '
  sleep "$1"
  exec 8>"$2/job.lock"; flock -n 8 || exit 0
  [ $(( $(date +%s) - $(stat -c %Y "$2/last-job") )) -ge "$1" ] || exit 0
  for p in $("$2/bin/x86sim" aot sim status 2>/dev/null | awk "/^linux-[0-9]+ .*running/ {print \$1}"); do
    "$2/bin/x86sim" stop "$p" >/dev/null 2>&1
  done' idle-reaper "$idle" "$R" </dev/null >/dev/null 2>&1 8>&- &
exit 0
