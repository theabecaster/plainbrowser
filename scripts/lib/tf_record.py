#!/usr/bin/env python3
"""Records an uploaded build: the tag tf/<build> on its commit, then its note and the bot's help on dev.

    tf_record.py <build> <commit>

The pipeline's record job runs it after the upload (docs/development.md, "TestFlight"); by hand,
`scripts/tf.sh record <build>` finishes what a failed one left. Running it twice changes nothing.

The commit on dev holds only: docs/help/releases/<build>.md, docs/help/releases/next.md (without the
lines this build shipped; lines added since stay), tools/plain-friends/help/help-<build>.json and
help-dev.json. That is checked before the push. If dev moved, it starts again from the new dev. It
never forces. A push made with the workflow's own token starts no workflow, and the files are not in
the app, so a build never leads to another build.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if __name__ == "__main__":
    sys.path.insert(0, os.path.join(ROOT, "scripts", "lib"))
import help_build as hb  # noqa: E402
import tf_rules as rules  # noqa: E402
from tf_rules import Stop, git  # noqa: E402

RELEASES = "docs/help/releases"
BOT = "tools/plain-friends/help"


def allowed(build):
    return {f"{RELEASES}/{build}.md", f"{RELEASES}/next.md", f"{BOT}/help-{build}.json", f"{BOT}/help-dev.json"}


def note(version, lines, cut=None):  # cut: the build's own number, so a late record keeps its place
    head = f"---\nversion: {version}\n" + (f"cut: {cut}\n" if cut else "") + "---\n"
    return head + "".join(f"- {k} {a}: {t}\n" for k, a, t in lines)


def compile_help(tree, name):
    """The bot's copy `name` as that tree's own sources make it."""
    r = subprocess.run([sys.executable, "-I", os.path.join(tree, "scripts", "lib", "help_build.py"), "bot", name],
                       capture_output=True, text=True)
    if r.returncode:
        raise Stop(f"could not compile the bot's help ({name}): {r.stderr.strip()[:300]}")


def tag(build, sha, cwd):
    name = f"tf/{build}"
    there = git("ls-remote", "origin", f"refs/tags/{name}", cwd=cwd).split()
    if there:
        if there[0] != sha:
            raise Stop(f"the tag {name} is already on another commit ({there[0][:9]})")
        return
    # By hand the tag may exist here already; it must be the same commit then.
    have = git("rev-parse", "-q", "--verify", f"refs/tags/{name}^{{commit}}", cwd=cwd, check=False)
    if have and have.strip() != sha:
        raise Stop(f"the local tag {name} is on another commit ({have[:9]})")
    git("push", "-q", "origin", f"{sha}:refs/tags/{name}", cwd=cwd)


def commit_on_dev(build, sha, cwd):
    """One try: True when pushed or already there, False when dev moved meanwhile."""
    git("fetch", "-q", "origin", "+refs/heads/dev:refs/remotes/origin/dev", cwd=cwd)
    if f"{build}.md" in rules.tree_notes("origin/dev", cwd):
        return True
    version = rules.marketing_version(sha, cwd)
    lines = rules.pending_lines(sha, "origin/dev", cwd)
    tmp = tempfile.mkdtemp(prefix="tf-record-")
    built, dev = os.path.join(tmp, "built"), os.path.join(tmp, "dev")
    try:
        git("worktree", "add", "-q", "--detach", built, sha, cwd=cwd)
        git("worktree", "add", "-q", "--detach", dev, "origin/dev", cwd=cwd)
        own = note(version, lines, build)
        # The bot's copy for this build: the articles of the build's own commit, with the notes of the builds in its history.
        # A release branch does not know the builds dev made after it, nor their articles.
        known = {f"{n}.md" for n in rules.tf_tags(cwd, merged=sha) if n < build}
        for name in known & set(rules.tree_notes("origin/dev", cwd)):
            shutil.copyfile(os.path.join(dev, RELEASES, name), os.path.join(built, RELEASES, name))
        for tree in (built, dev):
            hb.write(os.path.join(tree, RELEASES, f"{build}.md"), own)
        compile_help(built, str(build))
        os.makedirs(os.path.join(dev, BOT), exist_ok=True)
        shutil.copyfile(os.path.join(built, BOT, f"help-{build}.json"), os.path.join(dev, BOT, f"help-{build}.json"))
        # next.md on dev keeps every line this build did not ship.
        path = os.path.join(dev, RELEASES, hb.NEXT)
        with open(path, encoding="utf-8") as f:
            waiting = rules.note_lines(f.read(), hb.NEXT)
        hb.write(path, note(rules.marketing_version("origin/dev", cwd), [x for x in waiting if x not in lines]))
        compile_help(dev, "dev")
        git("add", "-A", "--", RELEASES, BOT, cwd=dev)
        staged = {x for x in git("diff", "--cached", "--name-only", "--no-renames", "-z", cwd=dev).split("\0") if x}
        extra = staged - allowed(build)
        if extra or not staged:
            raise Stop(f"the record of build {build} would change {sorted(extra) or 'nothing'}; nothing was pushed to dev")
        git("commit", "-q", "-m", f"Release notes of TestFlight build {build}", "-m", "Parity: none", cwd=dev)
        r = subprocess.run(["git", "push", "origin", "HEAD:refs/heads/dev"], cwd=dev, capture_output=True, text=True)
        if r.returncode == 0:
            return True
        if re.search(r"non-fast-forward|fetch first|cannot lock ref|stale info", r.stderr):
            return False
        raise Stop(f"GitHub refused the push to dev: {r.stderr.strip()[-300:]}")
    finally:
        for tree in (built, dev):
            git("worktree", "remove", "--force", tree, cwd=cwd, check=False)
        shutil.rmtree(tmp, ignore_errors=True)


def record(build, sha, cwd, tries=6):
    try:
        tag(build, sha, cwd)
        for _ in range(tries):
            if commit_on_dev(build, sha, cwd):
                return
        raise Stop(f"dev moved {tries} times in a row")
    except Stop as e:
        raise Stop(f"Build {build} IS uploaded, but its record is not finished: {e}. "
                   f"Finish it by hand from an up-to-date checkout: scripts/tf.sh record {build} {sha[:12]}") from e


def main(argv):
    if len(argv) != 2 or not re.fullmatch(r"[1-9]\d{9}", argv[0]):
        print(__doc__, file=sys.stderr)
        return 2
    try:
        cwd = os.getcwd()
        sha = git("rev-parse", "--verify", f"{argv[1]}^{{commit}}", cwd=cwd).strip()
        record(int(argv[0]), sha, cwd)
        print(f"build {argv[0]} is recorded: tag tf/{argv[0]}, its note and the bot's help are on dev")
    except Stop as e:
        if os.environ.get("GITHUB_ACTIONS"):
            rules.tell("error", str(e))
        else:
            print(f"tf: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
