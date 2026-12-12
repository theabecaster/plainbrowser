#!/usr/bin/env python3
"""Reads test results for scripts/test.sh: which tests failed, and a one-line count.

    test_results.py xcresult-failed <bundle.xcresult>      -only-testing ids that failed, one per line
    test_results.py xcresult-count <bundle.xcresult>       "<passed> <failed> <skipped> <seconds>"
    test_results.py xcresult-skipped <bundle.xcresult>     -only-testing ids the run skipped
    test_results.py swift-skipped <swift.log> <xunit.xml>... swift test ids the run skipped
    test_results.py xcresult-unpassed <bundle.xcresult> <id>...
                                                            the ids (as given) the run did not pass:
                                                            "<id> failed|skipped|not run", one per line
    test_results.py xcresult-missing <bundle.xcresult> <list.json>
                                                            -only-testing ids the -enumerate-tests list
                                                            holds that the run never reached
    test_results.py swift-failed <swift.log> <xunit.xml>... swift test --filter ids that failed (escaped)
    test_results.py swift-count <swift.log> <xunit.xml>...  "<run> <failed>"
    test_results.py swift-unpassed <ids file> <swift.log> <xunit.xml>...
                                                            the ids (escaped, one per line) the run
                                                            did not pass: failed, skipped or missing
    test_results.py swift-crashed <swift.log>               exit 0 when a test process crashed
    test_results.py swift-complete <list> <pattern> <swift.log> <xunit.xml>...
                                                            exit 0 when the run reached every listed
                                                            test the pattern selects

`swift test` on SwiftPM 6.4 runs each test target's bundle in its own process and writes the
xUnit file for Swift Testing only (swift-swift-testing.xml); its XCTest cases (about 36) are read
from the log's "Test Case '-[Module.Class test]' passed|failed|skipped" lines.
"""
import json
import re
import subprocess
import sys
import xml.etree.ElementTree as ET


def xcresult_tests(path):
    out = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", path],
                         capture_output=True, text=True, check=True).stdout
    cases = []

    def walk(node, bundle):
        kind = node.get("nodeType", "")
        if kind in ("UI test bundle", "Unit test bundle"):
            bundle = node.get("name", bundle)
        if kind == "Test Case":
            ident = node.get("nodeIdentifier") or node.get("name", "")
            cases.append((f"{bundle}/{ident}", node.get("result", ""), node.get("nodeIdentifierURL", "")))
            return
        for child in node.get("children", []):
            walk(child, bundle)

    for node in json.loads(out).get("testNodes", []):
        walk(node, "")
    return cases


def only_testing_id(ident, url):
    # The result names every test with parentheses. Swift Testing selects only that form; XCTest
    # takes it or Target/Class/test (xcodebuild, Xcode 26.6: build/check-retry-proof). The name
    # cannot tell the kinds apart (a Swift Testing function may be called test...()), the result's
    # URL can: an XCTest case's URL ends without them. XCTest keeps its usual form; anything else,
    # or a result with no URL, keeps the parentheses, which select either kind.
    if ident.endswith("()") and url and not url.endswith(")"):
        return ident[:-2]
    return ident


def test_key(ident):
    # One key for both spellings of a test's id: XCTest's with or without "()".
    return ident[:-2] if ident.endswith("()") else ident


def listed_tests(path):
    # The tests the -enumerate-tests list asks for, by their listed ids. Plain's plans have one
    # configuration each, so a test is listed once; a list that names a test twice (a second
    # configuration) or an entry with no id cannot be checked test by test: it is unreadable.
    with open(path) as f:
        listed = json.load(f)
    # Every enabledTests array, wherever it sits (the same walk test.sh counts the list with), so
    # the ids read here are never fewer than the tests the list holds.
    ids = []

    def walk(node):
        if isinstance(node, dict):
            for test in node.get("enabledTests", []) or []:
                ident = test.get("identifier") if isinstance(test, dict) else None
                if not ident:
                    sys.exit("a listed test has no id")
                ids.append(ident)
            # Everything else, the entries' own members included, exactly as jq's `..` walks it.
            for key, child in node.items():
                if key == "enabledTests":
                    for test in child or []:
                        if isinstance(test, dict):
                            walk({k: v for k, v in test.items() if k != "identifier"})
                else:
                    walk(child)
        elif isinstance(node, list):
            for child in node:
                walk(child)

    walk(listed)
    if len({test_key(i) for i in ids}) != len(ids):
        sys.exit("a test is listed more than once (several configurations)")
    # A list in a shape this does not read names nothing it can check: unreadable, never empty.
    if not ids:
        sys.exit("the list names no test")
    return ids


# A test case's result once it ended; any other value (unknown, or none) means it never finished.
ENDED = ("Passed", "Failed", "Skipped", "Expected Failure")


def is_bundle(ident):
    # The list names a whole test bundle when xcodebuild cannot list its tests one by one (Swift
    # Testing bundles under test-without-building, Xcode 26.6): "MessagesTests", no class, no test.
    return "/" not in ident


def reports_for(ident, results):
    # Every report the run has for `ident`: its own, or for a whole bundle, every test in it.
    if is_bundle(ident):
        prefix = ident + "/"
        return [r for key, rs in results.items() if key.startswith(prefix) for r in rs]
    return results.get(test_key(ident), [])


def swift_cases(paths, skipped_too=False, strict=False):
    # strict: a file that cannot be read fails the command, for the reads that decide a verdict.
    cases = []
    for p in paths:
        try:
            root = ET.parse(p).getroot()
        except (OSError, ET.ParseError):
            if strict:
                sys.exit(f"cannot read {p}")
            continue
        for tc in root.iter("testcase"):
            failed = tc.find("failure") is not None or tc.find("error") is not None
            case = (tc.get("classname", ""), tc.get("name", ""), failed)
            cases.append(case + (tc.find("skipped") is not None,) if skipped_too else case)
    return cases


def swift_id(cls, name):
    # The test's id as `swift test --filter` matches it: Module.Suite/test. Swift Testing joins
    # nested suites with slashes where xUnit's classname has periods, and adds the test's source
    # location as one more component (`/File.swift:12:6`), which test.sh's pattern allows. A test
    # outside any suite is Module.test() (`swift test list` spells it so).
    module, _, suites = cls.partition(".")
    return f"{module}.{suites.replace('.', '/')}/{name}" if suites else f"{cls}.{name}"


XCTEST_LINE = re.compile(r"^Test Case '-\[(\S+) (\S+)\]' (passed|failed|skipped)")


def xctest_cases(log, skipped_too=False, strict=False):
    # XCTest's own end line per case: (Module.Class, test, failed[, skipped]).
    cases = []
    try:
        with open(log, errors="replace") as f:
            for line in f:
                m = XCTEST_LINE.match(line)
                if m:
                    case = (m.group(1), m.group(2), m.group(3) == "failed")
                    cases.append(case + (m.group(3) == "skipped",) if skipped_too else case)
    except OSError:
        if strict:
            sys.exit(f"cannot read {log}")
    return cases


# What SwiftPM and the runtime print when a test process dies: its cases after that never ran,
# and the ones before may already be counted, so a crash is never a flake.
CRASH = re.compile(r"Exited with (unexpected )?signal|Fatal error:|Fatal access conflict|terminated due to signal", re.I)


def swift_all(args):
    # Every case the run ended, as (filter id, failed, is_xctest).
    log, xmls = args[0], args[1:]
    out = [(swift_id(c, n), bad, False) for c, n, bad in swift_cases(xmls)]
    out += [(f"{c}/{n}", bad, True) for c, n, bad in xctest_cases(log)]
    return out


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "xcresult-failed":
        for ident, result, url in xcresult_tests(args[0]):
            if result == "Failed":
                print(only_testing_id(ident, url))
    elif cmd == "xcresult-skipped":
        # The tests the run skipped, as -only-testing ids: a run where every one skipped is named.
        for ident, result, url in xcresult_tests(args[0]):
            if result == "Skipped":
                print(only_testing_id(ident, url))
    elif cmd == "swift-skipped":
        # The tests swift test skipped (disabled, or skipped by a trait or XCTSkip), by filter id.
        log, xmls = args[0], args[1:]
        skipped = {swift_id(c, n) for c, n, bad, skip in swift_cases(xmls, True, strict=True) if skip}
        skipped |= {f"{c}/{n}" for c, n, bad, skip in xctest_cases(log, True, strict=True) if skip}
        for ident in sorted(skipped):
            print(ident)
    elif cmd == "xcresult-unpassed":
        # A retry by id that selects nothing runs nothing and still ends cleanly: every asked id
        # is named, failed or not run, so a missing one can never read as passed. A test reported
        # more than once (a restart) passed only when every report of it passed.
        results = {}
        for ident, result, _ in xcresult_tests(args[0]):
            results.setdefault(test_key(ident), []).append(result)
        for ident in dict.fromkeys(args[1:]):
            reports = reports_for(ident, results)
            # A whole bundle's own skipped tests are part of it passing; one asked test skipped is not.
            fine = ("Passed", "Expected Failure") + (("Skipped",) if is_bundle(ident) else ())
            bad = [r for r in reports if r not in fine]
            if is_bundle(ident) and reports and all(r == "Skipped" for r in reports):
                bad = ["Skipped"]  # every test of it skipped itself: named as skipped, not passed
            if reports and not bad:
                continue
            print(f"{ident} {(bad[0] or 'unknown').lower() if bad else 'not run'}")
    elif cmd == "xcresult-missing":
        # The listed tests the run has no ended result for: what a crash or a stopped runner took
        # with it. Matched by the whole id, target included. The list names both kinds with
        # parentheses, the form that selects either.
        # A bundle the list names whole cannot be checked test by test: it counts as reached only
        # when every test of it the run reports ended without failing. One failure (a crash, a
        # test past its time) may have cut off tests the result never names, so the whole bundle
        # goes to the second try.
        ended, every = {}, {}
        for ident, result, _ in xcresult_tests(args[0]):
            every.setdefault(test_key(ident), []).append(result)
            if result in ENDED:
                ended.setdefault(test_key(ident), []).append(result)
        for ident in listed_tests(args[1]):
            if is_bundle(ident):
                reports = reports_for(ident, every)
                if not reports or any(r not in ("Passed", "Expected Failure", "Skipped") for r in reports):
                    print(ident)
            elif not reports_for(ident, ended):
                print(ident)
    elif cmd == "xcresult-count":
        cases = xcresult_tests(args[0])
        summary = json.loads(subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", args[0]],
            capture_output=True, text=True, check=True).stdout)
        seconds = int((summary.get("finishTime", 0) or 0) - (summary.get("startTime", 0) or 0))
        count = lambda r: sum(1 for _, x, _ in cases if x == r)
        print(count("Passed") + count("Expected Failure"), count("Failed"), count("Skipped"), seconds)
    elif cmd == "swift-failed":
        for ident in sorted({i for i, failed, _ in swift_all(args) if failed}):
            print(re.escape(ident))
    elif cmd == "swift-count":
        cases = swift_all(args)
        print(len(cases), sum(1 for c in cases if c[1]))
    elif cmd == "swift-unpassed":
        with open(args[0]) as f:
            wanted = [line.strip() for line in f if line.strip()]
        log, xmls = args[1], args[2:]
        passed = {re.escape(swift_id(c, n)) for c, n, bad, skip in swift_cases(xmls, True) if not bad and not skip}
        passed |= {re.escape(f"{c}/{n}") for c, n, bad, skip in xctest_cases(log, True) if not bad and not skip}
        for ident in wanted:
            if ident not in passed:
                print(ident)
    elif cmd == "swift-crashed":
        try:
            with open(args[0], errors="replace") as f:
                sys.exit(0 if any(CRASH.search(line) for line in f) else 1)
        except OSError:
            sys.exit(1)
    elif cmd == "swift-complete":
        # By id, never by count: a parameterized test's cases or a test reported twice would
        # hide one never reached. A listed Swift Testing id may end with its source location.
        listed, pattern, rest = args[0], re.compile(args[1]), args[2:]
        with open(listed) as f:
            ids = [line.strip() for line in f if line.strip() and pattern.search(line.strip())]
        location = re.compile(r"/[^/]+\.swift:\d+:\d+$")
        want = {location.sub("", i) for i in ids}
        ran = {c[0] for c in swift_all(rest)}
        lost = sorted(want - ran)
        print(f"{len(want) - len(lost)} of {len(want)} listed tests reached")
        for ident in lost[:20]:
            print(f"  not reached: {ident}")
        sys.exit(0 if ids and not lost else 1)
    else:
        sys.exit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()
