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
    kind: howto                           # howto | absent | problem | privacy | about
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
KINDS = ("howto", "absent", "problem", "privacy", "about")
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
    }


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
        arts.append(dict(a))
    places = [pid for pid, since in catalog() if shipped(since)]
    known = set(places)
    for a in arts:
        if a["place"] is not None and a["place"] not in known:
            raise HelpError(f"docs/help/{a['id']}.md: place {a['place']} is not in this build's catalog")
    return {"build": build, "articles": arts, "places": places,
            "phrases": _json_file("phrases.json"), "lines": _json_file("lines.json")}


def dumps(obj):
    return json.dumps(obj, ensure_ascii=False, indent=1) + "\n"


def digest():
    """The hash of the dev bundle: what the lead approves (help-build.sh --approve)."""
    return hashlib.sha256(dumps(bundle(0)).encode("utf-8")).hexdigest()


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
        elif argv[:1] == ["check"]:            # check: the committed bundle is the dev bundle
            want = dumps(bundle(0))
            have = open(BUNDLE, encoding="utf-8").read() if os.path.exists(BUNDLE) else ""
            if have != want:
                print("help: Packages/PlainKit/Sources/FeatureUI/Resources/help.json is stale; "
                      "run scripts/help-build.sh and commit it", file=sys.stderr)
                return 1
        elif argv[:1] == ["digest"]:
            print(digest())
        elif argv[:1] == ["future"]:           # future <build>: ids whose since is above build
            build = int(argv[1])
            for a in articles():
                if a["since"] > build or any(c["build"] > build for c in a["changed"]):
                    print(a["id"])
        else:
            print("usage: help_build.py compile [build] | check | digest | future <build>",
                  file=sys.stderr)
            return 2
    except HelpError as e:
        print(f"help: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
