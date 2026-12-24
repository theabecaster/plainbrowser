#!/usr/bin/env python3
"""Self-test for scripts/lib/test_crashes.py: a dead test process is named CRASH, with its
signature, and its report kept; a report written late is waited for; another checkout's report, an
older one and a run without one are not; a check that fails says so (exit 2), never "no crash".
scripts/check.sh --lint runs it."""
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOL = HERE / "test_crashes.py"
OURS, THEIRS = "d92b8a03-6670-3a68-af66-07495906b7a4", "0b7c520c-19c3-4825-a7fc-ffdff8c64a32"


def ips(uuid, triggered_symbol="objc_msgSend"):
    head = {"app_name": "xctest", "timestamp": "2026-12-16 07:04:18.00 -0500"}
    body = {
        "exception": {"type": "EXC_BAD_ACCESS", "signal": "SIGSEGV"},
        "usedImages": [
            {"name": "libobjcMsgSend.dylib", "path": "/usr/lib/libobjc.A.dylib"},
            {"name": "UIKitCore", "path": "/System/UIKitCore"},
            {"name": "ShellUITests", "path": "/Users/USER/*/ShellUITests", "uuid": uuid},
        ],
        "threads": [
            {"frames": [{"imageIndex": 1, "symbol": "idle"}]},
            {"triggered": True, "frames": [
                {"imageIndex": 0, "symbol": triggered_symbol},
                {"imageIndex": 1, "symbol": "-[UIView(CALayerDelegate) layoutSublayersOfLayer:]"},
            ]},
        ],
    }
    return json.dumps(head) + "\n" + json.dumps(body)


def run(reports, root, since, keep, log, wait=0):
    env = dict(os.environ, PLAIN_CRASH_REPORTS=str(reports))
    return subprocess.run([sys.executable, str(TOOL), "report", "--since", str(since), "--root", str(root),
                           "--keep", str(keep), "--log", str(log), "--label", "package tests on iPhone 17", "--uuid", OURS.upper(),
                           "--wait", str(wait)],
                          capture_output=True, text=True, env=env)


def main():
    failures = []

    def check(what, ok):
        print(("  ok   " if ok else "  FAIL ") + what)
        if not ok:
            failures.append(what)

    with tempfile.TemporaryDirectory() as t:
        t = Path(t)
        root, other, reports, keep = t / "lane", t / "other-lane", t / "reports", t / "lane/build/test"
        for d in (root, other, reports):
            d.mkdir(parents=True)
        log = t / "package-ios.log"
        log.write_text("Test Suite started\n")
        since = time.time() - 5

        r = run(reports, root, since, keep, log)
        check("no report: exit 1, nothing printed", r.returncode == 1 and r.stdout == "")

        old = reports / "xctest-2026-12-01-000000.ips"
        old.write_text(ips(OURS))
        os.utime(old, (since - 3600, since - 3600))
        (reports / "xctest-2026-12-16-070000.ips").write_text(ips(THEIRS))
        r = run(reports, root, since, keep, log)
        check("an older report and another checkout's are not this run's", r.returncode == 1)

        # Written 2 s after the run ended, as ReportCrash does: found when the log says a process stopped.
        log.write_text("Restarting after unexpected exit, crash, or test timeout; summary will include totals\n")
        late = reports / "xctest-2026-12-16-070418.ips"
        writer = subprocess.Popen([sys.executable, "-c", f"import time,sys; time.sleep(2); open(sys.argv[1],'w').write(sys.argv[2])", str(late), ips(OURS)])
        r = run(reports, root, since, keep, log, wait=10)
        writer.wait()
        lines = r.stdout.splitlines()
        check("a report written late is waited for, and the dead process is named CRASH, never FLAKY",
              r.returncode == 0 and lines and lines[0].startswith("CRASH package tests on iPhone 17: the test process died (EXC_BAD_ACCESS SIGSEGV)")
              and "FLAKY" not in r.stdout)
        check("its signature is the crashed thread's frames",
              "  signature: libobjcMsgSend.dylib:objc_msgSend < UIKitCore:-[UIView(CALayerDelegate) layoutSublayersOfLayer:]" in lines)
        check("the report is kept in build/test", (keep / "xctest-2026-12-16-070418.ips").exists())

        (reports / "Retired").mkdir()
        late.rename(reports / "Retired" / late.name)
        (keep / late.name).unlink()
        r = run(reports, root, since, keep, log)
        check("a report moved to Retired is still found and kept",
              r.returncode == 0 and r.stdout.count("CRASH ") == 1 and (keep / late.name).exists())

        (reports / "xctest-2026-12-16-070419.ips").write_text("not json")
        r = run(reports, root, since, keep, log)
        check("an unreadable report is passed over", r.returncode == 0 and r.stdout.count("CRASH ") == 1)

        blocked = t / "a-file"
        blocked.write_text("")
        r = run(reports, root, since, blocked / "test", log)
        check("a check that fails exits 2, never 1 (no crash)", r.returncode == 2 and "crash check failed" in r.stderr)

    print(f"test_crashes: {'all passed' if not failures else str(len(failures)) + ' failed'}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
