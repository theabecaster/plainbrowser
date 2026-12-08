#!/usr/bin/env python3
"""Reads test results for scripts/test.sh: which tests failed, and a one-line count.

    test_results.py xcresult-failed <bundle.xcresult>      -only-testing ids that failed, one per line
    test_results.py xcresult-count <bundle.xcresult>       "<passed> <failed> <skipped> <seconds>"
    test_results.py swift-failed <xunit.xml>...            swift test --filter ids that failed (escaped)
    test_results.py swift-count <xunit.xml>...             "<run> <failed>"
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
            cases.append((f"{bundle}/{ident}", node.get("result", "")))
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


def swift_cases(paths):
    cases = []
    for p in paths:
        try:
            root = ET.parse(p).getroot()
        except (OSError, ET.ParseError):
            continue
        for tc in root.iter("testcase"):
            failed = tc.find("failure") is not None or tc.find("error") is not None
            cases.append((tc.get("classname", ""), tc.get("name", ""), failed))
    return cases


def swift_id(cls, name):
    # The test's id as `swift test --filter` matches it: Module.Suite/test. Swift Testing joins
    # nested suites with slashes where xUnit's classname has periods, and adds the test's source
    # location as one more component (`/File.swift:12:6`), which test.sh's pattern allows.
    module, _, suites = cls.partition(".")
    return f"{module}.{suites.replace('.', '/')}/{name}" if suites else f"{cls}/{name}"


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "xcresult-failed":
        for ident, result in xcresult_tests(args[0]):
            if result == "Failed":
                print(only_testing_id(ident))
    elif cmd == "xcresult-count":
        cases = xcresult_tests(args[0])
        summary = json.loads(subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", args[0]],
            capture_output=True, text=True, check=True).stdout)
        seconds = int((summary.get("finishTime", 0) or 0) - (summary.get("startTime", 0) or 0))
        count = lambda r: sum(1 for _, x in cases if x == r)
        print(count("Passed") + count("Expected Failure"), count("Failed"), count("Skipped"), seconds)
    elif cmd == "swift-failed":
        for cls, name, failed in swift_cases(args):
            if failed:
                print(re.escape(swift_id(cls, name)))
    elif cmd == "swift-count":
        cases = swift_cases(args)
        print(len(cases), sum(1 for c in cases if c[2]))
    else:
        sys.exit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()
