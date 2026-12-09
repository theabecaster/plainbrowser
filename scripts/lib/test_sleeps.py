#!/usr/bin/env python3
"""Fixed sleeps in tests may only go down (docs/testing.md, "Writing tests that survive load").

    test_sleeps.py            exit 1 when a test file has more sleeps than its line in the baseline
    test_sleeps.py --update   writes the baseline from the tree as it is (after removing sleeps)

A sleep followed by a check is a guess about how long something takes: a loaded test Mac takes
longer, and the check fails. Wait for the event instead. A sleep that is a poll's interval inside
a bounded wait, or the pause a test must leave because nothing reports the event, is counted in
the baseline (scripts/lib/test-sleeps.txt: "<count> <path>"); a new one goes there on purpose,
with a comment at the sleep that says why.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BASELINE = os.path.join(ROOT, "scripts", "lib", "test-sleeps.txt")
DIRS = ["Packages/PlainKit/Tests", "PlainUITests", "PlainTests"]
SLEEP = re.compile(r"\bTask\.sleep\b|\busleep\(|\bThread\.sleep|(?:^|[^.\w])sleep\(")


def counts():
    found = {}
    for top in DIRS:
        for folder, _, files in os.walk(os.path.join(ROOT, top)):
            for name in files:
                if not name.endswith(".swift"):
                    continue
                path = os.path.join(folder, name)
                with open(path, encoding="utf-8", errors="replace") as f:
                    n = sum(len(SLEEP.findall(line)) for line in f if not line.lstrip().startswith("//"))
                if n:
                    found[os.path.relpath(path, ROOT)] = n
    return found


def main():
    now = counts()
    if "--update" in sys.argv[1:]:
        with open(BASELINE, "w") as f:
            for path in sorted(now):
                f.write(f"{now[path]} {path}\n")
        print(f"test sleeps: baseline written, {sum(now.values())} in {len(now)} files")
        return
    allowed = {}
    if os.path.exists(BASELINE):
        with open(BASELINE) as f:
            for line in f:
                count, _, path = line.strip().partition(" ")
                if path:
                    allowed[path] = int(count)
    over = [(p, n, allowed.get(p, 0)) for p, n in sorted(now.items()) if n > allowed.get(p, 0)]
    for path, n, limit in over:
        print(f"check.sh: {path} has {n} sleeps, {limit} allowed: wait for the event instead "
              f"(docs/testing.md, \"Writing tests that survive load\")", file=sys.stderr)
    sys.exit(1 if over else 0)


if __name__ == "__main__":
    main()
