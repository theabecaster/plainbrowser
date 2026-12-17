#!/usr/bin/env python3
"""Fail on a bridged animation whose completion may never run.

    bridged_completion_lint.py              exit 1 on a bridged animation with an unchecked completion
    bridged_completion_lint.py --self-test  prove the scanner still finds one before trusting it
    bridged_completion_lint.py --list       print every bridged animation with a completion

A bridged animation is one UIKit runs through its SwiftUI bridge: `UIView.animate(<Animation>, ...)`
or `Motion.animate(<Animation>, ...)` (not `withDuration:`, `springDuration:`, `spring:` or
`keyframes`). The bridge has more than once never called its completion (the Share extension never
closed; docs/decisions.md, "Bridged completions"). So a completion that is not `nil` must be:

  - `Motion.ensured(...)` (DesignSystem/MotionEnsured.swift): it runs at the curve's end if the
    bridge never calls it; or
  - marked `// cosmetic completion: <reason>` on the comment lines right above the call (or on
    its first line), when nothing depends on it (a signpost's end, a hidden label's words); or
  - listed in scripts/lib/bridged_completion_allow.txt (`<path> <animation> # reason`), for a
    file another lane owns; each entry lets one call through. One that matches nothing is
    reported, not failed.

Scans Packages/PlainKit/Sources, Plain, PlainShare, PlainWidgets and PlainNotifications. A token
scanner over comment- and string-masked Swift, not a parser: it reads labeled (`completion:`) and
trailing completions, and a first trailing closure after `changes:` as the completion.
"""
import os
import re
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
DIRS = ["Packages/PlainKit/Sources", "Plain", "PlainShare", "PlainWidgets", "PlainNotifications"]
ALLOW = os.path.join(ROOT, "scripts/lib/bridged_completion_allow.txt")
NOT_BRIDGED = {"withDuration", "springDuration", "withSpringDuration", "keyframes", "spring"}
CALL = re.compile(r"\b(UIView|Motion)\s*\.\s*animate\s*\(")
MARK = re.compile(r"//\s*cosmetic completion:\s*(\S+(?:\s+\S+){2,})")


def mask(source):
    """Comments and string contents become spaces; offsets and newlines are kept."""
    out = list(source)
    i, n = 0, len(source)

    def blank(a, b):
        for k in range(a, b):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        if source.startswith("//", i):
            j = source.find("\n", i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
        elif source.startswith("/*", i):
            j = source.find("*/", i)
            j = n if j < 0 else j + 2
            blank(i, j)
            i = j
        elif source.startswith('"""', i):
            j = source.find('"""', i + 3)
            j = n if j < 0 else j + 3
            blank(i + 3, max(i + 3, j - 3))
            i = j
        elif source[i] == '"':
            j = i + 1
            while j < n and source[j] not in '"\n':
                j += 2 if source[j] == "\\" else 1
            blank(i + 1, min(j, n))
            i = j + 1
        else:
            i += 1
    return "".join(out)


def closing(masked, i, opener, closer):
    depth = 0
    while i < len(masked):
        if masked[i] == opener:
            depth += 1
        elif masked[i] == closer:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return len(masked) - 1


def top_level_args(masked, p, e):
    """The call's own arguments, split at depth 0: [(label or None, start, end)]."""
    args, depth, start = [], 0, p + 1
    for j in range(p + 1, e + 1):
        ch = masked[j]
        if j == e or (ch == "," and depth == 0):
            text = masked[start:j]
            label = re.match(r"\s*([A-Za-z_][A-Za-z0-9_]*)\s*:(?!:)", text)
            lead = len(text) - len(text.lstrip())
            if text.strip():
                if label:
                    value = start + label.end()
                    value += len(masked[value:j]) - len(masked[value:j].lstrip())
                    args.append((label.group(1), value, j))
                else:
                    args.append((None, start + lead, j))
            start = j + 1
        elif ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
    return args


def calls(source):
    """Every bridged animation call: (line, animation, completion text or None)."""
    masked = mask(source)
    found = []
    for match in CALL.finditer(masked):
        p = match.end() - 1
        e = closing(masked, p, "(", ")")
        args = top_level_args(masked, p, e)
        if not args or args[0][0] in NOT_BRIDGED:
            continue
        labels = {label: (b, end) for label, b, end in args if label}
        labeled_changes = "changes" in labels or "animations" in labels
        trailing = {}
        t = e + 1
        while True:
            q = t
            while q < len(masked) and masked[q] in " \t\n":
                q += 1
            label = re.match(r"([A-Za-z_]+):\s*\{", masked[q:])
            if q < len(masked) and masked[q] == "{" and not trailing:
                end = closing(masked, q, "{", "}")
                trailing["completion" if labeled_changes else "changes"] = (q, end)
                t = end + 1
            elif label and trailing:
                b = q + label.end() - 1
                end = closing(masked, b, "{", "}")
                trailing[label.group(1)] = (b, end)
                t = end + 1
            else:
                break
        completion = None
        if "completion" in trailing:
            b, end = trailing["completion"]
            completion = source[b:end + 1]
        elif "completion" in labels:
            b, end = labels["completion"]
            completion = source[b:end].strip()
        line = source.count("\n", 0, match.start()) + 1
        animation = " ".join(source[args[0][1]:args[0][2]].split())
        found.append((line, animation, completion))
    return found


def marked(lines, line):
    """A `cosmetic completion:` reason on the call's first line or the comments right above it."""
    if MARK.search(lines[line - 1]):
        return True
    k = line - 2
    while k >= 0 and lines[k].strip().startswith("//"):
        if MARK.search(lines[k]):
            return True
        k -= 1
    return False


def findings(files, allow):
    """Unchecked completions as `path:line: animation`, and the allow entries that matched."""
    bad, used = [], set()
    for path, source in files:
        lines = source.split("\n")
        for line, animation, completion in calls(source):
            if completion is None or completion == "nil":
                continue
            if completion.startswith("Motion.ensured("):
                continue
            if marked(lines, line):
                continue
            if (path, animation) in allow and (path, animation) not in used:
                used.add((path, animation))
                continue
            bad.append(f"{path}:{line}: {animation}")
    return bad, used


def read_allow():
    allow = set()
    if not os.path.exists(ALLOW):
        return allow
    for raw in open(ALLOW, encoding="utf-8"):
        entry = raw.split("#", 1)[0].strip()
        if entry:
            path, animation = entry.split(None, 1)
            allow.add((path, animation.strip()))
    return allow


def sources():
    for folder in DIRS:
        for dirpath, _, names in os.walk(os.path.join(ROOT, folder)):
            for name in sorted(names):
                if name.endswith(".swift"):
                    full = os.path.join(dirpath, name)
                    yield os.path.relpath(full, ROOT), open(full, encoding="utf-8").read()


SAMPLE = '''
func a() {
    UIView.animate(Motion.quick) { v.alpha = 0 } completion: { v.removeFromSuperview() }
    Motion.animate(Motion.quick, changes: { v.alpha = 0 }) { v.removeFromSuperview() }
    Motion.animate(Motion.content, changes: c, completion: finish)
    UIView.animate(
        Motion.quick, changes: { v.alpha = 0 }, completion: { done() })
    UIView.animate(Motion.quick, changes: { v.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) { done() })
    // cosmetic completion: ends a signpost interval only.
    UIView.animate(Motion.quick, changes: c, completion: { end() })
    // cosmetic completion:
    UIView.animate(Motion.quick, changes: c, completion: { end() })
    UIView.animate(withDuration: 0.2, animations: c) { _ in done() }
    Motion.animate(spring: Motion.quickSpring, changes: c, completion: done)
    UIView.animate(Motion.quick, changes: c, completion: nil)
    UIView.animate(Motion.quick) { v.alpha = 0 }
    let s = "UIView.animate(Motion.quick) { } completion: { }"
    UIView.animate(Motion.surfaceLeave, changes: gone) { close() }
    UIView.animate(a, changes: { f(completion: nil, value: 1) }, completion: close)
    UIView.animate(a, changes: { f(completion: done) }, completion: nil)
    UIView .animate(Motion.quick, changes: c, completion : close)
    UIView.animate(springDurationToken, changes: c, completion: close)
    UIView.animate(Motion.surfaceLeave, changes: gone) { close() }
}
'''


def self_test():
    bad, used = findings([("Sample.swift", SAMPLE)], {("Sample.swift", "Motion.surfaceLeave")})
    lines = [int(b.split(":")[1]) for b in bad]
    expected = [3, 4, 5, 6, 12, 19, 21, 22, 23]
    if lines != expected or used != {("Sample.swift", "Motion.surfaceLeave")}:
        print(f"bridged_completion_lint self-test: found lines {lines}, expected {expected}; allow used {used}")
        return 1
    return 0


def main(argv):
    if "--self-test" in argv:
        return self_test()
    files = list(sources())
    if "--list" in argv:
        for path, source in files:
            for line, animation, completion in calls(source):
                if completion and completion != "nil":
                    print(f"{path}:{line}: {animation}: {' '.join(completion.split())[:100]}")
        return 0
    allow = read_allow()
    bad, used = findings(files, allow)
    for path, animation in sorted(allow - used):
        print(f"bridged_completion_lint: allow entry matches nothing, remove it: {path} {animation}")
    if bad:
        print("bridged_completion_lint: a bridged animation's completion may never run (docs/decisions.md,")
        print("  \"Bridged completions\"). Wrap required work in Motion.ensured(<spring>) { ... }, or mark")
        print("  `// cosmetic completion: <reason>` above the call when nothing depends on it:")
        for b in bad:
            print(f"  {b}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
