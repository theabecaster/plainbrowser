#!/usr/bin/env python3
"""Site-setting stores and LiveBrowsingDataClearer in tests must use their own NotificationCenter.

    test_notices.py    exit 1 when any file under Packages/PlainKit/Tests constructs one of the
                       stores or LiveBrowsingDataClearer without a `notices:` argument (or a
                       `.notices =` assignment within the next few lines for the clearer)

Sharing NotificationCenter.default lets a clear in one test empty stores in a parallel test
(docs/testing.md, "Writing tests that survive load").
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pane_gate_lint import strip_comments_and_strings  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TESTS_DIR = os.path.join(ROOT, "Packages", "PlainKit", "Tests")
CLEARER = "LiveBrowsingDataClearer"
TYPES = (
    "StorageSiteContentModeStore",
    "StorageSitePageZoomStore",
    "StorageSiteCookieBannersStore",
    "StoragePageAppearanceStore",
    "StorageHiddenItemsStore",
    "StorageSitePopupStore",
    CLEARER,
)
CTOR = re.compile(r"\b(?P<name>" + "|".join(TYPES) + r")(?:\s*\.\s*init)?\s*\(")
NOTICES_ARG = re.compile(r"\bnotices\s*:")
NOTICES_ASSIGN = re.compile(r"\.\s*notices\s*=(?!=)")
CLEARER_STOP = re.compile(r"\bLiveBrowsingDataClearer(?:\s*\.\s*init)?\s*\(|\bfunc\b|@Test\b")
CLEARER_LOOKAHEAD_LINES = 8


def _call_args(clean, open_paren):
    paren = 0
    brace = 0
    bracket = 0
    top = []
    i = open_paren
    n = len(clean)
    while i < n:
        ch = clean[i]
        if ch == "(":
            if paren == 1 and brace == 0 and bracket == 0:
                top.append(" ")
            paren += 1
        elif ch == ")":
            paren -= 1
            if paren == 0:
                return "".join(top), i
        elif ch == "{":
            if paren == 1 and brace == 0 and bracket == 0:
                top.append(" ")
            brace += 1
        elif ch == "}":
            if brace > 0:
                brace -= 1
        elif ch == "[":
            if paren == 1 and brace == 0 and bracket == 0:
                top.append(" ")
            bracket += 1
        elif ch == "]":
            if bracket > 0:
                bracket -= 1
        elif paren == 1 and brace == 0 and bracket == 0:
            top.append(ch)
        i += 1
    return "".join(top), n - 1


def _has_clearer_notices_assign(clean, close_paren):
    tail = clean[close_paren + 1 :]
    window = "\n".join(tail.splitlines()[: CLEARER_LOOKAHEAD_LINES + 1])
    stop = CLEARER_STOP.search(window)
    if stop:
        window = window[: stop.start()]
    return NOTICES_ASSIGN.search(window) is not None


def scan_source(src, rel):
    clean = strip_comments_and_strings(src)
    violations = []
    for match in CTOR.finditer(clean):
        name = match.group("name")
        args, close_paren = _call_args(clean, match.end() - 1)
        if NOTICES_ARG.search(args):
            continue
        if name == CLEARER and _has_clearer_notices_assign(clean, close_paren):
            continue
        line = clean.count("\n", 0, match.start()) + 1
        violations.append((rel, line, name))
    return violations


def main():
    violations = []
    if os.path.isdir(TESTS_DIR):
        for folder, dirs, files in os.walk(TESTS_DIR):
            dirs.sort()
            for name in sorted(files):
                if not name.endswith(".swift"):
                    continue
                path = os.path.join(folder, name)
                with open(path, encoding="utf-8", errors="replace") as f:
                    src = f.read()
                violations.extend(scan_source(src, os.path.relpath(path, ROOT)))
    for rel, line, name in violations:
        print(
            f"{rel}:{line}: {name} constructed without `notices:` — pass `notices: NotificationCenter()` "
            f"so parallel tests do not share NotificationCenter.default "
            f"(docs/testing.md, \"Writing tests that survive load\")",
            file=sys.stderr,
        )
    sys.exit(1 if violations else 0)


if __name__ == "__main__":
    main()
