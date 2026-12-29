# Testing

The one place for Plain's test rules. Commands and device setup are in `docs/development.md`; the
perf gate is in "Perf gate" and "Perf A/B" there.

## The rule

Test every change with `scripts/check.sh`. It picks the tests the change needs and runs them
through the shared job queue (`~/.claude/scripts/plain-remote.zsh`), in one job, on a test Mac or
on this Mac (`--host local`). This Mac (the owner's) runs jobs only through the same queue: two
slots, one of which may run a simulator (`PLAIN_SIM_SLOTS` `local=1`); nothing runs outside the
queue.

Plain uses a merge train. A lane runs tier 1 (the suites its change touches) and is READY on those.
The lead merges READY lanes into `dev`, and a push that changes the app becomes a TestFlight build by
itself (`docs/development.md`, "TestFlight"): lint and a Release compile gate it there, never the test sets. The full regression
set (tier 3) runs once, on the release branch after the freeze, and what it finds is fixed there
(owner, 2026-12-23; `AGENTS.md`, "Git"). A lane
whose files do not overlap `dev`'s new commits merges without a retest.

| Tier | Command | When | What runs |
|---|---|---|---|
| 1 | `scripts/check.sh` | every fix round (lane READY) | the package test targets the change touches (macOS, and on an iPhone 17 simulator for those with iOS-only tests), and the UI tests of the features it touches on the iPhone 17 |
| 2 | `scripts/check.sh --merge` | when a merge is risky enough for more than its own tests | all package tests (macOS and an iPhone 17 simulator), the Check plan on the iPhone 17 and the iPhone Duo, the Wide tests the change touches on an iPad |
| 3 | `scripts/check.sh --all` | once per release, on the release branch | everything: slow tests too, the full UI suite (Smoke plan) on the iPhone 17 and iPhone Duo, the whole Wide plan on an iPad |

- `--dry-run` prints what would run and why, and runs nothing.
- `--wide` adds the touched Wide tests to tier 1.
- `--host mac1|mac2|local` picks the host: a test Mac alias in `scripts/local.env`
  (`PLAIN_BUILD_HOSTS`), its ssh name, or `local` (this Mac, through the queue); default
  `PLAIN_TEST_HOST`, else the first one, test Mac 1.
- `--base <ref>` compares with something other than `dev`.
- The lane is `PLAIN_LANE` or the checkout's folder name. Simulators come from the Mac's set
  (`scripts/lib/sim.zsh`); each job claims a set, resets the devices it uses and shuts them down.
- When you are done, remove the lane on the test Mac: `ssh <host> 'rm -rf ~/plain-lanes/<lane>'`
  (after `--all`, also `<lane>-countdown` on test Mac 2).
- Tier 2 prints whether the perf A/B is needed: it is when app sources changed
  (`Packages/PlainKit/Sources`, `Plain/`, `PlainWidgets/`, `project.yml`). Test-, script- and
  doc-only changes skip it. Lanes do not chase millisecond budgets mid-lane: a lane ships when its
  tests pass, budgets a lane's change misses are logged in `docs/perf-log.md`, and they are fixed in
  the end-of-work perf pass (`scripts/perf-ab.sh perf-baseline` against the tag `perf-baseline`, fix
  loop until every metric is at or below baseline; `docs/workflow.md`, "Perf and devices"). A perf
  lane (whose purpose is speed) still proves its own gain.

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
- **Nothing.** Docs, scripts, tools and CI files select nothing (Plain Team's retrieval gate is the
  one exception: a change in `tools/plain-friends/` or `docs/help/` runs it, "Plain Team's eval"). A change to the job queue
  (`scripts/lib/plain-remote.zsh`) runs its own tests with `scripts/check.sh --lint`
  (`scripts/lib/plain-remote-test.zsh`: fake hosts in a temp folder, no test Mac, no real slot; its
  tests run 12 at a time, about 40 s on a quiet Mac).

## Waiting in the queue

Jobs wait for a slot in arrival order on each host: a lane that queues its next job right after
one ends lines up behind the jobs already waiting. Priority jobs (the lead's, `PLAIN_PRIORITY=1`)
go first; a both-slot job at the front of a host keeps later one-slot jobs off it until it starts.
Each test Mac has two slots, and this Mac has two slots (`PLAIN_LOCAL_SLOTS=2`, `local`,
`auto:<test Mac>`), one of which may run a simulator (`PLAIN_SIM_SLOTS` `local=1`). Nothing runs on
this Mac outside the queue. When the line is long, a job may ask for one of GitHub's Macs by name
(`actions`; "CI", below, says for what): 4 slots, one job per lane. `auto:` never picks them.

A job says what it needs. By default it is a simulator job: it may boot a simulator, so it takes
one of the host's simulator slots. A job that runs no simulator (a build, macOS package tests,
`scripts/check.sh --lint`, a script) says `PLAIN_REMOTE_KIND=build` in its environment:

```sh
PLAIN_REMOTE_KIND=build ~/.claude/scripts/plain-remote.zsh mac2 <lane> 'scripts/check.sh --lint'
```

`scripts/check.sh` sets it itself when every run of its job is macOS package tests (tier 1 with no
UI or iOS package tests). A host may cap its simulator jobs: `PLAIN_SIM_SLOTS="mac2=1 local=1"` in
the main checkout's `scripts/local.env` gives test Mac 2 (16 GB, it swaps with two simulators) and
this Mac (`local`) one simulator slot and one slot for build jobs only. On such a host a build job
runs only in the build-only slot, never in the simulator slot, and goes past an older simulator job
that waits for the simulator slot. So a simulator job never waits behind a build while a slot is
free. The cost: two build jobs on that host run one after the other, even when the simulator slot
is idle; send the second to the other test Mac. When unsure, leave the default: a simulator job marked build would put a second simulator on a capped
host.

The time limit a
caller puts on a queued job counts its wait: give it at least 6 hours. Exit 142 is the caller's
alarm, not a test result. A job stopped while it waited never ran. A job stopped while it runs
ends on the host too: kill its `plain-remote.zsh` client (TERM, INT, HUP or KILL, or its ssh dies)
and the host stops the job's whole process tree (TERM, KILL 30 s later) and frees its slot, at
once (within 5 s for KILL). A network drop does not stop it: only 10 minutes without a word from
the client do. Clients from before 2026-12-15 lack this: their jobs keep running until killed on
the host by pid. How it works: `docs/development.md`, "Test
Macs".

## The plans

| Plan | What | Runs in |
|---|---|---|
| `Check` | 29 end-to-end flows on phone-size screens, no real network, plus `PlainTests` (App Intents in the app) | tier 2 |
| `Wide` | the tests that need a window at least 600 pt wide: split view, sidebar, strip, side pane, top bar, the Duo's inner screen, iPad splits | tier 2 (touched ones), tier 3 |
| `Smoke` | every UI test except `PerfTests`: the full UI suite | tier 3 |
| `Perf` | `PerfTests` | `perf-ab.sh`, `perf-gate.sh` |

The Check plan names one test per flow, the fastest that proves it: launch, the intro, relaunch,
type and go, back and forward, suggestions, the bars, pull to refresh, the address field, the
switcher, the phone bar's grabber, tab swipes, restore after a relaunch, new tab, close and reopen, tab search, private tabs
and the private lock, the search sheet, Reader, the reading list's offline copy, downloads, the
blocked page, import, History, a favorite added and edited from the field (its sheet's Done
returns to the field; missed until fix-hold-keyboard-guard broke it, 2026-12-16), Appearance, the edge swipe back, a link from another app, and a
held message and a held countdown under their menu (nothing moves; on the test Macs they skip, see
"A keyboard with no first responder").

Wide runs on an iPad Pro 13-inch simulator (1032 pt wide upright), because `simctl` cannot unfold
the Duo. A phone never launches the Wide tests just to skip them. `PLAIN_WIDE=1`
(`TEST_RUNNER_PLAIN_WIDE=1` through xcodebuild) runs them anyway; `0` skips them on every phone,
the Duo too. `scripts/test.sh` sets `0` for the Duo, which is closed there: the tests see its two screens and
can't tell. Tests that fold the Duo themselves (through Device Hub) don't ask this rule.

## A keyboard with no first responder

A software keyboard that XCUITest sees while no field in Plain holds the focus is the simulator's,
not Plain's. On a Mac with no real keyboard attached (the test Macs; this Mac has one, and its
simulators hide the software keyboard), XCUITest's long press draws one over the context menu, and
the menu and the lifted message move up for it (fix-hold-keyboard, 2026-12-16: on test Mac 1 the
keyboard count is 0 at the list, in the chat and at rest, and 1 under the held message's menu, with
no launch search). A real phone shows none (the 14 Pro, 6 of 6 clean). Check on the phone before
calling it a bug. The iPhone Duo's simulator (its own runtime) draws it on this Mac too, where
the iPhone 17 on this Mac shows none (fix-duo-menu-keyboard, 2026-12-19: on 17, duo-outer and duo-inner no field held the focus,
the app's first responder stayed the browser and no keyboard-will-show came; probes in
`build/fix-duo-menu-keyboard-proof/`).

The hold tests (`MessageHoldTests`, `CountdownHoldTests`) check it right after the press
(`skipForTheSimulatorsKeyboard`): a keyboard with a field in focus fails, and a keyboard with none
skips the test with that reason, named in the run's summary. A check at the end of a longer test
uses `assertNoFieldHoldsTheKeyboard` instead: the same rule, but the simulator's keyboard passes
with a note, so the steps before it still count. They count on this Mac and on a phone.
They also launch with `-PlainNoLaunchSearch` (isolated Debug runs only), with no launch search and
no fallback search, so nothing of Plain's raises a keyboard before the press.

## Leaving the app

The iPhone Duo simulator drops `XCUIDevice.shared.press(.home)`: no app closes, Apple's Settings no more than
Plain. So a test leaves Plain with `leaveApp` or `leaveAppAndReturn` (`PlainUITests/Support`), which open
Settings and check that Plain is in the background. Where the way out must be the Home Screen, or must be
quick, `byHome: true` swipes up on the Duo and presses Home elsewhere (`XCUIApplication.goHome()`).

## A swipe up in an iPad window

iPadOS takes a drag that starts within about 28 pt of a window's bottom edge to resize the window
(Apple's apps too), and the app's touch is cancelled. The phone's bar ends 10 pt above that edge, and
XCUITest's `swipeUp()` on the address starts there: no switcher opens, and the window gets shorter
unless its size is held. Drag from the address's middle or above it
(`IPadWindowSizeTests/testTheMenuAndTheSwitcherWithTheIPadOnItsSide`).

## A stuck SpringBoard

XCUITest waits for the simulator's SpringBoard to idle before each tap, as it does for Plain.
SpringBoard can lose the end of one of its own animations and then never idles again: on 2026-12-23
an iPad turned back upright at the end of a split test, and every later test waited 60 s a step
(49 waits, all on SpringBoard; Plain answered each time). `scripts/test.sh` reads the run's log
(`scripts/lib/system-stall.zsh`): at a 60 s wait on SpringBoard it restarts SpringBoard, writes
`SPRINGBOARD STUCK` with the test's name in the summary, and the run goes on. The test in progress
ends there and gets the second try. A 60 s wait on Plain is never touched: it is Plain's until proved
otherwise (`-PlainIdleProbe`, docs/development.md). The line above the "App animations complete
notification not received" in the log names the app that was waited for.

## "Observation tracking feedback loop detected"

UIKit prints this thousands of times in the iOS package tests (about 7,000 in `ShellUITests`). It
is not a loop in Plain, and nothing works around it in the tests. Measured on iOS 27.2 simulators,
2026-12-25 and 26:

- UIKit tracks the `@Observable` values a view or controller reads in its layout methods. After 42
  invalidations of one object it prints the message **and stops calling that object's layout when a
  value changes**. Waiting, a new layout pass, or leaving the window did not bring it back. Apple's
  documentation states no limit.
- In the package tests the count never went down, even at one change a second, and it stayed with
  the memory address: a new object at the address of a stopped one printed the message at its first
  layout. That is why it names views just created. Why the count behaves differently there than in
  the app is not known. A package test must not rely on a value change alone to lay out a view.
- In the app, Debug and Release, 70 changes 50 ms to 1 s apart were all followed, also after the
  background. Only a burst did it: 42 rounds of change and forced layout in one turn of the run
  loop, and then the view stayed stopped.
- No screen came near it: at most 8 changes in one turn, in the browser's root controller
  (`TabStore.windows`), with up to 60 tabs asked for at launch, 70 tab switches, 100 switcher
  toggles, scrolling, search and a chat, on iPhone 17 and iPad mini. The open Duo was not measured.

So the message in a run of **the app** is a real bug: some view no longer follows its data. The
usual cause is a layout method that changes a value it, or another view's layout, reads. Set the
view from one observation outside layout instead (`TabObservation`, `MessagesObservation.track`),
which has no such limit.

## The feature map

`PlainUITests/features.json`: `feature: {about, paths, classes}`. Paths are globs (`*` inside a
folder, `**` across folders). A class entry is `Class` (all of it), `Class/test` (one test),
`PlainTests`, or `@Check` (the Check plan).

Keep it true. When you add a source file, a feature or a UI test class, add it to the map. When you
rename or delete a test, fix the map and the plans in the same commit. `scripts/check.sh --lint`
(also run by every `check.sh`) fails when a path matches no file or a class or test
does not exist.

## The phone check

**A build from GitHub** has no phone beside it, so its check comes after: the pipeline puts the pending
status `phone-check/<build>` on the commit and says on its page that the build went out unchecked.
`scripts/tf.sh phone` runs the check for the newest build on the test iPhone and puts the result on the
commit; `scripts/tf.sh status` lists what is still open. It never blocks, and never passes in silence.
A failure means a hotfix, and the lead expires the build in App Store Connect.

Before a TestFlight cut on a Mac, `scripts/testflight.sh` runs `scripts/phone-check.sh` on the test
iPhone (never the owner's Duo) beside the archive, through the queue's device host, and waits for
it before the upload (at most 10 minutes). It checks what a simulator cannot (b91 passed every
simulator test and crashed on every phone at the Passport's first motion sample), and each check
proves the hardware answered, from Debug's `-PlainHardwareProbe` counts:

- the Passport card with live motion: over 300 samples, turns, 5 reopenings, background
  (`PassportFlipTests/testOnAPhoneWithItsOwnMotion`);
- a held message: its haptic asked for, and the haptic engine started;
- a countdown's Live Activity: started with an id, verified, ended (`-PlainActivityProbe`);
- the Passport's scanner: camera frames counted.

A crash or a failed check stops the upload, with the reason; the phone's crash reports, the
evidence and the result bundle stay in `build/testflight-phone`. The phone away, locked or not
paired, or no verdict in 10 minutes: the log says so loudly and the cut goes on, so a cut never hangs
on the cable. A phone with under 1 GB free is not run either: the log says how much is free.
No build writes coverage files (every test plan has `codeCoverage` off): each launch left 5 MB in
Plain Dev on the phone, 2.9 GB when it was full (2026-12-23). On Xcode Cloud, which uploads by
itself, the check is waited for before the cloud build starts. Each cut has a token, so a late run
never answers another cut. A normal Plain Dev goes back on the phone after, read back by its build
number; its account is never touched. The gate's self-test (`scripts/lib/phone-gate-test.zsh`)
runs in `check.sh --lint`.

Never record the test iPhone with Instruments (`xctrace`): 60 s filled it, 3 GB (2026-12-23). Use the
app's own frame timing instead.

## Flaky tests

- A failed test runs once more, alone. If it passes, it is **FLAKY**: the summary says so, and it
  goes into `build/flaky.log` (time, lane, commit, test). The run counts as passed, never silently.
  The macOS `swift test` run and the simulator runs do the same: every failure of a run that
  reached all its tests is collected first, then the failed ones run once more, together. A
  `swift test` run cut short (a crash) fails without the second try. On the simulator, tests a
  crash or a stopped runner kept the first run from reaching are named and join the second try.
  The second try asks each test by its own id (a Swift Testing function keeps its parentheses,
  even one named `test...()`). Every test it did not pass is named, failed or not run; one it
  did not run is never counted as passed. The retry checks test by test, so a plan has one
  configuration: a test listed twice fails the run instead of a retry. A bundle the list names
  whole (Swift Testing bundles, whose tests xcodebuild does not list one by one) counts as reached
  when every test of it the run reports ended without failing; otherwise the whole bundle goes to
  the second try.
- A key test whose launch got no key from the simulator skips (`typeKeyReachingPlain`;
  docs/decisions.md, "⌘-key UI tests on the Duo simulator"). The summary names each one as
  **KEY-SKIPPED**, so a key test that skips in every run is seen, never only counted; so does
  `scripts/matrix.sh`'s summary
  (fix-cmdz-undo-close, 2026-12-18: TabCloseTests' ⌘Z test failed on test Mac 1 after
  KeyCommandTests, keys:0 before and after the key).
- A package test process that dies is a **CRASH**, never FLAKY (2026-12-16: ShellUITests' death
  hid behind eight test names). `scripts/test.sh` finds the crash report the run left (an
  `xctest-*.ips` from a bundle this checkout built, matched by UUID), names it `CRASH` in the
  summary with its signature, keeps the `.ips` in `build/test`, and names the tests it took with no
  second try; the run fails. A report written late is waited for (20 s, when xcodebuild says a test
  process stopped), the second try is checked too, and a check that cannot run fails the run
  (`scripts/lib/test_crashes.py`, its self-test in `check.sh --lint`). ShellUITests' process died
  this way four times (2026-12-11 to 12-16, `-[UIView(CALayerDelegate) layoutSublayersOfLayer:]`
  on a freed view; test only: no TestFlight or device report has it).
- A run that ended cleanly but where every test asked skipped itself (a test for another kind of
  screen) reads **SKIPPED**, never PASS, and names them; it does not fail the run. A run that
  asked for tests and ran none, or fewer than its list holds, is never a pass.
- A test that flakes twice in a week goes into `PlainUITests/quarantine.txt` with a date, a reason
  and the lane that fixes it. Tiers 1 and 2 skip it; tier 3 still runs it. Package tests have no
  quarantine: `scripts/test.sh` retries a failed one alone and reports it FLAKY. A package test that
  flakes twice in a week gets a fix lane from the lead at once.
- Flaked once, not studied yet (a second time within a week needs its fix lane):
  `MessagesTests/MessagesEngineTests/unsendCommittedRecordsGalleryRemovalBeforeMessagesChanged()`
  (macOS run, 2026-12-22, lane files-video).
- A test that fails twice is a failure.

Seen flaking, once each so far (a second time within a week sends a UI test to the quarantine):

- `PlainUITests/SiteClaimTests/testHidingAndUnhiding`, iPhone 17, 2026-12-22, `SiteClaimTests.swift`
  line 94: Hide did not show within 5 s of the tap on a comment's More; it passed alone. Cause not
  found (lane switcher-no-pane, which does not touch that screen).

An idle guard (`xcb_idle_guard` in `scripts/lib/sim.zsh`) watches each simulator `xcodebuild` run
and stops it (`TERM`, then `KILL` after 30 s) if it writes nothing to its log for too long,
covering stalls before XCTest's execution time allowance starts. The default limit is 600 s in
`scripts/test.sh` and 900 s in `scripts/matrix.sh`; set `PLAIN_XCODEBUILD_IDLE` (greater than each
runner's maximum test allowance: 300 s for `test.sh`, 600 s for `matrix.sh`) to change it. GitHub's
Macs have 1800 s (`.github/workflows/ci.yml`): compiling MessagesTests there is silent for 10
minutes. A run stopped by the idle guard is a FAIL and is never retried. The retry run in
`scripts/test.sh` is guarded too, a stopped warm-up in `scripts/matrix.sh` fails its row, and `scripts/check.sh`
forwards `PLAIN_XCODEBUILD_IDLE`.

## The switcher and the tabs menu in UI tests

Every UI test reaches the switcher and the tabs menu through `UITestSupport.swift`: `openSwitcher`,
`openTabsMenu`, `pickInTabsMenu`, `barTabCount`, and `tabsButton` for tests about the button
itself. The phone bar has no Tabs button (the grabber in the pill stands for it), so the helpers
take the bar's own way in: the page sheet's Show All Tabs and More's hold there, Tabs elsewhere.
A change to the bar's way in changes these helpers, not the tests (lane phone-bar-plain,
2026-12-11). The perf runs open the switcher with `openSwitcherDirectly`, which keeps a sheet out
of the measured transition.

## Writing tests that survive load

The test Macs run several lanes at once: load averages of 50 to 400 are normal (2026-12-09). A
test that passes on a quiet Mac and fails there is broken, not unlucky. The patterns that broke,
and what replaced them (lane flaky-load):

- **Never sleep, then check.** A sleep is a guess about how long something takes. Wait for the
  thing the check reads: the model's own task (`HistoryModel.searchSettled()`), the text the page
  shows (`waitUntilAsync` in WebEngineTests, not "the translator was asked, sleep 100 ms"), the
  end of an actor's queue (`SystemSync.settled()`).
- **Wait for the whole operation, not its first sign.** SystemSync writes the shared file, then
  the icons it fetches: a test that saw the file and read the icons raced the rest
  (`SystemSync.settled()`).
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
- **A hang guard on a long pipeline times a stall, not the whole.** The countdown fakes count their
  calls (`FakeProgress`, per test), and `awaitBounded` fails only when none came for its bound: a
  pass with failing stores took over 10 s in a full parallel run while every step went on
  (2026-12-15). Any call of the test's fakes counts, a background one or another case's of the
  same parameterized test too, so a stall that such work hides ends at the suite's time limit
  instead, which cancels the wait and names it.
- **Hold a hook until the work before it has ended.** A test hook installed while an earlier
  publication was still reading ran in that read, and the subscriber the test then waited for
  read too and waited on the hook: the run hung (CommentMentionsEngineTests, 2026-12-15). Wait
  for the earlier work (`commentsDeletingUnderWay == 0`) first, and give a test's own waits a way
  out on cancellation so its time limit can end them.
- **A product timer under test runs on the test's clock.** A countdown that ends "in a quarter
  second" had ended before a loaded Mac looked; `MessagesServiceModel.countdownNow` and
  `countdownWait` let the test move the clock. Where the product gathers for a fixed time
  (`NoticesCenter.askDelay`), the test holds the gathering (`askGatherForTests`) until its read
  has landed.
- **A step that must land mid-animation holds the drawn time still.** `layer.speed = 0` (with
  `timeOffset` at the moment held) from the sample to the step, then on again: a loaded Mac let a
  move run on for more frames than the check allowed (HiddenRevealCaptionTests).
- **A cost compared across sizes counts instructions, not CPU time.** CPU time of the same work
  moves 2-3x on a loaded Mac (clock speed, efficiency cores, caches); the instructions a thread
  retired (`thread_selfcounts`) stay within about 2% (`ConversationStateCostTests.work()`).
  An absolute frame budget is read in instructions at a fixed rate (`GalleryWorkClock`, 4.5 a
  nanosecond: the 8.3 ms frame is 37 million instructions).
- **What the process has one of, a test never leaves to chance.** Package suites run side by side in
  one process and one scene. Found on 2026-12-26 behind failures seen only in whole runs:
  - A test posts one of the app's own notifications (the background, a memory warning) to the whole
    process, which changes shared state for later suites. It takes its turn: `.ownMotion`.
  - The scene keeps the side pane and the sidebar for the next window. A test's browser sets
    `sidePaneUI.didRestore` and `duo.didRestoreSidebar`, and a test clears what it left through its
    own window's scene: `UIApplication.shared.connectedScenes` is empty in a package test.
  - The key window is whichever suite asked last: make yours key in the turn that reads it, with no
    `await` between.
  - The Messages unread count is part of the start screen's look. A test that compares looks offers
    no Messages (`offerForTest`).
  - A spring reads the real clock when something takes it over. A test that needs it mid-way slows it
    (`SpringDriver.debugTimeScale`) and puts the speed back before its next `await`.
- **A page's own scroll can jump for a moment under load.** A page that scrolls itself again and again
  found itself elsewhere for one tick, up to three seconds after Plain's last move (3 of 8 runs with the
  Mac busy, 2026-12-26). Recorded beside it, the scroll view never went back and none of Plain's scripts
  moved the page. Four of the five jumps recorded put the page 50 to 150 pt back, exactly where the
  scroll view then stood: most likely WebKit brings the page the position the app side has, older than
  the page's newest scroll. The fifth read one window's height too far, for a reason not found. To judge
  who moves a page, count the moves (`LineHoldTests` wraps `scrollTo` in the world of Plain's scripts and
  watches the scroll view), not the page's `scrollY`.
- **A UI test that turns the device says which way it starts** (`startUpright`): a sideways row
  already lies the way it turns to, and then nothing turns.
- **Give site-setting stores and `LiveBrowsingDataClearer` a private `NotificationCenter()`** (`scripts/lib/test_notices.py` enforces this): sharing `NotificationCenter.default` lets a clear in one test empty stores in a parallel test.

`scripts/check.sh --lint` counts the sleeps in each test file against
`scripts/lib/test-sleeps.txt` and fails when a file has more: wait for the event instead. A sleep
that must stay (a poll's interval, a "nothing happens" pause) goes into that file on purpose, with
a comment at the sleep (`python3 scripts/lib/test_sleeps.py --update` after removing some).

## Parked cost gates

A cost gate that misses on some hosts is never loosened to pass. When its cause is not fixed yet,
it is parked for the end-of-work perf pass: it keeps a ceiling that still fails, prints its value
every run, and docs/perf-log.md names what is known and the limit the pass restores. Parked now
(2026-12-16): `ChatGalleryCostTests`' round 5 held Save (large gallery) and Hide Media's worst
hold, ceiling 25 ms, target 8.3 ms. Measured, not guessed: the same code reads about 16 and 20 ms
on one Mac and 1 to 5 ms on the test Macs, with the same Xcode on all three (so not the
toolchain), and no display effect (every host has one); the work runs inside a held Save when a
model change orders before its read. The phone opens the gallery's viewer with no hitch.

## Cost gates hold one turn

What a person sees as a dropped frame is one main-thread turn over its budget, so a cost gate holds
each turn to the frame, never a sum across turns (lead, 2026-12-16). A gallery landing is two turns
(the one its read lands in, and the apply), and a pin move up to three (its tap, the landing that
lets it go on, the apply): `ChatGalleryCostTests` holds the busiest turn to 8.3 ms and prints the
sum, which is the latency the person waits (two frames for a pin made while a read is due). Before,
the sum was held to one frame: a pin made while a read was due read 8.2-8.6 ms (the read's landing,
about 2 ms, in a turn before the apply) though no turn passed 6.9 ms. A pin's tap counts only for
its own move (its tap turn).

## No AI provider's name

`scripts/check.sh --lint` (every tier) runs `scripts/provider-name-lint.py`, with its `--self-test`
first (owner, 2026-12-10; docs/ui-reference.md, "Wording"). It fails when a provider's name is in
a string literal of `Packages/PlainKit/Sources`, the app's text resources (the shipped `help.json`
among them; not ContentBlocking's filter lists), `docs/help` (release notes and pending articles
included) or the bot's `help-dev.json`. Server code, `docs/privacy.md`, the server's privacy
template and research docs are out of its scope: the policy names the provider. The same lint
fails on the list's `[words]`, "AI provider" and its Spanish ("proveedor de IA"): the app says
Plain's AI (owner, 2026-12-10). It skips what a person may type and the app never shows: the
help's `keys:` and `asks:` and the compiled `keys`, `asks` and `phrases`. Plain Team's answer check
refuses a reply with those words too.
- The names are one list, `tools/plain-friends/assist/provider_names.txt`: OpenAI, ChatGPT, GPT
  followed by a digit or a dash, Anthropic, Claude, Gemini, Mistral, Llama (with its version, or
  "Meta Llama", or "LLaMA": "llama" alone is everyday Spanish), Grok, xAI, DeepSeek, Cohere,
  Perplexity. Whole words, case ignored; a name inside a host name (chatgpt.com) passes.
- The file's `[allow]` lines are the exceptions, each with its reason: the search engines ChatGPT
  and Perplexity where the search engine list is.
- Plain Team's answer check reads the same list (`assist/provider_names.go`): a reply that names a
  provider its articles don't hold is refused.
- The one exception is the consent card's line "Processed by <company>." (owner, 2026-12-10). The
  company is the server's (`team_ai_processor`); the app holds only `TeamWording`'s two templates,
  "Processed by %@." and "Procesado por %@.", once each in `TeamChat.swift`. The lint fails on any
  other "Processed by" or "Procesado por" in what the app shows, so a typed company name cannot
  hide in it. The made-up data takes the company from the launch arguments, as the app takes it
  from the server: `-PlainTeamProcessor "Example Co."` (PlainTeamTests and PlainTeamCaptureTests
  pass it). Without it the `team-ai` and `team-device` scenarios offer no cloud answers, as the
  real server does with no name.

## Slow tests

Tests too slow for every round (the full cookie-banner index check, the long fuzz cases, the large
seeds) run only with `PLAIN_SLOW_TESTS=1`. Tier 3 sets it; tiers 1 and 2 leave it off.

## The countdown model

`CountdownModelTests` (the executable specification of the chat countdown,
`docs/research/chat-timer-plan.md` §13.8) searches every interleaving of its events to a cap set by
`PLAIN_COUNTDOWN_MODEL`, never by `PLAIN_SLOW_TESTS`:

| Cap | Value | Where | Size and time |
|---|---|---|---|
| quick | unset (default) | tiers 1 and 2, and tier 3's package run | 10,000 states per depth, every seed to depth 3, 80 walks per seed (40 in R5, 10 in L7/L8, 150 in coverage); ExplorerTests about 20 s, DifferentialTests about 11 s alone |
| smoke | `smoke` | `PLAIN_COUNTDOWN_MODEL=smoke`, by hand | 150,000 states per depth, every seed to depth 4, 400 walks per seed (3,000 in coverage); about 4 minutes |
| full | `full` | `check.sh --all` only, as its own job | 2 million states per depth, every seed to depth 6, 4,000 walks per seed (30,000 in coverage); about an hour |
| slow | `slow` | by hand only | 8 million states per depth, every seed to depth 7, 20,000 walks per seed (150,000 in coverage); hours |

- The full walk counts run only under `check.sh --all`. `check.sh --all` queues the full cap as a second job, alongside the main one: build kind
  (`PLAIN_REMOTE_KIND=build`, no simulator), pinned to test Mac 2 (`mac2`, or
  `PLAIN_COUNTDOWN_HOST`), in its own lane folder (`<lane>-countdown`). An hour-long search never
  holds this Mac's single slot or a simulator slot, so other lanes do not wait behind it.
- A change to the model runs tier 1 as usual (quick). Before the model lane is called ready, it
  runs the full cap once on its final commit, the same way: one build job on test Mac 2.
- `DifferentialTests` (`Packages/PlainKit/Tests/CountdownModelTests/DifferentialTests.swift`, with
  `ProductMapping.swift`) proves the shipping countdown core (`Sources/Messages/Countdowns/`)
  against the model on the same seeded random walks and prefixes used by `ExplorerTests`, following
  the same `PLAIN_COUNTDOWN_MODEL` cap (quick by default, `smoke` by hand, `full` under `check.sh --all`). At every
  visited state for every phone it compares `desired`, `effectWork` across all five scopes and three
  reaches, `owedAtOnce`, `stopStep`, and every `recordIntent` / `recordResult` / `reconciled`
  transition, plus asserts that the product's 2 s tolerance never changes a whole-tick decision and
  that every pure-core rule reached by the model is emitted by the product on the same state. Three
  approved departures exist (lead, 2026-12-13): row 8's drain-counter stand-in (`drainsCompleted`
  mapped from `fullReadLc >= seenLc`), ending a local card on Delete Conversation when the product
  no longer holds the message (mapped with `held: true, deleted: true` so both emit `13.4#7`), and
  the edit rule `edit.deliveredRowGoes` (the model has no edits, so it never triggers on model
  states).

## Phone smoke

A short real-phone check of Messages before a new Messages feature's **first TestFlight** (owner,
2026-12-15, after countdowns shipped broken): the notification extension and countdowns on the
spare test iPhone, which a simulator cannot show (no APNs, no Live Activity pushes). It never holds
a build that does not touch Messages, and it does not replace the tiers.

```sh
~/.claude/scripts/plain-remote.zsh device <lane> 'scripts/phone-smoke.sh [--tap-in]'
```

- **Setup.** Plain Dev (Release, `scripts/install-duo.sh` through the `device` host) on the test
  iPhone, signed in to the dev-server account named by `PLAIN_SMOKE_TO` in `scripts/local.env`,
  notifications allowed. The sender is `plain-friends smoke` (`tools/plain-friends/smoke.go`): an
  account of its own on the dev server (`@phonesmoke`, dev sign-in `smoke_phone`), built and run on
  this Mac, its keys in `~/Library/Application Support/plain-phone-smoke` (never in the repo). It
  writes only in its DM with that account; the dev sign-in secret comes from the Keychain.
- **Needs the owner once.** The first run stops with "NEEDS THE OWNER ONCE": on the phone, Plain
  Dev > Messages, the request from Phone Smoke, Accept. The DM stays accepted after that.
- **What it proves**, each step PASS, FAIL or NOT OBSERVABLE, evidence in
  `build/phone-smoke/<time>/` (`summary.txt`); exit 1 on any FAIL, about 3 minutes:
  A, with Plain Dev terminated, a message's banner shows its decrypted words (the extension ran; a
  screenshot read with Vision, `scripts/lib/ocr.swift`); B, a 2-minute countdown is taken by the
  server and Plain holds exactly one Live Activity card for it; D, the sender's second, longer
  countdown while it runs replaces it (owner, 2026-12-15) and the card changes in place: the
  screenshots before and after (`B-activity.png`, `D-activity.png`) show one activity whose time
  moved, and Plain, opened for one pass and closed again, holds exactly one card, D's, none for B
  (both read from Plain's database: NOT OBSERVABLE while Plain has not stored the countdown, then
  the screenshots are the evidence; the notification extension never stores messages, Plain does
  when it runs: on the test iPhone on 2026-12-15 none of a run's messages were stored while Plain
  Dev was terminated, all eight after one 40 s launch). Where the dev server does not move cards
  yet, it ends B's card and starts D's: still one card, but the screenshots cannot tell a moved
  card from a new one (no tool lists activities); C, with Plain Dev terminated, the cancel reaches the extension (a decrypted
  banner or a new extension process; iOS reuses one extension process across pushes, so a
  process that was already there proves nothing: NOT OBSERVABLE);
  E, no crash log of Plain Dev or its extensions since the start. D and C run only when B started;
  a step whose Plain Dev cannot be confirmed terminated is a FAIL.
- **T, TD: the time moves.** Shots of the island at +5, +15 and +25 s after B (T) and after D
  (TD), with Plain closed; the time read off each (Vision OCR on the island's right half, ImageMagick
  crop) must differ: a FAIL when two read the same (b84 to b88 froze it, a gradient on the timer
  text), NOT OBSERVABLE when fewer than two can be read. The Lock Screen card and the expanded
  island cannot be shown by a script (the phone stays unlocked, no long-press): there the source
  check in `CountdownCardThemeTests` holds.
- **`--after-zero`**: D comes 76 s after B's zero instead of while B runs (TestFlight b84, the
  owner's case: two cards). `B-now.png` shows B's card at Now before D; D passes only with one card,
  D's, and none for B, as above.
- **`--tap-in`** (one tap per run: "I'm In" on the countdown when the script asks; the countdown
  is then 4 minutes): R, Plain's record shows the reminder armed and its verification record
  written; C2, past the end Plain's record holds no reminder (armed or rung is a FAIL). Whether a
  banner rang is seen only on the screenshot (`C-after-end.png`). Without it both are NOT OBSERVABLE: a recipient gets a reminder
  only after answering In or Late, which no script can do for the phone's account.
- **What it cannot see.** The App Group: on iOS 27, devicectl reads only `Library/` of an App
  Group container, so `countdowns.json`, `countdowns/nse/marks/` and `nse/verify/` are out of reach;
  the script reads Plain Dev's own database instead (copied, its countdown tables written to the
  evidence, the copy deleted), which shows the cards and reminders Plain itself holds. The system's
  own list of Live Activities and of pending or delivered notifications (no tool lists them);
  device logs (`log collect --device` needs root on this Mac), so ActivityKit's start and end
  lines are not read.
- **Limits.** No hourly or daily countdown cap (owner, 2026-12-15); a run starts two countdowns
  (B, then D replacing it). A run cut short can leave D running: the next run's B replaces it.

## CI

GitHub's hosted Macs are one more test machine, for when the test Macs have a long line (owner,
2026-12-23). They are free because the repository is public. Use them only through the queue:

```sh
git commit ...    # the job runs the commit it was queued with, never uncommitted changes
~/.claude/scripts/plain-remote.zsh actions <lane> 'scripts/test.sh --swift StorageTests --no-ui'
```

The job waits here for one of 4 slots, runs the command on a fresh Mac, prints its output and ends
with its exit status. `build/test`, `build/check` and `build/*.log` come back to
`build/actions/<lane>/`.

A lane's first job there builds everything (10 to 20 minutes), the next ones only what changed. Put a
round's tests in one job, and send it when the line at the test Macs is longer than that.

**A simulator job is slow there; send one only when the line at the test Macs is longer than half an
hour.** A `--package-ios` job takes about 30 minutes for a lane's first one (6 to 9 to prepare the
simulator, about 20 to compile every test target, whichever suite was asked for) and about 15 for the
next ones, plus the wait for a Mac. Prefer `--swift` for every suite that runs on macOS.

- **Good for:** package tests (`--swift`, `--package-ios`), builds, lint, the server's Go tests, and
  small UI runs on the iPhone 17 (`--only PlainUITests/<Class> --devices 17 --swift none`).
- **Not for:** speed measurements, films and frame strips, Device Hub folds, signing, TestFlight, the
  phone, anything with a secret.
- **A pass is a pass.** Check a failure once on a test Mac before it blocks a lane or is called a bug,
  unless it is a compile error: the hosted Macs are slow (3 cores, 1 to 2.5 minutes a UI test).
- **Exit 75: nothing ran** (no Mac within 15 minutes, or few API calls left). Queue it on a test Mac.
- **Everything there is public:** the commit's files, the command, the log and the results. The queue
  refuses the lanes named in `PLAIN_ACTIONS_DENY` and any with "private" in its name.
- A passed run is deleted; a failed one stays 2 days, and its address is printed.
- Nothing starts a run of it but the queue: no push, no schedule, no pull request. The builds for
  TestFlight and the App Store are another workflow, with its own rules (`docs/development.md`, "TestFlight").

`.github/workflows/uptime.yml` is not a test: it asks the production addresses every 10 minutes
from `main` (`docs/messages-prod-deploy.md`, section 1). How the host works: `docs/development.md`,
"GitHub Actions".

## Where results go

- `scripts/check.sh` copies them to `build/check/<time>/` (`build/check/latest`): `summary.txt`,
  the logs, and the result bundles when something failed. Otherwise the bundles stay on the test
  Mac in `~/plain-lanes/<lane>/build/test/`.
- A tier-2 or tier-3 result for a committed, clean tree goes into `plain-check.log` in the
  repository's shared git folder, so every worktree on this Mac sees it.
- `scripts/check.sh --status [rev]` says whether a commit has a green tier-2 result: a passing
  `check.sh --merge` or `--all` of the same tree.
  `scripts/testflight.sh` runs it and warns when there is none. It never blocks a release.

## Other runners

- `scripts/test.sh`: what `check.sh` runs on the test Mac. Options: `--swift`, `--package-ios`,
  `--plan`, `--only`, `--skip`, `--devices duo,17,ipad`, `--no-ui`, `--no-retry`, `--slow`.
  With no options it runs all of `swift test` and the Smoke plan on the Duo and iPhone 17.

  In both package phases (`--swift` and `--package-ios`), `scripts/test.sh` runs every cost suite
  (`*CostTests` under `Packages/PlainKit/Tests/<Target>/`) in its own invocation after the rest.
  Those tests measure the main thread's own work (its CPU time, `CLOCK_THREAD_CPUTIME_ID`, or in
  `ConversationStateCostTests` the instructions it retired), and `@Suite(.serialized)` orders
  only inside one suite, so other suites' parallel main-actor tests would be counted in the
  measured window (`ShellUITests/ConversationStateCostTests/aMessageComingIn` went FLAKY in tier 1
  on 2026-12-13 for this reason). The cost invocation itself runs its tests one at a time
  (`swift test --no-parallel`, `-parallel-testing-enabled NO`), so two cost suites never measure
  each other. Name any new cost test suite `...CostTests` (in a `*CostTests.swift` file) so it is
  isolated automatically.
- `scripts/matrix.sh`: screenshots per screen class for UI changes. Narrow it to the screens the
  change touches with `--rows` and `-only-testing:` (`docs/device-matrix.md`).
- `scripts/perf-ab.sh`, `scripts/perf-gate.sh`: perf (`docs/development.md`).

## The Linux test box

An x86-64 Linux PC runs UI tests on Apple's iOS simulator through x86sim (github.com/x86sim/x86sim,
GPL-3.0; Darling, an ARM64 translator and Metal on Vulkan). **Tests only.** Apple's license
allows its simulators and Xcode's parts only on Apple computers; the owner decided on 2026-12-16 to
run tests there and nothing else. The box compiles, signs, uploads and publishes nothing, holds no
Apple ID, key, certificate or `scripts/local.env`, and listens on 127.0.0.1 only.

- Use it by name: `~/.claude/scripts/plain-remote.zsh linux <lane> 'scripts/linux-ui.sh --plan
  Check'` (also `--plan Smoke`, `--only`, `--skip`). `auto:` never picks it. One job at a time,
  split over the box's 6 phones (iPhone 17, iOS 27.2).
- A job builds in the first build slot that frees, this Mac's included (the box compiles nothing),
  copies the products and the lane's tracked sources there (tests read fixtures by `#filePath`),
  runs what `scripts/linux-sim/tests.txt` allows, and ends, so the next lane has the box at once. When
  a Mac must still run something (what that list keeps on the Macs, a red, a test the box did not
  reach), the job exits 1 and `build/test/summary.txt` says `NEEDS-MAC`, with the ids and the exact
  command. Queue that command as a job of its own: **its result is the one that counts, for a red on
  the box too.** Until then none of them passed.
- A class runs on the box only after 3 runs there gave the Mac's result for every test
  (`scripts/linux-sim/compare.py`), and leaves at the first wrong green. Speed, cost and perf
  tests never run there: the box is slower (UI tests about 1.6 times a Mac's time per test) and its
  frame rate and memory differ.
- When the box is away (in Windows, off) the queue says so within seconds and sends the same job to
  a test Mac, where `scripts/linux-ui.sh` runs `scripts/test.sh` for the same tests.
- Phones restart between jobs and stop after 30 idle minutes; nothing starts when the box boots.
  `scripts/linux-sim/setup.sh` builds the box from scratch, with the pinned x86sim version and its
  sha256.

## Plain Team's eval

Plain Team's AI answers are tested through the dev bot, never with a key on a Mac
(`docs/research/team-friend-design.md` §12.4). From `tools/plain-friends`:

- **Smoke** (`go run ./cmd/plain-team-eval -suite smoke`): the rows marked smoke, a few cents.
  Run it after any change to the prompt, the model or the help; `-record-smoke` then writes
  `tools/plain-friends/eval/last-smoke.json`.
- **Full** (`-suite full -tier release`): every row, graded by the release grader, after a
  change to the prompt, the model or the help. It exits 3 (STALE) until a passing full release run
  records the hashes with `-record`.
- `-dry` runs the runner against an in-process fake bot, offline, at no cost; `go test` covers it.
- **Faithfulness** (gate `faithfulness`, 0.95): every reply in the model's own words (the trace's
  `ai`) gets a second grade, rubric or not: is every fact in it in the help it was made from? The
  dev bot rebuilds that help from the article ids the trace named, the row's build (fixture builds
  included), the release notes and the owner's replies (`assist/faith.go`). An honest "not sure" or
  handoff is faithful. Fixed lines, local answers, canned replies (fault `reply`) and device rows
  are not graded and not counted. A grade that does not come back counts as not faithful. The
  verdict is `faithful` and `faith` in `results.jsonl`. The dry grader's verdict is a word check
  (every word of 4 letters or more is in the sources): it tests the runner, not a model.
- Map rows (`eval/cases/map.jsonl`, `check_cases.py --map`): "where did X go" and "why can't I
  see X" questions that the app map (`docs/help/map.tsv`, the `<map>` block) should answer with
  the real condition; a by-design hide is an answer, not a report. They name a map `row` and no
  article, so the retrieval gate does not count them.
- Release rows (`eval/cases/releases.jsonl`, gate `release_pass`) carry a `build`: one of the
  fixture builds in `tools/plain-friends/assist/evalfixtures.json` (month 00, which no real
  build has; the dev bot makes them from `help-dev.json` only for an eval question). They check
  "update to get it" for a newer feature, the replacement for a removed one, and an old build's
  names. The release notes themselves are linted by `scripts/help-lint.py` (rule 7, with
  `--self-test`).

The dev bot serves only what is deployed on dev, so the live eval runs after the merge:
- `check.sh --lint` (every tier) runs the offline gates: help-eval on every change, and the
  retrieval gate (`go test ./eval/` in `tools/plain-friends`, about a minute of CPU). A lane's run
  (tier 1, `--lint` too) skips the gate when nothing it reads changed since the base:
  `tools/plain-friends/` or `docs/help/`, committed, uncommitted or new (the same diff as "How
  tier 1 picks"). `--merge` and `--all` always run it (on `dev` after a merge the diff is empty),
  and so does a run on the base itself or one whose diff can't be read. It used to run on every
  `check.sh` call, on this Mac outside the queue; the skip saves that minute and is safe because
  the gate reads nothing else (2026-12-17).
- `check.sh --merge` says when the change touches `tools/plain-friends/assist/`,
  `tools/plain-friends/help/` or `docs/help/`.
- Once dev is deployed, run the smoke eval with `-record-smoke` and commit `last-smoke.json`.

**No eval number blocks a TestFlight build** (the lead, 2026-12-10). `scripts/testflight.sh` checks
only Plain Team's release notes (`docs/help/releases/next.md` not empty), builds the help and the
notes, and holds the help to the lead's `--diff`/`--approve`. The risk is the assistant's AI
answering in production, so the bars sit on the production bot instead:
- The image carries `eval/gates.json`, `eval/last-smoke.json` and `eval/last-retrieval.json`
  (`deploy/Dockerfile`, in `/usr/local/share/plain-team/eval`).
- When the AI would be on in production (`PLAIN_TEAM_ENV` not `dev`; the key is then
  required), the bot needs both records: `last-retrieval.json` for its own
  `PLAIN_TEAM_RETRIEVAL` mode, at or above the bar (`thresholds.retrieval`, 98 %), at the image's
  `help-dev.json` hash; and `last-smoke.json` at the bot's prompt hash, model and help hash.
- A record missing, stale or under the bar keeps the AI off: the app answers from its own help,
  and reports and replies work as before. The bot never exits over it. It logs the reason once at
  start, `plain-team status` shows it (`ai_gate`), and `plain-team check-config [--json]` exits 1.
- The dev bot (`PLAIN_TEAM_ENV=dev`) is never gated, so the evals run there.
- Tests: `go test -run 'TestAIGate|TestTeamCheckConfig|TestTeamStatusShowsTheGate' .` in
  `tools/plain-friends`.

**Retrieval** (`PLAIN_TEAM_RETRIEVAL`: `bm25` in production, `hybrid` or `embed` on dev):
- **Offline gate** (`check.sh --lint`, `go test ./eval/`): the bot's BM25 over the tuning cases
  (`eval/cases`) must not fall below `eval/retrieval-baseline.json`. After a deliberate change to
  the cases or the help, re-record it: `go test ./eval/ -run TestRetrievalGate -args -record-baseline`.
  `go test -v ./eval/` also prints the rate per language at 3, 4 and 5 articles, for the bot's
  BM25 and for BM25 with each article's context and asks.
- **Deployed rate** (`-retrieval`): the dev bot retrieves through its production code and traces
  the article ids; no model call, the cost is embeddings only (eval ledger). It prints the rate per
  language and the misses. `-mode bm25|embed|hybrid` and `-k 3|4|5` override the bot's mode and
  article count for the eval account only. `-cases PATH` takes a file or a folder outside the
  repository. `-lock SHA256` refuses a set whose hash differs. `-once MARKER` refuses a set the
  marker names already (unless `-force`), and names it before the first question, so a locked set
  is measured once. `-dry` runs it in process.
- **The 98 % bar** is on the deployed retrieval. `-retrieval -mode bm25 -record` on dev (the
  repository's whole set, 3 articles, no question falling back) writes that mode's rate and help
  hash to `eval/last-retrieval.json`. The production bot holds its own `PLAIN_TEAM_RETRIEVAL` mode
  to it (above): no record, a stale help hash or a rate under 98 % keeps production's AI off,
  never a TestFlight build. `plain-team-eval retrieval-gate` previews that check from a checkout,
  for production's mode as `production_retrieval` in `eval/gates.json` names it.
