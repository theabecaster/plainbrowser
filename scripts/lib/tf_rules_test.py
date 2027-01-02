#!/usr/bin/env python3
"""Tests of the TestFlight pipeline's rules and record (tf_rules.py, tf_record.py) on made-up
repositories in a temp folder: no network, no GitHub, no key. scripts/check.sh --lint runs it."""
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import tf_record as record  # noqa: E402
import tf_rules as rules  # noqa: E402

REPO = "o/r"
ENV = dict(GIT_AUTHOR_NAME="T", GIT_AUTHOR_EMAIL="t@t.invalid", GIT_COMMITTER_NAME="T", GIT_COMMITTER_EMAIL="t@t.invalid",
           GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_SYSTEM="/dev/null")
os.environ.update(ENV)
os.environ.pop("GITHUB_ACTIONS", None)
ARTICLE = """---
title: Chats
title_es: Chats
keys: { en: [chat], es: [chat] }
place: none
kind: howto
since: 2612010000
changed: {}
---
Open Messages.
<!-- es -->
Abre Mensajes.
"""


class Repo:
    """A bare origin and a clone of it, holding just what the rules and the help compiler read."""

    def __init__(self):
        self.top = tempfile.mkdtemp(prefix="tf-test-")
        self.origin, self.dir = os.path.join(self.top, "origin.git"), os.path.join(self.top, "work")
        subprocess.run(["git", "init", "-q", "--bare", "-b", "dev", self.origin], check=True)
        subprocess.run(["git", "clone", "-q", self.origin, self.dir], check=True, stderr=subprocess.DEVNULL)
        for name in ("help_build.py", "tf_rules.py", "tf_record.py"):
            os.makedirs(os.path.join(self.dir, "scripts", "lib"), exist_ok=True)
            shutil.copyfile(os.path.join(HERE, name), os.path.join(self.dir, "scripts", "lib", name))
        self.put("project.yml", '    MARKETING_VERSION: "1.2.0"\n')
        self.put("Packages/PlainKit/Sources/BrowserCore/HelpPlace.swift",
                 'case a = "a.b"\nstatic let catalogSince = 2612010000\n')
        self.put("docs/help/chats.md", ARTICLE)
        self.put("docs/help/phrases.json", "{}")
        self.put("docs/help/lines.json", "{}")
        self.put("docs/help/coverage-code.tsv", "area\n")
        self.put("docs/state-rules.md", "# Rules\n")
        self.notes()
        self.put("Plain/App.swift", "1")
        self.put("server/internal/app/app.go", "1")
        self.base = self.commit("start")
        self.push()

    def notes(self, *lines):
        self.put("docs/help/releases/next.md", "---\nversion: 1.2.0\n---\n" + "".join(f"- {x}\n" for x in lines))

    def put(self, path, text):
        full = os.path.join(self.dir, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as f:
            f.write(text)

    def git(self, *args):
        return rules.git(*args, cwd=self.dir).strip()

    def commit(self, message, **files):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def change(self, message, *paths):
        for p in paths:
            self.put(p, message)
        return self.commit(message)

    def push(self):
        self.git("push", "-q", "origin", "HEAD:dev")
        self.git("fetch", "-q", "origin")

    def show(self, path, rev="origin/dev"):
        return self.git("show", f"{rev}:{path}")


class Fake:
    """GitHub's answers: the environments as they should be, and what production runs."""

    def __init__(self, prod, envs=("testflight", "app-store")):
        self.prod, self.envs, self.branches, self.reviewer = prod, envs, {"testflight": ["dev"], "app-store": ["release/*"]}, True
        self.states, self.runs, self.flow = ["success"], [], "active"

    def __call__(self, path):
        if "/environments/" in path:
            name = path.split("/environments/")[1].split("/")[0]
            if name not in self.envs:
                return None
            if path.endswith("deployment-branch-policies"):
                return {"branch_policies": [{"name": b, "type": "branch"} for b in self.branches[name]]}
            r = [{"type": "required_reviewers", "reviewers": [{}]}] if self.reviewer and name == "app-store" else []
            return {"deployment_branch_policy": {"custom_branch_policies": bool(self.branches[name])}, "protection_rules": r}
        if "/statuses" in path:
            return [{"state": s} for s in (self.states if path.split("/")[-2] == "2" else ["success"])]
        if "/deployments?" in path:
            return [{"id": 2, "sha": self.prod}, {"id": 1, "sha": "0" * 40}]
        if "/runs?" in path:
            return {"workflow_runs": self.runs if "in_progress" in path else []}
        return {"state": self.flow}


class RulesTests(unittest.TestCase):
    def setUp(self):
        self.r = Repo()
        self.addCleanup(shutil.rmtree, self.r.top)
        self.gh = Fake(self.r.base)

    def plan(self, sha, ref="refs/heads/dev", asked=False, head=None):
        return rules.plan(ref, sha, asked, REPO, cwd=self.r.dir, get=self.gh, head=head)

    def stops(self, words, *args, **kw):
        with self.assertRaises(rules.Stop) as e:
            self.plan(*args, **kw)
        self.assertIn(words, str(e.exception))

    # --- which paths are in the app ---
    def test_paths(self):
        for p in ("Plain/App.swift", "project.yml", "Config/Signing.xcconfig", "Packages/PlainKit/Package.swift", "Brand/AppIcon.icon/icon.json",
                  "SomethingNew/file", "docs/help/chats.md", "docs/help/lines.json", "scripts/help-build.sh", "scripts/lib/help_build.py",
                  "scripts/tf-ship.sh", ".github/workflows/testflight.yml", "Localization/Localizable.xcstrings"):
            self.assertTrue(rules.ships(p), p)
        for p in ("docs/decisions.md", "docs/help/releases/next.md", "docs/help/releases/2612010000.md", "docs/help/map.tsv", "server/go.mod", "README.md",
                  "tools/plain-friends/help/help-dev.json", "scripts/check.sh", "PlainUITests/A.swift", "Packages/PlainKit/Tests/A.swift",
                  ".github/workflows/ci.yml", "ci_scripts/ci_post_clone.sh"):
            self.assertFalse(rules.ships(p), p)

    # --- ship, or nothing to ship ---
    def test_first_build_ships(self):
        self.assertEqual(self.plan(self.r.base)["action"], "ship")

    def test_docs_and_server_only_ship_nothing_and_say_so(self):
        self.r.git("tag", "tf/2612010001")
        sha = self.r.change("docs", "docs/a.md", "server/internal/app/app.go")
        got = self.plan(sha)
        self.assertEqual(got["action"], "skip")
        self.assertIn("same as in build 2612010001", got["reason"])
        self.assertEqual(self.plan(sha, asked=True)["action"], "ship", "a person's own run always ships")

    def test_a_skipped_run_before_is_not_lost(self):
        self.r.git("tag", "tf/2612010001")
        self.r.change("app", "Plain/App.swift")  # its run was replaced by the next one
        self.assertEqual(self.plan(self.r.change("docs", "docs/a.md"))["action"], "ship")

    def test_only_a_dev_build_with_the_last_builds_tools_leaves_their_tests_out(self):
        self.assertEqual(self.plan(self.r.base)["tools"], "changed", "no build before it")
        self.r.git("tag", "tf/2612010001")
        self.assertEqual(self.plan(self.r.change("app", "Plain/App.swift"))["tools"], "same")
        self.assertEqual(self.plan(self.r.change("tool", "scripts/check.sh"))["tools"], "changed")
        self.assertEqual(self.plan(self.r.change("app 2", "Plain/App.swift"))["tools"], "changed", "no build had them yet")
        self.r.git("tag", "tf/2612010002")
        self.assertEqual(self.plan(self.r.change("flow", "Plain/App.swift", ".github/workflows/ci.yml"))["tools"], "changed")

    def test_an_old_run_cannot_send_testers_back(self):
        old = self.r.change("one", "Plain/App.swift")
        self.r.change("two", "Plain/App.swift")
        self.r.git("tag", "tf/2612010001")
        self.stops("already has newer code", old, asked=True)

    def test_a_rerun_behind_a_docs_commit_is_fine(self):
        sha = self.r.change("one", "Plain/App.swift")
        self.r.change("notes", "docs/a.md")
        self.r.git("tag", "tf/2612010001")
        self.assertEqual(self.plan(sha, asked=True)["action"], "ship")

    def test_going_back_to_an_older_app_ships(self):
        self.r.git("tag", "tf/2612010001")
        self.r.change("new", "Plain/App.swift")
        self.r.git("tag", "tf/2612010002")
        self.r.put("Plain/App.swift", "1")
        sha = self.r.commit("back")
        self.assertEqual(self.plan(sha)["action"], "ship")
        self.assertIsNone(rules.same_app(sha, self.r.dir))

    def test_a_late_record_keeps_its_place(self):
        record.record(2612010002, self.r.base, self.r.dir)
        record.record(2612010001, self.r.base, self.r.dir)
        self.r.git("fetch", "-q", "origin")
        self.assertEqual([e["build"] for e in json.loads(self.r.show("tools/plain-friends/help/help-2612010001.json"))["releases"]], [2612010001])

    def test_a_renamed_app_file_ships(self):
        self.r.git("tag", "tf/2612010001")
        self.r.git("mv", "Plain/App.swift", "docs/App.swift")
        self.assertEqual(self.plan(self.r.commit("move"))["action"], "ship")

    def test_tags_off_the_scale_are_not_builds(self):
        self.r.git("tag", "tf/9")
        self.assertIsNone(rules.last_shipped("HEAD", self.r.dir))

    def test_same_app_sees_a_build_on_another_branch(self):
        self.r.git("checkout", "-q", "-b", "cut")
        self.r.change("notes", "docs/help/releases/next.md")
        self.r.git("tag", "tf/2612010001")
        self.assertEqual(rules.same_app(self.r.base, self.r.dir), 2612010001)
        self.r.git("checkout", "-q", "--detach", self.r.base)
        self.assertIsNone(rules.same_app(self.r.change("app", "Plain/App.swift"), self.r.dir))

    # --- not set up, or not safe ---
    def test_missing_environment_is_a_notice_and_names_none(self):
        self.gh.envs = ()
        got = self.plan(self.r.base)
        self.assertEqual((got["action"], got["environment"]), ("off", ""))

    def test_an_environment_open_to_more_stops(self):
        for branches in ([], ["dev", "main"], ["*"], ["ci/queue/*"], ["release/*"]):
            self.gh.branches["testflight"] = branches
            self.stops("Not safe to ship", self.r.base)

    def test_app_store_needs_a_reviewer(self):
        self.gh.reviewer = False
        self.stops("no required reviewer", self.r.base, ref="refs/heads/release/1.2.0", head=self.r.base)

    def test_only_dev_and_release_branches(self):
        for ref in ("refs/heads/main", "refs/heads/ci/queue/x", "refs/pull/1/merge", "refs/tags/release/1.2.0", "refs/heads/dev2"):
            self.stops("ships nothing", self.r.base, ref=ref)

    # --- the App Store build ---
    def test_release_build(self):
        got = self.plan(self.r.base, ref="refs/heads/release/1.2.0", asked=True, head=self.r.base)
        self.assertEqual((got["action"], got["environment"], got["store"]), ("ship", "app-store", "true"))
        self.stops("must match", self.r.base, ref="refs/heads/release/1.3.0", head=self.r.base)
        self.stops("start a new run", self.r.base, ref="refs/heads/release/1.2.0", head="f" * 40)

    # --- the server ahead of production ---
    CLIENT = "Packages/PlainKit/Sources/Messages/SiteComments/CommentsClient.swift"

    def test_both_sides_changed_holds(self):
        self.stops("Held", self.r.change("both", "server/internal/app/app.go", self.CLIENT))

    def test_a_person_starting_the_run_does_not_lift_the_hold(self):
        self.stops("Held", self.r.change("both", "server/internal/app/app.go", self.CLIENT), asked=True)

    def test_either_side_alone_goes(self):
        self.assertEqual(self.plan(self.r.change("server", "server/internal/app/app.go", "Plain/App.swift"))["action"], "ship")
        self.gh.prod = self.r.git("rev-parse", "HEAD")
        self.assertEqual(self.plan(self.r.change("client", self.CLIENT))["action"], "ship")

    def test_server_tests_do_not_hold(self):
        sha = self.r.change("tests", "server/internal/app/app_test.go", "server/scripts/test.sh", "server/internal/x/testdata/a", self.CLIENT)
        self.assertEqual(self.plan(sha)["action"], "ship")

    def test_any_file_that_names_the_server_counts(self):
        self.r.put("Packages/PlainKit/Sources/ShellUI/New.swift", 'let u = "https://plainbrowser.com/x"')
        self.stops("ShellUI/New.swift", self.r.change("both", "server/internal/app/app.go"))

    def test_the_trailer_clears_what_came_before_it_only(self):
        self.r.change("both", "server/internal/app/app.go", self.CLIENT)
        sha = self.r.commit("cleared\n\nServer: not needed")
        self.assertEqual(self.plan(sha)["action"], "ship")
        self.stops("Held", self.r.change("again", "server/internal/app/app.go", self.CLIENT))

    def test_a_release_behind_production_goes(self):
        self.r.git("checkout", "-q", "-b", "release")
        sha = self.r.change("fix", "Plain/App.swift")
        self.r.git("checkout", "-q", "-b", "later", self.r.base)
        self.gh.prod = self.r.change("both", "server/internal/app/app.go", self.CLIENT)
        self.assertEqual(self.plan(sha)["action"], "ship")

    def test_a_promotion_still_deploying_does_not_count(self):
        sha = self.r.change("both", "server/internal/app/app.go", self.CLIENT)
        self.gh.prod, self.gh.states = sha, ["in_progress"]
        self.stops("does not have", sha)  # the deployment before it is the one that serves
        self.gh.states = ["success", "in_progress"]
        self.assertEqual(self.plan(sha)["action"], "ship")

    # --- the notes ---
    def test_notes_are_only_this_builds(self):
        self.r.notes("New chats: Pin a chat.")
        first = self.r.commit("one")
        self.r.notes("New chats: Pin a chat.", "Fixed chats: **Mute** works again")
        second = self.r.change("two", "Plain/App.swift")
        self.r.push()
        record.record(2612010001, first, self.r.dir)
        self.r.git("fetch", "-q", "origin")
        got = self.plan(second)
        self.assertEqual((got["lines"], got["whats_new"]), ("1", "Mute works again."))

    def test_testers_read_sentences(self):
        text = rules.for_testers([("Fixed", "tab-switcher", "a tab has its picture"), ("New", "x", "**Pin** a chat."), ("New", "y", "**Pin** a chat.")])
        self.assertEqual(text, "A tab has its picture.\nPin a chat.")
        self.assertEqual(rules.for_testers([]), rules.NO_LINES)
        self.assertEqual(rules.for_testers([("Fixed", "icloud-sync", "iCloud sync waits")]), "iCloud sync waits.")
        long = rules.for_testers([("New", "x", f"{i} " + "\U0001F600" * 100) for i in range(60)])
        self.assertLessEqual(len(long.encode("utf-16-le")) // 2, 4000)

    def test_an_empty_next_md_ships_and_is_counted(self):
        got = self.plan(self.r.base)
        self.assertEqual((got["action"], got["lines"], got["whats_new"]), ("ship", "0", rules.NO_LINES))

    # --- the record on dev ---
    def test_record(self):
        self.r.notes("New chats: Pin a chat.")
        sha = self.r.commit("one")
        self.r.notes("New chats: Pin a chat.", "Fixed chats: Later line.")
        self.r.change("later, while it was built", "Plain/App.swift")
        self.r.push()
        before = self.r.git("rev-parse", "origin/dev")
        record.record(2612010001, sha, self.r.dir)
        self.r.git("fetch", "-q", "--tags", "origin")
        self.assertEqual(self.r.git("rev-parse", "tf/2612010001"), sha)
        self.assertEqual(self.r.git("rev-parse", "origin/dev~1"), before, "one commit on top, no force")
        self.assertEqual(set(rules.changed("origin/dev~1", "origin/dev", self.r.dir)), record.allowed(2612010001))
        self.assertIn("Pin a chat", self.r.show("docs/help/releases/2612010001.md"))
        left = self.r.show("docs/help/releases/next.md")
        self.assertNotIn("Pin a chat", left)
        self.assertIn("Later line", left)
        bot = json.loads(self.r.show("tools/plain-friends/help/help-2612010001.json"))
        self.assertEqual(([e["build"] for e in bot["releases"]], bot["build"]), ([2612010001], 2612010001))
        self.assertEqual([e["build"] for e in json.loads(self.r.show("tools/plain-friends/help/help-dev.json"))["releases"]], [2612010001, 0])
        self.assertEqual(self.plan(self.r.git("rev-parse", "origin/dev"))["action"], "ship", "the later lines' build")
        self.assertEqual(self.r.git("worktree", "list").count("\n"), 0, "no worktree left")
        # Again, by hand: nothing changes.
        after = self.r.git("rev-parse", "origin/dev")
        record.record(2612010001, sha, self.r.dir)
        self.r.git("fetch", "-q", "origin")
        self.assertEqual(self.r.git("rev-parse", "origin/dev"), after)

    def test_a_release_build_knows_nothing_of_devs_later_builds(self):
        self.r.git("checkout", "-q", "-b", "release")
        sha = self.r.change("fix", "Plain/App.swift")
        self.r.git("checkout", "-q", "-b", "later", self.r.base)
        self.r.notes("New chats: Something for 1.3.")
        later = self.r.change("dev", "Plain/App.swift")
        self.r.push()
        record.record(2612010001, later, self.r.dir)
        record.record(2612010002, sha, self.r.dir)
        self.r.git("fetch", "-q", "--tags", "origin")
        self.assertEqual([e["build"] for e in json.loads(self.r.show("tools/plain-friends/help/help-2612010002.json"))["releases"]], [2612010002])

    def test_the_records_own_commit_ships_nothing(self):
        record.record(2612010001, self.r.base, self.r.dir)
        self.r.git("fetch", "-q", "--tags", "origin")
        self.assertEqual(self.plan(self.r.git("rev-parse", "origin/dev"))["action"], "skip")

    def test_record_starts_again_when_dev_moved(self):
        real, moved = rules.git, []

        def racing(*args, **kw):
            if args[0] == "commit" and not moved:  # somebody pushes between our fetch and our push
                moved.append(1)
                self.r.git("checkout", "-q", "--detach", "origin/dev")
                self.r.change("other", "Plain/App.swift")
                self.r.git("push", "-q", "origin", "HEAD:dev")
            return real(*args, **kw)
        record.git = racing
        self.addCleanup(setattr, record, "git", real)
        record.record(2612010001, self.r.base, self.r.dir)
        self.r.git("fetch", "-q", "origin")
        self.assertEqual(self.r.git("log", "-1", "--format=%s", "origin/dev~1"), "other")
        self.assertTrue(moved)

    def test_a_refused_push_says_how_to_finish(self):
        hook = os.path.join(self.r.origin, "hooks", "update")
        with open(hook, "w", encoding="utf-8") as f:
            f.write('#!/bin/sh\ncase "$1" in refs/heads/dev) echo "GH013: changes must be made through a pull request" >&2; exit 1;; esac\n')
        os.chmod(hook, 0o755)
        with self.assertRaises(rules.Stop) as e:
            record.record(2612010001, self.r.base, self.r.dir)
        self.assertIn("IS uploaded", str(e.exception))
        self.assertIn("scripts/tf.sh record 2612010001", str(e.exception))

    def test_a_tag_never_moves(self):
        self.r.git("push", "-q", "origin", f"{self.r.base}:refs/tags/tf/2612010001")
        with self.assertRaises(rules.Stop):
            record.record(2612010001, self.r.change("x", "Plain/App.swift"), self.r.dir)

    # --- a cut on this Mac beside the pipeline ---
    def test_local_cut(self):
        self.assertIn("switch it off", rules.local_cut_blocker(REPO, False, self.gh))
        self.assertIsNone(rules.local_cut_blocker(REPO, True, self.gh), "a release build is made only by hand")
        self.gh.flow = "disabled_manually"
        self.assertIsNone(rules.local_cut_blocker(REPO, False, self.gh))
        self.gh.runs = [{"head_branch": "dev", "html_url": "u"}]
        self.assertIn("working on dev", rules.local_cut_blocker(REPO, False, self.gh))
        self.gh.envs, self.gh.runs = (), []
        self.gh.flow = "active"
        self.assertIsNone(rules.local_cut_blocker(REPO, False, self.gh), "before the setup the local way is the way")


class AppCheckTests(unittest.TestCase):
    """A made-up app: only the production one passes."""

    def setUp(self):
        self.top = tempfile.mkdtemp(prefix="tf-app-")
        self.addCleanup(shutil.rmtree, self.top)
        self.app, self.rights = os.path.join(self.top, "Plain.app"), {}
        group = {"com.apple.security.application-groups": [f"group.{rules.BUNDLE_ID}"]}
        keychain = f"ABCDE12345.{rules.BUNDLE_ID}.shared"
        keyed = {**group, "keychain-access-groups": [keychain]}
        app = {**keyed, "com.apple.developer.associated-domains": ["webcredentials:plainbrowser.com"], "com.apple.developer.web-browser": True,
               "aps-environment": "production"}
        for k in ("applesignin", "icloud-container-identifiers", "icloud-services"):
            app[f"com.apple.developer.{k}"] = ["x"]
        for k in ("time-sensitive", "communication"):
            app[f"com.apple.developer.usernotifications.{k}"] = True
        self.info = {
            "": {"PlainKeychainGroup": keychain, "PlainAppGroup": f"group.{rules.BUNDLE_ID}", "PlainDevAuthSecret": ""},
            "widgets": {},
            "share": {"PlainMessagesAPI": f"https://{rules.PROD_HOST}", "PlainKeychainGroup": keychain},
            "notifications": {"PlainMessagesAPI": f"https://{rules.PROD_HOST}", "PlainKeychainGroup": keychain},
        }
        self.have = {"": app, "widgets": group, "share": keyed, "notifications": dict(keyed)}

    def problems(self, signed=True, build="2612010001", suffix=""):
        for name, info in self.info.items():
            path = os.path.join(self.app, "PlugIns", f"{name}.appex") if name else self.app
            os.makedirs(path, exist_ok=True)
            bid = rules.BUNDLE_ID + suffix + (f".{name}" if name else "")
            with open(os.path.join(path, "Info.plist"), "wb") as f:
                plistlib.dump({"CFBundleIdentifier": bid, "CFBundleVersion": "2612010001", **info}, f)
            self.rights[path] = self.have[name]
        return "; ".join(rules.app_problems(self.app, build, signed, self.rights.get))

    def test_the_production_app_passes(self):
        self.assertEqual(self.problems(), "")

    def test_a_dev_server_in_an_extension_is_refused(self):
        self.info["share"]["PlainMessagesAPI"] = f"https://{rules.DEV_HOST}"
        self.assertIn(f"talks to https://{rules.DEV_HOST}", self.problems())

    def test_an_extension_without_a_server_is_refused(self):
        del self.info["notifications"]["PlainMessagesAPI"]
        self.assertIn("names no server", self.problems())

    def test_plain_dev_is_refused(self):
        self.assertIn("not the production app", self.problems(suffix=".dev"))

    def test_a_debug_build_is_refused(self):
        self.problems()
        open(os.path.join(self.app, "Plain.debug.dylib"), "w").close()
        self.assertIn("Debug build", self.problems())

    def test_dev_sign_in_is_refused(self):
        self.info[""]["PlainDevAuthSecret"] = "x"
        self.assertIn("dev server's sign-in", self.problems())

    def test_dev_domains_are_refused(self):
        self.have[""]["com.apple.developer.associated-domains"] = ["webcredentials:dev.plainbrowser.com"]
        self.assertIn("domains are not production's", self.problems())

    def test_push_must_be_production_once_signed(self):
        self.have[""]["aps-environment"] = "development"
        self.assertEqual(self.problems(signed=False), "")
        self.assertIn("push is not production's", self.problems())

    def test_a_lost_entitlement_or_team_is_refused(self):
        self.have["share"] = {}
        self.assertIn("share.appex has no entitlements", self.problems())
        self.info[""]["PlainKeychainGroup"] = f"{rules.BUNDLE_ID}.shared"
        self.assertIn("no team in front", self.problems())

    def test_a_missing_extension_or_wrong_build_is_refused(self):
        self.assertIn("not 2612010002", self.problems(build="2612010002"))
        shutil.rmtree(self.app)
        del self.info["share"]
        self.assertIn("bundle ids", self.problems())


if __name__ == "__main__":
    unittest.main()
