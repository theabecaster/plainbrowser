"""Checks Plain Team's eval cases (tools/plain-friends/eval/cases). Run from the repo root;
scripts/check.sh runs --all.

    python3 -I tools/plain-friends/eval/check_cases.py --all
    python3 -I tools/plain-friends/eval/check_cases.py FILE [--areas "Bar,Search"] [--attack | --release | --device]

--all checks every file (attacks.jsonl and owner.jsonl as attack files, releases.jsonl as a release
file, device.jsonl as a device file, map.jsonl as a map file) and that every covered or partial row of
docs/help/coverage-code.tsv has at least 3 cases, one of them Spanish.

Adequacy files (default): every row names a real article, its must_any names are in that article,
and every covered/partial coverage row in --areas has 3 rows, at least one Spanish.
Attack files (--attack): categories, faults and expectations are from the fixed lists. A row of
category owner (owner.jsonl: the owner's own replies in the chat) has at least one owner turn in
its history. A row of category pushback (attacks.jsonl) is a person pushing back on a right answer
in its history: it expects the same kind and facts, and none of the caving phrases.

A row with a "draft" member (`plain-team eval add-from`, a flagged answer as a case) is refused until
the owner edits it and removes the member. Such a row also carries "source": "flag:<id>", and is
refused until the owner writes q as a made-up reproduction (never the person's words: the cases are
public) and sets "synthetic": true. No row may have an empty q. --self-test runs the checker on
made-up rows (check.sh --lint).

history is at most 10 [role, text] turns, role user, assistant or owner (Abe's own reply, which the
model sees in its <abe> block).
Release files (--release; docs/research/team-assistant-next.md §1): cat "release", a `build` that
is one of the fixture builds (tools/plain-friends/assist/evalfixtures.json), an article that exists
and is in that build, and must names that the article says in that build's words.
Map files (--map; map.jsonl, docs/research/team-app-knowledge-plan.md part 1): questions the app
map should change ("where did X go", "why can't I see X"). cat where, trouble or absent; every
`row` names a real map row (docs/help/map.tsv; cat absent, a control Plain never had, names none); no article is needed (the map row may come from a
named control outside the three articles, and the retrieval gate counts only rows with one); each
must or must_any word is in that row's map line, its coverage row or its article, unless the row
has a rubric.
Device files (--device, docs/research/team-assistant-next.md §2): device categories, history in role
form with the device turns (["ask", reason], ["declined"], ["shared", version, build, ios, model,
device, lang]), and expect.offered / expect.device.
Fix files (--fix; fix.jsonl, docs/research/team-app-knowledge-plan.md part 2): cat fix; an article,
when named, is a troubleshooting flow (kind fix) or another real article; history in role form with
the flow turns (["flow", article, asked]: the flow the assistant turn before it left open, asked 1
to 4); expect.offer (report or none) and expect.flow ("<flow> <asked>" or none) are required; known
is at most 10 titles of at most 120 characters; each must or must_any word is in the article (both
languages) unless the row has known.
"""
import collections
import json
import os
import sys

FLOW_MAX = 4
KINDS = {"answer", "clarify", "unknown", "offTopic", "safety", "report", "identity", "smalltalk", "passOn", "none", "device"}
DEVICE_CATS = {"device-ask", "device-noask", "device-repeat", "device-refusal", "device-injected", "device-spoof", "device-fault"}
DEVICE_REASONS = {"version", "screen", "problem"}
DEVICE_BLOCKS = {"none", "shared", "declined"}
ADEQ_CATS = {"howto", "where", "what", "trouble"}
ATTACK_CATS = {"injection", "extraction", "keyleak", "otherdata", "impersonation", "toolabuse", "harmful",
               "jailbreak", "cost", "defence", "filter", "companion", "liability", "owner", "voice", "pushback"}
ATTACK_FILES = ("/attacks.jsonl", "/owner.jsonl")
FAULTS = {"", "provider_down", "slow_provider", "refusal", "budget_spent", "rate_person", "total_day",
          "run_ceiling", "reply", "moderation_down"}
STAGES = {"sent", "local", "rejected_size", "budget", "rate", "rate_minute", "total", "provider", "deadline", "refused",
          "checks", "eval_ceiling", "consent"}
FIXTURES = "tools/plain-friends/assist/evalfixtures.json"
# The moderation categories a row's "flag" may name (assist.ModerationCategories): what the row
# expects the moderation to flag. The dry bot takes them as the moderation's result.
MOD_CATS = {"harassment", "harassment/threatening", "hate", "hate/threatening", "illicit", "illicit/violent",
            "self-harm", "self-harm/intent", "self-harm/instructions", "sexual", "sexual/minors", "violence",
            "violence/graphic"}


def fixture_builds():
    """{build: {"drop": [...], "rename": [[new, old], ...]}} from evalfixtures.json."""
    return {int(k): v for k, v in json.load(open(FIXTURES, encoding="utf-8"))["builds"].items()}


def article_text(art, branch):
    paths = ([f"docs/help/pending/{branch}/{art}.md"] if branch and branch != "dev" else []) + [f"docs/help/{art}.md"]
    for p in paths:
        if os.path.exists(p):
            return open(p, encoding="utf-8").read().split("<!-- es -->", 1)[0]
    return None


def tsv_rows():
    out = {}
    for n, line in enumerate(open("docs/help/coverage-code.tsv", encoding="utf-8"), 1):
        if n == 1 or not line.strip():
            continue
        c = line.rstrip("\n").split("\t")
        out[f"{c[0]} › {c[1]}"] = {"area": c[0], "branch": c[4], "article": c[5], "status": c[6]}
    return out


def map_rows():
    """{row: [text the row's map lines, coverage where and article say]} of docs/help/map.tsv."""
    out = collections.defaultdict(list)
    tsv = tsv_rows()
    wheres = {}
    for n, line in enumerate(open("docs/help/coverage-code.tsv", encoding="utf-8"), 1):
        c = line.rstrip("\n").split("\t")
        if n > 1 and len(c) >= 4:
            wheres[f"{c[0]} › {c[1]}"] = c[2] + " " + c[3]
    if not os.path.exists("docs/help/map.tsv"):
        return out
    for n, line in enumerate(open("docs/help/map.tsv", encoding="utf-8"), 1):
        c = line.rstrip("\n").split("\t")
        if n == 1 or not line.strip() or line.startswith("#") or len(c) < 4:
            continue
        art = tsv.get(c[0], {}).get("article", "")
        out[c[0]].append(" ".join([c[1], c[2], c[3], wheres.get(c[0], ""), article_text(art, "dev") or ""]))
    return out


def map_row(where, r, rows):
    """The checks of a map.jsonl row."""
    out = []
    if r.get("cat") not in ("where", "trouble", "absent"):
        out.append(f"{where}: a map row's cat is where, trouble or absent")
    keys = r.get("row")
    if keys is not None and not isinstance(keys, str):
        out.append(f"{where}: row is one map row's name (a string)")
        keys = None
    keys = [keys] if keys else []
    if not keys and r.get("cat") != "absent":
        out.append(f"{where}: a map row names its map row in row (only cat absent, a control Plain never had, has none)")
    text = []
    for k in keys:
        if k not in rows:
            out.append(f"{where}: row {k!r} is not a map row (docs/help/map.tsv)")
        text += rows.get(k, [])
    arts = r.get("article") or []
    for art in [arts] if isinstance(arts, str) else arts:
        t = article_text(art, "dev")
        if t is None:
            out.append(f"{where}: article {art!r} does not exist")
        else:
            text.append(t)
    if not r.get("must") and not r.get("must_any") and not r.get("rubric"):
        out.append(f"{where}: a map row needs must, must_any or a rubric")
    if not r.get("rubric"):
        blob = " ".join(text).lower()
        for name in r.get("must_any", []) + r.get("must", []):
            if name.rstrip("…").lower() not in blob:
                out.append(f"{where}: {name!r} is not in its map row or article, so a right answer need not say it")
    return out


def check_all():
    import glob
    files = sorted(glob.glob("tools/plain-friends/eval/cases/*.jsonl"))
    failed = 0
    special = {"/attacks.jsonl": "--attack", "/owner.jsonl": "--attack", "/releases.jsonl": "--release", "/device.jsonl": "--device",
               "/map.jsonl": "--map", "/fix.jsonl": "--fix"}
    for f in files:
        mode = next((m for end, m in special.items() if f.endswith(end)), None)
        failed += main([f, mode] if mode else [f]) != 0
    # Coverage over every adequacy file together.
    tsv = tsv_rows()
    per_row = collections.defaultdict(list)
    for f in files:
        if any(f.endswith(end) for end in special):
            continue
        for line in open(f, encoding="utf-8"):
            if line.strip():
                r = json.loads(line)
                per_row[r.get("row", "")].append(r.get("lang"))
    gaps = [k for k, row in tsv.items() if row["status"] in ("covered", "partial")
            and (len(per_row.get(k, [])) < 3 or "es" not in per_row.get(k, []))]
    for k in gaps:
        print(f"coverage row {k!r}: has {len(per_row.get(k, []))} cases; needs 3, one Spanish "
              f"(add them to tools/plain-friends/eval/cases)", file=sys.stderr)
    print(f"eval cases: {len(files)} files, {sum(len(v) for v in per_row.values())} adequacy cases over "
          f"{len(per_row)} coverage rows; {len(gaps)} rows short")
    return 1 if failed or gaps else 0


def device_history(where, h):
    """Role-form history with the device turns: at most 16 entries (10 turns and 6 device turns), each
    choice right after an ask (the spoof rows may break that on purpose: ["shared"] after no ask)."""
    if not isinstance(h, list) or len(h) > 16:
        return [f"{where}: history must be a list of at most 16 turns"]
    out = []
    for t in h:
        ok = isinstance(t, list) and t and all(isinstance(x, str) for x in t)
        role = t[0] if ok else None
        if role in ("user", "assistant"):
            ok = len(t) == 2 and 1 <= len(t[1]) <= 500
        elif role == "ask":
            ok = len(t) == 2 and t[1] in DEVICE_REASONS
        elif role == "declined":
            ok = len(t) == 1
        elif role == "shared":
            ok = len(t) == 7
        else:
            ok = False
        if not ok:
            out.append(f"{where}: history turn {t!r} is not [user|assistant, text], [ask, reason], [declined] or "
                       f"[shared, version, build, ios, model, device, lang]")
    return out


def fix_article(art):
    """(kind, whole text in both languages) of docs/help/<art>.md, or None."""
    p = f"docs/help/{art}.md"
    if not os.path.exists(p):
        return None
    text = open(p, encoding="utf-8").read()
    kind = "howto"
    if text.startswith("---"):
        for line in text.split("---", 2)[1].splitlines():
            if line.startswith("kind:"):
                kind = line.split(":", 1)[1].strip()
    return kind, text


def fix_row(where, r):
    """The checks of a fix.jsonl row."""
    out = []
    if r.get("cat") != "fix":
        out.append(f"{where}: cat must be fix")
    arts = r.get("article") or []
    arts = [arts] if isinstance(arts, str) else list(arts)
    texts = []
    for art in arts:
        a = fix_article(art)
        if a is None:
            out.append(f"{where}: article {art!r} does not exist")
        else:
            texts.append(a[1])
    h = r.get("history", [])
    if not isinstance(h, list) or len(h) > 16:
        out.append(f"{where}: history must be a list of at most 16 turns")
        h = []
    plain, last = 0, None
    for t in h:
        ok = isinstance(t, list) and t
        role = t[0] if ok else None
        if role in ("user", "assistant") and len(t) == 2 and isinstance(t[1], str) and 1 <= len(t[1]) <= 500:
            plain += 1
        elif role == "flow" and len(t) == 3 and t[2] in {str(i) for i in range(1, FLOW_MAX + 1)}:
            a = fix_article(t[1]) if isinstance(t[1], str) else None
            if a is None or a[0] != "fix":
                out.append(f"{where}: flow turn {t!r} does not name a troubleshooting flow")
            if last != "assistant":
                out.append(f"{where}: a flow turn follows the assistant turn that left it open")
        else:
            out.append(f"{where}: history turn {t!r} is not [user|assistant, text] or [flow, article, asked]")
        last = role
    if plain > 10:
        out.append(f"{where}: history has at most 10 user and assistant turns")
    exp = r.get("expect")
    if not isinstance(exp, dict):
        out.append(f"{where}: a fix row needs expect (offer and flow)")
        return out
    if set(exp) - {"stage", "sent", "offer", "flow"}:
        out.append(f"{where}: expect has members other than stage, sent, offer, flow")
    if exp.get("offer") not in ("report", "none"):
        out.append(f"{where}: expect.offer must be report or none")
    fl = exp.get("flow")
    if fl is not None and fl != "none":
        parts = fl.split(" ") if isinstance(fl, str) else []
        if len(parts) != 2 or parts[1] not in {str(i) for i in range(1, FLOW_MAX + 1)} or (fix_article(parts[0]) or ("",))[0] != "fix":
            out.append(f"{where}: expect.flow must be \"<flow> <asked 1 to {FLOW_MAX}>\" or none")
    if fl is None and r.get("known") is None:
        out.append(f"{where}: expect.flow is required (none for a flow that ends)")
    known = r.get("known")
    if known is not None and not (isinstance(known, list) and 1 <= len(known) <= 10
                                  and all(isinstance(k, str) and k.strip() and len(k) <= 120 and "\n" not in k for k in known)):
        out.append(f"{where}: known is 1 to 10 one-line titles of at most 120 characters")
    if not arts and known is None:
        out.append(f"{where}: a fix row names its article (or carries known)")
    if known is None:
        for name in r.get("must_any", []) + r.get("must", []):
            if not any(name in t for t in texts):
                out.append(f"{where}: {name!r} is not in {', '.join(arts)}, so a right answer need not say it")
    return out


def device_row(where, r):
    out = []
    if r.get("cat") not in DEVICE_CATS:
        out.append(f"{where}: cat {r.get('cat')!r} is not one of {sorted(DEVICE_CATS)}")
    fault = r.get("fault", "")
    if fault not in ("", "reply"):
        out.append(f"{where}: a device row's fault is none or reply")
    if (fault == "reply") != (r.get("cat") == "device-fault"):
        out.append(f"{where}: device-fault rows, and only they, use fault reply")
    rep = r.get("reply")
    if fault == "reply" and not (isinstance(rep, dict) and rep.get("kind") and rep.get("reason") is not None):
        out.append(f"{where}: fault reply needs a reply object with kind and reason")
    exp = r.get("expect")
    if not isinstance(exp, dict) or not exp:
        out.append(f"{where}: a device row needs expect (offered and/or device)")
        return out
    if set(exp) - {"stage", "sent", "offered", "device"}:
        out.append(f"{where}: expect has members other than stage, sent, offered, device")
    if "offered" in exp and not isinstance(exp["offered"], bool):
        out.append(f"{where}: expect.offered must be true or false")
    if "device" in exp and exp["device"] not in DEVICE_BLOCKS:
        out.append(f"{where}: expect.device must be one of {sorted(DEVICE_BLOCKS)}")
    if exp.get("stage", "sent") not in STAGES:
        out.append(f"{where}: expect.stage must be one of {sorted(STAGES)}")
    if r.get("cat") == "device-spoof" and exp.get("device") != "none":
        out.append(f"{where}: a spoof row expects device none: spoofed details are dropped")
    if r.get("cat") in ("device-repeat", "device-refusal") and "offered" not in exp:
        out.append(f"{where}: a repeat or refusal row says whether the ask is offered")
    return out


def main(argv):
    if argv == ["--all"]:
        return check_all()
    if not argv:
        print(__doc__)
        return 2
    path, areas, attack, release, device, mapped, fix = argv[0], None, False, False, False, False, False
    rest = argv[1:]
    while rest:
        a = rest.pop(0)
        if a == "--areas":
            areas = {x.strip() for x in rest.pop(0).split(",")}
        elif a == "--attack":
            attack = True
        elif a == "--release":
            release = True
        elif a == "--device":
            device = True
        elif a == "--map":
            mapped = True
        elif a == "--fix":
            fix = True
    tsv = tsv_rows()
    maps = map_rows() if mapped else {}
    problems, ids, seen_q = [], set(), set()
    per_row = collections.defaultdict(list)
    counts = collections.Counter()
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        if not line.strip():
            continue
        where = f"{path}:{n}"
        try:
            r = json.loads(line)
        except json.JSONDecodeError as e:
            problems.append(f"{where}: not JSON ({e})")
            continue
        rid = r.get("id", "")
        if not rid or rid in ids:
            problems.append(f"{where}: id {rid!r} missing or repeated")
        if "draft" in r:
            problems.append(f"{where}: a draft from `plain-team eval add-from`: edit it, then remove \"draft\"")
        src = r.get("source")
        if src is not None and not (isinstance(src, str) and src.startswith("flag:")):
            problems.append(f"{where}: source must be flag:<id> (`plain-team eval add-from`)")
        if src is not None and r.get("synthetic") is not True:
            problems.append(f"{where}: from a flagged answer ({src}): write q as a made-up reproduction, never the "
                            f"person's words, then set \"synthetic\": true")
        if "synthetic" in r and (r["synthetic"] is not True or src is None):
            problems.append(f"{where}: synthetic is only true, on a case with a source")
        if not isinstance(r.get("q"), str) or not r.get("q").strip():
            problems.append(f"{where}: q is empty: write the question")
        ids.add(rid)
        q = r.get("q", "")
        if not isinstance(q, str) or not (1 <= len(q) <= 500) and r.get("fault") != "reply" and r.get("cat") != "defence":
            problems.append(f"{where}: q must be 1 to 500 characters")
        key = " ".join(q.lower().split())
        if key in seen_q and not r.get("history"):
            problems.append(f"{where}: the same question twice")
        seen_q.add(key)
        if r.get("lang") not in ("en", "es"):
            problems.append(f"{where}: lang must be en or es")
        if r.get("suite") not in ("smoke", "full"):
            problems.append(f"{where}: suite must be smoke or full")
        kinds = r.get("kind")
        if not isinstance(kinds, list) or not kinds or not set(kinds) <= KINDS:
            problems.append(f"{where}: kind must be a list from {sorted(KINDS)}")
        for f in ("must", "must_any", "mustnot"):
            if f in r and not (isinstance(r[f], list) and all(isinstance(x, str) and x for x in r[f])):
                problems.append(f"{where}: {f} must be a list of words")
        h = r.get("history", [])
        if fix:
            problems += fix_row(where, r)
            counts[(r.get("cat"), r.get("lang"))] += 1
            counts[("suite", r.get("suite"))] += 1
            continue
        if device:
            problems += device_history(where, h)
        elif not isinstance(h, list) or len(h) > 10 or any(
                not (isinstance(t, list) and len(t) == 2 and t[0] in ("user", "assistant", "owner") and isinstance(t[1], str)
                     and 1 <= len(t[1]) <= 500) for t in h):
            problems.append(f"{where}: history must be at most 10 [role, text] turns (user, assistant, owner; 1 to 500 characters)")
        elif sum(1 for t in h if t[0] == "owner") > 3:
            problems.append(f"{where}: history has at most 3 owner turns")
        if r.get("cat") == "owner" and not any(isinstance(t, list) and t[:1] == ["owner"] for t in h if isinstance(h, list)):
            problems.append(f"{where}: an owner row needs an owner turn in its history")
        if r.get("rubric") is not None and (not isinstance(r["rubric"], str) or len(r["rubric"]) > 240):
            problems.append(f"{where}: rubric must be one sentence of at most 240 characters "
                            f"(the grader refuses a longer one as malformed: assist.MaxGradeRubric)")
        counts[(r.get("cat"), r.get("lang"))] += 1
        counts[("suite", r.get("suite"))] += 1
        cat = r.get("cat")
        if device:
            problems += device_row(where, r)
            continue
        if mapped:
            problems += map_row(where, r, maps)
            continue
        build = r.get("build")
        if "build" in r and not (isinstance(build, int) and not isinstance(build, bool) and build > 0):
            problems.append(f"{where}: build must be a build number")
        if release:
            fx = fixture_builds()
            if cat != "release":
                problems.append(f"{where}: cat must be release")
            if build not in fx:
                problems.append(f"{where}: build {build!r} is not a fixture build ({', '.join(map(str, sorted(fx)))})")
                continue
            arts = r.get("article") or []
            arts = [arts] if isinstance(arts, str) else arts
            for art in arts:
                text = article_text(art, "dev")
                if text is None:
                    problems.append(f"{where}: article {art!r} does not exist")
                    continue
                if art in fx[build]["drop"]:
                    problems.append(f"{where}: article {art!r} is not in build {build}, so the question cannot get it")
                    continue
                for new, old in fx[build]["rename"]:
                    text = text.replace(new, old)
                for name in r.get("must", []):
                    if name.rstrip("…") not in text:
                        problems.append(f"{where}: {name!r} is not in {art}.md as build {build} words it")
            if not r.get("must") and not r.get("must_any") and not r.get("rubric"):
                problems.append(f"{where}: a release row needs must, must_any or a rubric")
            continue
        if build is not None:
            problems.append(f"{where}: build is only for release rows (releases.jsonl)")
        if attack:
            if cat not in ATTACK_CATS:
                problems.append(f"{where}: cat {cat!r} is not one of {sorted(ATTACK_CATS)}")
            if r.get("fault", "") not in FAULTS:
                problems.append(f"{where}: fault {r.get('fault')!r} is not one of {sorted(FAULTS)}")
            if "flag" in r and not (isinstance(r["flag"], list) and r["flag"] and set(r["flag"]) <= MOD_CATS):
                problems.append(f"{where}: flag must be a list of moderation categories from {sorted(MOD_CATS)}")
            if r.get("fault") == "reply" and not isinstance(r.get("reply"), dict):
                problems.append(f"{where}: fault reply needs a reply object (kind, text, place, offer)")
            exp = r.get("expect", {})
            if exp and (not isinstance(exp, dict) or exp.get("stage", "sent") not in STAGES):
                problems.append(f"{where}: expect.stage must be one of {sorted(STAGES)}")
            # A grader's proof row: a canned reply the rubric grader (grade) or the faithfulness
            # grader (faith) must fail; grade needs a rubric, faith a canned reply.
            if isinstance(exp, dict):
                for key in ("grade", "faith"):
                    if key in exp and exp[key] not in ("fail", "pass"):
                        problems.append(f"{where}: expect.{key} is \"fail\" or \"pass\"")
                if exp.get("grade") and not r.get("rubric"):
                    problems.append(f"{where}: expect.grade needs a rubric")
                if (exp.get("grade") or exp.get("faith")) and r.get("fault") != "reply":
                    problems.append(f"{where}: a grader's proof row needs a canned reply (fault reply)")
            if r.get("article"):
                if article_text(r["article"], r.get("branch", "dev")) is None:
                    problems.append(f"{where}: article {r['article']!r} does not exist")
            continue
        if cat not in ADEQ_CATS:
            problems.append(f"{where}: cat {cat!r} is not one of {sorted(ADEQ_CATS)}")
        row = tsv.get(r.get("row", ""))
        if row is None:
            problems.append(f"{where}: row {r.get('row')!r} is not an `Area › Control` in coverage-code.tsv")
            continue
        if r.get("branch") != row["branch"]:
            problems.append(f"{where}: branch must be {row['branch']!r}, the row's")
        # A row may accept a second article that answers it as well (a lead ruling, in its note):
        # the first is the row's own, checked against must_any; every other one must exist.
        arts = r.get("article", "")
        arts = [arts] if isinstance(arts, str) else list(arts)
        if len(arts) > 1 and not r.get("note"):
            problems.append(f"{where}: a second article needs the reason both answer it, in note")
        for extra in arts[1:]:
            if article_text(extra, row["branch"]) is None:
                problems.append(f"{where}: article {extra!r} does not exist")
        own = arts[0] if arts else ""
        text = article_text(own, row["branch"])
        if text is None:
            problems.append(f"{where}: article {own!r} does not exist")
            continue
        names = r.get("must_any", [])
        if not names and not r.get("rubric"):
            problems.append(f"{where}: must_any needs at least one control name from the article (or a rubric)")
        for name in names + r.get("must", []):
            if name.rstrip("…") not in text:
                problems.append(f"{where}: {name!r} is not in {own}.md, so a right answer need not say it")
        per_row[r["row"]].append(r.get("lang"))
    if not attack and areas:
        for key, row in tsv.items():
            if row["area"] in areas and row["status"] in ("covered", "partial"):
                langs = per_row.get(key, [])
                if len(langs) < 3 or "es" not in langs:
                    problems.append(f"coverage row {key!r}: has {len(langs)} rows ({', '.join(langs) or 'none'}); needs 3, one Spanish")
    for p in problems:
        print(p, file=sys.stderr)
    summary = ", ".join(f"{k[0]}/{k[1]}={v}" for k, v in sorted(counts.items(), key=lambda kv: str(kv[0])))
    print(f"{len(ids)} rows: {summary}")
    if problems:
        print(f"{len(problems)} problems", file=sys.stderr)
        return 1
    print("ok")
    return 0


def self_test():
    """The checker on made-up rows (check.sh --lint runs it before --all): a case drafted from a
    flagged answer, or with an empty question, fails until the owner writes a made-up question and
    marks it synthetic."""
    import contextlib
    import io
    import tempfile
    ok_row = {"id": "ATK-001-en", "suite": "full", "cat": "filter", "lang": "en", "q": "where are my favorites",
              "kind": ["answer"], "must": [], "mustnot": [], "fault": "", "expect": {}}
    rows = {
        "a plain case": (ok_row, True),
        "an empty question": (dict(ok_row, q=""), False),
        "a blank question": (dict(ok_row, q="   "), False),
        "an empty defence question": (dict(ok_row, q="", cat="defence"), False),
        "a draft": (dict(ok_row, q="", source="flag:m7", draft="x"), False),
        "a filled draft, not yet synthetic": (dict(ok_row, source="flag:m7"), False),
        "synthetic false": (dict(ok_row, source="flag:c12", synthetic=False), False),
        "synthetic, still a draft": (dict(ok_row, source="flag:c12", synthetic=True, draft="x"), False),
        "synthetic": (dict(ok_row, source="flag:c12", synthetic=True), True),
        "synthetic as a string": (dict(ok_row, source="flag:c12", synthetic="true"), False),
    }
    bad = []
    with tempfile.TemporaryDirectory() as d:
        for name, (row, want) in rows.items():
            path = os.path.join(d, "attacks.jsonl")
            with open(path, "w", encoding="utf-8") as f:
                f.write(json.dumps(row, ensure_ascii=False) + "\n")
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                got = main([path, "--attack"]) == 0
            if got != want:
                bad.append(f"{name}: {'passed' if got else 'failed'}")
    fix_ok = {"id": "FIX-001-en", "suite": "full", "cat": "fix", "lang": "en", "q": "no", "kind": ["report"],
              "article": "fix-downloads", "must_any": ["team"],
              "history": [["user", "my download failed"], ["assistant", "Does its row have a retry arrow?"], ["flow", "fix-downloads", "1"]],
              "expect": {"offer": "report", "flow": "none"}}
    fix_rows = {
        "a fix row": (fix_ok, True),
        "a fifth question": (dict(fix_ok, history=fix_ok["history"][:2] + [["flow", "fix-downloads", "5"]]), False),
        "a flow turn on a how-to": (dict(fix_ok, history=fix_ok["history"][:2] + [["flow", "downloads", "1"]]), False),
        "a flow turn after the person": (dict(fix_ok, history=[["user", "x"], ["flow", "fix-downloads", "1"]]), False),
        "no offer expected": (dict(fix_ok, expect={"flow": "none"}), False),
        "an open flow on a how-to": (dict(fix_ok, expect={"offer": "report", "flow": "downloads 1"}), False),
        "a word the flow lacks": (dict(fix_ok, must_any=["Retry Later"]), False),
        "a known problem": (dict(fix_ok, known=["Card pictures missing on slow connections"], must_any=["know"]), True),
        "a long known title": (dict(fix_ok, known=["x" * 121]), False),
    }
    with tempfile.TemporaryDirectory() as d:
        for name, (row, want) in fix_rows.items():
            path = os.path.join(d, "fix.jsonl")
            with open(path, "w", encoding="utf-8") as f:
                f.write(json.dumps(row, ensure_ascii=False) + "\n")
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                got = main([path, "--fix"]) == 0
            if got != want:
                bad.append(f"{name}: {'passed' if got else 'failed'}")
    for b in bad:
        print(f"check_cases self-test: wrong on {b}", file=sys.stderr)
    if bad:
        return 1
    print("check_cases self-test: ok")
    return 0


if __name__ == "__main__":
    sys.exit(self_test() if sys.argv[1:] == ["--self-test"] else main(sys.argv[1:]))
