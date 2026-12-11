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

The one exception (owner, 2026-12-10; App Review 5.1.2(i)): the consent card's small line
"Processed by <company>." under its Privacy Policy link. The company comes from the server; the app
holds only the templates, "Processed by %@." and "Procesado por %@.", once each, in TeamChat.swift
(TEMPLATE_FILE). Any other "Processed by" or "Procesado por" in what the app shows fails: a typed
company name in it would pass the name list, so the phrase itself is held to the templates.

The [words] of the same file ("AI provider", "proveedor de IA") fail the same way: the app calls it
Plain's AI (owner, 2026-12-10). They are not looked for in what a person may type and the app never
shows: the help's `keys:` and `asks:` lines, and the compiled `keys`, `asks` and `phrases`.
"""
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
NAMES_FILE = os.path.join(ROOT, "tools", "plain-friends", "assist", "provider_names.txt")
SOURCES = os.path.join("Packages", "PlainKit", "Sources")
SKIP_RESOURCES = (os.path.join(SOURCES, "ContentBlocking", "Resources"),)
TEXT_EXT = {".json", ".txt", ".md", ".strings", ".xcstrings", ".html", ".js", ".css", ".plist", ".tsv"}
EXTRA_FILES = [os.path.join("tools", "plain-friends", "help", "help-dev.json")]
# The "Processed by <company>." line: its templates, and the one file that may hold them.
PROCESSED = re.compile(r"(?<![\w])(?:process(?:ed|ing)\s+by|procesad[oa]s?\s+por)(?![\w])", re.IGNORECASE)
TEMPLATES = ("Processed by %@.", "Procesado por %@.")
TEMPLATE_FILE = os.path.join(SOURCES, "FeatureUI", "Messages", "Team", "TeamChat.swift")


def load(path=NAMES_FILE):
    """(names regex, words regex, {path: {lowercased names}}) from the names file."""
    section, patterns, words, allow = None, [], [], {}
    for n, raw in enumerate(open(path, encoding="utf-8"), 1):
        line = raw.rstrip("\n")
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if line.strip() in ("[names]", "[words]", "[allow]"):
            section = line.strip()
            continue
        if section in ("[names]", "[words]"):
            (patterns if section == "[names]" else words).append(line.split("#", 1)[0].strip())
        elif section == "[allow]":
            head = line.split("|", 1)[0].split()
            if len(head) != 2 or "|" not in line:
                raise SystemExit(f"{path}:{n}: an allow line is `<path> <Name>[,<Name>] | <reason>`")
            allow.setdefault(head[0], set()).update(x.lower() for x in head[1].split(","))
        else:
            raise SystemExit(f"{path}:{n}: a line outside [names], [words] or [allow]")
    if not patterns or not words:
        raise SystemExit(f"{path}: no names or no words")

    def compiled(ps):
        return re.compile(r"(?<![\w.@/])(?:" + "|".join(ps) + r")(?![\w])", re.IGNORECASE)
    return compiled(patterns), compiled(words), allow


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


TYPED = ("keys", "asks", "phrases")


def shown_text(rel, text):
    """The text with what a person may type left out (never shown): blanks the help's `keys:` and
    `asks:` lines (line numbers kept), or drops `keys`, `asks` and `phrases` from a compiled bundle."""
    if rel.endswith(".md"):
        return "\n".join("" if re.match(r"(keys|asks):", ln) else ln for ln in text.split("\n"))
    if rel.endswith(".json"):
        try:
            data = json.loads(text)
        except ValueError:
            return text

        def drop(v):
            if isinstance(v, dict):
                return {k: drop(x) for k, x in v.items() if k not in TYPED}
            if isinstance(v, list):
                return [drop(x) for x in v]
            return v
        return json.dumps(drop(data), ensure_ascii=False, indent=1)
    return text


def scan_words(rx, rel, text, problems, from_line=1):
    for m in find(rx, text):
        ln = from_line + text.count("\n", 0, m.start())
        where = f"{rel}:{ln}" if not rel.endswith(".json") else rel
        problems.append(f"{where}: {m.group(0)!r}: say Plain's AI, never an AI provider")


def scan_processed(rel, text, kind, problems, seen, from_line=1):
    """The "Processed by" phrase only as a whole template literal, only in TEMPLATE_FILE."""
    for m in PROCESSED.finditer(text):
        ln = from_line + text.count("\n", 0, m.start())
        if kind == "swift" and rel == TEMPLATE_FILE and text in TEMPLATES:
            seen.append(text)
            continue
        problems.append(f"{rel}:{ln}: {text.strip()[:60]!r}: the only \"Processed by\" line is the server's company in "
                        f"TeamWording's templates {TEMPLATES} ({TEMPLATE_FILE})")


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
    rx, words, allow = load()
    problems, seen = [], []
    for rel, kind in files():
        text = open(os.path.join(ROOT, rel), encoding="utf-8", errors="replace").read()
        allowed = allow.get(rel, set())
        if kind == "swift":
            for ln, lit in swift_literals(text):
                scan_text(rx, rel, lit, allowed, problems, ln)
                scan_words(words, rel, lit, problems, ln)
                scan_processed(rel, lit, kind, problems, seen, ln)
        else:
            scan_text(rx, rel, text, allowed, problems)
            scan_words(words, rel, shown_text(rel, text), problems)
            scan_processed(rel, shown_text(rel, text), kind, problems, seen)
    for t in TEMPLATES:
        if seen.count(t) != 1:
            problems.append(f"{TEMPLATE_FILE}: the template {t!r} is there {seen.count(t)} times, not once")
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
    rx, words, _ = load()
    hits = ['"Ask ChatGPT"', '"OpenAI keeps them"', '"by gpt-4o"', '"GPT5 answers"', '"Claude"', '"Gemini"', '"xAI"',
            '"Meta Llama 3"', '"LLaMA"', '"DeepSeek"', '"Perplexity"', '"Grok"', '"Mistral"', '"Cohere"', '"Anthropic\'s"']
    misses = ['"chatgpt.com"', '"*.apps.grok.bot"', '"Se llama Search"', '"llama ahora al número"', '"open AI Answers"',
              '"Answers with AI"', '"an AI provider"', '"gpt"', '"Google"']
    bad = [h for h in hits if not find(rx, h)] + [m for m in misses if find(rx, m)]
    word_hits = ['"An AI provider writes"', '"AI providers"', '"an LLM provider"', '"un proveedor de IA"', '"proveedores de IA"']
    word_misses = ['"Plain\'s AI"', '"Answers with AI"', '"provider"', '"an AI-written answer"', '"AI Answers"']
    bad += [h for h in word_hits if not find(words, h)] + [m for m in word_misses if find(words, m)]
    md = shown_text("x.md", "keys: { en: [ai provider] }\nasks: { en: [\"who is the ai provider\"] }\nBody, AI provider.")
    js = shown_text("x.json", json.dumps({"articles": [{"keys": {"en": ["ai provider"]}, "body": {"en": "ok"}}]}))
    if len(find(words, md)) != 1 or md.count("\n") != 2 or find(words, js):
        bad.append(f"shown text: {md!r} {js!r}")
    p_hits = ['"Processed by Example Co."', '"processed  by x"', '"Processing by"', '"Procesado por Acme."', '"procesada por"']
    p_misses = ['"Processed"', '"Process by"', '"processed byte"', '"por"']
    bad += [h for h in p_hits if not PROCESSED.search(h)] + [m for m in p_misses if PROCESSED.search(m)]
    probs, seen = [], []
    scan_processed(TEMPLATE_FILE, TEMPLATES[0], "swift", probs, seen)
    scan_processed(TEMPLATE_FILE, TEMPLATES[1], "swift", probs, seen)
    scan_processed(TEMPLATE_FILE, "Processed by Example Co.", "swift", probs, seen)
    scan_processed("other.swift", TEMPLATES[0], "swift", probs, seen)
    scan_processed("x.json", "Processed by %@.", "text", probs, seen)
    if len(probs) != 3 or seen != list(TEMPLATES):
        bad.append(f"processed-by: {probs} {seen}")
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
