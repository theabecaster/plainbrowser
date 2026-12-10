#!/usr/bin/env python3
"""No AI provider's name in what the app shows or ships (owner, 2026-12-10; docs/ui-reference.md,
"Wording"). Run by scripts/check.sh with the help lint.

    python3 -I scripts/provider-name-lint.py
    python3 -I scripts/provider-name-lint.py --self-test   # the matcher on made-up lines

The names, and the few files allowed to say one, are in tools/plain-friends/assist/provider_names.txt
(the same list Plain Team's answer check reads). Scope:
  - the string literals of Swift sources under Packages/PlainKit/Sources (comments are skipped);
  - the text resources under Packages/PlainKit/Sources/*/Resources, the shipped help.json among
    them, except ContentBlocking's filter lists (third-party domains and selectors, never shown);
  - docs/help, the release notes and pending articles included;
  - tools/plain-friends/help/help-dev.json, the help Plain Team answers from.
Not server code, docs/privacy.md, the server's privacy template or research docs: the privacy
policy is where the provider is named.
A name that is part of a host name (chatgpt.com, *.grok.bot) is a domain, not a name, and passes.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
NAMES_FILE = os.path.join(ROOT, "tools", "plain-friends", "assist", "provider_names.txt")
SOURCES = os.path.join("Packages", "PlainKit", "Sources")
SKIP_RESOURCES = (os.path.join(SOURCES, "ContentBlocking", "Resources"),)
TEXT_EXT = {".json", ".txt", ".md", ".strings", ".xcstrings", ".html", ".js", ".css", ".plist", ".tsv"}
EXTRA_FILES = [os.path.join("tools", "plain-friends", "help", "help-dev.json")]


def load(path=NAMES_FILE):
    """(compiled regex, {path: {lowercased names}}) from the names file."""
    section, patterns, allow = None, [], {}
    for n, raw in enumerate(open(path, encoding="utf-8"), 1):
        line = raw.rstrip("\n")
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if line.strip() in ("[names]", "[allow]"):
            section = line.strip()
            continue
        if section == "[names]":
            patterns.append(line.split("#", 1)[0].strip())
        elif section == "[allow]":
            head = line.split("|", 1)[0].split()
            if len(head) != 2 or "|" not in line:
                raise SystemExit(f"{path}:{n}: an allow line is `<path> <Name>[,<Name>] | <reason>`")
            allow.setdefault(head[0], set()).update(x.lower() for x in head[1].split(","))
        else:
            raise SystemExit(f"{path}:{n}: a line outside [names] or [allow]")
    if not patterns:
        raise SystemExit(f"{path}: no names")
    rx = re.compile(r"(?<![\w.@/])(?:" + "|".join(patterns) + r")(?![\w])", re.IGNORECASE)
    return rx, allow


def is_host_part(text, m):
    """The match sits inside a host name: a dot and a letter right after it."""
    end = m.end()
    return end + 1 < len(text) and text[end] == "." and text[end + 1].isalnum()


def find(rx, text):
    return [m for m in rx.finditer(text) if not is_host_part(text, m)]


def swift_literals(src):
    """[(line, text)] of every string literal in Swift source, comments left out. Handles //, nested
    /* */, "...", multi-line \"\"\"...\"\"\" and raw #"..."# strings. Interpolations stay in the text."""
    out, i, n, line = [], 0, len(src), 1
    while i < n:
        c = src[i]
        if c == "\n":
            line += 1
            i += 1
        elif src.startswith("//", i):
            j = src.find("\n", i)
            i = n if j < 0 else j
        elif src.startswith("/*", i):
            depth, i = 1, i + 2
            while i < n and depth:
                if src.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif src.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                else:
                    line += src[i] == "\n"
                    i += 1
        elif c == '"' or (c == "#" and re.match(r'#+"', src[i:])):
            hashes = len(src[i:]) - len(src[i:].lstrip("#"))
            j = i + hashes
            multi = src.startswith('"""', j)
            quote = ('"""' if multi else '"') + "#" * hashes
            start = j + (3 if multi else 1)
            k = start
            while k < n:
                if hashes == 0 and src[k] == "\\":
                    k += 2
                    continue
                if src.startswith(quote, k):
                    break
                if not multi and src[k] == "\n":
                    break
                k += 1
            out.append((line, src[start:k]))
            line += src.count("\n", i, k)
            i = k + len(quote)
        else:
            i += 1
    return out


def scan_text(rx, rel, text, allowed, problems, from_line=1):
    for m in find(rx, text):
        if m.group(0).lower() in allowed:
            continue
        ln = from_line + text.count("\n", 0, m.start())
        problems.append(f"{rel}:{ln}: {m.group(0)!r} names an AI provider")


def files():
    for folder, _, names in os.walk(os.path.join(ROOT, SOURCES)):
        rel_folder = os.path.relpath(folder, ROOT)
        for name in names:
            rel = os.path.join(rel_folder, name)
            ext = os.path.splitext(name)[1]
            if ext == ".swift":
                yield rel, "swift"
            elif f"{os.sep}Resources{os.sep}" in rel + os.sep and ext in TEXT_EXT and not rel.startswith(SKIP_RESOURCES):
                yield rel, "text"
    for folder, _, names in os.walk(os.path.join(ROOT, "docs", "help")):
        for name in names:
            if os.path.splitext(name)[1] in TEXT_EXT:
                yield os.path.relpath(os.path.join(folder, name), ROOT), "text"
    for rel in EXTRA_FILES:
        yield rel, "text"


def lint():
    rx, allow = load()
    problems = []
    for rel, kind in files():
        text = open(os.path.join(ROOT, rel), encoding="utf-8", errors="replace").read()
        allowed = allow.get(rel, set())
        if kind == "swift":
            for ln, lit in swift_literals(text):
                scan_text(rx, rel, lit, allowed, problems, ln)
        else:
            scan_text(rx, rel, text, allowed, problems)
    for rel in allow:
        if not os.path.exists(os.path.join(ROOT, rel)):
            problems.append(f"provider_names.txt: allowed file {rel} does not exist")
    for p in problems:
        print(p, file=sys.stderr)
    if problems:
        print(f"provider-name-lint: {len(problems)} problems. No AI provider's name in the app or its help "
              f"(tools/plain-friends/assist/provider_names.txt; the privacy policy names it)", file=sys.stderr)
        return 1
    print("provider names: ok")
    return 0


def self_test():
    rx, _ = load()
    hits = ['"Ask ChatGPT"', '"OpenAI keeps them"', '"by gpt-4o"', '"GPT5 answers"', '"Claude"', '"Gemini"', '"xAI"',
            '"Meta Llama 3"', '"LLaMA"', '"DeepSeek"', '"Perplexity"', '"Grok"', '"Mistral"', '"Cohere"', '"Anthropic\'s"']
    misses = ['"chatgpt.com"', '"*.apps.grok.bot"', '"Se llama Search"', '"llama ahora al número"', '"open AI Answers"',
              '"Answers with AI"', '"an AI provider"', '"gpt"', '"Google"']
    bad = [h for h in hits if not find(rx, h)] + [m for m in misses if find(rx, m)]
    lits = swift_literals('let a = "x" // "ChatGPT"\n/* "Claude" /* nested */ */\nlet b = #"Gemini"#\nlet c = """\nOpenAI\n"""\n')
    if [t for _, t in lits] != ["x", "Gemini", "\nOpenAI\n"] or [ln for ln, _ in lits] != [1, 3, 4]:
        bad.append(f"swift literals: {lits}")
    for b in bad:
        print(f"provider-name-lint self-test: wrong on {b}", file=sys.stderr)
    if bad:
        return 1
    print("provider-name-lint self-test: ok")
    return 0


if __name__ == "__main__":
    sys.exit(self_test() if sys.argv[1:] == ["--self-test"] else lint())
