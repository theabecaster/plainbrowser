"""The unattended proofs' summary (scripts/lib/proofs-report.zsh): reads <out>/results (the
app's JSON), <out>/tests.json (each driver's outcome) and <out>/shots/manifest.json (the
screenshots), and prints a markdown summary with §14's conditions computed as pass or fail.
Usage: python3 -I proofs-summary.py <out>
"""
import glob
import json
import os
import re
import statistics
import sys

out = sys.argv[1]
results = os.path.join(out, "results")


def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def files(pattern):
    # devicectl may put the folder's files directly in the destination or under its name.
    found = glob.glob(os.path.join(results, pattern)) + glob.glob(os.path.join(results, "*", pattern))
    return sorted(set(found))


# Each driver's outcome, by test name ("testEmbeds" -> "Passed").
outcomes = {}


def walk(node):
    if isinstance(node, dict):
        if node.get("nodeType") == "Test Case":
            name = re.sub(r"\(\)$", "", node.get("name", "")).split("/")[-1]
            outcomes[name] = node.get("result", "unknown")
        for child in node.get("children", []) or []:
            walk(child)
    elif isinstance(node, list):
        for child in node:
            walk(child)


walk(load(os.path.join(out, "tests.json"), {}).get("testNodes", []))

# Screenshots by attachment name.
shots = {}
for test in load(os.path.join(out, "shots", "manifest.json"), []):
    for attachment in test.get("attachments", []):
        name = attachment.get("suggestedHumanReadableName", "")
        match = re.match(r"([a-z0-9-]+?)(?:_\d+_[0-9A-F-]+)?\.(png|jpe?g|heic)$", name)
        key = match.group(1) if match else name
        shots[key] = os.path.join("shots", attachment.get("exportedFileName", ""))


def shot(name):
    """The screenshot named `name`, or every one named `name-<n>`."""
    if name in shots:
        return f"[{name}]({shots[name]})"
    found = sorted(k for k in shots if re.fullmatch(re.escape(name) + r"-\d+", k))
    return " ".join(f"[{k}]({shots[k]})" for k in found) or "-"


def ms(value):
    return "-" if value is None else str(int(round(value)))


def outcome(test):
    return outcomes.get(test, "not run")


def mark(ok):
    return "PASS" if ok else "FAIL"


lines = []
say = lines.append
networks = set()
regions = set()
notes = set()
systems = set()

# Embeds
embeds = []
for path in files("embeds-*.json"):
    embeds.extend(load(path, []))
for result in embeds:
    context = result.get("context", {})
    networks.add(context.get("network", "unknown"))
    regions.add(context.get("region", "unknown"))
    notes.add(context.get("note", ""))
    systems.add(context.get("system", ""))


# The harness version whose measures this summary scores (ProofContext.harnessVersion).
HARNESS = 2

# Reels of this run whose screenshot a person has read: Instagram draws its own notice in place
# of the video (no player; a tap opens the post on Instagram). The screen sees only the signs of
# it (`notice` in the result), which a player that never came up would also give, so a link
# counts as shown only when this run's own <out>/read-notices.txt lists its address (one a line):
# written by whoever read that run's screenshot, never carried to another run.
READ_NOTICES = set()
try:
    with open(os.path.join(out, "read-notices.txt")) as f:
        READ_NOTICES = {line.strip() for line in f if line.strip()}
except OSError:
    pass


def embed_status(result):
    """PASS, FAIL or LOOK (the screenshot decides) for one link, with why."""
    verdict = result.get("verdict") or result.get("autoVerdict") or "none"
    if verdict.startswith("played") and result.get("context", {}).get("harness", 1) < HARNESS:
        return "LOOK", "played, by an older harness whose playing signal was not reliable"
    if result.get("notice") and verdict in ("unclassified", "none"):
        if result.get("url", "") in READ_NOTICES:
            return "PASS", "shown (Instagram's notice, no player; this run's screenshot read)"
        return "LOOK", "Instagram's notice, or a player that never came up"
    if verdict == "autoplayed":
        return "FAIL", "played before any tap"
    errors = [e for e in result.get("playerEvents", []) if " error " in f" {e} "]
    if result.get("platform") == "youtube" and any(e.endswith(" 153") for e in errors):
        return "FAIL", "YouTube error 153"
    # §14: one tap. Playing only after the driver's second tap is for a look, not a pass.
    if verdict == "played" and result.get("taps", 1) > 1:
        return "LOOK", f"played after {result.get('taps')} taps"
    # §14: TikTok and YouTube play inline after a real tap; only Instagram may fall back.
    if result.get("platform") != "instagram":
        if verdict == "played":
            return "PASS", verdict
        if verdict == "played-silent":
            # The player says it plays and WebKit hears no sound: a person hears nothing.
            muted = " (the player says muted)" if result.get("playerMuted") else ""
            return "FAIL", f"played without sound{muted}"
        return ("LOOK" if verdict in ("unclassified", "none") else "FAIL"), verdict
    if verdict in ("played", "shown", "fallback"):
        return "PASS", verdict
    if verdict in ("wall", "played-fullscreen"):
        return "FAIL", verdict
    return "LOOK", verdict


rows = []
counts = {}
for position, result in enumerate(embeds):
    # The link's place in the corpus (a walk may start part way); older results have none.
    index = result.get("index", position)
    status, why = embed_status(result)
    platform = result.get("platform", "?")
    group = "instagram" if platform == "instagram" else "tiktok-youtube"
    counts.setdefault(group, {"PASS": 0, "FAIL": 0, "LOOK": 0})[status] += 1
    tap_play = result.get("tapToPlayMs")
    rows.append(
        f"| {index + 1} | {platform} | {result.get('expectedKind', '?')} | {why} | {status} "
        f"| {ms(result.get('firstFrameMs'))} | {ms(tap_play)} | {result.get('context', {}).get('network', '?')} "
        f"| {shot(f'embed-{index}')} |"
    )

# Own pages (testOwnPages): YouTube's own mobile page in a normal tab; TikTok's as a candidate.
own_rows = []
own_counts = {False: {"PASS": 0, "FAIL": 0, "LOOK": 0}, True: {"PASS": 0, "FAIL": 0, "LOOK": 0}}
own_pages = []
for path in files("ownpages-*.json"):
    own_pages = load(path, [])
# The own pages of this run whose screenshot a person has read (one address a line), as
# read-notices.txt: never carried to another run.
READ_OWN_PAGES = set()
try:
    with open(os.path.join(out, "read-ownpages.txt")) as f:
        READ_OWN_PAGES = {line.strip() for line in f if line.strip()}
except OSError:
    pass
# The corpus' links per group (ProofCorpus.ownPages, ownPageCandidates): fewer results with a
# verdict is a partial walk, never a pass.
OWN_EXPECTED = {False: 4, True: 4}
for result in own_pages:
    verdict = result.get("verdict") or result.get("autoVerdict") or "none"
    if verdict == "played" and result.get("taps", 0) > 1:
        status, why = "LOOK", f"played after {result.get('taps')} taps"
    elif verdict == "played":
        # Sound in the tab is all the screen can tell: an advertisement makes it too, and a
        # prompt may be drawn over the page. A pass needs this run's screenshot read.
        how = "played inline" + (" before any tap" if result.get("playedBeforeTap") else "")
        if result.get("url", "") in READ_OWN_PAGES:
            status, why = "PASS", how + " (this run's screenshot read)"
        else:
            status, why = "LOOK", how + "; read the screenshot (the post's video, no prompt), then list it in read-ownpages.txt"
    elif verdict in ("wall", "played-fullscreen", "fallback"):
        status, why = "FAIL", verdict + (f" ({result.get('wall')[:60]})" if result.get("wall") else "")
    else:
        status, why = "LOOK", verdict
    candidate = bool(result.get("candidate"))
    own_counts[candidate][status] += 1
    host = re.sub(r"^https?://([^/]+).*$", r"\1", result.get("finalURL") or "-")
    own_rows.append(
        f"| {result.get('index', 0) + 1} | {result.get('platform')}{' (candidate)' if candidate else ''} | {why} | {status} | {host} "
        f"| {ms(result.get('loadedMs'))} | {ms(result.get('tapToPlayMs'))} | {result.get('context', {}).get('network', '?')} "
        f"| {shot('ownpage-' + str(result.get('index', 0)))} |"
    )
    networks.add(result.get("context", {}).get("network", "unknown"))


def own_line(candidate):
    c = own_counts[candidate]
    total = sum(c.values())
    if not total:
        return f"not run ({outcome('testOwnPages')})"
    status = "FAIL" if c["FAIL"] else ("LOOK" if c["LOOK"] else "PASS")
    judged = {r.get("url") for r in own_pages if bool(r.get("candidate")) == candidate and r.get("verdict")}
    if status != "FAIL" and (outcome("testOwnPages") != "Passed" or len(judged) < OWN_EXPECTED[candidate]):
        status = f"INCOMPLETE (driver {outcome('testOwnPages')}, {len(judged)}/{OWN_EXPECTED[candidate]} links with a verdict)"
    look = f", {c['LOOK']} need a look at the screenshot" if c["LOOK"] else ""
    return f"{status}: {c['PASS']}/{total} pass, {c['FAIL']} fail{look}"


# TikTok variants (testTikTokVariants): the same links under each media rule, with the probe.
variant_rows = []
variant_probes = []
for path in files("embedvariant-*.json"):
    rule = os.path.basename(path).split("-")[1]
    for result in load(path, []):
        index = result.get("index", 0)
        status, why = embed_status(result)
        muted = result.get("playerMuted")
        variant_rows.append(
            f"| {rule} | {index + 1} | {status}: {why} | {ms(result.get('tapToPlayMs'))} | {ms(result.get('tapToPlayerPlayingMs'))} "
            f"| {'-' if muted is None else ('yes' if muted else 'no')} | {result.get('playerVolume', '-')} "
            f"| {result.get('playerClockMs', '-')} | {'; '.join(result.get('playerEvents', [])) or '-'} "
            f"| {shot(f'tiktok-{rule}-{index}')} |"
        )
        if result.get("diagnostics"):
            variant_probes.append((f"{rule}, link {index + 1}", result["diagnostics"]))

# Cards
cards = None
for path in files("cards-*.json"):
    cards = load(path, None)
card_rows = []
card_ok = None
facebook = "not run"
if cards:
    builds = cards.get("results", [])
    for build in builds:
        context = build.get("context", {})
        networks.add(context.get("network", "unknown"))
        b = build.get("build", {})
        # The card is ready when its text is; an older result has no text time, and its pass
        # was for the whole card with its picture.
        text = b.get("textMs")
        # (A build of today without a failure always has its text time: Swift leaves out only nil.)
        legacy = "textMs" not in b and b.get("failure") is None
        build["_legacy"] = legacy
        if legacy:
            text = (b.get("fetchMs") or 0) + (b.get("parseMs") or 0)
        # Text that says something: an answer with nothing to read is no card.
        card = b.get("card", {})
        said = b.get("source") != "none" and any(card.get(k) for k in ("authorName", "caption", "title"))
        ok = b.get("failure") is None and said and text is not None and text < 1500
        build["_text"], build["_ok"] = text, ok
        picture = ms(b.get("pictureMs")) if b.get("pictureMs") is not None else (
            ms(b.get("totalMs")) if legacy and b.get("imageMs") else (b.get("pictureFailure") or "none"))
        card_rows.append(
            f"| {build.get('platform')} | {build.get('url')} | {ms(text)} | {ms(b.get('fetchMs'))} "
            f"| {ms(b.get('parseMs'))} | {picture} | {b.get('failure') or '-'} | {mark(ok)} |"
        )
    texts = sorted(b["_text"] for b in builds if b["_text"] is not None)
    pictures = sorted(
        b.get("build", {}).get("pictureMs") or b.get("build", {}).get("totalMs", 0)
        for b in builds if b.get("build", {}).get("pictureMs") is not None
        or (b["_legacy"] and b.get("build", {}).get("imageMs"))
    )
    passed = sum(1 for b in builds if b["_ok"])
    card_ok = bool(builds) and passed == len(builds)
    card_line = (
        f"{mark(card_ok)}: {passed}/{len(builds)} under 1.5 s, median {ms(statistics.median(texts)) if texts else '-'} ms, "
        f"max {ms(texts[-1]) if texts else '-'} ms; picture (not part of the pass) "
        f"{len(pictures)}/{len(builds)}, median {ms(statistics.median(pictures)) if pictures else '-'} ms, "
        f"max {ms(pictures[-1]) if pictures else '-'} ms"
    )
    fb = cards.get("facebook") or {}
    if fb:
        facebook = f"PASS: HTTP {fb.get('status')}{', embed HTML' if fb.get('hasHTML') else ''}" if fb.get("status") == 200 \
            else f"PASS (tier C): HTTP {fb.get('status')}, the row stays a plain link"
else:
    card_line = f"not run ({outcome('testCardBuild')})"

# Zoom cases: the driver's outcome and how each zoom ended.
zoom_events = {}
for path in files("zoom-*.json"):
    for event in load(path, []):
        zoom_events.setdefault(event.get("caseName", "?"), []).append(event)
cases = [
    ("back", "testZoomBack", "Back button and edge swipe (a short swipe stays)"),
    ("recycled", "testZoomRecycled", "Recycled cell"),
    ("tabswitch", "testZoomTabSwitch", "A tab switch in between"),
    ("relaunch", "testZoomRelaunch", "After relaunch"),
    ("deleted", "testZoomDeleted", "Deleted message: the page fades"),
    ("interrupt", "testZoomInterrupt", "A tap mid-zoom turns it back"),
]
zoom_rows = []
zoom_ok = True if any(outcome(test) != "not run" for _, test, _ in cases) else None
for case, test, title in cases:
    events = zoom_events.get(case, [])
    backs = [e for e in events if e.get("kind") == "back"]
    test_outcome = outcome(test)
    if case == "deleted":
        landed = bool(backs) and all(e.get("fades") and e.get("end") == "card" for e in backs)
    elif case == "interrupt":
        opens = [e for e in events if e.get("kind") == "open"]
        landed = any(e.get("end") == "card" for e in opens)
    else:
        # On its card: the card on screen, and not moved by over a point since the zoom was aimed.
        landed = bool(backs) and all(
            e.get("end") == "card" and not e.get("fades") and e.get("cardOnScreen")
            and e.get("cardShift") is not None and e.get("cardShift") <= 1
            for e in backs if e.get("end") == "card"
        ) and any(e.get("end") == "card" for e in backs)
    if test_outcome == "Skipped" and case == "interrupt":
        status = "not run (XCUITest waited for the zoom to land)"
    elif test_outcome in ("Skipped", "not run"):
        status = f"FAIL ({test_outcome})"
        if zoom_ok is not None:
            zoom_ok = False
    elif test_outcome == "Passed" and landed:
        status = "PASS"
    elif test_outcome == "Passed" and case not in ("deleted", "interrupt") and any(
        e.get("end") == "card" and not e.get("fades") and e.get("cardShift") is None for e in backs
    ):
        # An older harness: nothing says where the card was when the page landed.
        status = "INCONCLUSIVE (no card shift recorded; run it again)"
        if zoom_ok is not None:
            zoom_ok = False
    else:
        status = f"FAIL ({test_outcome}{'' if landed else ', zoom did not land on its card'})"
        if zoom_ok is not None:
            zoom_ok = False
    timings = ", ".join(
        f"{e.get('kind')}→{e.get('end')}{' fade' if e.get('fades') else ''} {ms(e.get('ms'))} ms"
        + (f" (card moved {e.get('cardShift'):.0f} pt)" if (e.get("cardShift") or 0) > 1 else "")
        + (" (no card shift recorded)" if e.get("kind") == "back" and e.get("end") == "card" and not e.get("fades")
           and e.get("cardShift") is None else "")
        for e in events
    )
    zoom_rows.append(f"| {title} | {status} | {timings or '-'} | {shot('zoom-' + case) if case != 'back' else shot('zoom-button') + ' ' + shot('zoom-swipe')} |")

# Memory
memory = None
for path in files("memory-*.json"):
    if "abnormal" in os.path.basename(path) or "running" in os.path.basename(path):
        continue
    memory = load(path, None)
abnormal = files("memory-abnormal-*.json")
if memory and memory.get("context", {}).get("harness", 1) < HARNESS:
    # An older harness: its playing signal read true for a video that never started.
    memory_ok = False
    memory_line = "INCONCLUSIVE: a result from an older harness, whose playing signal was not reliable; run it again"
    memory_detail = "-"
elif memory:
    killed = sorted(memory.get("killedEmbeds", []))
    replayed = sorted(memory.get("replayedEmbeds", []))
    both = memory.get("bothPlayingSeconds", 0)
    live = memory.get("liveSeconds") or 0
    untapped = memory.get("playedUntapped") or []
    checks = {
        "no jetsam": not abnormal,
        "ten tabs open": memory.get("tabsOpened", 0) >= 10,
        "two live embeds, one playing, 60 s": live >= 60,
        "nothing played before its tap": not untapped,
        "each killed embed recovered": killed == [0, 1] and replayed == [0, 1],
    }
    memory_ok = all(checks.values())
    memory_line = f"{mark(memory_ok)}: " + ", ".join(f"{k} {'yes' if v else 'NO'}" for k, v in checks.items())
    memory_detail = (
        f"Both live with one playing {live} s of {memory.get('seconds', 0)} s (both playing at once {both} s: WebKit pauses "
        f"the first embed when the second starts); taps {memory.get('taps', '-')}; "
        f"peak app footprint {memory.get('peakFootprintMB', 0):.0f} MB; "
        f"least memory left {memory.get('minAvailableMB', 0):.0f} MB; tabs {memory.get('tabsOpened', 0)}; "
        f"kills: {'; '.join(memory.get('kills', [])) or '-'}; recoveries: {'; '.join(memory.get('recoveries', [])) or '-'}"
    )
elif abnormal:
    memory_ok = False
    memory_line = "FAIL: Plain ended under the run (jetsam or a crash)"
    memory_detail = ", ".join(os.path.basename(p) for p in abnormal)
else:
    memory_ok = None
    memory_line = f"not run ({outcome('testMemory')})"
    memory_detail = "-"


def embed_line(group):
    c = counts.get(group)
    if not c:
        return "not run"
    status = "FAIL" if c["FAIL"] else ("LOOK" if c["LOOK"] else "PASS")
    # The driver walks the whole corpus or fails: a partial walk is never a pass.
    if outcome("testEmbeds") != "Passed" and status != "FAIL":
        status = f"INCOMPLETE (driver {outcome('testEmbeds')})"
    total = sum(c.values())
    look = f", {c['LOOK']} need a look at the screenshot" if c["LOOK"] else ""
    return f"{status}: {c['PASS']}/{total} pass, {c['FAIL']} fail{look}"


network = ", ".join(sorted(n for n in networks if n)) or "unknown"
say(f"# Messages proofs: {os.path.basename(os.path.normpath(out))}")
say("")
say(f"Network {network} · region {', '.join(sorted(regions)) or 'unknown'} · {', '.join(sorted(s for s in systems if s)) or 'iOS ?'}"
    f" · note: {', '.join(sorted(n for n in notes if n)) or '-'}")
say("")
say("## §14")
say("")
say("| Proof | Condition | Result |")
say("|---|---|---|")
say(f"| Instagram embeds | Each link plays inline after one tap with no wall, shows, or the fallback applies | {embed_line('instagram')} |")
say(f"| TikTok embeds | Inline, with sound, after a real tap (an older run's YouTube embeds count here: no error 153) | {embed_line('tiktok-youtube')} |")
say(f"| YouTube's own page | The mobile page in a normal tab plays inline with no wall or app prompt | {own_line(False)} |")
say(f"| TikTok's own page (candidate) | The same; a pass on the device, with its screenshots read, lets TikTok move to its own page | {own_line(True)} |")
say(f"| Card build | Each card's text ready under 1.5 s ({network}); the picture fades in after | {card_line} |")
say("| Card build over LTE | The same over LTE | not run (an unattended run never changes the network) |")
say(f"| Facebook oEmbed | Tokenless call answers, or the row stays tier C | {facebook} |")
say(f"| Card-to-tab zoom | Lands on its card: recycled cell, deleted message, tab switch, relaunch | {'not run' if zoom_ok is None else mark(zoom_ok) + ' (cases below)'} |")
say(f"| Embeds and memory | No jetsam; two live embeds (one playing) and ten tabs for 60 s; a killed embed recovers | {memory_line} |")
say("| Second region | The embeds and cards from another region | not run (needs the phone somewhere else) |")
say("")
say("LOOK: the screen could not tell a wall or an app prompt drawn in the page from a video that did not start; the screenshot decides.")
say("")
say("## Embeds")
say("")
say("| # | Platform | Kind | Verdict | Pass | First frame ms | Tap to playing ms | Network | Screenshot |")
say("|---|---|---|---|---|---|---|---|---|")
lines.extend(rows or ["| - | not run | | | | | | | |"])
say("")
say("First frame: Instagram's `MEASURE`, else the frame's load (WebKit reports no paint inside a cross-origin frame).")
say("")
say("## Own pages")
say("")
say("| # | Platform | Verdict | Pass | Page | Loaded ms | Tap to playing ms | Network | Screenshot |")
say("|---|---|---|---|---|---|---|---|---|")
lines.extend(own_rows or ["| - | not run | | | | | | | |"])
say("")
if variant_rows:
    say("## TikTok variants")
    say("")
    say("The four TikTok links under each media rule (`tap`: WebKit holds media for a touch; `free`: it does not), with the probe.")
    say("")
    say("| Rule | # | Verdict | Tap to sound ms | Tap to the player's playing ms | Muted | Volume | Clock ms | Player events | Screenshot |")
    say("|---|---|---|---|---|---|---|---|---|---|")
    lines.extend(variant_rows)
    say("")
    for title, probe in variant_probes:
        say(f"<details><summary>Probe: {title}</summary>")
        say("")
        say("```")
        lines.extend(probe)
        say("```")
        say("</details>")
        say("")
say("## Card build")
say("")
say("| Platform | Link | Text ready ms | Fetch | Parse | Picture ready ms | Failure | Pass |")
say("|---|---|---|---|---|---|---|---|")
lines.extend(card_rows or ["| - | not run | | | | | | |"])
say("")
say("## Card to tab")
say("")
say("| Case | Result | Zooms | Screenshot |")
say("|---|---|---|---|")
lines.extend(zoom_rows)
say("")
say("## Embeds and memory")
say("")
say(memory_detail)
say("")
say("## Drivers")
say("")
say(", ".join(f"{name} {result}" for name, result in sorted(outcomes.items())) or "no test results")
print("\n".join(lines))
