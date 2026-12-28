# Plain

Plain is an iOS web browser built for speed and feel. It has a UIKit shell, uses `WKWebView`, and is designed for iPhone Duo first while working on every iPhone. Swift 6, iOS 27.2+.

## Layout

- `project.yml`: XcodeGen spec. The `.xcodeproj` is generated and not committed, so run `xcodegen generate` after pulling.
- `Packages/PlainKit`: all app code, split into modules. The app target (`Plain/`) and its three extensions (`PlainWidgets/`, `PlainNotifications/`, `PlainShare/`) are thin wrappers.
- `server/`: Plain's Go server (Messages, Site Comments, summary reports, and the web pages that serve `docs/privacy.md` and `docs/terms.md`).
- `Brand/`: app icon (Icon Composer `.icon`) and color identity.
- `scripts/`: build, test, install, screenshot and perf gate. See `docs/development.md`; tests: `scripts/check.sh`, `docs/testing.md`.
- `docs/`: `testing.md` (how to test a change: tiers, plans, flaky tests, CI), `architecture.md` (modules and data flow), `decisions.md` (what was chosen and why), `feedback.md` (owner feedback from testing, open and done), `development.md` (commands and device setup), `perf-log.md` (perf numbers per merge), `research/notes.md` (verified API facts), `research/design-audit.md` (comparison with reference browsers), `ui-reference.md` (interface rules: settings, menus, chrome, wording), `ui-motion.md` (glyphs, motion tokens, transitions), `state-rules.md` (which control shows in which state), `device-matrix.md` (the screens every UI change is checked on), `workflow.md` (the build loop), `privacy.md` and `terms.md` (the public privacy policy and terms; the server serves copies that must stay identical), the Messages specs (`messages-protocol.md`, `messages-api.md`, `messages-auth.md`, `messages-storage.md`, `messages-moderation.md`, `messages-account-data.md`, `messages-operations.md`, `messages-prod-deploy.md`, `messages-followups.md`), the App Store docs (`app-store-readiness.md`, `app-store-submission.md`, `app-review-guide.md`), `polish-backlog.md` (small open polish items), and `plan.md` (the original build plan; where it disagrees, the code and `decisions.md` win).

## Rules

- **Opinionated and simple.** Plain makes the decisions in its internal logic. Users get the fewest possible settings and options. Add a setting only when no single default can be right for most people, and prefer a smart automatic behavior over a toggle. Per-site choices are remembered automatically, not configured. Options live in menus on the thing they act on. Every value Plain decides goes in `FixedChoices.swift` with a reason. See `docs/ui-reference.md`.
- **Every control earns its place in the current state.** See `docs/state-rules.md`.
- **Tests gate every change.** Test with `scripts/check.sh` on the merge train: a lane runs tier 1 (the suites its change touches, every fix round) and is READY on those; the lead merges READY lanes into `dev` in batches, and every push to `dev` that changes the app becomes a TestFlight build by itself on GitHub's Macs (`docs/development.md`, "TestFlight"); run `scripts/tf.sh before` first. The full regression set runs once, on the release branch after the freeze ("Git", below); no full set runs per merge or per night. Small runs that share a build go in one job, and nothing is tested twice on the same code (owner, 2026-12-23). A lane whose files do not overlap `dev`'s new commits merges without a retest. Every build, test and perf job runs through the shared job queue (`~/.claude/scripts/plain-remote.zsh`) on a test Mac or this Mac (`local`). This Mac (the owner's) runs jobs only through the same queue: two slots, one of which may run a simulator (`PLAIN_SIM_SLOTS` `local=1`); nothing runs outside the queue, but the TestFlight and App Store builds GitHub makes. A failing test blocks the change; a FLAKY one is reported, never ignored. See `docs/testing.md`.
- **Performance is a requirement, and it never holds a release.** Nothing slower stays on `dev`. Lanes do not chase millisecond budgets mid-lane: a lane ships when its tests pass; budgets that a lane's change misses are logged in `docs/perf-log.md` and fixed in the end-of-work perf pass (`scripts/perf-ab.sh perf-baseline` against the tag `perf-baseline`, fix loop until every metric is at or below baseline). A perf lane (whose purpose is speed) still proves its own gain. A TestFlight build ships when the tests pass; a metric the A/B finds worse (exit 1 or 4) is fixed in a follow-up build. Perf runs on simulators; the device gate, `scripts/perf-gate.sh --device`, runs once at the end of a body of work (`docs/device-matrix.md`, "Device pass"). Budgets live in `perf/budgets.json`.
- **Devices come last.** Device tests use the spare test iPhone on the owner's Mac. The owner's own Duo is never used unless he says it is free; then Plain Dev only, launched silently, no settings changed, nothing deleted.
- **Layers point one way:** UI → WebEngine/ContentBlocking/Reader → Storage → BrowserCore. `BrowserCore` and `Storage` never import UIKit or WebKit.
- **One owner per piece of state.** `TabStore` owns tabs. Each `Tab` owns its own state. The web view pool owns every `WKWebView`; UI code never creates one.
- **The main thread is for UI only.** No disk, network, database or decoding work on it.
- **Every user-visible interaction gets a signpost** in `PerfSignposts`.
- **No frameworks for architecture.** No TCA, DI, coordinator or reactive libraries. Use plain types, initializer injection, `@Observable` and async/await. Every dependency needs a reason in `docs/decisions.md`.
- **UIKit for the hot paths:** shell, web views, tab gallery, gestures, transitions. SwiftUI is for low-frequency screens only.
- **Every screen we support.** Every UI change runs `scripts/matrix.sh --quick` for the screens and states it touches (`--rows` and `-only-testing:` narrow it) before it is handed back, and the lead reads the contact sheets. The full matrix runs once per release, on the release branch. See `docs/device-matrix.md`.
- **Layout comes from size classes and view bounds.** Never use `UIScreen.main`, device model or orientation.
- **Simulators:** every Mac has one set per test slot, plainly named ("iPhone 17", "iPhone 17 (2)"), made and reset by `scripts/lib/sim.zsh`. Never create, delete or boot simulators by hand; `scripts/sim-set.sh --list` shows them.
- **Clean up when you finish.** Remove build output, test results, traces and screenshots you made. Remove your worktrees and merged branches. Leave the repo, its folders and the machine clean and ready for the next person. Proof and deliverables are kept, in `build/<name>-proof/` (gitignored) or in `docs/`, never only in a temp folder.

## Git

- **Branches.** `main` is production: what is in the App Store, nothing else. `dev` is what is on TestFlight and the work after it. `release/<version>` is one App Store version, named with the full version number, made when its App Store build is cut. Only one release is in the making at a time: a bug found in production is fixed in `dev` and ships with the next release. No separate patch line, unless the owner asks for one.
- **How a release goes** (owner, 2026-12-28; 1.1.0 finishes on its `release/1.1.0` as it began):
  1. **Build it.** Work lands on `dev`, and every push that changes the app goes to TestFlight.
  2. **Cut.** When everything planned is on `dev` and the owner says it is ready, create `release/<version>` from `dev` at the commit the App Store build is made of, not before. It takes only fixes the release needs, and each goes back to `dev` at once. New features go to `dev`, for the release after.
  3. **Test everything.** The full regression runs on the release branch, on the commit that will be submitted: all tests (`scripts/check.sh --all`), the full screen matrix, the speed comparison, the device pass and the rehearsal of App Review's path. What it finds is fixed there, and only what the fix can reach is tested again.
  4. **Build and submit.** Start the App Store build by hand on `release/<version>` (`docs/development.md`, "App Store build"); the owner approves it on GitHub, and it goes on the App Store version and to TestFlight. Submitting to App Review is a separate step, after the owner's yes. A fix from review is committed on the release branch and goes back to `dev`.
  5. **Release.** Once the version is live in the App Store, merge `release/<version>` into `main` and tag `main` `v<version>`. `main` never moves before the version is out.
  6. **Bring it back.** Merge `main` into `dev`: that is how `dev` surely has every fix made after the cut. Raise `dev`'s `MARKETING_VERSION` **in the same push**: Apple takes no build of a released version, and the pipeline stops with that reason.
- A change made on `main` itself (a link, a doc) goes back to `dev` at once.
- The release branch and its tag stay after the release: they are the record of what shipped. The newest shipped release branch and `main` are the same commit.
- **Never put a secret, a cache or a pull request trigger near `.github/workflows/testflight.yml`**, and never add its key as a repository secret: the App Store Connect key lives in two GitHub environments only.
- Work branches start from `dev`, merge back into `dev`, and are deleted, with their worktrees, once merged.
- A bug TestFlight testers hit gets a small hotfix lane: fix, `dev`, and the push makes the TestFlight build.
- Commit small and often, then push.
- Never commit secrets, device IDs or machine names. Local values go in the gitignored `scripts/local.env`; the test Macs are `mac1` and `mac2` there (`PLAIN_BUILD_HOSTS`), and docs call them test Mac 1 and test Mac 2.
- License: AGPL-3.0-only. Code from other projects must use a compatible license, recorded in `docs/decisions.md`.
