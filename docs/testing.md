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
- When you are done, remove the lane on the test Mac: `ssh <host> 'rm -rf ~/plain-lanes/<lane>'`.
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
- **Nothing.** Docs, scripts, tools and CI files select nothing. A change to the job queue
  (`scripts/lib/plain-remote.zsh`) runs its own tests with `scripts/check.sh --lint`
  (`scripts/lib/plain-remote-test.zsh`: fake hosts in a temp folder, no test Mac, no real slot).

## Waiting in the queue

Jobs wait for a slot in arrival order on each host: a lane that queues its next job right after
one ends lines up behind the jobs already waiting. Priority jobs (the lead's, `PLAIN_PRIORITY=1`)
go first; a both-slot job at the front of a host keeps later one-slot jobs off it until it starts.
Each test Mac has two slots and this Mac one more, or two with `PLAIN_LOCAL_SLOTS=2` (`local`,
`auto:<test Mac>`).

A job says what it needs. By default it is a simulator job: it may boot a simulator, so it takes
one of the host's simulator slots. A job that runs no simulator (a build, macOS package tests,
`scripts/check.sh --lint`, a script) says `PLAIN_REMOTE_KIND=build` in its environment:

```sh
PLAIN_REMOTE_KIND=build ~/.claude/scripts/plain-remote.zsh mac2 <lane> 'scripts/check.sh --lint'
```

`scripts/check.sh` sets it itself when every run of its job is macOS package tests (tier 1 with no
UI or iOS package tests). A host may cap its simulator jobs: `PLAIN_SIM_SLOTS="mac2=1"` in the main
checkout's `scripts/local.env` gives test Mac 2 (16 GB, it swaps with two simulators) one simulator
slot and one slot for build jobs only. A build job takes the build-only slot first and goes past an
older simulator job that waits for the simulator slot. When unsure, leave the default: a simulator
job marked build would put a second simulator on test Mac 2.

The time limit a
caller puts on a queued job counts its wait: give it at least 6 hours. Exit 142 is the caller's
alarm, not a test result. A job stopped while it waited never ran; one that had started may still
be running on the host (the host's queue log gets its line when it ends). How it works: `docs/development.md`, "Test
Macs".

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
  The macOS `swift test` run and the simulator runs do the same: every failure of a run that
  reached all its tests is collected first, then the failed ones run once more, together. Only a
  run cut short (a crash) fails without the second try.
- A test that flakes twice in a week goes into `PlainUITests/quarantine.txt` with a date, a reason
  and the lane that fixes it. Tiers 1 and 2 skip it; tier 3 still runs it.
- A test that fails twice is a failure.

## Writing tests that survive load

The test Macs run several lanes at once: load averages of 50 to 400 are normal (2026-12-09). A
test that passes on a quiet Mac and fails there is broken, not unlucky. The patterns that broke,
and what replaced them (lane flaky-load):

- **Never sleep, then check.** A sleep is a guess about how long something takes. Wait for the
  thing the check reads: the model's own task (`HistoryModel.searchSettled()`), the text the page
  shows (`waitUntilAsync` in WebEngineTests, not "the translator was asked, sleep 100 ms"), the
  end of an actor's queue (`SystemSync.settled()`).
- **Wait for the whole operation, not its first sign.** SystemSync writes the shared file, then
  Spotlight, then Spotlight's record: a test that saw the file and read the record raced the rest.
- **Stop what the test does not test.** Messages' sign-up starts the loops, and their connect syncs
  the account's data on a task of its own; a test that makes the server fail once must close Plain
  first (`closeForTest()`), or that sync takes the failure.
- **A pause orders nothing.** "The old read lands during the search pause" holds on a quiet Mac
  only. Check what must hold in every order (never the old query's rows), then wait for the end.
- **A deadline is a guard against a hang, never a measurement.** Every wait returns as soon as its
  condition holds, so its deadline costs nothing on a pass: 30 s for our own pipelines (Messages'
  `eventually`, SystemSyncTests), 60 s for a wait on WebKit's processes (WebEngineTests'
  `webKitWait`: a page's request took over 15 s to reach the test server) or on TipKit's answer
  (FeatureTipsTests: it came 17.5 s into a 5 s wait while other suites held the main actor). A
  two-second poll was what failed. Raise a deadline only for a wait on something outside Plain, and say why.
- **A product's own time limit is a deadline too.** Where the code under test gives up after a
  short window (the address bar holds the old engine rows 120 ms for an answer), a test whose
  answer is meant to come in time passes a long window (`LiveAddressBarData(holdWindow:)`): a
  loaded Mac delivered even a fake's instant answer past 120 ms (AddressBarDataTests, twice,
  2026-12-10). A test of the late case keeps the real window and a delay well past it.
- **A sleep is fine only for "nothing happens".** A check that something did not happen may wait a
  short while first: a slow Mac makes it pass, never fail. Say so in a comment.
- **Polls stay bounded and say what they waited for**, so a failure names the step.
- **Count the work, not the time.** A unit test that guards an algorithm counts what the algorithm
  does: rows SQLite hands back (`ImportTests`, `SQLITE_TRACE_ROW`), tabs folded
  (`OpenTabSearch.Index.foldCount`). A busy machine can't fail a count, and a return of the slow
  path still does. Time budgets belong to the perf gate (`perf/budgets.json`).
- **Never block Swift's cooperative pool, in the app or a test.** It has one thread per core: 3 on
  the hosted runners. A synchronous system call that waits (the language model's checks, WebKit's
  Screen Time check) goes on a queue of its own (`FoundationSummaryModel.offThePool`). A timer a
  test relies on runs on its own serial queue, not `DispatchQueue.global()`, which gives work a
  thread only while fewer than a core's worth of the process's threads are busy (lane ci-green,
  2026-12-10: `WriterLockTests`, `FoundationSummaryModelTests`).

`scripts/check.sh --lint` counts the sleeps in each test file against
`scripts/lib/test-sleeps.txt` and fails when a file has more: wait for the event instead. A sleep
that must stay (a poll's interval, a "nothing happens" pause) goes into that file on purpose, with
a comment at the sleep (`python3 scripts/lib/test_sleeps.py --update` after removing some).

## Slow tests

Tests too slow for every round (the full cookie-banner index check, the long fuzz cases, the large
seeds) run only with `PLAIN_SLOW_TESTS=1`. Tier 3 sets it; tiers 1 and 2 leave it off.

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
- **`ci/**` branches:** `scripts/ci.sh` (`docs/development.md`, "GitHub Actions").
- Every test job runs `scripts/test.sh`, as a test Mac does: the same retry and FLAKY rule
  ("Flaky tests"; a FLAKY test is an annotation on the run and a line in the job's summary), the
  quarantine for tiers 1 and 2, and a quieted simulator (`PLAIN_SIM_QUIET`). Only the per-test
  time allowance differs: 300 s on the 3-core runners, 120 s on a test Mac.
- A test that fails twice there fails the run. Each job prints `rerun:` lines for what did not
  pass; if a test Mac passes one that the runner fails, the runner found a difference: find its
  cause (the runner has 3 cores, so the Swift cooperative pool has 3 threads), never wave it off.

### Using CI instead of the Mac queue

When the test Macs' queue is long, a lane may run its tier 2 on the hosted runners instead:
`scripts/ci.sh --tier2` runs exactly what a push to `dev` runs. Its green run stands in for
`scripts/check.sh --merge` before a merge into `dev`, and goes into `plain-check.log` (the lane
as `<lane>(ci)`), so `scripts/check.sh --status` sees it; with these limits:

- **It covers** `swift test` (macOS), all package tests on an iPhone 17 simulator, the Check plan
  on the iPhone 17, and the server's tests. Plain `scripts/ci.sh` adds the Smoke plan, Wide, or
  matrix rows on request.
- **It does not cover:** the Check plan on the Duo (tier 2 on a test Mac runs it there too), the
  UI matrix for a UI change (`scripts/matrix.sh --quick` and the sheets read by you, on a test Mac:
  hosted rows have no Device Hub), the perf A/B and the device gate, anything that signs, needs a
  secret, the phone or TestFlight.
- **Only HEAD's committed tree goes up**, as one parentless commit; uncommitted work is not
  tested. The repository is public, so the run's logs and artifacts are too: no secrets, device
  ids or machine names in the tree, the request or anything a test prints.
- **A run that did not pass, or passed with a FLAKY test, is saved before it is deleted.**
  `scripts/ci.sh` writes its failed steps' logs (`failed.log`) and the whole log (`run.log`),
  the failing and flaky tests and their lines (`failures.txt`), the job table and every
  artifact the run lists (the result bundles, build and warm-up logs) to
  `build/ci-runs/<lane>-<run>/` and prints the path. If any of them can't be saved, or a test
  job that did not pass after its tests started left no results (a result bundle; logs for
  `swift test`, shots for a matrix row), or the run had a flaky test or a warm-up retry and
  no artifact at all, the run is kept and its link printed. Every step has a time limit, and
  their sum with the failure upload fits the job's, so the upload always runs. Flaky tests also go into `build/flaky.log`, as `check.sh`'s do. A
  run whose log has a `ci-save:` line (the simulator warm-up needed another try, or failed) is
  saved the same way. A clean pass is deleted unsaved; `--keep` keeps any run.
- **The account runs at most 5 macOS jobs at once**, shared by every lane and `dev`'s own runs (a
  tier-2 run takes 3). When several lanes are waiting, the Mac queue may still be the faster one.

## Where results go

- `scripts/check.sh` copies them to `build/check/<time>/` (`build/check/latest`): `summary.txt`,
  the logs, and the result bundles when something failed. Otherwise the bundles stay on the test
  Mac in `~/plain-lanes/<lane>/build/test/`.
- Every run that FAILED or was FLAKY also keeps its bundles and logs in `build/test-kept/` (outside
  `build/test`, which the next run clears), the newest `PLAIN_KEEP_FAILED` (default 5): a loop of
  repeats keeps each failure's screenshots and recording. `check.sh` brings them back to
  `build/check/<time>/kept/` and removes them from the test Mac; a job of your own finds them in
  the lane folder's `build/test-kept/`.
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
