#!/usr/bin/env python3
"""What a TestFlight or App Store run does with a commit (docs/development.md, "TestFlight").

The pipeline (.github/workflows/testflight.yml), the local cut (scripts/testflight.sh) and the lead's
tool (scripts/tf.sh) all ask here, so they always agree:

    tf_rules.py plan            the pipeline's first job: reads GITHUB_*, writes the outputs
    tf_rules.py server [rev]    may a build of rev go out before the server is promoted?
                                exit 0 yes, 3 no (with the files)
    tf_rules.py same [rev]      the newest build with the same app in it, or nothing
    tf_rules.py last [rev]      the last build in rev's own history when its app is the same: the
                                pipeline's "nothing to ship"
    tf_rules.py environment testflight|app-store
                                exit 0 when GitHub has it, limited as it must be
    tf_rules.py local-cut [--store]
                                exit 0 when scripts/testflight.sh may build here: the pipeline must not
                                send the same commit
    tf_rules.py app-check <Plain.app> --build N [--signed]
                                the built app and its extensions are the production app

It reads git and GitHub's public API only. No secret is ever in its reach.
"""
import json
import os
import plistlib
import re
import secrets
import subprocess
import sys
import urllib.parse

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if __name__ == "__main__":
    sys.path.insert(0, os.path.join(ROOT, "scripts", "lib"))  # python3 -I leaves this folder out
import help_build as hb  # noqa: E402

BUNDLE_ID = "dev.abrahamgonzalez.plainbrowser"
EXTENSIONS = ("notifications", "share", "widgets")
PROD_HOST, DEV_HOST = "api.plainbrowser.com", "api.dev.plainbrowser.com"
# The two GitHub environments that hold the key: the one branch pattern each allows, and whether a
# person must approve every job that names it.
ENVIRONMENTS = {"testflight": ("dev", False), "app-store": ("release/*", True)}
PROD_DEPLOYS = "plainbrowser-prod / production"  # Railway's GitHub environment for production

# --- nothing to ship -----------------------------------------------------------------------------
# Only what is listed here is known not to be in the app. Any other path ships, a new folder too.
NOT_IN_APP = ("docs/", "server/", "tools/", "scripts/", ".github/", ".claude/", "ci_scripts/", "perf/",
              "PlainTests/", "PlainUITests/", "Packages/PlainKit/Tests/")
# These sit under a folder above but do change what a build holds: the help is stamped for each
# build, and these files build, check and sign the app.
IN_APP_ANYWAY = re.compile(r"docs/help/(?:[^/]+\.md|phrases\.json|lines\.json)\Z"
                           r"|scripts/help-build\.sh\Z|scripts/lib/help_build\.py\Z"
                           r"|scripts/tf-ship\.sh\Z|\.github/workflows/testflight\.yml\Z")
ROOT_DOC = re.compile(r"[^/]+\.md\Z|LICENSE\Z|\.gitignore\Z")


def ships(path):
    """Does a change to this file change the app people get?"""
    if IN_APP_ANYWAY.match(path):
        return True
    return not (path.startswith(NOT_IN_APP) or ROOT_DOC.match(path))


# --- the server ahead of production --------------------------------------------------------------
# A build is held when, since the commit production runs, BOTH changed: what the server does, and
# app code that talks to it.
SERVER_SIDE = re.compile(r"server/(?!scripts/)(?!.*/testdata/)(?!.*_test\.go\Z)(?!.*\.md\Z)(?!\.env)")
CLIENT_SIDE = re.compile(r"Packages/PlainKit/Sources/(?:Messages|MessagesCore|Nearby)/"
                         r"|Packages/PlainKit/Sources/BrowserCore/(?:SiteComments/|FixedChoices\+(?:Messages|Passport|PlainTeam))"
                         r"|PlainShare/|PlainNotifications/|docs/messages-fixtures/")
# Any other app file that names the server or one of its routes counts too.
NAMES_SERVER = re.compile(r"plainbrowser\.com|MessagesServer|PlainMessagesAPI|apiBaseURL|\"/?v\d/")
CLEARED = re.compile(r"^Server: not needed\s*$", re.M)


class Stop(Exception):
    """The run must fail, with these words."""


def git(*args, cwd=None, check=True):
    r = subprocess.run(["git", *args], cwd=cwd or os.getcwd(), capture_output=True, text=True)
    if check and r.returncode:
        raise Stop(f"git {args[0]} failed: {r.stderr.strip()[:300]}")
    return r.stdout if check or not r.returncode else None


def changed(a, b, cwd=None):
    return [x for x in git("diff", "--name-only", "--no-renames", "-z", a, b, cwd=cwd).split("\0") if x]


def tf_tags(cwd=None, merged=None):
    args = ["tag", "-l", "tf/*"] + (["--merged", merged] if merged else [])
    nums = [int(t[3:]) for t in git(*args, cwd=cwd).split() if re.fullmatch(r"tf/[1-9]\d{9}", t)]
    return sorted(nums)


def last_shipped(rev, cwd=None):
    """The newest build whose commit is part of rev's history, or None."""
    tags = tf_tags(cwd, merged=rev)
    return tags[-1] if tags else None


def same_app(rev, cwd=None):
    """The newest build, of rev's history or of all, when it holds the same app as rev; else None. An
    older one does not count: going back to it is a change for testers."""
    for n in {last_shipped(rev, cwd), *tf_tags(cwd)[-1:]} - {None}:
        if not any(ships(p) for p in changed(f"tf/{n}", rev, cwd)):
            return n
    return None


def newer_shipped(sha, cwd=None):
    """A build made of newer code that has sha in its history, with another app, or None."""
    tags = [int(t[3:]) for t in git("tag", "-l", "tf/*", "--contains", sha, cwd=cwd).split() if re.fullmatch(r"tf/[1-9]\d{9}", t)]
    return next((n for n in sorted(tags, reverse=True) if any(ships(p) for p in changed(f"tf/{n}", sha, cwd))), None)


def names_server(rev, path, cwd=None):
    if not path.endswith((".swift", ".plist", ".entitlements", ".yml")):
        return False
    text = git("show", f"{rev}:{path}", cwd=cwd, check=False)
    return bool(text and NAMES_SERVER.search(text))


def server_hold(prod, rev, cwd=None):
    """None when a build of rev may go out while production runs `prod`, else (server files, app files).
    A commit with the trailer `Server: not needed` clears everything up to itself."""
    base = prod
    log = git("log", "--format=%H%x00%B%x01", f"{prod}..{rev}", cwd=cwd)
    for entry in log.split("\x01"):
        sha, _, body = entry.strip("\n").partition("\0")
        if sha and CLEARED.search(body):
            base = sha
            break
    # Only what rev has and production has not: a release branch can be behind production's commit.
    base = (git("merge-base", base, rev, cwd=cwd, check=False) or base).strip()
    files = changed(base, rev, cwd)
    server = [p for p in files if SERVER_SIDE.match(p)]
    if not server:
        return None
    app = [p for p in files if CLIENT_SIDE.match(p) or (ships(p) and names_server(rev, p, cwd))]
    return (server, app) if app else None


def hold_words(hold, prod):
    server, app = hold

    def some(files):
        return ", ".join(files[:6]) + (f" and {len(files) - 6} more" if len(files) > 6 else "")
    return (f"Held: production's server runs {prod[:9]}, and both the server and app code that talks to it changed "
            f"since. Server: {some(server)}. App: {some(app)}. Promote server-prod "
            "(docs/messages-prod-deploy.md, section 9), wait for the deploy, then re-run all jobs of this run. If the app works "
            "with today's server, push a commit with the trailer `Server: not needed` instead.")


# --- GitHub --------------------------------------------------------------------------------------
def api(path):
    """GitHub's answer, or None for 404. The token is gh's own (GH_TOKEN, read-only in the pipeline)."""
    r = subprocess.run(["gh", "api", path], capture_output=True, text=True)
    if r.returncode:
        if "HTTP 404" in r.stderr:
            return None
        raise Stop(f"GitHub did not answer {path.split('?')[0]}: {r.stderr.strip()[:200]}")
    return json.loads(r.stdout)


def environment_state(repo, name, get=api):
    """"ready", "missing", or the reason it is not safe to use. A job that names an environment which
    does not exist makes GitHub create it with no limits, so nothing names it before this said ready."""
    branch, reviewer = ENVIRONMENTS[name]
    where = f"repos/{repo}/environments/{urllib.parse.quote(name, safe='')}"
    env = get(where)
    if env is None:
        return "missing"
    policy = env.get("deployment_branch_policy") or {}
    if not policy.get("custom_branch_policies"):
        return f"the environment {name} is not limited to selected branches"
    rules = (get(f"{where}/deployment-branch-policies") or {}).get("branch_policies", [])
    have = sorted((r.get("type", "branch"), r["name"]) for r in rules)
    if have != [("branch", branch)]:
        return f"the environment {name} must allow the branch {branch} and nothing else"
    if reviewer and not any(r.get("type") == "required_reviewers" and r.get("reviewers")
                            for r in env.get("protection_rules", [])):
        return f"the environment {name} has no required reviewer"
    return "ready"


def production_commit(repo, get=api):
    """The commit production's server runs: Railway's newest deployment that succeeded. A promotion
    that is still deploying, or failed, does not count."""
    path = f"repos/{repo}/deployments?environment={urllib.parse.quote(PROD_DEPLOYS, safe='')}&per_page=20"
    for d in get(path) or []:
        states = [s["state"] for s in get(f"repos/{repo}/deployments/{d['id']}/statuses") or []]
        if "success" in states:
            return d["sha"]
    raise Stop("GitHub lists no successful deployment of production's server, so nobody can say what it runs")


WORKFLOW = "testflight.yml"


def local_cut_blocker(repo, store, get=api):
    """Why a build made on this Mac could be sent twice, or None. The pipeline ships every push to dev,
    so a local TestFlight cut needs it switched off; a release build it makes only by hand."""
    active = [r for state in ("queued", "in_progress", "waiting", "pending")
              for r in (get(f"repos/{repo}/actions/workflows/{WORKFLOW}/runs?status={state}&per_page=20") or {}).get("workflow_runs", [])
              if str(r.get("head_branch", "")).startswith("release/") == store]
    if active:
        return f"the pipeline is working on {active[0]['head_branch']} now: {active[0]['html_url']}"
    if store or environment_state(repo, "testflight", get) != "ready":
        return None
    flow = get(f"repos/{repo}/actions/workflows/{WORKFLOW}")
    if flow and flow.get("state") == "active":
        return ("the pipeline sends every push to dev by itself. To build here instead, switch it off first "
                f"(gh workflow disable {WORKFLOW}) and on again after (gh workflow enable {WORKFLOW})")
    return None


# --- notes ---------------------------------------------------------------------------------------
def note_lines(text, where):
    _, lines, problems = hb.read_note(text, where)
    if problems:
        raise Stop(problems[0])
    return [(x["kind"], x["article"], x["text"]) for x in lines]


def tree_notes(rev, cwd=None):
    """{file name: its lines} of docs/help/releases at rev."""
    out = {}
    for path in git("ls-tree", "--name-only", rev, "docs/help/releases/", cwd=cwd).split():
        name = os.path.basename(path)
        if name == hb.NEXT or re.fullmatch(r"[1-9]\d*\.md", name):
            out[name] = path
    return out


def pending_lines(rev, dev, cwd=None):
    """The lines a build of rev is the first to ship: rev's next.md, without the lines of builds that
    dev has recorded and rev does not know yet."""
    mine, theirs = tree_notes(rev, cwd), tree_notes(dev, cwd)
    if hb.NEXT not in mine:
        raise Stop("docs/help/releases/next.md is missing")
    lines = note_lines(git("show", f"{rev}:{mine[hb.NEXT]}", cwd=cwd), hb.NEXT)
    shipped = set()
    for name in set(theirs) - set(mine):
        shipped |= set(note_lines(git("show", f"{dev}:{theirs[name]}", cwd=cwd), name))
    return [x for x in lines if x not in shipped]


NO_LINES = "Small changes under the hood. There is nothing new to look for in this build."
TESTERS_MAX = 4000


def for_testers(lines):
    """What to Test: the sentences alone, one a line, never over Apple's limit."""
    out, size = [], 0
    for _, _, text in lines:
        said = text.replace("**", "").strip()
        if not re.match(r"i[A-Z]", said):  # iCloud, iPhone
            said = said[:1].upper() + said[1:]
        if said[-1:] not in ".!?":
            said += "."
        if said in out:
            continue
        long = len(said.encode("utf-16-le")) // 2 + 1  # as Apple and JavaScript count
        if size + long > TESTERS_MAX - 40:
            out.append("And more small changes.")
            break
        out.append(said)
        size += long
    return "\n".join(out) or NO_LINES


# --- the plan ------------------------------------------------------------------------------------
def marketing_version(rev, cwd=None):
    text = git("show", f"{rev}:project.yml", cwd=cwd)
    m = re.search(r'^ *MARKETING_VERSION: *"?([0-9.]+)"? *$', text, re.M)
    if not m:
        raise Stop("no MARKETING_VERSION in project.yml")
    return m.group(1)


def plan(ref, sha, asked, repo, cwd=None, get=api, dev="origin/dev", head=None):
    """{action, environment, reason, ...}: ship, skip (the same app), off (not set up). Raises Stop
    when the run must fail. `asked`: a person started or re-ran it."""
    store = ref.startswith("refs/heads/release/")
    if not store and ref != "refs/heads/dev":
        raise Stop(f"{ref} ships nothing: builds come from dev and release/<version>")
    env = "app-store" if store else "testflight"
    version = marketing_version(sha, cwd)
    out = {"environment": env, "version": version, "store": "true" if store else "false"}
    state = environment_state(repo, env, get)
    if state == "missing":
        return {**out, "environment": "", "action": "off", "reason": f"Not set up yet: GitHub has no environment named {env}. Nothing was "
                "built (docs/development.md, \"TestFlight\")."}
    if state != "ready":
        raise Stop(f"Not safe to ship: {state}.")
    if store:
        if ref != f"refs/heads/release/{version}":
            raise Stop(f"{ref[11:]} holds version {version}: the branch and MARKETING_VERSION must match")
        if head != sha:
            raise Stop(f"this run is of {sha[:9]}, and {ref[11:]} is at {str(head)[:9]}: start a new run")
    else:
        newer = newer_shipped(sha, cwd)
        if newer:
            raise Stop(f"build {newer} already has newer code than {sha[:9]}: testers would go back. Run dev's head instead "
                       "(gh workflow run testflight.yml --ref dev)")
    last = last_shipped(sha, cwd)
    if last and not asked and not any(ships(p) for p in changed(f"tf/{last}", sha, cwd)):
        return {**out, "action": "skip", "reason": f"Nothing to ship: the app is the same as in build {last}. Only docs, "
                "server, tools or tests changed. To send it anyway, re-run this run."}
    # The queue's and the simulator sets' own tests are long and read only these: the lint leaves them
    # out of a dev build whose tools are those of the last build, which passed them.
    same = bool(last) and not store and not any(p.startswith(("scripts/", ".github/")) for p in changed(f"tf/{last}", sha, cwd))
    out["tools"] = "same" if same else "changed"
    prod = production_commit(repo, get)
    if git("cat-file", "-t", prod, cwd=cwd, check=False) is None:
        raise Stop(f"production's server runs {prod[:9]}, a commit this repository does not have")
    hold = server_hold(prod, sha, cwd)
    if hold:
        raise Stop(hold_words(hold, prod))
    lines = pending_lines(sha, dev, cwd)
    return {**out, "action": "ship", "whats_new": for_testers(lines), "lines": str(len(lines)),
            "reason": f"Version {version}, {len(lines)} release note lines"
            + (f", last build {last}." if last else ".")}


def write_outputs(values):
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as f:
        for k, v in values.items():
            mark = "END-" + secrets.token_hex(12)  # a value can never end its own block
            f.write(f"{k}<<{mark}\n{v}\n{mark}\n")


def tell(kind, text):
    """A line on the run's page and in its summary."""
    flat = text.replace("%", "%25").replace("\r", "").replace("\n", "%0A")
    print(f"::{kind}::{flat}")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as f:
            f.write(text + "\n\n")


# --- the built app --------------------------------------------------------------------------------
def entitlements(bundle):
    r = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", bundle], capture_output=True)
    if r.returncode or not r.stdout.strip():
        return {}
    return plistlib.loads(r.stdout)


def app_problems(app, build, signed, rights=entitlements):
    """What makes this app not the production app: [] when it is. `signed`: after Apple's signing,
    where push must be the production kind and each bundle must carry its team."""
    out, found = [], {}
    bundles = [("", app)]
    plugins = os.path.join(app, "PlugIns")
    for name in sorted(os.listdir(plugins)) if os.path.isdir(plugins) else []:
        if name.endswith(".appex"):
            bundles.append((name, os.path.join(plugins, name)))
    for name, path in bundles:
        label = name or "the app"
        with open(os.path.join(path, "Info.plist"), "rb") as f:
            info = plistlib.load(f)
        bid = info.get("CFBundleIdentifier", "")
        found[bid] = path
        if str(info.get("CFBundleVersion")) != str(build):
            out.append(f"{label} is build {info.get('CFBundleVersion')}, not {build}")
        if "PlainMessagesAPI" in info and info["PlainMessagesAPI"].replace("https://", "").strip("/") != PROD_HOST:
            out.append(f"{label} talks to {info['PlainMessagesAPI']}, not {PROD_HOST}")
        if info.get("PlainDevAuthSecret"):
            out.append(f"{label} carries the dev server's sign-in")
        if bid.endswith((".share", ".notifications")) and "PlainMessagesAPI" not in info:
            out.append(f"{label} names no server")
        for key in ("PlainAppGroup", "PlainKeychainGroup"):
            if ".plainbrowser.dev" in str(info.get(key, "")):
                out.append(f"{label}: {key} is Plain Dev's")
        # An unresolved team prefix would lock people out of their own Keychain items.
        group = info.get("PlainKeychainGroup")
        if group is not None and not re.fullmatch(r"[A-Z0-9]{10}\." + re.escape(BUNDLE_ID) + r"\.shared", group):
            out.append(f"{label}: PlainKeychainGroup has no team in front")
        # Only a Debug build is split into a stub and this library, and only Debug uses the dev server
        # under the production id (FixedChoices.MessagesServer.resolve).
        if any(x.endswith(".debug.dylib") for x in os.listdir(path)):
            out.append(f"{label} is a Debug build")
        have = rights(path)
        if not have:
            out.append(f"{label} has no entitlements")
            continue
        if f"group.{BUNDLE_ID}" not in have.get("com.apple.security.application-groups", []):
            out.append(f"{label}: the App Group is missing")
        if group is not None and group not in have.get("keychain-access-groups", []):
            out.append(f"{label}: the Keychain group is missing")
        if signed and have.get("get-task-allow"):
            out.append(f"{label} is signed for development")
        if not name:
            if have.get("com.apple.developer.associated-domains") != ["webcredentials:plainbrowser.com"]:
                out.append("the app's associated domains are not production's")
            if have.get("com.apple.developer.web-browser") is not True:
                out.append("the app lost the web browser entitlement")
            for key in ("com.apple.developer.applesignin", "com.apple.developer.icloud-container-identifiers",
                        "com.apple.developer.icloud-services", "com.apple.developer.usernotifications.time-sensitive",
                        "com.apple.developer.usernotifications.communication"):
                if not have.get(key):
                    out.append(f"the app lost {key}")
            if signed and have.get("aps-environment") != "production":
                out.append("the app's push is not production's")
    want = {BUNDLE_ID} | {f"{BUNDLE_ID}.{x}" for x in EXTENSIONS}
    if set(found) != want:
        out.append(f"the bundle ids are {sorted(found)}, not the production app and its {len(EXTENSIONS)} extensions")
    return out


def main(argv):
    try:
        if argv[:1] == ["plan"]:
            ref, sha, repo = os.environ["GITHUB_REF"], os.environ["GITHUB_SHA"], os.environ["GITHUB_REPOSITORY"]
            asked = os.environ.get("GITHUB_EVENT_NAME") == "workflow_dispatch" or int(os.environ.get("GITHUB_RUN_ATTEMPT", "1")) > 1
            head = (git("ls-remote", "origin", ref).split() or [None])[0]
            got = plan(ref, sha, asked, repo, head=head)
            write_outputs(got)
            tell("warning" if got["action"] == "off" else "notice", got["reason"])
            if got["action"] == "ship" and got["lines"] == "0":
                tell("warning", "This build has no release note: docs/help/releases/next.md has no new line. Testers read: "
                     + got["whats_new"])
        elif argv[:1] == ["server"]:
            rev = argv[1] if len(argv) > 1 else "HEAD"
            prod = production_commit(os.environ.get("GITHUB_REPOSITORY", "{owner}/{repo}"))
            hold = server_hold(prod, rev)
            if hold:
                print(hold_words(hold, prod))
                return 3
            print(f"server: a build of {rev} may go out; production runs {prod[:9]}")
        elif argv[:1] == ["same"]:
            n = same_app(argv[1] if len(argv) > 1 else "HEAD")
            if n:
                print(n)
        elif argv[:1] == ["last"]:
            n = last_shipped(argv[1] if argv[1:] else "HEAD")
            if n and not any(ships(p) for p in changed(f"tf/{n}", argv[1] if argv[1:] else "HEAD")):
                print(n)
        elif argv[:1] == ["environment"] and argv[1:2] and argv[1] in ENVIRONMENTS:
            state = environment_state(os.environ.get("GITHUB_REPOSITORY", "{owner}/{repo}"), argv[1])
            if state != "ready":
                raise Stop(f"GitHub has no environment named {argv[1]}" if state == "missing" else state)
            print(f"{argv[1]}: ready, only for the branch {ENVIRONMENTS[argv[1]][0]}")
        elif argv[:1] == ["local-cut"]:
            why = local_cut_blocker(os.environ.get("GITHUB_REPOSITORY", "{owner}/{repo}"), "--store" in argv)
            if why:
                print(why)
                return 3
        elif argv[:1] == ["app-check"]:
            build = argv[argv.index("--build") + 1]
            bad = app_problems(argv[1], build, "--signed" in argv)
            if bad:
                raise Stop("this is not the production app: " + "; ".join(bad))
            print(f"app check: build {build} and its {len(EXTENSIONS)} extensions are the production app")
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except Stop as e:
        if os.environ.get("GITHUB_ACTIONS"):
            tell("error", str(e))
        else:
            print(f"tf: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
