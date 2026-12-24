#!/usr/bin/env python3
"""A package test run's dead test process, named (scripts/test.sh, fix-layout-zombie 2026-12-16).

xcodebuild restarts a test process that crashed and the run then reads as failed or FLAKY tests;
the death itself hid behind eight test names on 2026-12-16. This finds the crash report the run
left (an xctest-*.ips in the host's DiagnosticReports, written since the run started, from a test
bundle under this checkout), keeps a copy in build/test, and prints the summary lines:

  CRASH <label>: the test process died (<exception>) at <time> (<kept .ips>)
    signature: <the crashed thread's top frames>

  test_crashes.py report --since <epoch> --root <checkout> --keep <dir> --log <log> --label <text> [--wait <s>]
    exit 0 and the lines above when the run left one or more reports, exit 1 when none, exit 2
    when the check itself failed (the caller fails closed). --wait: ReportCrash writes the report
    a moment after the death; when the run's log says a test process stopped unexpectedly, the
    reports are looked for again until they are there or the wait is over.
  PLAIN_CRASH_REPORTS (a folder) stands in for ~/Library/Logs/DiagnosticReports (the tests).
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

RESTART = "Restarting after unexpected exit, crash, or test timeout"


def reports_dir():
    return Path(os.environ.get("PLAIN_CRASH_REPORTS") or Path.home() / "Library/Logs/DiagnosticReports")


def read_ips(path):
    """(header, body) of an .ips file, or None when it is not one."""
    try:
        text = path.read_text(errors="replace")
        head, _, rest = text.partition("\n")
        return json.loads(head), json.loads(rest)
    except (OSError, ValueError):
        return None


def signature(body, frames=5):
    """The exception and the crashed thread's top frames, as one line."""
    images = body.get("usedImages", [])
    thread = next((t for t in body.get("threads", []) if t.get("triggered")), None)
    named = []
    for f in (thread or {}).get("frames", [])[:frames]:
        i = f.get("imageIndex")
        image = images[i].get("name", "?") if isinstance(i, int) and 0 <= i < len(images) else "?"
        named.append(f"{image}:{f.get('symbol') or '+' + str(f.get('imageOffset', '?'))}")
    exc = body.get("exception", {})
    what = " ".join(x for x in (exc.get("type"), exc.get("signal")) if x) or "no exception"
    return what, " < ".join(named) or "(no crashed thread)"


def bundle_uuids(root):
    """The UUIDs of the test bundles this checkout built (build/pkg*/Build/Products/**.xctest): the
    reports blank their image paths, but name each image's UUID."""
    uuids = set()
    for binary in Path(root).glob("build/pkg*/Build/Products/*/*.xctest/*"):
        if not binary.is_file() or binary.suffix:
            continue
        try:
            out = subprocess.run(["xcrun", "dwarfdump", "--uuid", str(binary)], capture_output=True, text=True, timeout=60).stdout
        except (OSError, subprocess.SubprocessError):
            continue
        uuids.update(w.lower() for line in out.splitlines() for w in line.split()[1:2])
    return uuids


def ours(body, uuids):
    """Whether the report is a test process of this checkout: one of its images is a bundle it built."""
    return any(str(im.get("uuid", "")).lower() in uuids for im in body.get("usedImages", []))


def found(since, uuids):
    """This run's test-process crash reports, oldest first (a report in Retired counted once)."""
    hits, names = [], set()
    folder = reports_dir()
    for path in sorted(folder.glob("xctest*.ips")) + sorted(folder.glob("Retired/xctest*.ips")):
        try:
            if path.name in names or path.stat().st_mtime < since:
                continue
        except OSError:
            continue
        parsed = read_ips(path)
        if parsed and ours(parsed[1], uuids):
            hits.append((path, parsed))
            names.add(path.name)
    return hits


def restarted(log):
    """Whether xcodebuild says a test process stopped unexpectedly (a crash, or a timeout)."""
    try:
        with open(log, errors="replace") as f:
            return any(RESTART in line for line in f)
    except OSError:
        return False


def keep_copy(path, keep):
    """A copy in build/test; the report may move to Retired meanwhile. The copy's path, or why not."""
    for source in (path, path.parent / "Retired" / path.name):
        try:
            return str(shutil.copy2(source, keep / path.name))
        except OSError:
            continue
    return f"not kept: {path.name} could not be copied"


def report(args):
    uuids = {u.lower() for u in args.uuid} if args.uuid else bundle_uuids(args.root)
    hits = found(args.since, uuids)
    # The report comes a moment after the death: when the log says a process stopped, wait for it.
    if not hits and args.wait > 0 and restarted(args.log):
        end = time.time() + args.wait
        while not hits and time.time() < end:
            time.sleep(1)
            hits = found(args.since, uuids)
    if not hits:
        return 1
    keep = Path(args.keep)
    keep.mkdir(parents=True, exist_ok=True)
    out = []
    for path, (head, body) in hits:
        kept = keep_copy(path, keep)
        what, frames = signature(body)
        out.append(f"CRASH {args.label}: the test process died ({what}) at {head.get('timestamp') or 'time unknown'} ({kept})")
        out.append(f"  signature: {frames}")
    print("\n".join(out))
    return 0


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("report")
    r.add_argument("--since", type=float, required=True)
    r.add_argument("--root", required=True)
    r.add_argument("--keep", required=True)
    r.add_argument("--log", required=True)
    r.add_argument("--label", required=True)
    # The tests' stand-in for the bundles' UUIDs, read from the checkout otherwise.
    r.add_argument("--uuid", action="append")
    r.add_argument("--wait", type=float, default=0)
    args = p.parse_args()
    try:
        return report(args)
    except Exception as error:  # the check failed: never read as "no crash"
        print(f"test_crashes: the crash check failed: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
