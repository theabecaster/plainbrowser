#!/usr/bin/env python3
"""The day the privacy policy and the terms say they were updated.

usage: scripts/legal-date.py YYYY-MM-DD   writes that day everywhere
       scripts/legal-date.py              checks that every copy agrees

The day is the one the pages go live (docs/messages-prod-deploy.md, section 9). It stands in both
languages of both pages, their docs/ copies, the server's test, and chatReadPolicy in the Plain
Team bot. legal-es.sha256 records the pages' hashes. This changes the day and those hashes only:
it refuses when a page's words differ from the recorded hash, so new words still need approval.
Stopped half-way, it refuses the next run too: `git checkout` the files it names, then run it again.
"""
import datetime
import hashlib
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WEB = "server/internal/web/"
HASHES = WEB + "legal-es.sha256"
MONTHS_ES = ("enero", "febrero", "marzo", "abril", "mayo", "junio", "julio", "agosto",
             "septiembre", "octubre", "noviembre", "diciembre")
MONTHS_EN = ("January", "February", "March", "April", "May", "June", "July", "August",
             "September", "October", "November", "December")

EN = re.compile(r"Updated (\w+) (\d{1,2}), (\d{4})\.")
ES = re.compile(r"Actualizado el (\d{1,2}) de (\w+) de (\d{4})\.")
BOT = re.compile(r'var chatReadPolicy = "(\d{4}-\d{2}-\d{2})"')

# Each file, its pattern, and how many times the day stands in it.
PLACES = (
    ("docs/privacy.md", EN, 1),
    ("docs/terms.md", EN, 1),
    (WEB + "privacy.md", EN, 1),
    (WEB + "terms.md", EN, 1),
    (WEB + "privacy.es.md", ES, 1),
    (WEB + "terms.es.md", ES, 1),
    (WEB + "legal_test.go", ES, 2),
    ("tools/plain-friends/team_cli.go", BOT, 1),
)
PAGES = ("privacy.md", "terms.md", "privacy.es.md", "terms.es.md")


def day_of(pattern, m):
    if pattern is BOT:
        return datetime.date.fromisoformat(m[1])
    if pattern is EN:
        return datetime.date(int(m[3]), MONTHS_EN.index(m[1]) + 1, int(m[2]))
    return datetime.date(int(m[3]), MONTHS_ES.index(m[2]) + 1, int(m[1]))


def words(pattern, d):
    if pattern is BOT:
        return f'var chatReadPolicy = "{d.isoformat()}"'
    if pattern is EN:
        return f"Updated {MONTHS_EN[d.month - 1]} {d.day}, {d.year}."
    return f"Actualizado el {d.day} de {MONTHS_ES[d.month - 1]} de {d.year}."


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def main(args):
    if len(args) > 1:
        sys.exit(__doc__)
    try:
        new = datetime.date.fromisoformat(args[0]) if args else None
        if new and new.year < 2026:
            raise ValueError
    except ValueError:
        sys.exit(f"legal-date: {args[0]!r} is not a day since 2026 as YYYY-MM-DD")

    texts, days, problems = {}, {}, []
    for rel, pattern, count in PLACES:
        with open(os.path.join(ROOT, rel), encoding="utf-8", newline="") as f:
            texts[rel] = f.read()
        found = list(pattern.finditer(texts[rel]))
        if len(found) != count:
            problems.append(f"{rel}: the day stands {len(found)} times, not {count}")
        for m in found:
            days.setdefault(day_of(pattern, m), []).append(rel)
    with open(os.path.join(ROOT, HASHES), encoding="utf-8", newline="") as f:
        hashes = f.read()
    for name in PAGES:
        rows = [l for l in hashes.splitlines() if l.split()[1:] == [name]]
        if rows != [f"{sha(texts[WEB + name])}  {name}"]:
            problems.append(f"{WEB}{name}: not the text {HASHES} records")
    for name in ("privacy.md", "terms.md"):
        if texts["docs/" + name] != texts[WEB + name]:
            problems.append(f"docs/{name} and {WEB}{name} differ")
    if not new and len(days) > 1:
        problems += [f"{d}: {', '.join(sorted(set(where)))}" for d, where in sorted(days.items())]
    if problems:
        sys.exit("legal-date: nothing written\n  " + "\n  ".join(problems))
    if not new:
        print(f"every copy says {next(iter(days))}")
        return

    for rel, pattern, _ in PLACES:
        after = pattern.sub(words(pattern, new), texts[rel])
        if rel.startswith(WEB) and rel[len(WEB):] in PAGES:
            hashes = hashes.replace(sha(texts[rel]), sha(after))
        texts[rel] = after
    texts[HASHES] = hashes
    for rel, text in texts.items():
        with open(os.path.join(ROOT, rel), "w", encoding="utf-8", newline="") as f:
            f.write(text)
    print(f"every copy says {new}")


if __name__ == "__main__":
    main(sys.argv[1:])
