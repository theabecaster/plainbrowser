#!/usr/bin/env python3
"""Every task the Messages engine starts has one owner (docs/decisions.md, "Messages engine: one
owner for every task"). Only Engine/EngineTasks.swift creates a task; every other file in
Messages' engine and transport goes through it (`spawn`, `spawnOff`, `tasks.detached`, `call`).
A bare `Task {`, `Task(priority:`, `Task.init` or `Task.detached` anywhere else would start work
that a close or a Sign Out does not wait for. Exit 1 and name the line when one appears.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
ENGINE = os.path.join(ROOT, "Packages", "PlainKit", "Sources", "Messages", "Engine")
OWNER = "EngineTasks.swift"
TASK = re.compile(r"\bTask\s*(\{|\(\s*priority\b|\.init\b|\.detached\b)|\bTask\s*<[^>]*>\s*(\{|\()")


def main():
    found = []
    for folder, _, files in os.walk(ENGINE):
        for name in sorted(files):
            if not name.endswith(".swift") or name == OWNER:
                continue
            path = os.path.join(folder, name)
            with open(path, encoding="utf-8", errors="replace") as f:
                for number, line in enumerate(f, 1):
                    code = line.split("//", 1)[0]
                    if TASK.search(code):
                        found.append(f"{os.path.relpath(path, ROOT)}:{number}: {line.strip()}")
    for hit in found:
        print(f"check.sh: a task started outside EngineTasks: {hit}", file=sys.stderr)
    if found:
        print("check.sh: start it with spawn, spawnOff, tasks.detached or call (Engine/EngineTasks.swift)", file=sys.stderr)
    sys.exit(1 if found else 0)


if __name__ == "__main__":
    main()
