#!/usr/bin/env python3
"""Reads test results for scripts/test.sh: which tests failed, and a one-line count.

    test_results.py xcresult-failed <bundle.xcresult>      -only-testing ids that failed, one per line
    test_results.py xcresult-count <bundle.xcresult>       "<passed> <failed> <skipped> <seconds>"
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
            # Run with -test-iterations (test.sh --iterations), a case holds one Repetition per
            # run: each counts.
            runs = [c for c in node.get("children", []) if c.get("nodeType") == "Repetition"]
            for result in [r.get("result", "") for r in runs] or [node.get("result", "")]:
                cases.append((f"{bundle}/{ident}", result))
            return
        for child in node.get("children", []):
            walk(child, bundle)

    for node in json.loads(out).get("testNodes", []):
        walk(node, "")
    return cases


def only_testing_id(ident):
    # XCTest takes Target/Class/test; Swift Testing keeps its function's parentheses.
    target, _, rest = ident.partition("/")
    cls, _, test = rest.rpartition("/")
    if test.startswith("test") and test.endswith("()"):
        test = test[:-2]
    return f"{target}/{cls}/{test}" if cls else f"{target}/{test}"


def swift_cases(paths, skipped_too=False):
    cases = []
    for p in paths:
        try:
            root = ET.parse(p).getroot()
        except (OSError, ET.ParseError):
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


def xctest_cases(log, skipped_too=False):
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
        pass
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
        failed = [only_testing_id(ident) for ident, result in xcresult_tests(args[0]) if result == "Failed"]
        for ident in dict.fromkeys(failed):
            print(ident)
    elif cmd == "xcresult-count":
        cases = xcresult_tests(args[0])
        summary = json.loads(subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", args[0]],
            capture_output=True, text=True, check=True).stdout)
        seconds = int((summary.get("finishTime", 0) or 0) - (summary.get("startTime", 0) or 0))
        count = lambda r: sum(1 for _, x in cases if x == r)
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
        # Counted per kind: a listed Swift Testing test ends with ")", an XCTest one does not.
        listed, pattern, rest = args[0], re.compile(args[1]), args[2:]
        with open(listed) as f:
            ids = [line.strip() for line in f if line.strip() and pattern.search(line.strip())]
        want_st = sum(1 for i in ids if i.endswith(")"))
        want_xc = len(ids) - want_st
        cases = swift_all(rest)
        ran_xc = sum(1 for c in cases if c[2])
        ran_st = len(cases) - ran_xc
        print(f"Swift Testing {ran_st} of {want_st}, XCTest {ran_xc} of {want_xc}")
        sys.exit(0 if ids and ran_st >= want_st and ran_xc >= want_xc else 1)
    else:
        sys.exit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()
