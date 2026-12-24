#!/usr/bin/env python3
"""Lints Plain Team's help (docs/research/team-friend-design.md §5.4). Run by scripts/check.sh.

    python3 -I scripts/help-lint.py
    python3 -I scripts/help-lint.py --self-test   # rules 6 and 7 on made-up rows; check.sh runs it first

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
  6. The code's controls are explained (docs/help/coverage-code.tsv, one row per control): every
     control the code makes (a UIAction, Button, Toggle, Label, menu or screen title with a
     literal name, outside #if DEBUG) is named by a row or by coverage-ignore.txt (whose names
     must still be controls); no row is a gap; a dev row's names are still in the code; and a
     covered or partial row's article names one of them. A lane's rows (branch other than dev)
     are skipped until every name in that lane's rows is in the code.
  7. Release notes (docs/help/releases, team-assistant-next.md §1): each line is
     `- New|Changed|Removed|Fixed <article-id>: <text>`, at most 160 characters; its article
     exists (a Removed line may name one that is gone); its quoted control names are strings the
     app has, by rule 3 (a Removed line's bold names are the gone controls and are not checked);
     nothing internal, by deny.txt; and an article whose `since` is a shipped build is named in
     that build's note.
     The app map (docs/help/map.tsv, team-app-knowledge-plan.md part 1): every such row has a
     map line with what it does and when it shows (split per condition, each line naming its own
     names), and rules 3 and 4 hold for those words.
  9. The map's stamps: every state-rules.md row a map line names carries the stamp of that row as
     it was checked; a changed or gone row fails until the map line is checked and restamped
     (scripts/help-build.sh --restamp '<area> › <control>').
 10. Troubleshooting flows (articles of kind fix, team-app-knowledge-plan.md part 2): numbered
     steps 1..n, at most 4, one a line, the Spanish with the same steps, ends and gotos as the
     English; every answer goes to a later step or ends with [design: <ref>], [likely] or [bug];
     every step but the first is reached; every flow ends in [bug] somewhere; a [design] end names
     a map.tsv row whose shows says "by design", or an article that is not a flow. The marks are
     only in flows.
  8. The Swift parity golden file (BrowserCoreTests/Fixtures/help-eval-decisions.json) was made
     from this help bundle, these eval rows and this help-eval.py (its .inputs.sha256).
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
LINE_KEYS = ("welcome", "safety", "reportBlock", "offTopic", "notSure", "mightBe", "which", "sorry", "stillWrong",
             "thanks", "hello", "who", "person", "bot", "provider", "rough", "passOn", "sent", "tooMany", "tooFast", "tooManyAll",
             "cantReach", "blocked", "whoAuto", "personAuto", "botAuto", "privacy", "newer", "othersChats", "flowEnd")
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
    r"(String\(localized:\s*|defaultValue:\s*|LocalizedString(Key|Resource)\(\s*|\b(Text|Label|Button|Toggle|Section|Menu|Link|"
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
    return [k for k, _ in hb.state_rule_rows()]


def control_name(cell):
    return hb.state_control_name(cell)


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


# --- rule 6: the code's controls --------------------------------------------------------------

CONTROL_CALL = re.compile(
    r'(?<![A-Za-z.])(?:UIAction\(title:|UIMenu\(title:|Button\(|Toggle\(|Label\(|navigationTitle\(|SideActionRow\([^)]*?title:)'
    r'\s*(?:String\(localized:\s*)?"((?:[^"\\]|\\.)*)"')
COVERAGE_CODE = os.path.join(HELP, "coverage-code.tsv")
COVERAGE_IGNORE = os.path.join(HELP, "coverage-ignore.txt")
STATUSES = ("covered", "partial", "gap", "none")


def code_controls():
    """[(name, "Module/File.swift:line")] for every control the app's Swift makes with a literal
    name, outside #if DEBUG blocks and interpolated names."""
    out = []
    base = os.path.join(ROOT, "Packages", "PlainKit", "Sources")
    for dirpath, _, files in os.walk(base):
        for f in sorted(files):
            if not f.endswith(".swift"):
                continue
            path = os.path.join(dirpath, f)
            stack = []  # per open #if: [is DEBUG-only now, the condition was !DEBUG]
            for n, line in enumerate(open(path, encoding="utf-8"), 1):
                t = line.strip()
                if t.startswith("#if"):
                    negated = "!DEBUG" in t
                    stack.append([("DEBUG" in t and not negated), negated])
                    continue
                if t.startswith(("#else", "#elseif")) and stack:
                    stack[-1][0] = stack[-1][1]  # #if DEBUG's else is not Debug; #if !DEBUG's is
                    continue
                if t.startswith("#endif") and stack:
                    stack.pop()
                    continue
                if any(debug for debug, _ in stack) or t.startswith("//"):
                    continue
                for m in CONTROL_CALL.finditer(line):
                    name = m.group(1)
                    if "\\(" in name or not ui_like(name):
                        continue
                    out.append((name, os.path.relpath(path, base) + f":{n}"))
    return out


def coverage_rows(path=COVERAGE_CODE):
    """The rows of coverage-code.tsv: (line, area, control, [names], where, branch, article, status, note)."""
    rows, problems = [], []
    if not os.path.exists(path):
        return rows, ["rule 6: docs/help/coverage-code.tsv is missing"]
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        if n == 1 or not line.strip() or line.startswith("#"):
            continue
        cells = line.rstrip("\n").split("\t")
        if len(cells) < 8:
            problems.append(f"rule 6: coverage-code.tsv:{n}: needs 8 columns, has {len(cells)}")
            continue
        area, control, names, where, branch, article, status, note = (c.strip() for c in cells[:8])
        if status not in STATUSES:
            problems.append(f"rule 6: coverage-code.tsv:{n}: status {status!r} is not one of {', '.join(STATUSES)}")
        if status == "none" and not note:
            problems.append(f"rule 6: coverage-code.tsv:{n}: status none needs a reason in the note")
        rows.append((n, area, control, [x.strip() for x in names.split("|") if x.strip()], where, branch, article, status, note))
    return rows, problems


def ignored_names(path=COVERAGE_IGNORE):
    out = set()
    if os.path.exists(path):
        for line in open(path, encoding="utf-8"):
            name = line.split("#", 1)[0].strip()
            if name:
                out.add(name)
    return out


def code_text():
    """Every non-comment line of the app's Swift and the Plain Team bot's Go, for "is this name
    still in the code" (a name may sit in a tuple, a wording constant or the bot's reply)."""
    lines = []
    for base, ext in ((os.path.join(ROOT, "Packages", "PlainKit", "Sources"), ".swift"),
                      (os.path.join(ROOT, "tools", "plain-friends"), ".go")):
        for dirpath, _, files in os.walk(base):
            for f in files:
                if f.endswith(ext) and not f.endswith("_test.go"):
                    for line in open(os.path.join(dirpath, f), encoding="utf-8"):
                        t = line.strip()
                        if not t.startswith("//"):
                            lines.append(t)
    return "\n".join(lines)


def in_code(name, text):
    name = name.rstrip("…").strip()
    return bool(name) and name in text


def code_coverage(arts, rows_path=COVERAGE_CODE, ignore_path=COVERAGE_IGNORE, controls=None,
                  text_of_code=None, texts=None):
    """Rule 6. The keyword arguments let --self-test run it on made-up rows, controls and code."""
    rows, problems = coverage_rows(rows_path)
    text_of_code = code_text() if text_of_code is None else text_of_code
    text = {a["id"]: hb_text(a) for a in arts} if texts is None else texts
    named = set()
    for row in rows:
        named.update(row[3])
    ignore = ignored_names(ignore_path)
    controls = code_controls() if controls is None else controls
    for name in sorted(ignore - {c for c, _ in controls} - {c.rstrip("…").strip() for c, _ in controls}):
        problems.append(f"rule 6: coverage-ignore.txt lists {name!r}, which no control has any more: remove it")
    for name, where in controls:
        if not any(c in named or c in ignore for c in (name, name.rstrip("…").strip())):
            problems.append(f"rule 6: new control {name!r} ({where}) is not in docs/help/coverage-code.tsv: "
                            f"add a row with the article that explains it (or the name to coverage-ignore.txt with why)")
    # A lane's rows count once all of that lane's names are in the code: it has merged.
    lane_names = {}
    for row in rows:
        if row[5] != "dev":
            lane_names.setdefault(row[5], []).extend(x for x in row[3] if not x.startswith("("))
    landed_lanes = {b for b, ns in lane_names.items() if ns and all(in_code(x, text_of_code) for x in ns)}
    for n, area, control, names, where, branch, article, status, note in rows:
        concrete = [x for x in names if not x.startswith("(")]
        if branch != "dev" and branch not in landed_lanes:
            continue
        label = f"{area} › {control}"
        if branch == "dev" and concrete and not any(in_code(x, text_of_code) for x in concrete):
            problems.append(f"rule 6: coverage-code.tsv:{n}: {label}: none of {concrete} is in the app any more: "
                            f"update the row and its article {article or '(none)'}")
        if status == "gap":
            problems.append(f"rule 6: {label} ({', '.join(names)}; {where}) has no article: write or extend one in "
                            f"docs/help, then set its id and covered in coverage-code.tsv:{n}")
        if status in ("covered", "partial"):
            if article not in text:
                problems.append(f"rule 6: coverage-code.tsv:{n}: {label}: article {article!r} does not exist")
            elif concrete and not any(x.rstrip("…") in text[article] for x in concrete):
                problems.append(f"rule 6: {article}.md does not name {label} ({' or '.join(concrete)}): "
                                f"add it, or fix coverage-code.tsv:{n}")
    return problems


MAP_DOES_MAX, MAP_SHOWS_MAX = 90, 200


def map_problems(rows_path=COVERAGE_CODE, map_path=None, stamps=None, text_of_code=None):
    """Rule 6 for the app map, and rule 9: every dev coverage row (and a merged lane's) has a map
    line with does and shows; every name of the row is on one of its lines; every map line names a
    coverage row and only its names; and every state-rules row a line names still has the stamp it
    was checked at. The keyword arguments let --self-test run it on made-up files."""
    problems = []
    map_path = map_path or hb.MAP
    stamps = hb.state_stamps() if stamps is None else stamps
    try:
        lines = hb.map_lines(map_path, known=stamps)
    except hb.HelpError as e:
        return [f"rule 6: {e}"]
    if not os.path.exists(map_path):
        return ["rule 6: docs/help/map.tsv is missing"]
    cov = hb.coverage_index(rows_path)
    text_of_code = code_text() if text_of_code is None else text_of_code
    lane_names = {}
    for c in cov.values():
        if c["branch"] != "dev":
            lane_names.setdefault(c["branch"], []).extend(x for x in c["names"] if not x.startswith("("))
    landed = {b for b, ns in lane_names.items() if ns and all(in_code(x, text_of_code) for x in ns)}
    by_row = {}
    for ln in lines:
        where = f"map.tsv:{ln['n']}"
        c = cov.get(ln["row"])
        if c is None:
            problems.append(f"rule 6: {where}: {ln['row']!r} is not an `Area › Control` row of coverage-code.tsv")
            continue
        by_row.setdefault(ln["row"], []).append(ln)
        for x in ln["names"]:
            if x not in c["names"]:
                problems.append(f"rule 6: {where}: {x!r} is not one of the names of {ln['row']} ({' | '.join(c['names'])})")
        for col, most in (("does", MAP_DOES_MAX), ("shows", MAP_SHOWS_MAX)):
            if not ln[col]:
                problems.append(f"rule 6: {where}: {ln['row']} needs {col}: what it does, and when it shows and hides")
            elif len(ln[col]) > most:
                problems.append(f"rule 6: {where}: {col} has {len(ln[col])} characters, max {most}")
        # 9. the stamp
        for key, stamp in ln["rules"]:
            if key not in stamps:
                problems.append(f"rule 9: {where}: state-rules.md no longer has {key!r}; check map row {ln['row']} "
                                f"against state-rules.md and fix its rules, then scripts/help-build.sh --restamp '{ln['row']}'")
            elif stamp != stamps[key]:
                how = "has no stamp" if stamp is None else "changed"
                problems.append(f"rule 9: state-rules › {key} {how}; check map row {ln['row']} (map.tsv:{ln['n']}), "
                                f"then scripts/help-build.sh --restamp '{ln['row']}'")
    for key, c in cov.items():
        if c["branch"] != "dev" and c["branch"] not in landed:
            continue
        mine = by_row.get(key, [])
        if not mine:
            problems.append(f"rule 6: {key} (coverage-code.tsv:{c['n']}) has no app map line: add it to docs/help/map.tsv "
                            f"with what it does and when it shows")
            continue
        if len(mine) > 1 and any(not ln["names"] for ln in mine):
            problems.append(f"rule 6: {key} is split over {len(mine)} map lines, so each line names its own names")
        named = {x for ln in mine for x in ln["names"]}
        if all(ln["names"] for ln in mine):
            for x in c["names"]:
                if x not in named:
                    problems.append(f"rule 6: {key}: name {x!r} is on no map line")
    return problems


def release_problems(ids, known_name, arts, deny=(), folder=None):
    """Rule 7 on the release notes in `folder` (docs/help/releases)."""
    folder = folder or hb.RELEASES
    try:
        files = hb.note_files(folder)
    except hb.HelpError as e:
        return [f"rule 7: {e}"]
    problems, shipped = [], {}
    if not any(b == 0 for b, _ in files):
        problems.append("rule 7: docs/help/releases/next.md is missing")
    for build, path in files:
        where = "releases/" + os.path.basename(path)
        meta, lines, found = hb.read_note(open(path, encoding="utf-8").read(), where)
        problems += [f"rule 7: {p}" for p in found]
        if build and "cut" not in meta and not hb.SCALE.match(str(build)):
            problems.append(f"rule 7: {where}: build {build} is not a yyMMddHHmm number, so it needs cut: <yyMMddHHmm>")
        if build:
            shipped[build] = {x["article"] for x in lines}
        for x in lines:
            w = f"{where}:{x['n']}"
            if x["length"] > hb.LINE_MAX:
                problems.append(f"rule 7: {w}: {x['length']} characters, max {hb.LINE_MAX}")
            if x["article"] not in ids and x["kind"] != "Removed":
                problems.append(f"rule 7: {w}: article {x['article']} does not exist (only a Removed line may name a gone one)")
            for cands, how in quoted_names(x["text"]):
                if how == "bold" and x["kind"] == "Removed":
                    continue
                if not cands or not cands[-1]:
                    problems.append(f"rule 7: {w}: an empty step in a › path")
                elif not any(known_name(c) for c in cands):
                    problems.append(f"rule 7: {w}: {how} {cands[-1]!r} is not a string the app has")
            for rx in deny:
                m = rx.search(x["text"])
                if m:
                    problems.append(f"rule 7: {w}: {m.group(0)!r} (deny.txt: {rx.pattern})")
    for a in arts:
        if a["since"] in shipped and a["id"] not in shipped[a["since"]]:
            problems.append(f"rule 7: releases/{a['since']}.md: {a['id']}.md is new in build {a['since']} "
                            f"(its since), but that build's note does not name it")
    return problems


def hb_text(a):
    """An article's English text, as written (title, answer and body)."""
    path = os.path.join(HELP, a["id"] + ".md")
    return open(path, encoding="utf-8").read().split("<!-- es -->", 1)[0]


CONTEXT_MAX, ASK_MAX, ASKS_MAX = 120, 100, {"en": 10, "es": 8}


def context_asks_problems(a, shown_checks=None):
    """The optional `context` line and `asks` questions of one article."""
    out, where = [], f"{a['id']}.md"
    for lang in ("en", "es"):
        c = a.get("context", {}).get(lang, "")
        if "context" in a and not c:
            out.append(f"{where}: context has no {lang} line")
        if len(c) > CONTEXT_MAX:
            out.append(f"{where}: context ({lang}) has {len(c)} characters, max {CONTEXT_MAX}")
        asks = a.get("asks", {}).get(lang, [])
        if len(asks) > ASKS_MAX[lang]:
            out.append(f"{where}: {len(asks)} {lang} asks, max {ASKS_MAX[lang]}")
        for q in asks:
            if len(q) > ASK_MAX:
                out.append(f"{where}: ask {q!r} has {len(q)} characters, max {ASK_MAX}")
        if shown_checks:
            for t in ([c] if c else []) + asks:
                shown_checks(f"{where} ({lang} context/asks)", t)
    return out


def flow_problems(arts, map_rows=None):
    """Rule 10 on every article: a flow's steps and ends, and no marks outside flows. map_rows:
    {row: [shows, ...]} of map.tsv (default: the file)."""
    if map_rows is None:
        map_rows = {}
        try:
            for ln in hb.map_lines():
                map_rows.setdefault(ln["row"], []).append(ln["shows"])
        except hb.HelpError:
            pass
    by_id = {a["id"]: a for a in arts}
    out = []
    for a in arts:
        where = f"rule 10: {a['id']}.md"
        if a["kind"] != "fix":
            for lang in ("en", "es"):
                if hb.FLOW_MARK.search(a["body"][lang]):
                    out.append(f"{where} ({lang}): [design], [likely] and [bug] belong only in a flow (kind fix)")
            continue
        raw = a.get("_flow", {}).get("raw", {})
        steps = {}
        for lang in ("en", "es"):
            got, problems = hb.flow_steps(raw.get(lang, []), lang)
            out += [f"{where} {p}" for p in problems]
            steps[lang] = got
        en, es = steps["en"], steps["es"]
        if not en:
            out.append(f"{where}: a flow needs numbered steps after its answer")
            continue
        if [x["n"] for x in en] != list(range(1, len(en) + 1)):
            out.append(f"{where}: steps are numbered 1, 2, ... in order")
        if len(en) > hb.FLOW_MAX_STEPS:
            out.append(f"{where}: {len(en)} steps, max {hb.FLOW_MAX_STEPS}")
        shape = lambda xs: [(x["n"], x["marks"], x["gotos"]) for x in xs]
        if shape(es) != shape(en):
            out.append(f"{where}: the Spanish steps differ from the English (numbers, ends or gotos): "
                       "each step keeps its marks and its 'pasa al N' for 'go to N'")
        reached = {1}
        for x in en:
            if not x["marks"] and not x["gotos"]:
                out.append(f"{where}: step {x['n']} neither ends nor goes on")
            for g in x["gotos"]:
                if g <= x["n"] or g > len(en):
                    out.append(f"{where}: step {x['n']} goes to {g}, which is not a later step")
                reached.add(g)
            for mark, ref in x["marks"]:
                if mark != "design" and ref:
                    out.append(f"{where}: step {x['n']}: [{mark}] takes no reference")
                if mark != "design":
                    continue
                if not ref:
                    out.append(f"{where}: step {x['n']}: [design] needs a reference: [design: <map row>] or [design: <article>]")
                elif "›" in ref:
                    shows = map_rows.get(ref)
                    if shows is None:
                        out.append(f"{where}: step {x['n']}: [design: {ref}] is not a map.tsv row")
                    elif not any("by design" in sh for sh in shows):
                        out.append(f"{where}: step {x['n']}: map row {ref} has no by-design hide")
                elif ref not in by_id:
                    out.append(f"{where}: step {x['n']}: [design: {ref}] is not an article")
                elif by_id[ref]["kind"] == "fix":
                    out.append(f"{where}: step {x['n']}: [design: {ref}] names another flow, not how Plain works")
        for x in en:
            if x["n"] not in reached:
                out.append(f"{where}: step {x['n']} is never reached")
        if not any(m == "bug" for x in en for m, _ in x["marks"]):
            out.append(f"{where}: a flow ends in [bug] somewhere, so a real bug always reaches the team")
    return out


def self_test():
    """Rules 6, 7 and 9 on made-up rows, notes and map lines: each case must give (or not give) the problem it names."""
    import tempfile
    head = "area\tcontrol\tnames\twhere\tbranch\tarticle\tstatus\tnote\n"
    code = "Button(\"Pin\")\nButton(\"Mute\")\nButton(\"Lane Thing\")"
    controls = [("Pin", "A.swift:1"), ("Mute", "A.swift:2")]
    texts = {"chats": "Swipe a chat and tap Pin."}
    cases = [
        ("a dev gap row fails, naming the control and what to do",
         "Chats\tPin a chat\tPin\tchat list\tdev\t\tgap\t\nChats\tMute\tMute\tx\tdev\t\tnone\twhy\n",
         "", "Chats › Pin a chat (Pin; chat list) has no article: write or extend one"),
        ("a covered row passes",
         "Chats\tPin a chat\tPin\tchat list\tdev\tchats\tcovered\t\nChats\tMute\tMute\tx\tdev\t\tnone\twhy\n",
         "", None),
        ("a new control with no row fails, naming it and its file",
         "Chats\tPin a chat\tPin\tchat list\tdev\tchats\tcovered\t\n",
         "", "new control 'Mute' (A.swift:2) is not in docs/help/coverage-code.tsv"),
        ("an ignored control passes",
         "Chats\tPin a chat\tPin\tchat list\tdev\tchats\tcovered\t\n",
         "Mute  # why\n", None),
        ("an ignore entry no control has fails",
         "Chats\tPin a chat\tPin\tchat list\tdev\tchats\tcovered\t\nChats\tMute\tMute\tx\tdev\t\tnone\twhy\n",
         "Gone  # why\n", "coverage-ignore.txt lists 'Gone'"),
        ("an article that does not name its control fails",
         "Chats\tMute a chat\tMute\tchat list\tdev\tchats\tcovered\t\nChats\tPin\tPin\tx\tdev\tchats\tcovered\t\n",
         "", "chats.md does not name Chats › Mute a chat (Mute)"),
        ("a dev row whose names left the code fails",
         "Chats\tPin a chat\tPin\tx\tdev\tchats\tcovered\t\nChats\tMute\tMute\tx\tdev\t\tnone\twhy\nChats\tOld\tArchive Chat\tx\tdev\tchats\tcovered\t\n",
         "", "none of ['Archive Chat'] is in the app any more"),
        ("a lane's gap row waits while its names are not in the code",
         "Chats\tPin a chat\tPin\tx\tdev\tchats\tcovered\t\nChats\tMute\tMute\tx\tdev\t\tnone\twhy\nChats\tSoon\tNot Yet Here\tx\tsome-lane\t\tgap\t\n",
         "", None),
        ("a lane's gap row fails once its names are in the code",
         "Chats\tPin a chat\tPin\tx\tdev\tchats\tcovered\t\nChats\tMute\tMute\tx\tdev\t\tnone\twhy\nChats\tLanded\tLane Thing\tx\tsome-lane\t\tgap\t\n",
         "", "Chats › Landed (Lane Thing; x) has no article"),
        ("a bad status fails",
         "Chats\tPin a chat\tPin\tx\tdev\tchats\tdone\t\nChats\tMute\tMute\tx\tdev\t\tnone\twhy\n",
         "", "status 'done' is not one of"),
    ]
    failed = 0
    # Rule 7 on made-up notes: (name, {file: text}, articles' (id, since), the problem or None).
    head7 = "---\nversion: 1.3\n---\n"
    arts7 = [("chats", 2612010000), ("search-engine", 2612050000)]
    known7 = {"Settings", "Search Engine", "Chats"}.__contains__
    cases7 = [
        ("good notes pass",
         {"next.md": head7 + "- New chats: Pin a chat.\n", "2612050000.md": head7 + "- Changed search-engine: Settings › Search Engine.\n"},
         None),
        ("a kind not in the list fails", {"next.md": head7 + "- Added chats: Pin a chat.\n"}, "kind 'Added' must be one of"),
        ("a line without an id fails", {"next.md": head7 + "- New: Pin a chat.\n"}, "a line is `- New|Changed|Removed|Fixed"),
        ("a line over 160 characters fails", {"next.md": head7 + "- New chats: " + "x" * 150 + "\n"}, "characters, max 160"),
        ("an article that does not exist fails", {"next.md": head7 + "- New gone-thing: It's here.\n"}, "article gone-thing does not exist"),
        ("a Removed line may name a gone article", {"next.md": head7 + "- Removed gone-thing: **Gone Thing** left; use Settings › Search Engine.\n"}, None),
        ("a control name the app lacks fails", {"next.md": head7 + "- New chats: Settings › Secret Panel.\n"}, "path 'Secret Panel' is not a string the app has"),
        ("a Removed line's replacement is still checked", {"next.md": head7 + "- Removed gone-thing: Use Settings › Old Place.\n"}, "path 'Old Place'"),
        ("a deny-listed word fails", {"next.md": head7 + "- New chats: Pin a chat, coming soon.\n"}, "deny.txt"),
        ("a shipped build whose new article is not named fails",
         {"next.md": head7, "2612050000.md": head7 + "- New chats: Pin a chat.\n"}, "search-engine.md is new in build 2612050000"),
        ("a note for a build off the yyMMddHHmm scale needs cut",
         {"next.md": head7, "15.md": head7 + "- New chats: Pin a chat.\n"}, "needs cut"),
        ("no next.md fails", {"2612050000.md": head7 + "- Changed search-engine: Settings › Search Engine.\n"}, "next.md is missing"),
    ]
    with tempfile.TemporaryDirectory() as d:
        for name, files, want in cases7:
            nd = os.path.join(d, "n" + str(cases7.index((name, files, want))))
            os.makedirs(nd)
            for fn, text in files.items():
                open(os.path.join(nd, fn), "w", encoding="utf-8").write(text)
            got = release_problems({a for a, _ in arts7}, known7, [{"id": a, "since": s} for a, s in arts7],
                                   deny=[re.compile(r"(?i)coming soon")], folder=nd)
            ok = (not got) if want is None else any(want in g for g in got)
            if not ok:
                failed += 1
                print(f"help lint self-test: FAIL {name}: got {got}", file=sys.stderr)
    cases_all = len(cases) + len(cases7)
    with tempfile.TemporaryDirectory() as d:
        for name, rows, ignore, want in cases:
            rp, ip = os.path.join(d, "rows.tsv"), os.path.join(d, "ignore.txt")
            open(rp, "w", encoding="utf-8").write(head + rows)
            open(ip, "w", encoding="utf-8").write(ignore)
            got = code_coverage([], rows_path=rp, ignore_path=ip, controls=controls, text_of_code=code, texts=texts)
            ok = (not got) if want is None else any(want in g for g in got)
            if not ok:
                failed += 1
                print(f"help lint self-test: FAIL {name}: got {got}", file=sys.stderr)
    long_a = {"id": "x", "context": {"en": "c" * 121, "es": "ok"},
              "asks": {"en": ["q"] * 11 + ["q" * 101], "es": ["q"] * 9}}
    got = context_asks_problems(long_a)
    for want in ("context (en) has 121", "12 en asks, max 10", "has 101 characters", "9 es asks, max 8"):
        if not any(want in g for g in got):
            failed += 1
            print(f"help lint self-test: FAIL context/asks {want!r}: got {got}", file=sys.stderr)
    if context_asks_problems({"id": "x", "context": {"en": "a", "es": "b"}, "asks": {"en": ["q"], "es": ["q"]}}):
        failed += 1
        print("help lint self-test: FAIL a good context/asks gave problems", file=sys.stderr)
    cases_all += 2
    # Rules 6 (the map) and 9 on made-up coverage rows, map lines and state-rules stamps.
    rows9 = ("Chats\tPin a chat\tPin\tx\tdev\tchats\tcovered\t\n"
             "Chats\tClose all\t(Close All N Tabs) | (Close All N Private Tabs)\tx\tdev\tchats\tcovered\t\n")
    mhead = "row\tnames\tdoes\tshows\trules\n"
    good = ("Chats › Pin a chat\t\tkeeps a chat on top\talways, on a chat\tChats | Pin#aaaaaaaa\n"
            "Chats › Close all\t(Close All N Tabs)\tcloses every tab\tin a regular tab\t\n"
            "Chats › Close all\t(Close All N Private Tabs)\tcloses every private tab\tin a private tab\t\n")
    stamps9 = {"Chats | Pin": "aaaaaaaa"}
    cases9 = [
        ("a full, stamped map passes", good, stamps9, None),
        ("a changed state-rules row fails, naming the row and the restamp",
         good, {"Chats | Pin": "bbbbbbbb"}, "state-rules › Chats | Pin changed; check map row Chats › Pin a chat"),
        ("a gone state-rules row fails", good, {}, "state-rules.md no longer has 'Chats | Pin'"),
        ("an unstamped rule fails", good.replace("#aaaaaaaa", ""), stamps9, "has no stamp"),
        ("a coverage row with no map line fails", good.split("\n", 1)[1], stamps9, "Chats › Pin a chat (coverage-code.tsv:2) has no app map line"),
        ("a map line without shows fails", good.replace("always, on a chat", ""), stamps9, "needs shows"),
        ("a split row must name each line's names", good.replace("(Close All N Private Tabs)\tcloses", "\tcloses"), stamps9, "is split over 2 map lines"),
        ("a name on no line fails", good.rsplit("Chats › Close all", 1)[0], stamps9, "name '(Close All N Private Tabs)' is on no map line"),
        ("a map line for no coverage row fails", good + "Chats › Gone\t\tx\ty\t\n", stamps9, "'Chats › Gone' is not an `Area › Control` row"),
        ("a name the row does not have fails", good.replace("\t\tkeeps", "\tMute\tkeeps"), stamps9, "'Mute' is not one of the names"),
    ]
    with tempfile.TemporaryDirectory() as d:
        rp, mp = os.path.join(d, "rows.tsv"), os.path.join(d, "map.tsv")
        open(rp, "w", encoding="utf-8").write(head + rows9)
        for name, lines9, st, want in cases9:
            open(mp, "w", encoding="utf-8").write(mhead + lines9)
            got = map_problems(rows_path=rp, map_path=mp, stamps=st, text_of_code=code)
            ok = (not got) if want is None else any(want in g for g in got)
            if not ok:
                failed += 1
                print(f"help lint self-test: FAIL {name}: got {got}", file=sys.stderr)
    cases_all += len(cases9)
    # Rule 10 on made-up flows: (name, English steps, Spanish steps, the problem or None).
    maprows10 = {"Bar › Glyph": ["never in a private tab (by design)"], "Bar › Plain": ["always"]}
    ok_en = ["1. Private tab? Yes: never there [design: Bar › Glyph]. No: go to 2.", "2. Other sites? No: the connection [likely]. Yes: send it [bug]."]
    ok_es = ["1. ¿Privada? Sí: nunca ahí [design: Bar › Glyph]. No: pasa al 2.", "2. ¿Otros? No: la conexión [likely]. Sí: mándalo [bug]."]
    cases10 = [
        ("a good flow passes", ok_en, ok_es, None),
        ("five steps fail", ok_en[:1] + [f"{n}. X? No: go to {n + 1}." for n in range(2, 5)] + ["5. Y? No: send it [bug]."],
         ok_es[:1] + [f"{n}. X? No: pasa al {n + 1}." for n in range(2, 5)] + ["5. Y? No: mándalo [bug]."], "5 steps, max 4"),
        ("no [bug] end fails", ok_en[:1] + ["2. Other sites? No: the connection [likely]."],
         ok_es[:1] + ["2. ¿Otros? No: la conexión [likely]."], "ends in [bug] somewhere"),
        ("a Spanish step with another end fails", ok_en, ok_es[:1] + ["2. ¿Otros? No: la conexión [likely]. Sí: mándalo [likely]."], "Spanish steps differ"),
        ("a design end on a row with no by-design hide fails", [ok_en[0].replace("Bar › Glyph", "Bar › Plain"), ok_en[1]],
         [ok_es[0].replace("Bar › Glyph", "Bar › Plain"), ok_es[1]], "has no by-design hide"),
        ("a design end on no row fails", [ok_en[0].replace("Bar › Glyph", "Bar › Gone"), ok_en[1]],
         [ok_es[0].replace("Bar › Glyph", "Bar › Gone"), ok_es[1]], "is not a map.tsv row"),
        ("a design end without a reference fails", [ok_en[0].replace(": Bar › Glyph", ""), ok_en[1]],
         [ok_es[0].replace(": Bar › Glyph", ""), ok_es[1]], "[design] needs a reference"),
        ("a goto back fails", [ok_en[0], ok_en[1].replace("send it [bug]", "go to 1 [bug]")],
         [ok_es[0], ok_es[1].replace("mándalo [bug]", "pasa al 1 [bug]")], "goes to 1, which is not a later step"),
        ("an unreached step fails", [ok_en[0].replace("go to 2", "send it [bug]"), ok_en[1]],
         [ok_es[0].replace("pasa al 2", "mándalo [bug]"), ok_es[1]], "step 2 is never reached"),
    ]
    for name, en10, es10, want in cases10:
        art = {"id": "f", "kind": "fix", "body": {"en": "", "es": ""}, "_flow": {"raw": {"en": ["Intro."] + en10, "es": ["Intro."] + es10}}}
        got = flow_problems([art], map_rows=maprows10)
        ok = (not got) if want is None else any(want in g for g in got)
        if not ok:
            failed += 1
            print(f"help lint self-test: FAIL {name}: got {got}", file=sys.stderr)
    marked = {"id": "h", "kind": "howto", "body": {"en": "Tap it [bug].", "es": "Tócalo."}}
    if not any("belong only in a flow" in g for g in flow_problems([marked], map_rows=maprows10)):
        failed += 1
        print("help lint self-test: FAIL a mark outside a flow passed", file=sys.stderr)
    cases_all += len(cases10) + 1
    print(f"help lint self-test: {cases_all - failed}/{cases_all} pass")
    return 1 if failed else 0


def main():
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    problems = []
    try:
        arts = hb.articles()
        bundle = hb.bundle(0)
    except hb.HelpError as e:
        print(f"help lint: {e}", file=sys.stderr)
        return 1
    if hb.main(["check"]) != 0:
        problems.append("the bundle or help-dev.json is stale: run scripts/help-build.sh and commit both")
    ids = {a["id"] for a in arts}
    catalog = [pid for pid, _ in hb.catalog()]
    pieces, system = app_strings()
    words_in_app = {w for p in pieces | system for w in re.findall(r"[A-Za-z]+", p)}
    cov_places, cov_controls, cov_problems = coverage()
    problems += cov_problems
    problems += code_coverage(arts)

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

    # 8. The Swift parity golden file is as new as the help: made from this bundle, these eval rows
    # and this script (scripts/help-eval.py --dump). Re-dump only after checking that Swift and the
    # script agree and that every changed decision is a good answer (BrowserCoreTests).
    try:
        with open(he.GOLDEN_INPUTS, encoding="utf-8") as f:
            recorded = f.read().strip()
        current = he.inputs_hash()
    except OSError:
        recorded, current = "", "missing"
    if recorded != current:
        problems.append(
            "rule 8: Packages/PlainKit/Tests/BrowserCoreTests/Fixtures/help-eval-decisions.json is older than the help "
            "(the help bundle, docs/research/team-friend-eval.jsonl or scripts/help-eval.py changed since it was made): "
            "run python3 -I scripts/help-eval.py --dump Packages/PlainKit/Tests/BrowserCoreTests/Fixtures/help-eval-decisions.json, "
            "read every changed decision, and run BrowserCoreTests (HelpEvalParityTests)")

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
        problems += context_asks_problems(a, shown_checks)

    # lines and phrases
    for lang in ("en", "es"):
        for k in LINE_KEYS:
            if not bundle["lines"].get(lang, {}).get(k):
                problems.append(f"lines.json: {lang}.{k} is missing")
        ph = bundle["phrases"].get(lang, {})
        for k in ("safety", "passOn", "problem", "everyday"):
            if not ph.get(k):
                problems.append(f"phrases.json: {lang}.{k} is missing")
        for g in ("thanks", "hello", "who", "person", "bot", "privacy", "rough"):
            if not ph.get("smalltalk", {}).get(g):
                problems.append(f"phrases.json: {lang}.smalltalk.{g} is missing")
    safety = he.phrase_list(bundle["phrases"], "safety")
    for lang in ("en", "es"):
        for s in bundle["phrases"][lang].get("everyday", []):
            hit = he.first_phrase(he.fold(s), safety)
            if hit:
                problems.append(f"phrases.json: everyday {s!r} sets off safety ({hit!r})")

    # 6 and 9. the app map; 3 and 4 on its words (the bot reads them, and may repeat them)
    problems += map_problems()
    try:
        map_lines = hb.map_lines()
    except hb.HelpError:
        map_lines = []
    cov_rows = hb.coverage_index()
    for ln in map_lines:
        shown_checks(f"map.tsv:{ln['n']} (does, shows)", ln["does"] + ". " + ln["shows"] + ".")
        c = cov_rows.get(ln["row"])
        if c:
            for rx in deny:
                m = rx.search(c["where"])
                if m:
                    problems.append(f"rule 4: coverage-code.tsv:{c['n']} where: {m.group(0)!r} (deny.txt: {rx.pattern})")

    # 10. troubleshooting flows
    problems += flow_problems(arts)

    # 7. release notes
    problems += release_problems(ids, lambda c: known(c, pieces, system), arts, deny=deny)

    for p in problems:
        print(f"help lint: {p}", file=sys.stderr)
    if problems:
        print(f"help lint: {len(problems)} problems", file=sys.stderr)
        return 1
    notes = sum(1 for b, _ in hb.note_files() if b)
    print(f"help lint: ok ({len(arts)} articles, {notes} shipped release notes and next.md)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
