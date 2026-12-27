#!/usr/bin/env python3
"""Compiles docs/help into the help bundle (docs/research/team-friend-design.md §5, §18).

Run through scripts/help-build.sh, which explains the modes. Also loaded by scripts/help-lint.py
(by path: python3 -I puts no script folder on sys.path).

An article is docs/help/<id>.md:

    ---
    title: Dark or light websites
    title_es: Páginas oscuras o claras        # the Spanish title (the "which" question names it)
    keys: { en: [dark mode, night mode], es: [modo oscuro] }
    place: page.appearance                # a HelpPlace id, or none
    kind: howto                           # howto | absent | problem | privacy | about | fix
    since: 2612091530                     # the first build that has it
    changed: { 2612110900: "Off is also in Site Settings" }   # or {}
    ---
    The answer: the first paragraph, at most 300 characters.

    The rest of the article. The whole English text is at most 1,200 characters.
    <!-- es -->
    La respuesta en español, con los nombres de los controles en inglés, como en la pantalla.

The bundle (§18, extended with `changed`, `phrases` and `lines`):
    {"build": n, "articles": [{id, title, titles{en,es}, keys{en,es}, context{en,es}?, asks{en[],es[]}?, place|null, kind, since,
     answer{en,es}, body{en,es}, changed[{build, note}]}], "places": [ids], "phrases": {...},
     "lines": {...}}

`changed` notes say what changed; an article keeps only its current wording, so a build older than
a change cannot get the older words back: compiling for such a build fails (write the new wording
as its own article with its own `since` instead).

Release notes (docs/help/releases, team-assistant-next.md §1) go only into the bot's copies, never
into the app's bundle: `next.md` (the lines no TestFlight build has yet) and `<build>.md` (the
note of a shipped build, renamed from next.md at the cut):

    ---
    version: 1.3
    cut: 2612101308                       # when the cut renamed it (yyMMddHHmm); orders the notes
    ---
    - New plain-team: Plain Team is a chat in Messages that answers questions about Plain.

The bot's copy adds `"releases": [{build, order, version, lines: [{kind, article, text}]}]`, oldest
first: help-<n>.json the notes of builds up to n, help-dev.json every note and next.md as build 0
("unreleased", last). `order` is the note's `cut`, else its build: Xcode Cloud numbers its builds
with its own counter, which is not on the yyMMddHHmm scale.
"""
import hashlib
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HELP_DIR = os.path.join(ROOT, "docs", "help")
CATALOG = os.path.join(ROOT, "Packages", "PlainKit", "Sources", "BrowserCore", "HelpPlace.swift")
BUNDLE = os.path.join(ROOT, "Packages", "PlainKit", "Sources", "FeatureUI", "Resources", "help.json")
BOT_DIR = os.path.join(ROOT, "tools", "plain-friends", "help")
RELEASES = os.path.join(HELP_DIR, "releases")
NEXT = "next.md"
LINE_KINDS = ("New", "Changed", "Removed", "Fixed")
LINE_MAX = 160
KINDS = ("howto", "absent", "problem", "privacy", "about", "fix")
FLOW_MAX_STEPS = 4
LANGS = ("en", "es")
ES_MARK = "<!-- es -->"


class HelpError(Exception):
    pass


def catalog():
    """[(id, since)] in HelpPlace.swift's order. Every place has the catalog's `since` today."""
    text = open(CATALOG, encoding="utf-8").read()
    ids = re.findall(r'^\s*case\s+\w+\s*=\s*"([^"]+)"', text, re.M)
    m = re.search(r"static let catalogSince\s*=\s*(\d+)", text)
    if not ids or not m:
        raise HelpError(f"{CATALOG}: no place ids or no catalogSince")
    return [(i, int(m.group(1))) for i in ids]


def _list(text, where):
    text = text.strip()
    if not (text.startswith("[") and text.endswith("]")):
        raise HelpError(f"{where}: expected [a, b, ...], got {text!r}")
    items = [x.strip() for x in text[1:-1].split(",")]
    return [x for x in items if x]


def _keys(value, where):
    """{ en: [a, b], es: [c] } -> {"en": [...], "es": [...]}"""
    v = value.strip()
    if not (v.startswith("{") and v.endswith("}")):
        raise HelpError(f"{where}: keys must be {{ en: [...], es: [...] }}")
    out = {}
    for m in re.finditer(r"(\w+)\s*:\s*(\[[^\]]*\])", v[1:-1]):
        out[m.group(1)] = _list(m.group(2), where)
    if set(out) != set(LANGS):
        raise HelpError(f"{where}: keys need en and es")
    return out


def _quoted(value, where, name, many):
    """{ en: "a", es: "b" } (many: { en: ["a", "b"], es: [...] }) -> {"en": ..., "es": ...}"""
    v = value.strip()
    if not (v.startswith("{") and v.endswith("}")):
        raise HelpError(f"{where}: {name} must be {{ en: ..., es: ... }}")
    s = r'"(?:[^"\\]|\\.)*"'
    pat = rf"\s*(en|es)\s*:\s*(\[\s*(?:{s}\s*,?\s*)*\]|{s})\s*,?"
    body, pos, out = v[1:-1], 0, {}
    for m in re.finditer(pat, body):
        if m.start() != pos:
            break
        pos = m.end()
        out[m.group(1)] = json.loads(m.group(2))
    if body[pos:].strip() or set(out) != set(LANGS) or any(isinstance(x, list) != many for x in out.values()):
        raise HelpError(f"{where}: cannot read {name}: use {{ en: ..., es: ... }} with {'lists' if many else 'one quoted line'}")
    return out


def _changed(value, where):
    """{ 2612110900: "note", ... } -> [{"build": n, "note": s}], sorted by build."""
    v = value.strip()
    if not (v.startswith("{") and v.endswith("}")):
        raise HelpError(f"{where}: changed must be {{}} or {{ <build>: \"note\" }}")
    body = v[1:-1].strip()
    out = []
    pos = 0
    for m in re.finditer(r'\s*(\d+)\s*:\s*"((?:[^"\\]|\\.)*)"\s*,?', body):
        if m.start() != pos:
            raise HelpError(f"{where}: cannot read changed near {body[pos:pos + 30]!r}")
        out.append({"build": int(m.group(1)), "note": m.group(2).replace('\\"', '"')})
        pos = m.end()
    if body[pos:].strip():
        raise HelpError(f"{where}: cannot read changed near {body[pos:pos + 30]!r}")
    return sorted(out, key=lambda c: c["build"])


def _paragraphs(text):
    paras, cur = [], []
    for line in text.splitlines():
        if line.strip():
            cur.append(line.strip())
        elif cur:
            paras.append(" ".join(cur))
            cur = []
    if cur:
        paras.append(" ".join(cur))
    return paras


# --- troubleshooting flows (docs/research/team-app-knowledge-plan.md, part 2) ------------------
#
# An article of kind `fix` is a flow: the answer paragraph, then at most FLOW_MAX_STEPS numbered
# steps, one a line ("1. <a check the person can do>? <answer>: <what it means> [end]. <answer>:
# go to 2."). Each answer either goes to a later step (English "go to N", Spanish "pasa al N") or
# ends the flow with a mark:
#   [design: <ref>]  Plain works this way (misuse): <ref> is a docs/help/map.tsv row whose shows
#                    says "by design", or the id of the article that says how it works
#   [likely]         the likely cause and its fix; Send to the Team stays one tap away
#   [bug]            this should not happen: Send to the Team
# Both bundles carry the marks without their reference ("[design]"): the model walks the flow,
# and the reference is for the lint only.

FLOW_MARK = re.compile(r"\s*\[(design|likely|bug)(?::\s*([^\]]+?))?\s*\]")
FLOW_STEP = re.compile(r"^(\d+)\.\s+(.*)\Z")
FLOW_GOTO = {"en": re.compile(r"\bgo to (\d+)\b"), "es": re.compile(r"\bpasa al (\d+)\b")}


def flow_marks(text):
    """[(mark, ref or None)] of a step's text, in order."""
    return [(m.group(1), (m.group(2) or "").strip() or None) for m in FLOW_MARK.finditer(text)]


def flow_compile(text):
    """The text as the bundles carry it: each mark without its reference."""
    return FLOW_MARK.sub(lambda m: f" [{m.group(1)}]", text)


def flow_steps(paragraphs, lang):
    """The steps of a flow's paragraphs (after the answer): [{n, text, marks, gotos}], and the
    problems found reading them."""
    steps, problems = [], []
    for p in paragraphs[1:]:
        m = FLOW_STEP.match(p)
        if not m:
            problems.append(f"({lang}) a flow's paragraphs after the answer are numbered steps, one a line: {p[:40]!r}")
            continue
        steps.append({"n": int(m.group(1)), "text": m.group(2), "marks": flow_marks(m.group(2)),
                      "gotos": [int(x) for x in FLOW_GOTO[lang].findall(m.group(2))]})
    return steps, problems


def parse_article(path):
    aid = os.path.splitext(os.path.basename(path))[0]
    where = f"docs/help/{aid}.md"
    if not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", aid):
        raise HelpError(f"{where}: file names are lowercase words joined by '-'")
    text = open(path, encoding="utf-8").read()
    m = re.match(r"---\n(.*?)\n---\n(.*)\Z", text, re.S)
    if not m:
        raise HelpError(f"{where}: needs front matter between --- lines")
    meta = {}
    for line in m.group(1).splitlines():
        if not line.strip():
            continue
        k, sep, v = line.partition(":")
        if not sep:
            raise HelpError(f"{where}: front matter line without ':': {line!r}")
        meta[k.strip()] = v.strip()
    need = ("title", "title_es", "keys", "place", "kind", "since", "changed")
    for k in need:
        if k not in meta:
            raise HelpError(f"{where}: front matter needs {k}")
    extra = set(meta) - set(need) - {"context", "asks"}
    if extra:
        raise HelpError(f"{where}: unknown front matter {sorted(extra)}")
    if meta["kind"] not in KINDS:
        raise HelpError(f"{where}: kind must be one of {', '.join(KINDS)}")
    if not meta["since"].isdigit():
        raise HelpError(f"{where}: since must be a build number")
    body = m.group(2)
    if body.count(ES_MARK) != 1:
        raise HelpError(f"{where}: needs one {ES_MARK} line before the Spanish answer")
    en, es = body.split(ES_MARK)
    en_p, es_p = _paragraphs(en), _paragraphs(es)
    flow = None
    if meta["kind"] == "fix":
        # A flow's steps are one a line: each line after the answer is a paragraph of its own.
        en_p, es_p = _flow_paragraphs(en), _flow_paragraphs(es)
        flow = {"raw": {"en": en_p, "es": es_p}}
        en_p, es_p = [flow_compile(x) for x in en_p], [flow_compile(x) for x in es_p]
    if not en_p or not es_p:
        raise HelpError(f"{where}: needs English text and a Spanish answer")
    return {
        "id": aid,
        "title": meta["title"],
        "titles": {"en": meta["title"], "es": meta["title_es"]},
        "keys": _keys(meta["keys"], where),
        **({"context": _quoted(meta["context"], where, "context", False)} if "context" in meta else {}),
        **({"asks": _quoted(meta["asks"], where, "asks", True)} if "asks" in meta else {}),
        "place": None if meta["place"] == "none" else meta["place"],
        "kind": meta["kind"],
        "since": int(meta["since"]),
        "answer": {"en": en_p[0], "es": es_p[0]},
        "body": {"en": "\n\n".join(en_p), "es": "\n\n".join(es_p)},
        "changed": _changed(meta["changed"], where),
        **({"_flow": flow} if flow else {}),
    }


def _flow_paragraphs(text):
    """The answer paragraph, then each step line as a paragraph of its own."""
    paras = _paragraphs(text)
    if not paras:
        return paras
    out = [paras[0]]
    for line in text.split("\n\n", 1)[1].splitlines() if "\n\n" in text.strip("\n") else []:
        if line.strip():
            out.append(line.strip())
    return out


def articles():
    if not os.path.isdir(HELP_DIR):
        raise HelpError("no docs/help folder")
    names = sorted(n for n in os.listdir(HELP_DIR) if n.endswith(".md"))
    return [parse_article(os.path.join(HELP_DIR, n)) for n in names]


def _json_file(name):
    path = os.path.join(HELP_DIR, name)
    try:
        return json.load(open(path, encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise HelpError(f"docs/help/{name}: {e}")


def bundle(build=0):
    """The bundle for `build`; 0 means every article (dev builds)."""
    def shipped(since):
        return build == 0 or since <= build

    arts = []
    for a in articles():
        if not shipped(a["since"]):
            continue
        later = [c["build"] for c in a["changed"] if not shipped(c["build"])]
        if later:
            raise HelpError(f"docs/help/{a['id']}.md changed in build {later[0]}, after build {build}, "
                            "and its older wording is not kept; give the new wording its own article and since")
        arts.append({k: v for k, v in a.items() if not k.startswith("_")})
    places = [pid for pid, since in catalog() if shipped(since)]
    known = set(places)
    for a in arts:
        if a["place"] is not None and a["place"] not in known:
            raise HelpError(f"docs/help/{a['id']}.md: place {a['place']} is not in this build's catalog")
    return {"build": build, "articles": arts, "places": places,
            "phrases": _json_file("phrases.json"), "lines": _json_file("lines.json")}


NOTE_LINE = re.compile(r"- (\S+) ([a-z0-9]+(?:-[a-z0-9]+)*): (\S.*)\Z")
VERSION = re.compile(r"\d{1,3}(\.\d{1,3}){1,2}\Z")
SCALE = re.compile(r"[1-9]\d{9}\Z")


def read_note(text, where):
    """(meta, lines, problems) of a release note: its front matter, its lines
    [{kind, article, text, n, length}] and what is wrong with it. The lint reports every problem;
    the compile stops at the first."""
    m = re.match(r"---\n(.*?)\n---\n?(.*)\Z", text, re.S)
    if not m:
        return {}, [], [f"{where}: needs front matter between --- lines (version: 1.3)"]
    problems, meta = [], {}
    for line in m.group(1).splitlines():
        if not line.strip():
            continue
        k, sep, v = line.partition(":")
        if not sep:
            problems.append(f"{where}: front matter line without ':': {line!r}")
            continue
        meta[k.strip()] = v.strip()
    extra = set(meta) - {"version", "cut"}
    if extra:
        problems.append(f"{where}: unknown front matter {sorted(extra)} (version, cut)")
    if not VERSION.match(meta.get("version", "")):
        problems.append(f"{where}: version must be the version people see, like 1.3 or 1.3.1")
    if "cut" in meta and not SCALE.match(meta["cut"]):
        problems.append(f"{where}: cut must be a yyMMddHHmm number")
    lines = []
    first = text[:m.start(2)].count("\n") + 1
    for i, raw in enumerate(m.group(2).splitlines()):
        raw = raw.rstrip()
        if not raw:
            continue
        n = first + i
        lm = NOTE_LINE.match(raw)
        if not lm:
            problems.append(f"{where}:{n}: a line is `- New|Changed|Removed|Fixed <article-id>: <text>`")
            continue
        kind, art, said = lm.groups()
        if kind not in LINE_KINDS:
            problems.append(f"{where}:{n}: kind {kind!r} must be one of {', '.join(LINE_KINDS)}")
            continue
        lines.append({"kind": kind, "article": art, "text": said.strip(), "n": n, "length": len(raw)})
    return meta, lines, problems


def note_files(folder=RELEASES):
    """[(build, path)]: each shipped build's note, and next.md as build 0."""
    out = []
    if not os.path.isdir(folder):
        return out
    for name in sorted(os.listdir(folder)):
        path = os.path.join(folder, name)
        if name == "README.md":
            continue
        if name == NEXT:
            out.append((0, path))
            continue
        m = re.fullmatch(r"([1-9]\d*)\.md", name)
        if not m:
            raise HelpError(f"docs/help/releases/{name}: a note is next.md or <build>.md")
        out.append((int(m.group(1)), path))
    return out


def notes(upto=None, unreleased=False, folder=RELEASES):
    """The `releases` array: shipped notes up to build `upto` (all when None), oldest first, then
    next.md as build 0 when `unreleased` and it has lines."""
    shipped, pending = [], None
    for build, path in note_files(folder):
        where = os.path.relpath(path, ROOT)
        meta, lines, problems = read_note(open(path, encoding="utf-8").read(), where)
        if problems:
            raise HelpError(problems[0])
        if build and "cut" not in meta and not SCALE.match(str(build)):
            raise HelpError(f"{where}: build {build} is not a yyMMddHHmm number, so the note needs cut: <yyMMddHHmm>")
        entry = {"build": build, "order": int(meta.get("cut") or build), "version": meta["version"],
                 "lines": [{k: x[k] for k in ("kind", "article", "text")} for x in lines]}
        if build == 0:
            pending = entry
        else:
            shipped.append(entry)
    shipped.sort(key=lambda e: (e["order"], e["build"]))
    if upto is not None:
        own = [e["order"] for e in shipped if e["build"] == upto]
        limit = own[0] if own else upto
        shipped = [e for e in shipped if e["order"] <= limit]
    if unreleased and pending and pending["lines"]:
        shipped.append(pending)
    return shipped


def bot_bundle(build=0):
    """The bot's copy for `build` (0: help-dev.json): the app's articles for that build, stamped
    with the build, the app map's rows for those articles, and the release notes it may know."""
    b = bundle(build if build == 0 or SCALE.match(str(build)) else 0)
    b["build"] = build
    b["map"] = bot_map({a["id"] for a in b["articles"]})
    b["releases"] = notes(upto=None if build == 0 else build, unreleased=build == 0)
    return b


# --- the app map (docs/research/team-app-knowledge-plan.md, part 1) ---------------------------
#
# docs/help/map.tsv: one line per control the person can see, keyed to its coverage-code.tsv row
# ("<area> › <control>"), tab-separated:
#
#     row  names  does  shows  rules
#
# names: empty for all of the row's names, else the "|"-separated subset this line covers (a row
# whose names show under different conditions gets one line per condition). does: what it does;
# shows: when it shows and when it hides, and why ("(by design)" for a deliberate hide). rules: the
# state-rules.md rows it comes from, "<section> | <control>#<stamp>" joined by "; ", the stamp the
# first 8 hex of the sha256 of that row's table line(s): a changed state-rules row fails the lint
# (rule 9) until the map line is checked and restamped (help-build.sh --restamp <row>).

MAP = os.path.join(HELP_DIR, "map.tsv")
COVERAGE_CODE = os.path.join(HELP_DIR, "coverage-code.tsv")
STATE_RULES = os.path.join(ROOT, "docs", "state-rules.md")
CONTROL_HEADERS = ("Control", "Item", "Part", "Control or state", "Control or event")
MAP_COLUMNS = ("row", "names", "does", "shows", "rules")


def state_control_name(cell):
    """A state-rules table cell as a short key: no code spans, no parentheses, at most 60 characters."""
    c = re.sub(r"`[^`]*`", "", cell)
    while re.search(r"\([^()]*\)", c):
        c = re.sub(r"\s*\([^()]*\)", "", c)
    c = re.sub(r"\s+", " ", c).strip(" ,;:")
    return c[:60].strip()


def state_rule_rows(path=STATE_RULES):
    """[(key, line)]: "<section> | <control>" and the table line, for every row of the control
    tables in state-rules.md (help-lint rule 2 and the map's stamps)."""
    lines = open(path, encoding="utf-8").read().splitlines()
    section, header, out = "", None, []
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
            out.append((f"{section} | {state_control_name(line.split('|')[1])}", line))
        elif not line.startswith("|"):
            header = None
    return out


def state_stamps(path=STATE_RULES):
    """{key: stamp}: a key two rows share is stamped over both lines, in order."""
    by_key = {}
    for key, line in state_rule_rows(path):
        by_key.setdefault(key, []).append(line.rstrip())
    return {k: hashlib.sha256("\n".join(v).encode("utf-8")).hexdigest()[:8] for k, v in by_key.items()}


def coverage_index(path=COVERAGE_CODE):
    """{"<area> › <control>": row} of coverage-code.tsv, in file order."""
    out = {}
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        if n == 1 or not line.strip() or line.startswith("#"):
            continue
        c = [x.strip() for x in line.rstrip("\n").split("\t")]
        if len(c) < 8:
            continue
        out[f"{c[0]} › {c[1]}"] = {"n": n, "area": c[0], "control": c[1],
                                   "names": [x.strip() for x in c[2].split("|") if x.strip()],
                                   "where": c[3], "branch": c[4], "article": c[5], "status": c[6]}
    return out


STAMP = re.compile(r"#([0-9a-f]{8})\Z")


def parse_rules(cell, known=None):
    """[(key, stamp or None)] of a map line's rules cell: refs joined by "; ", each "<key>#<stamp>".
    A key may hold "; " itself, so the parts are joined into the longest run that is a key
    state-rules has (`known`); without `known`, a run ends at a part with a stamp."""
    parts = [x.strip() for x in re.split(r"\s*;\s*", cell.strip()) if x.strip()]
    out, i = [], 0
    while i < len(parts):
        j = i + 1
        for k in range(len(parts), i, -1):
            cand = "; ".join(parts[i:k])
            key = STAMP.sub("", cand).strip()
            if known is not None and key in known and (k == i + 1 or not any(STAMP.search(x) for x in parts[i:k - 1])):
                j = k
                break
            if known is None and STAMP.search(parts[k - 1]) and not any(STAMP.search(x) for x in parts[i:k - 1]):
                j = k
                break
        ref = "; ".join(parts[i:j])
        m = STAMP.search(ref)
        out.append((STAMP.sub("", ref).strip(), m.group(1) if m else None))
        i = j
    return out


def map_lines(path=MAP, known=None):
    """The lines of map.tsv: {n, row, names, does, shows, rules: [(key, stamp)]}. A missing file is
    an empty map; a line without five columns is an error."""
    out = []
    if not os.path.exists(path):
        return out
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        if n == 1 or not line.strip() or line.startswith("#"):
            continue
        c = [x.strip() for x in line.rstrip("\n").split("\t")]
        if len(c) != len(MAP_COLUMNS):
            raise HelpError(f"docs/help/map.tsv:{n}: needs {len(MAP_COLUMNS)} columns ({', '.join(MAP_COLUMNS)}), has {len(c)}")
        out.append({"n": n, "row": c[0], "names": [x.strip() for x in c[1].split("|") if x.strip()],
                    "does": c[2], "shows": c[3], "rules": parse_rules(c[4], known)})
    return out


_app = None


def _app_names():
    """(known(name), quoted_names(text)): help-lint's rule 3, loaded once. The bot's map holds only
    names and paths the app shows, the same test the articles pass."""
    global _app
    if _app is None:
        import importlib.util
        spec = importlib.util.spec_from_file_location("help_lint_for_map", os.path.join(ROOT, "scripts", "help-lint.py"))
        lint = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(lint)
        pieces, system = lint.app_strings()
        _app = (lambda n: lint.known(n, pieces, system), lint.quoted_names)
    return _app


# Names rule 3 finds only since their words went through String(localized:). The bot's map keeps them
# as it had them (picking the row, not naming it), because any change to the map changes the answer
# hash, and Plain Team's AI answers in production only at the hash its evals ran on. Empty this set
# with the next change to docs/help, when the evals run again.
HELD_NAMES = {"Close All Private Tabs", "Close All Tabs", "Member since", "Name and Photo", "New in Plain", "Next",
              "Open Anyway", "Send to the Team", "Turn On Apple Intelligence"}


def map_names(line, cov):
    """(names, match) of a map line: the names it goes by that are strings the app shows (rule 3),
    and the other names a question may still call it by (a name filled in at run time, "Close N
    Other Tabs", or one rule 3 does not find), used only to pick the row."""
    known, _ = _app_names()
    raw = line["names"] or cov["names"]
    cands = [x for x in raw if not x.startswith("(")] + \
            [x.strip("()") for x in raw if x.startswith("(") and x[1:2].isupper()]
    names = [x for x in cands if known(x) and x not in HELD_NAMES]
    return names, [x for x in cands if x not in names]


def map_where(where):
    """The coverage row's where as the bot shows it: a › path only when every step is a string the
    app shows (rule 3), else its steps joined by commas, so no made-up step reads as a control."""
    known, quoted = _app_names()
    ok = all(c and c[-1] and any(known(x) for x in c) for c, _ in quoted(where + "."))
    return where if ok else re.sub(r"\s*›\s*", ", ", where)


def bot_map(article_ids):
    """The map rows the bot gets, in coverage order: dev rows only (a lane's rows wait for it to
    merge), and only rows whose article is in this bundle (or that have none)."""
    cov = coverage_index()
    out = []
    for line in map_lines(known=state_stamps()):
        c = cov.get(line["row"])
        if c is None or c["branch"] != "dev" or (c["article"] and c["article"] not in article_ids):
            continue
        names, match = map_names(line, c)
        row = {"row": line["row"], "name": " / ".join(names), "where": map_where(c["where"]),
               "does": line["does"], "shows": line["shows"], "article": c["article"]}
        if match:
            row["match"] = match
        out.append(row)
    return out


def restamp(which):
    """Stamps the rules of the map lines for coverage row `which` ("all": every line) with the
    state-rules rows as they are now. Returns how many lines changed."""
    stamps = state_stamps()
    lines = open(MAP, encoding="utf-8").read().split("\n")
    changed, found = 0, False
    for i, line in enumerate(lines):
        if i == 0 or not line.strip() or line.startswith("#"):
            continue
        c = line.split("\t")
        if len(c) != len(MAP_COLUMNS) or (which != "all" and c[0].strip() != which):
            continue
        found = True
        refs = []
        for key, _ in parse_rules(c[4], known=stamps):
            if key not in stamps:
                raise HelpError(f"docs/help/map.tsv:{i + 1}: state-rules.md has no row {key!r}: fix the line first")
            refs.append(f"{key}#{stamps[key]}")
        new = "; ".join(refs)
        if new != c[4].strip():
            c[4] = new
            lines[i] = "\t".join(c)
            changed += 1
    if not found:
        raise HelpError(f"docs/help/map.tsv has no line for row {which!r}")
    write(MAP, "\n".join(lines))
    return changed


def bot_path(name):
    return os.path.join(BOT_DIR, f"help-{name}.json")


def cut(build, version, now, folder=RELEASES):
    """At the TestFlight cut: next.md becomes <build>.md (with the version this build carries and
    the time of the cut), and a fresh next.md starts. Refused when next.md has no lines."""
    src, dst = os.path.join(folder, NEXT), os.path.join(folder, f"{build}.md")
    if not os.path.exists(src):
        raise HelpError("docs/help/releases/next.md is missing")
    if os.path.exists(dst):
        raise HelpError(f"docs/help/releases/{build}.md exists already")
    if not VERSION.match(version) or not SCALE.match(str(now)):
        raise HelpError(f"cut: bad version {version!r} or time {now!r}")
    meta, lines, problems = read_note(open(src, encoding="utf-8").read(), "docs/help/releases/next.md")
    if problems:
        raise HelpError(problems[0])
    if not lines:
        raise HelpError("docs/help/releases/next.md has no lines: add one for each user-visible change "
                        "(docs/help/releases/README.md)")
    body = "".join(f"- {x['kind']} {x['article']}: {x['text']}\n" for x in lines)
    write(dst, f"---\nversion: {version}\ncut: {now}\n---\n{body}")
    write(src, f"---\nversion: {version}\n---\n")
    if meta.get("version") != version:
        print(f"help: next.md said version {meta.get('version')}; build {build} carries {version}, so its note says {version}")
    return len(lines)


def uncut(build, folder=RELEASES):
    """Undoes cut() when the build did not ship: <build>.md goes back to next.md, if next.md has no
    lines of its own yet."""
    src, dst = os.path.join(folder, f"{build}.md"), os.path.join(folder, NEXT)
    if not os.path.exists(src):
        return
    _, lines, _ = read_note(open(dst, encoding="utf-8").read(), "next.md") if os.path.exists(dst) else ({}, [], [])
    if lines:
        raise HelpError(f"next.md has lines again; put docs/help/releases/{build}.md back by hand")
    text = open(src, encoding="utf-8").read()
    write(dst, re.sub(r"^cut: .*\n", "", text, count=1, flags=re.M))
    os.remove(src)


def dumps(obj):
    return json.dumps(obj, ensure_ascii=False, indent=1) + "\n"


def digest():
    """The hash of what the lead approves (help-build.sh --approve): the dev bundle and the bot's
    app map, so a changed map phrase never rides on an older approval."""
    b = bundle(0)
    approved = {"bundle": b, "map": bot_map({a["id"] for a in b["articles"]})}
    return hashlib.sha256(dumps(approved).encode("utf-8")).hexdigest()


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(tmp, path)


def main(argv):
    try:
        if argv[:1] == ["compile"]:            # compile [build]: the app's bundle
            build = int(argv[1]) if len(argv) > 1 else 0
            write(BUNDLE, dumps(bundle(build)))
        elif argv[:1] == ["bot"]:              # bot <n>|dev: the bot's copy, with the notes
            name = argv[1]
            write(bot_path(name), dumps(bot_bundle(0 if name == "dev" else int(name))))
        elif argv[:1] == ["check"]:            # check: the committed bundle and help-dev.json are fresh
            stale = 0
            for path, want, how in ((BUNDLE, lambda: dumps(bundle(0)), "Packages/PlainKit/Sources/FeatureUI/Resources/help.json"),
                                    (bot_path("dev"), lambda: dumps(bot_bundle(0)), "tools/plain-friends/help/help-dev.json")):
                have = open(path, encoding="utf-8").read() if os.path.exists(path) else ""
                if have != want():
                    print(f"help: {how} is stale; run scripts/help-build.sh and commit it", file=sys.stderr)
                    stale = 1
            return stale
        elif argv[:1] == ["cutcheck"]:         # cutcheck: next.md has lines to cut
            src = os.path.join(RELEASES, NEXT)
            if not os.path.exists(src):
                raise HelpError("docs/help/releases/next.md is missing")
            meta, lines, problems = read_note(open(src, encoding="utf-8").read(), "docs/help/releases/next.md")
            if problems:
                raise HelpError(problems[0])
            if not lines:
                raise HelpError("docs/help/releases/next.md has no lines: add one for each user-visible change "
                                "(docs/help/releases/README.md)")
            print(len(lines))
        elif argv[:1] == ["cut"]:              # cut <build> <version> <yyMMddHHmm>
            n = cut(int(argv[1]), argv[2], int(argv[3]))
            write(bot_path("dev"), dumps(bot_bundle(0)))
            print(f"help: docs/help/releases/next.md ({n} lines) is now {argv[1]}.md; a fresh next.md started")
        elif argv[:1] == ["uncut"]:            # uncut <build>: the build did not ship
            uncut(int(argv[1]))
            write(bot_path("dev"), dumps(bot_bundle(0)))
            print(f"help: docs/help/releases/{argv[1]}.md is next.md again")
        elif argv[:1] == ["digest"]:
            print(digest())
        elif argv[:1] == ["restamp"]:          # restamp <row>|all: the map's state-rules stamps
            n = restamp(argv[1])
            write(bot_path("dev"), dumps(bot_bundle(0)))
            print(f"help: restamped {n} map line(s); checked against docs/state-rules.md as it is now")
        elif argv[:1] == ["future"]:           # future <build>: ids whose since is above build
            build = int(argv[1])
            for a in articles():
                if a["since"] > build or any(c["build"] > build for c in a["changed"]):
                    print(a["id"])
        else:
            print("usage: help_build.py compile [build] | bot <build>|dev | check | digest | future <build> | "
                  "cutcheck | cut <build> <version> <yyMMddHHmm> | uncut <build> | restamp <row>|all", file=sys.stderr)
            return 2
    except HelpError as e:
        print(f"help: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
