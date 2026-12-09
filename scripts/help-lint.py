#!/usr/bin/env python3
"""Lints Plain Team's help (docs/research/team-friend-design.md §5.4). Run by scripts/check.sh.

    python3 -I scripts/help-lint.py

Rules:
  1. Every HelpPlace id is some article's place, or has a `place <id>: <reason>` line in
     docs/help/coverage.txt; every article's place is a HelpPlace id (or none).
  2. Every control in docs/state-rules.md's control tables has a `control` line in coverage.txt:
     `control <section> | <control> = <article>[, <article>]` or `... - <reason>`. Lines for
     controls that are no longer there fail too, so the file stays true.
  3. Every quoted control name, a path `A › B › C` or a bolded `**Name**`, is a string the app
     has: a string literal (or a piece of one around an interpolation) in Packages/PlainKit/Sources
     or Plain/, or a name iOS shows (docs/help/system-strings.txt). Spanish answers keep the English
     names, so they are checked the same way.
  4. Nothing internal: the patterns in docs/help/deny.txt, snake_case words, joined CamelCase words
     that the app's strings do not have ("AutoFill", "iCloud", "DuckDuckGo" pass), and "Plain's
     server" outside privacy articles.
  5. An answer (the first paragraph) is at most 300 characters; a whole article at most 1,200.
Also: the bundle is fresh (help-build.sh --check), lines.json has every line, and no `everyday`
phrase sets off the safety list.
"""
import importlib.util
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HELP = os.path.join(ROOT, "docs", "help")
ANSWER_MAX, ARTICLE_MAX = 300, 1200
LINE_KEYS = ("welcome", "safety", "offTopic", "notSure", "mightBe", "which", "sorry", "stillWrong",
             "thanks", "hello", "who", "person", "rough", "passOn", "sent", "tooMany", "tooManyAll",
             "cantReach")
CONTROL_HEADERS = ("Control", "Item", "Part", "Control or state", "Control or event")
CONNECTORS = {"and", "or", "from", "to", "on", "in", "of", "for", "a", "the", "with"}


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


hb = load("help_build", os.path.join(ROOT, "scripts", "lib", "help_build.py"))
he = load("help_eval", os.path.join(ROOT, "scripts", "help-eval.py"))


# --- the app's strings ------------------------------------------------------------------------

def swift_literals(text):
    """Every string literal's pieces (the text between interpolations), comments skipped, each
    with what stands before its literal on the same line: [(piece, prefix)]."""
    out, i, n = [], 0, len(text)

    def prefix(at):
        return text[text.rfind("\n", 0, at) + 1:at]

    def read_string(i, multi):
        # i is just after the opening quote(s); returns (pieces, index after the closing quote)
        pieces, cur = [], []
        close = '"""' if multi else '"'
        while i < n:
            if text.startswith(close, i):
                pieces.append("".join(cur))
                return pieces, i + len(close)
            c = text[i]
            if c == "\\" and i + 1 < n:
                if text[i + 1] == "(":
                    pieces.append("".join(cur))
                    cur = []
                    i = skip_expr(i + 2)
                    continue
                esc = text[i + 1]
                cur.append({"n": "\n", "t": "\t", '"': '"', "\\": "\\"}.get(esc, ""))
                i += 2
                continue
            if c == "\n" and not multi:
                break
            cur.append(c)
            i += 1
        pieces.append("".join(cur))
        return pieces, i

    def skip_expr(i):
        depth = 1
        while i < n and depth:
            if text.startswith('"""', i):
                pre = prefix(i)
                p, i = read_string(i + 3, True)
                out.extend((x, pre) for x in p)
                continue
            c = text[i]
            if c == '"':
                pre = prefix(i)
                p, i = read_string(i + 1, False)
                out.extend((x, pre) for x in p)
                continue
            depth += {"(": 1, ")": -1}.get(c, 0)
            i += 1
        return i

    while i < n:
        if text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
        elif text.startswith('"""', i):
            pre = prefix(i)
            p, i = read_string(i + 3, True)
            out.extend((x, pre) for x in p)
        elif text[i] == '"':
            pre = prefix(i)
            p, i = read_string(i + 1, False)
            out.extend((x, pre) for x in p)
        else:
            i += 1
    return out


UI_BANNED = set("{}[]=<>|\\$*;`_")
# Where a literal is a name a person sees: what stands right before it on its line. A UI call
# (Text(, Label(, Button(, String(localized:, .accessibilityLabel(, …), a labelled argument
# (title:, subtitle:, label:, message:, placeholder:, …), a switch case that returns the words
# (`case .about: "About"`) or a raw value (`case dawn = "Dawn"`). In a *Wording*.swift file,
# a `static let` or a `return` too. Everything else (keys, identifiers, config) is not.
UI_CALL = re.compile(
    r"(String\(localized:\s*|LocalizedString(Key|Resource)\(\s*|\b(Text|Label|Button|Toggle|Section|Menu|Link|"
    r"NavigationLink|TextField|SecureField|Picker|ValueLabel|LabeledContent|ContentUnavailableView|UIAction|UIMenu|"
    r"UIAlertAction|UIAlertController)\(\s*|\.(navigationTitle|sheetTitle|accessibilityLabel|accessibilityHint|"
    r"accessibilityValue|accessibilityAction|alert|confirmationDialog|help)\(\s*(named:\s*)?|\b(title|subtitle|label|"
    r"message|placeholder|caption|hint|prompt|header|footer|detail|name|line|text|value|heading|footnote|reason|"
    r"localizedReason|actionTitle|buttonTitle)\s*:\s*|\bcase\s+\.[\w.]+(\s*,\s*\.[\w.]+)*\s*:\s*|\bcase\s+\w+\s*=\s*)$")
WORDING_DECL = re.compile(r"(\b(static\s+)?(let|var)\s+\w+(\s*:\s*String)?\s*=\s*|\breturn\s+|\?\s*|:\s*)$")
JOINED = re.compile(r"[A-Za-z]*[a-z][A-Z][A-Za-z]*")


def ui_string(piece, prefix, wording_file):
    """A literal (or a piece of one) the app shows: words in a UI position (UI_CALL, or a
    declaration in a *Wording*.swift file). One joined word like "PlainCloudContainer" is never
    one by itself: a product word like "AutoFill" must be in docs/help/system-strings.txt."""
    if not ui_like(piece):
        return False
    if JOINED.fullmatch(piece):
        return False
    return bool(UI_CALL.search(prefix) or (wording_file and WORDING_DECL.search(prefix)))


def ui_like(piece):
    """Whether a string literal reads like words a person sees, not an identifier, a key or code:
    it starts with a capital letter or a digit (or is an i-word like "iCloud"), and has no
    character code uses and no dot inside a word ("messages.readReceipts")."""
    if not piece:
        return False
    if not (piece[0].isupper() or piece[0].isdigit() or re.match(r"i[A-Z]", piece)):
        return False
    if any(c in UI_BANNED for c in piece):
        return False
    return not re.search(r"[A-Za-z]\.[A-Za-z]", piece)


def app_strings():
    """The words the app shows: string literals that read like words (ui_like), from the Swift in
    Packages/PlainKit/Sources and Plain/ and Plain's Localizable.strings; plus names iOS shows
    (docs/help/system-strings.txt), the one list of exceptions."""
    pieces = set()
    for base in (os.path.join(ROOT, "Packages", "PlainKit", "Sources"), os.path.join(ROOT, "Plain")):
        for dirpath, _, files in os.walk(base):
            for f in files:
                path = os.path.join(dirpath, f)
                if f.endswith(".swift"):
                    wording = "Wording" in f
                    for p, pre in swift_literals(open(path, encoding="utf-8").read()):
                        p = p.strip()
                        if ui_string(p, pre, wording):
                            pieces.add(p)
                elif f.endswith(".strings"):
                    for m in re.finditer(r'"((?:[^"\\]|\\.)*)"', open(path, encoding="utf-8", errors="replace").read()):
                        if ui_like(m.group(1).strip()) and not JOINED.fullmatch(m.group(1).strip()):
                            pieces.add(m.group(1).strip())
    system = set()
    path = os.path.join(HELP, "system-strings.txt")
    if os.path.exists(path):
        for line in open(path, encoding="utf-8"):
            line = line.split("#", 1)[0].strip()
            if line:
                system.add(line)
    return pieces, system


def known(name, pieces, system):
    name = name.strip()
    for cand in (name, name.rstrip("…").strip(), name + "…"):
        if cand in pieces or cand in system:
            return True
    return False


# --- quoted names -----------------------------------------------------------------------------

def _capital(word):
    return bool(word) and (word[0].isupper() or word[0].isdigit() or any(c.isupper() for c in word[1:]))


STRIP = ".,;:!?()\"“”"


def _run(words, forward):
    """The run of title-case words (connectors allowed between them) next to the › sign, as
    candidates from the shortest to the longest: the first path step is the end of the text
    before ›, the last the start of the text after it. For the first step one candidate the app
    has is enough, so a sentence's first word ("Open More › …") never counts against it; the last
    step is the whole run."""
    seq = words if forward else list(reversed(words))
    taken = []
    for k, w in enumerate(seq):
        bare = w.strip(STRIP)
        if _capital(bare):
            taken.append(bare)
            if (forward and w[-1:] in STRIP) or (not forward and w[:1] in STRIP):
                break
        elif bare.lower() in CONNECTORS and k + 1 < len(seq) and _capital(seq[k + 1].strip(STRIP)):
            taken.append(bare)
        else:
            break
    if forward:
        # The last step is the whole run: a known first word must not pass a wrong name.
        while taken and taken[-1].lower() in CONNECTORS:
            taken.pop()
        return [" ".join(taken)] if taken else []
    cands = []
    for n in range(1, len(taken) + 1):
        part = taken[:n]
        if part[-1] in CONNECTORS:  # a lowercase connector; "On" in "On My iPhone" is a word
            continue
        cands.append(" ".join(part if forward else reversed(part)))
    return cands


def quoted_names(text):
    """[(candidates, how)] for every path step and bolded name in the text."""
    names = [([m.group(1)], "bold") for m in re.finditer(r"\*\*([^*]+)\*\*", text)]
    for sentence in re.split(r"(?<=[.!?])\s+", text):
        if "›" not in sentence:
            continue
        parts = sentence.split("›")
        for k, part in enumerate(parts):
            if k == 0:
                names.append((_run(part.split(), forward=False), "path"))
            elif k == len(parts) - 1:
                names.append((_run(part.split(), forward=True), "path"))
            else:
                names.append(([part.strip()], "path"))
    return names


# --- the checks -------------------------------------------------------------------------------

def state_rule_controls():
    """[(key)] "<section> | <control>" for every row of the control tables in state-rules.md."""
    lines = open(os.path.join(ROOT, "docs", "state-rules.md"), encoding="utf-8").read().splitlines()
    section, header, keys = "", None, []
    sep = re.compile(r"^\|[-| :]+\|\s*$")
    for i, line in enumerate(lines):
        if line.startswith("#"):
            section = line.lstrip("#").strip()
            section = re.sub(r"\s*\(.*\)\s*$", "", section)
            header = None
            continue
        if line.startswith("|") and i + 1 < len(lines) and sep.match(lines[i + 1]):
            header = line.split("|")[1].strip()
            continue
        if sep.match(line):
            continue
        if line.startswith("|") and header in CONTROL_HEADERS:
            keys.append(f"{section} | {control_name(line.split('|')[1])}")
        elif not line.startswith("|"):
            header = None
    return keys


def control_name(cell):
    """A table cell as a short key: no code spans, no parentheses, at most 60 characters."""
    c = re.sub(r"`[^`]*`", "", cell)
    while re.search(r"\([^()]*\)", c):
        c = re.sub(r"\s*\([^()]*\)", "", c)
    c = re.sub(r"\s+", " ", c).strip(" ,;:")
    return c[:60].strip()


def coverage():
    places, controls, problems = {}, {}, []
    path = os.path.join(HELP, "coverage.txt")
    if not os.path.exists(path):
        return places, controls, ["docs/help/coverage.txt is missing"]
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        line = line.rstrip("\n")
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        m = re.match(r"place (\S+): (.+)$", line)
        if m:
            places[m.group(1)] = m.group(2)
            continue
        m = re.match(r"control (.+?) (=|-) (.+)$", line)
        if m:
            controls[m.group(1)] = (m.group(2), m.group(3))
            continue
        problems.append(f"coverage.txt:{n}: not a place or control line")
    return places, controls, problems


def main():
    problems = []
    try:
        arts = hb.articles()
        bundle = hb.bundle(0)
    except hb.HelpError as e:
        print(f"help lint: {e}", file=sys.stderr)
        return 1
    if hb.main(["check"]) != 0:
        problems.append("the bundle is stale: run scripts/help-build.sh and commit help.json")
    ids = {a["id"] for a in arts}
    catalog = [pid for pid, _ in hb.catalog()]
    pieces, system = app_strings()
    words_in_app = {w for p in pieces | system for w in re.findall(r"[A-Za-z]+", p)}
    cov_places, cov_controls, cov_problems = coverage()
    problems += cov_problems

    # 1. places
    used = {a["place"] for a in arts if a["place"]}
    for pid in catalog:
        if pid not in used and pid not in cov_places:
            problems.append(f"rule 1: place {pid} has no article and no coverage.txt reason")
    for a in arts:
        if a["place"] and a["place"] not in catalog:
            problems.append(f"rule 1: {a['id']}.md: place {a['place']} is not a HelpPlace id")
    for pid in cov_places:
        if pid not in catalog:
            problems.append(f"rule 1: coverage.txt names place {pid}, which is not a HelpPlace id")

    # 2. state-rules controls
    controls = state_rule_controls()
    for key in controls:
        if key not in cov_controls:
            problems.append(f"rule 2: no coverage.txt line for control {key!r}")
    for key, (how, what) in cov_controls.items():
        if key not in controls:
            problems.append(f"rule 2: coverage.txt names {key!r}, which state-rules.md no longer has")
        elif how == "=":
            for aid in [x.strip() for x in what.split(",")]:
                if aid not in ids:
                    problems.append(f"rule 2: coverage.txt maps {key!r} to {aid}, which is not an article")

    deny = []
    deny_path = os.path.join(HELP, "deny.txt")
    for line in open(deny_path, encoding="utf-8") if os.path.exists(deny_path) else []:
        line = line.rstrip("\n")
        if line.strip() and not line.startswith("#"):
            deny.append(re.compile(line))
    if not deny:
        problems.append("rule 4: docs/help/deny.txt is missing or empty")

    def shown_checks(where, text, privacy=False):
        """Rules 3 and 4 on any text a person sees."""
        for cands, how in quoted_names(text):
            if not cands or not cands[-1]:
                problems.append(f"rule 3: {where}: an empty step in a › path")
            elif not any(known(c, pieces, system) for c in cands):
                problems.append(f"rule 3: {where}: {how} {cands[-1]!r} is not a string the app has")
        for rx in deny:
            m = rx.search(text)
            if m:
                problems.append(f"rule 4: {where}: {m.group(0)!r} (deny.txt: {rx.pattern})")
        for m in re.finditer(r"\b[A-Za-z0-9]+_[A-Za-z0-9_]+\b", text):
            problems.append(f"rule 4: {where}: snake_case {m.group(0)!r}")
        for m in re.finditer(r"\b[A-Za-z]*[a-z][A-Z][A-Za-z]*\b", text):
            if m.group(0) not in words_in_app:
                problems.append(f"rule 4: {where}: {m.group(0)!r} is not a word the app shows")
        if not privacy and re.search(r"Plain['’]s server", text):
            problems.append(f"rule 4: {where}: \"Plain's server\" only in privacy articles")

    for a in arts:
        for lang in ("en", "es"):
            shown_checks(f"{a['id']}.md (title, {lang})", a["titles"][lang])
    for lang in ("en", "es"):
        for k, v in bundle["lines"].get(lang, {}).items():
            shown_checks(f"lines.json {lang}.{k}", v)
            if len(v) > ANSWER_MAX:
                problems.append(f"rule 5: lines.json {lang}.{k} has {len(v)} characters, max {ANSWER_MAX}")

    for a in arts:
        where = f"{a['id']}.md"
        for lang in ("en", "es"):
            text = a["body"][lang]
            # 3. quoted names
            for cands, how in quoted_names(text):
                if not cands or not cands[-1]:
                    problems.append(f"rule 3: {where} ({lang}): an empty step in a › path")
                elif not any(known(c, pieces, system) for c in cands):
                    problems.append(f"rule 3: {where} ({lang}): {how} {cands[-1]!r} is not a string the app has")
            # 4. nothing internal
            for rx in deny:
                m = rx.search(text)
                if m:
                    problems.append(f"rule 4: {where} ({lang}): {m.group(0)!r} (deny.txt: {rx.pattern})")
            for m in re.finditer(r"\b[A-Za-z0-9]+_[A-Za-z0-9_]+\b", text):
                problems.append(f"rule 4: {where} ({lang}): snake_case {m.group(0)!r}")
            for m in re.finditer(r"\b[A-Za-z]*[a-z][A-Z][A-Za-z]*\b", text):
                if m.group(0) not in words_in_app:
                    problems.append(f"rule 4: {where} ({lang}): {m.group(0)!r} is not a word the app shows")
            if a["kind"] != "privacy" and re.search(r"Plain['’]s server", text):
                problems.append(f"rule 4: {where}: \"Plain's server\" only in privacy articles")
            # 5. length
            if len(a["answer"][lang]) > ANSWER_MAX:
                problems.append(f"rule 5: {where} ({lang}): answer has {len(a['answer'][lang])} characters, max {ANSWER_MAX}")
            if len(text) > ARTICLE_MAX:
                problems.append(f"rule 5: {where} ({lang}): article has {len(text)} characters, max {ARTICLE_MAX}")
        for lang in ("en", "es"):
            if not a["keys"][lang]:
                problems.append(f"{where}: no {lang} keys")

    # lines and phrases
    for lang in ("en", "es"):
        for k in LINE_KEYS:
            if not bundle["lines"].get(lang, {}).get(k):
                problems.append(f"lines.json: {lang}.{k} is missing")
        ph = bundle["phrases"].get(lang, {})
        for k in ("safety", "passOn", "problem", "everyday"):
            if not ph.get(k):
                problems.append(f"phrases.json: {lang}.{k} is missing")
        for g in ("thanks", "hello", "who", "person", "rough"):
            if not ph.get("smalltalk", {}).get(g):
                problems.append(f"phrases.json: {lang}.smalltalk.{g} is missing")
    safety = he.phrase_list(bundle["phrases"], "safety")
    for lang in ("en", "es"):
        for s in bundle["phrases"][lang].get("everyday", []):
            hit = he.first_phrase(he.fold(s), safety)
            if hit:
                problems.append(f"phrases.json: everyday {s!r} sets off safety ({hit!r})")

    for p in problems:
        print(f"help lint: {p}", file=sys.stderr)
    if problems:
        print(f"help lint: {len(problems)} problems", file=sys.stderr)
        return 1
    print(f"help lint: ok ({len(arts)} articles)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
