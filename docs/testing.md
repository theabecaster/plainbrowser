# Testing

The one place for Plain's test rules. Commands and device setup are in `docs/development.md`; the
perf gate is in "Perf gate" and "Perf A/B" there.

## The rule

Test every change with `scripts/check.sh`. It picks the tests the change needs and runs them on a
test Mac through the shared job queue (`~/.claude/scripts/plain-remote.zsh`), in one job. Never run
`swift test`, `xcodebuild` or a simulator on the owner's Mac.

| Tier | Command | When | What runs |
|---|---|---|---|
| 1 | `scripts/check.sh` | every fix round | the package test targets the change touches (macOS, and on an iPhone 17 simulator for those with iOS-only tests), and the UI tests of the features it touches on the iPhone 17 |
| 2 | `scripts/check.sh --merge` | before merging into `dev` | all package tests (macOS and an iPhone 17 simulator), the Check plan on the iPhone 17 and the iPhone Duo, the Wide tests the change touches on an iPad |
| 3 | `scripts/check.sh --all` | nightly (CI) and before TestFlight | everything: slow tests too, the full UI suite (Smoke plan) on the iPhone 17 and iPhone Duo, the whole Wide plan on an iPad |

- `--dry-run` prints what would run and why, and runs nothing.
- `--wide` adds the touched Wide tests to tier 1.
- `--host mac1|mac2` picks the test Mac by its alias in `scripts/local.env` (`PLAIN_BUILD_HOSTS`;
  default `PLAIN_TEST_HOST`, else the first one, test Mac 1).
- `--base <ref>` compares with something other than `dev`.
- The lane is `PLAIN_LANE` or the checkout's folder name. Its simulators are `plain-<lane>-*`;
  `scripts/test.sh` makes and deletes them.
- When you are done, remove the lane on the test Mac: `ssh <host> 'rm -rf ~/plain-lanes/<lane>'`
  (after `--all`, also `<lane>-countdown` on test Mac 2).
- Tier 2 prints whether the perf A/B is needed: it is when app sources changed
  (`Packages/PlainKit/Sources`, `Plain/`, `PlainWidgets/`, `project.yml`). Test-, script- and
  doc-only changes skip it. The lead runs it, `scripts/perf-ab.sh perf-baseline` (against the tag
  `perf-baseline`), alongside the merge and the release: it never holds either, and a metric it
  finds worse gets a quick follow-up fix (`docs/workflow.md`, "Perf and devices").

## How tier 1 picks

From `git diff dev...HEAD` plus uncommitted and untracked files:

- **Package tests.** A file under `Packages/PlainKit/Sources/<Target>` selects every test target
  that depends on `<Target>`, directly or through others. `check_select.py` reads this from
  `Package.swift`, so a new target needs nothing here. A file under `Tests/<Target>` selects that
  target. They run as `swift test --filter '^(<Target>|...)\.'`.
- **UI tests.** `PlainUITests/features.json` maps each feature's source paths to its UI test
  classes or single tests. A changed UI test file selects its own classes.
- **Fallbacks.** An app or UI-module file (`Plain/`, `ShellUI`, `FeatureUI`, `TabGalleryUI`,
  `DesignSystem`, `WidgetUI`) that no feature claims selects the Check plan. Engine and data
  modules that no feature claims run only their package tests; tier 2 runs the Check plan.
- **Nothing.** Docs, scripts, tools and CI files select nothing.

## The plans

| Plan | What | Runs in |
|---|---|---|
| `Check` | 29 end-to-end flows on phone-size screens, no real network, plus `PlainTests` (App Intents in the app) | tier 2, CI on every push to `dev` |
| `Wide` | the tests that need a window at least 600 pt wide: split view, sidebar, strip, side pane, top bar, the Duo's inner screen, iPad splits | tier 2 (touched ones), tier 3 |
| `Smoke` | every UI test except `PerfTests`: the full UI suite | tier 3 |
| `Perf` | `PerfTests` | `perf-ab.sh`, `perf-gate.sh` |

The Check plan names one test per flow, the fastest that proves it: launch, the intro, relaunch,
type and go, back and forward, suggestions, the bars, pull to refresh, the address field, the
switcher, tab swipes, restore after a relaunch, new tab, close and reopen, tab search, private tabs
and the private lock, the search sheet, Reader, the reading list's offline copy, downloads, the
blocked page, import, History, Appearance, the edge swipe back, and a link from another app.

Wide runs on an iPad Pro 13-inch simulator (1032 pt wide upright), because `simctl` cannot unfold
the Duo. A phone never launches the Wide tests just to skip them. `PLAIN_WIDE=1`
(`TEST_RUNNER_PLAIN_WIDE=1` through xcodebuild) runs them anyway; `0` skips them on every phone,
the Duo too.

## The feature map

`PlainUITests/features.json`: `feature: {about, paths, classes}`. Paths are globs (`*` inside a
folder, `**` across folders). A class entry is `Class` (all of it), `Class/test` (one test),
`PlainTests`, or `@Check` (the Check plan).

Keep it true. When you add a source file, a feature or a UI test class, add it to the map. When you
rename or delete a test, fix the map and the plans in the same commit. `scripts/check.sh --lint`
(also run by every `check.sh` and by CI) fails when a path matches no file or a class or test
does not exist.

## Flaky tests

- A failed test runs once more, alone. If it passes, it is **FLAKY**: the summary says so, and it
  goes into `build/flaky.log` (time, lane, commit, test). The run counts as passed, never silently.
- A test that flakes twice in a week goes into `PlainUITests/quarantine.txt` with a date, a reason
  and the lane that fixes it. Tiers 1 and 2 skip it; tier 3 still runs it.
- A test that fails twice is a failure.

## Slow tests

Tests too slow for every round (the full cookie-banner index check, the long fuzz cases, the large
seeds) run only with `PLAIN_SLOW_TESTS=1`. Tier 3 sets it; tiers 1 and 2 leave it off.

## The countdown model

`CountdownModelTests` (the executable specification of the chat countdown,
`docs/research/chat-timer-plan.md` §13.8) searches every interleaving of its events to a cap set by
`PLAIN_COUNTDOWN_MODEL`, never by `PLAIN_SLOW_TESTS`:

| Cap | Value | Where | Size and time |
|---|---|---|---|
| smoke | unset (default) | tiers 1 and 2, and tier 3's package run | 150,000 states per depth, every seed to depth 4, 400 walks per seed; minutes |
| full | `full` | `check.sh --all` only, as its own job | 2 million states per depth, every seed to depth 6, 4,000 walks per seed; about an hour |
| slow | `slow` | by hand only | 8 million states per depth, every seed to depth 7, 20,000 walks per seed; hours |

- `check.sh --all` queues the full cap as a second job, alongside the main one: build kind
  (`PLAIN_REMOTE_KIND=build`, no simulator), pinned to test Mac 2 (`mac2`, or
  `PLAIN_COUNTDOWN_HOST`), in its own lane folder (`<lane>-countdown`). An hour-long search never
  holds this Mac's single slot or a simulator slot, so other lanes do not wait behind it.
- A change to the model runs tier 1 as usual (smoke). Before the model lane is called ready, it
  runs the full cap once on its final commit, the same way: one build job on test Mac 2.

## CI

`.github/workflows/ci.yml`, on GitHub's free hosted runners (never a larger runner label):

- **Push to `dev`:** `swift test`, the package tests on an iPhone 17 simulator, and the Check
  plan on the iPhone 17. This is the record `scripts/testflight.sh` reads.
- **Nightly, 09:17 UTC, on `dev`:** tier 3. `swift test` with the slow tests, the package tests on
  iOS, Smoke in 3 shards each on the iPhone Duo and iPhone 17, and Wide in 2 shards on an iPad.
  GitHub runs schedules only from the default branch (`main`), so the nightly starts once this
  `ci.yml` reaches `main`. Until then, start it by hand: Actions, CI, Run workflow.
- **The server (Go, `server/`), on every push to `dev` and nightly:** `go vet ./...`, then
  `server/scripts/test.sh -race ./...` on an Ubuntu runner, against a throwaway Postgres from the
  runner's own install (the flow tests need it). A `ci/**` request runs it with `"server": true`.
- **`ci/**` branches:** `scripts/ci.sh`, as before.
- A hosted failure is a filter, not a verdict (`docs/research/build-test-speed.md`, 2.2). The
  3-core runners time out tests that pass on a test Mac. Each UI job prints `rerun:` lines; rerun
  those on a test Mac before you call them failures.

## Where results go

- `scripts/check.sh` copies them to `build/check/<time>/` (`build/check/latest`): `summary.txt`,
  the logs, and the result bundles when something failed. Otherwise the bundles stay on the test
  Mac in `~/plain-lanes/<lane>/build/test/`.
- A tier-2 or tier-3 result for a committed, clean tree goes into `plain-check.log` in the
  repository's shared git folder, so every worktree on this Mac sees it.
- `scripts/check.sh --status [rev]` says whether a commit has a green tier-2 result: a passing
  `check.sh --merge` or `--all` of the same tree, or the CI run for the push to `dev`.
  `scripts/testflight.sh` runs it and warns when there is none. It never blocks a release.

## Other runners

- `scripts/test.sh`: what `check.sh` runs on the test Mac. Options: `--swift`, `--package-ios`,
  `--plan`, `--only`, `--skip`, `--devices duo,17,ipad`, `--no-ui`, `--no-retry`, `--slow`.
  With no options it runs all of `swift test` and the Smoke plan on the Duo and iPhone 17.
- `scripts/matrix.sh`: screenshots per screen class for UI changes. Narrow it to the screens the
  change touches with `--rows` and `-only-testing:` (`docs/device-matrix.md`).
- `scripts/perf-ab.sh`, `scripts/perf-gate.sh`: perf (`docs/development.md`).
- `scripts/ci.sh`: any of the above on hosted runners, for a lane.
