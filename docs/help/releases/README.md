# Release notes for Plain Team's help

Each TestFlight build gets one note, for the assistant and for TestFlight's testers. The bot uses it to
tell someone on an older build that a feature comes in a newer version of Plain, and to answer
"where did X go" (docs/research/team-assistant-next.md, section 1).

- `next.md` holds the lines of changes that no TestFlight build has yet.
- `<build>.md` is a shipped build's note. The TestFlight pipeline writes it to `dev` after the upload
  (`docs/development.md`, "TestFlight") and takes those lines out of `next.md`; lines added meanwhile
  stay. A build with no line still goes out: the run warns, and its note is empty. A cut on a Mac
  (`scripts/testflight.sh`) renames `next.md` instead, and refuses when it has no lines.
- **Testers read these lines too:** the pipeline's "What to Test" is the text after the colon, one
  sentence a line. So write each as a whole sentence a person can read alone.
- The notes go only into the bot's copies (`tools/plain-friends/help/help-<build>.json`,
  `help-dev.json`). They are never in the app. The text is public, like the articles.

## How a lane adds a line

A lane that adds, changes or removes something a person sees adds one line to `next.md` in the
same change:

Made-up examples of the form (not real changes):

```
- New split-tabs: Two tabs side by side: drag a tab and hold it over another.
- Changed page-appearance: <what moved, and where it is now>.
- Removed <article-id>: **<the control that is gone>** is gone; <what to use instead>.
- Fixed find-on-page: <what works now that did not>.
```

- The kind is New, Changed, Removed or Fixed.
- The id is the article (`docs/help/<id>.md`) that explains it. A Removed line may name an article
  that is gone.
- One line, at most 160 characters, plain words, control names as the app shows them. A path
  (`A › B`) or a **bold** name must be a string the app has, as in the articles. In a Removed
  line, put the control that is gone in bold; only its replacement is checked.
- No dates, no "soon", no promises. Never a version: the cut writes the version this build
  carries (`project.yml`'s `MARKETING_VERSION`) into the note's front matter.
- Then run `scripts/help-build.sh` and commit `help-dev.json` with the line.

An article whose `since` is a shipped build must be named in that build's note.
`python3 -I scripts/help-lint.py` checks all of this.
