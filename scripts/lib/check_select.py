#!/usr/bin/env python3
"""Picks the tests a change needs, for scripts/check.sh (docs/testing.md).

    check_select.py --tier 1|2|3 [--base <ref>] [--wide] [--files <path>...]   JSON on stdout
    check_select.py --lint                                                      problems on stderr, exit 1

Runs on this Mac and only reads files and git: it builds and runs nothing.

Package tests: a changed file under Packages/PlainKit/Sources/<target> selects every test target
that depends on that target, directly or through others (read from Package.swift); a changed file
under Tests/<target> selects that target. UI tests: PlainUITests/features.json maps source paths
to UI test classes; a changed UI test file selects its own classes; an app or UI-module file that
no feature claims selects the Check plan. Docs, scripts and tools select nothing.
"""
import argparse
import fnmatch
import functools
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PKG = "Packages/PlainKit"
UI_DIR = "PlainUITests"
# Package targets whose code is UI: a file of theirs that no feature claims selects the Check plan.
UI_MODULES = {"ShellUI", "FeatureUI", "TabGalleryUI", "DesignSystem", "WidgetUI"}
# Paths that never need a test run of their own (check.sh --lint and CI check the map and plans).
NO_TESTS = ["docs/**", "*.md", "**/*.md", "LICENSE*", "scripts/**", "tools/**", ".github/**", "perf/**",
            "ci_scripts/**", ".gitignore", "**/.gitignore", "Brand/tools/**", f"{UI_DIR}/features.json",
            f"{UI_DIR}/quarantine.txt", f"{UI_DIR}/Smoke.xctestplan", f"{UI_DIR}/Perf.xctestplan",
            f"{UI_DIR}/Perf/PerfTests.swift", ".claude/**", "AGENTS.md", "CLAUDE.md"]
# Files under these paths change what the app does: the simulator perf A/B applies (docs/testing.md).
APP_SOURCES = [f"{PKG}/Sources/**", "Plain/**", "PlainWidgets/**", "project.yml", f"{PKG}/Package.swift"]


@functools.lru_cache(maxsize=None)
def glob_re(pattern):
    """A glob as a regex: ** crosses folders, * and ? stay inside one."""
    out, i = "", 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out += "(?:.*/)?"; i += 3
        elif pattern.startswith("**", i):
            out += ".*"; i += 2
        elif pattern[i] == "*":
            out += "[^/]*"; i += 1
        elif pattern[i] == "?":
            out += "[^/]"; i += 1
        else:
            out += re.escape(pattern[i]); i += 1
    return re.compile(out + r"\Z")


def matches(path, patterns):
    return any(glob_re(p).match(path) for p in patterns)


def git(*args):
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True, check=True).stdout


# --- Package.swift ---------------------------------------------------------------------------

def package_targets():
    """{name: {"deps": set, "path": str, "test": bool}} from Package.swift's target list."""
    text = open(os.path.join(ROOT, PKG, "Package.swift")).read()
    text = re.sub(r"//[^\n]*", "", text)
    targets = {}
    for m in re.finditer(r"\.(target|testTarget)\(", text):
        depth, i = 1, m.end()
        while depth:
            depth += {"(": 1, ")": -1}.get(text[i], 0)
            i += 1
        body = text[m.end():i - 1]
        name = re.search(r'name:\s*"([^"]+)"', body).group(1)
        deps = set()
        d = re.search(r"dependencies:\s*\[(.*?)\]", body, re.S)
        if d:
            deps = set(re.findall(r'"([^"]+)"', d.group(1)))
        path = re.search(r'path:\s*"([^"]+)"', body)
        test = m.group(1) == "testTarget"
        targets[name] = {"deps": deps, "test": test,
                         "path": path.group(1) if path else ("Tests/" if test else "Sources/") + name}
    return targets


def closure(targets, name, seen=None):
    seen = set() if seen is None else seen
    for d in targets.get(name, {}).get("deps", ()):
        if d not in seen:
            seen.add(d)
            closure(targets, d, seen)
    return seen


def target_of(targets, path):
    """The package target whose folder holds <path> (the longest match), or None."""
    if not path.startswith(PKG + "/"):
        return None
    rel = path[len(PKG) + 1:]
    best = None
    for name, t in targets.items():
        p = t["path"].rstrip("/") + "/"
        if rel.startswith(p) and (best is None or len(p) > len(targets[best]["path"])):
            best = name
    return best


def ios_test_targets(targets):
    """Test targets with tests that compile only for iOS (#if canImport(UIKit) / #if os(iOS))."""
    out = []
    for name, t in targets.items():
        if not t["test"]:
            continue
        folder = os.path.join(ROOT, PKG, t["path"])
        for base, _, files in os.walk(folder):
            if any(re.search(r"#if\s+(canImport\(UIKit\)|os\(iOS\))", open(os.path.join(base, f), errors="ignore").read())
                   for f in files if f.endswith(".swift")):
                out.append(name)
                break
    return sorted(out)


# --- UI tests ----------------------------------------------------------------------------------

def ui_classes():
    """{class: (file, [test names])} for every XCTestCase subclass in PlainUITests and its
    subfolders; file is the path below PlainUITests (Features/Tabs/TabsTests.swift)."""
    out = {}
    top = os.path.join(ROOT, UI_DIR)
    paths = sorted(os.path.relpath(os.path.join(base, f), top)
                   for base, _, files in os.walk(top) for f in files if f.endswith(".swift"))
    for f in paths:
        cls = None
        for line in open(os.path.join(top, f), errors="ignore"):
            m = re.match(r"\s*(?:(?:final|public|open|internal|@MainActor)\s+)*class\s+(\w+)\s*:\s*XCTestCase", line)
            if m:
                cls = m.group(1)
                out[cls] = (f, [])
                continue
            if re.match(r"\s*(?:(?:final|public|open|internal|@MainActor|private)\s+)*class\s+\w+", line):
                cls = None
            t = re.match(r"\s*func\s+(test\w*)\s*\(", line)
            if t and cls:
                out[cls][1].append(t.group(1))
    return out


def plan_entries(name):
    """{target: [entries]} a plan selects, '' meaning the whole target."""
    plan = json.load(open(os.path.join(ROOT, UI_DIR, f"{name}.xctestplan")))
    out = {}
    for t in plan["testTargets"]:
        sel = t.get("selectedTests")
        out[t["target"]["name"]] = [s.replace("()", "") for s in sel] if sel is not None else [""]
    return out


def ui_id(entry):
    """A map or plan entry as an -only-testing id."""
    if entry == "PlainTests" or entry.startswith("PlainTests/"):
        return entry
    return f"{UI_DIR}/{entry}"


def check_ids():
    ids = []
    for target, entries in plan_entries("Check").items():
        ids += [target if e == "" else f"{target}/{e}" for e in entries]
    return ids


def wide_ids():
    return [f"{UI_DIR}/{e}" for e in plan_entries("Wide").get(UI_DIR, [])]


def overlaps(a, b):
    """True when one id contains the other (a class contains its tests)."""
    return a == b or a.startswith(b + "/") or b.startswith(a + "/")


def quarantine():
    path = os.path.join(ROOT, UI_DIR, "quarantine.txt")
    if not os.path.exists(path):
        return []
    ids = [l.split("#")[0].strip() for l in open(path) if l.split("#")[0].strip()]
    return [i[len(UI_DIR) + 1:] if i.startswith(UI_DIR + "/") else i for i in ids]


# --- selection -----------------------------------------------------------------------------------

def changed_files(base):
    files = set()
    if base:
        files |= set(git("diff", "--name-only", f"{base}...HEAD").split())
    files |= set(git("diff", "--name-only", "HEAD").split())
    files |= set(git("ls-files", "--others", "--exclude-standard").split())
    return sorted(f for f in files if f)


def default_base():
    for ref in ("dev", "origin/dev"):
        if subprocess.run(["git", "rev-parse", "--verify", "-q", ref], cwd=ROOT, capture_output=True).returncode == 0:
            return ref
    return None


def select(tier, files, want_wide):
    targets = package_targets()
    tests = sorted(n for n, t in targets.items() if t["test"])
    ios = ios_test_targets(targets)
    features = json.load(open(os.path.join(ROOT, UI_DIR, "features.json")))["features"]
    classes = ui_classes()
    reasons, ui, affected, direct = [], set(), set(), set()
    all_package = False

    for f in files:
        why = []
        if matches(f, NO_TESTS):
            reasons.append(f"{f}: no tests needed")
            continue
        if f == f"{PKG}/Package.swift":
            all_package = True
            ui.add("@Check")
            reasons.append(f"{f}: every package test target, the Check plan")
            continue
        t = target_of(targets, f)
        if t:
            (direct if targets[t]["test"] else affected).add(t)
            why.append(f"target {t}")
        hits = [n for n, feat in features.items() if matches(f, feat["paths"])]
        for n in hits:
            ui.update(features[n]["classes"])
        if hits:
            why.append("features " + ", ".join(hits))
        if f.startswith(UI_DIR + "/") and f.endswith(".swift"):
            # A changed UI test file always runs its own classes, whatever else it selects.
            own = [c for c, (file, _) in classes.items() if file == f[len(UI_DIR) + 1:]]
            ui.update(own)
            why.append("its classes " + ", ".join(own) if own else "no test class")
        elif hits:
            pass
        elif f == f"{UI_DIR}/Wide.xctestplan":
            ui.update(e[len(UI_DIR) + 1:] for e in wide_ids())
            why.append("the Wide plan")
        elif f.startswith("PlainTests/"):
            ui.add("PlainTests")
            why.append("PlainTests")
        elif t and not targets[t]["test"] and t not in UI_MODULES:
            pass  # engine and data code: its package tests cover it; the Check plan runs in tier 2
        elif not t or t in UI_MODULES:
            ui.add("@Check")
            why.append("no feature claims it: the Check plan")
        reasons.append(f"{f}: " + ("; ".join(why) if why else "package tests only"))

    # Package tests.
    if tier >= 2 or all_package:
        swift = tests
    else:
        swift = sorted(n for n in tests if n in direct or closure(targets, n) & affected)
    pkg_ios = ios if tier >= 2 else [n for n in swift if n in ios]

    # UI tests: ids, with the Check plan expanded, split into phone and wide.
    ids = set()
    for c in ui:
        ids.update(check_ids() if c == "@Check" else [ui_id(c)])
    wide = wide_ids()
    wide_only = {w for w in wide if w.count("/") == 1}  # whole classes that only run wide
    phone = sorted(i for i in ids if i not in wide
                   and not any(overlaps(i, w) and i.count("/") >= w.count("/") for w in wide_only))
    touched_wide = sorted(w for w in wide if any(overlaps(i, w) for i in ids))
    skip = [ui_id(q) for q in quarantine()] if tier <= 2 else []
    perf_ab = any(matches(f, APP_SOURCES) and not matches(f, NO_TESTS) for f in files)
    skips = [a for s in skip for a in ("--skip", s)]

    # One scripts/test.sh run for the package and phone tests (one simulator per device, reused),
    # and one for the wide tests on the iPad.
    main, wide_run, what = [], [], []
    if tier == 1:
        main += ["--swift", ",".join(swift) if swift else "none"]
        if swift:
            what.append("package tests on macOS: " + ", ".join(swift))
        if pkg_ios:
            main += ["--package-ios", ",".join(pkg_ios)]
            what.append("package tests on the iPhone 17 simulator: " + ", ".join(pkg_ios))
        if phone:
            main += ["--plan", "Smoke"] + [a for i in phone for a in ("--only", i)] + skips
            what.append(f"{len(phone)} UI test ids on the iPhone 17 simulator")
        else:
            main += ["--no-ui"]
        main += ["--devices", "17"]
        if touched_wide and want_wide:
            wide_run = ["--swift", "none", "--plan", "Wide", "--devices", "ipad"] \
                + [a for i in touched_wide for a in ("--only", i)] + skips
            what.append(f"{len(touched_wide)} Wide plan ids on the iPad simulator")
        elif touched_wide:
            what.append(f"not run: {len(touched_wide)} Wide plan ids (add --wide, or they run in --merge)")
        if not (swift or pkg_ios or phone or wide_run):
            main = []
    elif tier == 2:
        main = ["--swift", "all", "--package-ios", "all", "--plan", "Check", "--devices", "17,duo"] + skips
        what += ["all package tests on macOS", "all package tests on the iPhone 17 simulator",
                 "the Check plan on the iPhone 17 and iPhone Duo simulators"]
        if touched_wide:
            wide_run = ["--swift", "none", "--plan", "Wide", "--devices", "ipad"] \
                + [a for i in touched_wide for a in ("--only", i)] + skips
            what.append(f"{len(touched_wide)} Wide plan ids the change touches on the iPad simulator")
    else:
        main = ["--swift", "all", "--package-ios", "all", "--plan", "Smoke", "--devices", "17,duo", "--slow"]
        wide_run = ["--swift", "none", "--plan", "Wide", "--devices", "ipad", "--slow"]
        what += ["all package tests on macOS, slow ones too", "all package tests on the iPhone 17 simulator",
                 "the full UI suite (Smoke plan) on the iPhone 17 and iPhone Duo simulators",
                 "the Wide plan on the iPad simulator"]
    runs = [r for r in (main, wide_run) if r]

    return {"tier": tier, "files": files, "reasons": reasons, "swift": swift, "packageIos": pkg_ios,
            "ui": phone, "wide": touched_wide, "quarantined": skip, "perfAB": perf_ab, "what": what, "runs": runs}


# --- lint ------------------------------------------------------------------------------------

def lint():
    problems = []
    classes = ui_classes()
    tracked = git("ls-files").split() + git("ls-files", "--others", "--exclude-standard").split()

    def check_entry(where, entry):
        if entry in ("@Check", "PlainTests"):
            return
        cls, _, test = entry.partition("/")
        if cls not in classes:
            problems.append(f"{where}: no UI test class {cls}")
        elif test and test not in classes[cls][1]:
            problems.append(f"{where}: no test {test} in {cls} ({classes[cls][0]})")

    features = json.load(open(os.path.join(ROOT, UI_DIR, "features.json")))["features"]
    for name, feat in features.items():
        for p in feat["paths"]:
            if not any(glob_re(p).match(f) for f in tracked):
                problems.append(f"features.json {name}: path {p} matches no file")
        for c in feat["classes"]:
            check_entry(f"features.json {name}", c)
    for plan in ("Check", "Wide"):
        for target, entries in plan_entries(plan).items():
            if target != UI_DIR:
                continue
            for e in entries:
                check_entry(f"{plan}.xctestplan", e)
    for q in quarantine():
        check_entry("quarantine.txt", q)
    for p in problems:
        print(f"check lint: {p}", file=sys.stderr)
    return 1 if problems else 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tier", type=int, choices=(1, 2, 3), default=1)
    ap.add_argument("--base")
    ap.add_argument("--wide", action="store_true")
    ap.add_argument("--files", nargs="*")
    ap.add_argument("--lint", action="store_true")
    a = ap.parse_args()
    if a.lint:
        sys.exit(lint())
    files = sorted(set(a.files)) if a.files is not None else changed_files(a.base or default_base())
    print(json.dumps(select(a.tier, files, a.wide), indent=1))


if __name__ == "__main__":
    main()
