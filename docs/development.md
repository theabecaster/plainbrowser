# Development

Xcode 27.2+, XcodeGen (`brew install xcodegen`) and `jq`. Every script runs from any directory.

## Commands

| Command | What it does |
|---|---|
| `scripts/build.sh` | `xcodegen generate`, then a Debug simulator build of the app and UI tests (no simulator needed), for this Mac's architecture only (arm64). Log: `build/build.log`. |
| `scripts/check.sh [--merge\|--all] [--dry-run] [--wide] [--host <name>]` | The way to test a change: picks the tests it needs and runs them on a test Mac through the job queue. Tier 1 by default, `--merge` for a risky merge, `--all` once per release. See `docs/testing.md`. |
| `scripts/test.sh` | What `check.sh` runs on the test Mac: `swift test`, PlainKit's tests on an iOS simulator (`--package-ios`), and a test plan (`--plan`, `--only`) on the Duo, iPhone 17 or iPad (`--devices duo,17,ipad`). Failed tests run once more; a pass then is reported FLAKY. With no options: all of `swift test`, then the Smoke plan on the Duo and iPhone 17. Claims a simulator set on the Mac, resets each device before use and shuts it down after (see "Simulators"). |
| `scripts/perf-ab.sh <base> [<candidate>]` | The simulator perf A/B, run against the tag `perf-baseline`: both builds measured in turns on one simulator of a test Mac. It runs alongside a merge or a release and never holds one. Measures only what the diff can move. See "Perf A/B". |
| `~/.claude/scripts/plain-remote.zsh <host> <lane> '<cmd>'` | The shared job queue every build and test job goes through (source: `scripts/lib/plain-remote.zsh`; install with `scripts/install-plain-remote.sh`). See "Test Macs". |
| `scripts/perf-gate.sh` | The perf tests (Perf test plan, Release). `--device` for the phone: the device gate, once at the end of a body of work, on the spare test iPhone. The simulator mode (the default) is trend only. Appends a row to `docs/perf-log.md`. See below. |
| `scripts/install-duo.sh [--no-launch] [build]` | Release build for the device as "Plain Dev" (`dev.abrahamgonzalez.plainbrowser.dev`), installed beside the TestFlight app, never over it, then launch. `perf-gate.sh --device` uses the same id. Best effort: an install that fails (phone locked or unreachable) prints a note and exits 0; launch is skipped on a locked phone. `--no-launch` installs only. |
| `scripts/matrix.sh [--quick\|--full] [--rows <ids>] [--out <dir>] [--host <name>\|--local] [-only-testing:<test>]` | The device matrix (`docs/device-matrix.md`): the capture tests, and the UI tests you name, on one simulator per screen class and setting from the Mac's set, one at a time; a contact sheet per screen in `<out>/sheets/`. Runs on the test Mac (`PLAIN_TEST_HOST`) when one is set; see "Test Macs". |
| `scripts/tf.sh before\|status\|phone\|record` | The lead's side of the TestFlight pipeline. See "TestFlight". |
| `scripts/ci.sh` | One job on a GitHub-hosted Mac. Only the queue's `actions` host calls it. See "GitHub Actions". |
| `scripts/phone-check.sh [--out <dir>] [--no-reinstall]` | The phone check on the test iPhone, through the queue's `device` host: live motion, a held message's haptics, a countdown's Live Activity and the scanner's camera, each proven by the app's hardware counts. `scripts/testflight.sh` runs it beside every archive and stops the upload on a failure. Writes `<dir>/verdict` (pass, fail or away; `<dir>` is the queue's `PLAIN_REMOTE_OUT` unless given), then puts a normal Plain Dev back. See `docs/testing.md`, "The phone check". |
| `scripts/phone-smoke.sh [--tap-in]` | The phone smoke: Messages' notification extension and countdowns on the spare test iPhone, from a scripted sender on the dev server, through the queue's `device` host. Before a Messages feature's first TestFlight. See `docs/testing.md`, "Phone smoke". |
| `scripts/shot.sh <name>` | Screenshots every active display of the device into `build/shots/<name>-<display>.png` (the Duo's two, or a single-display iPhone's one). |

Package tests: `scripts/check.sh` picks and runs them. A bare `swift test` runs on macOS only and
misses the tests behind `#if canImport(UIKit)` (see below).

PlainSQLite's concurrency stress suite scales with `PLAIN_STRESS_SCALE` (default 1), and runs under
the sanitizers: `PLAIN_STRESS_SCALE=20 swift test --filter FuzzStressTests`,
`swift test --sanitize=thread --filter FuzzStressTests`. The perf tests in
`PlainSQLiteTests/Benchmarks.swift` run with the rest.

## Test isolation

Tests on the owner's device are isolated. Every UI, perf and capture launch goes through `XCUIApplication.isolated()`, which adds `-PlainInMemoryStore` (or a test adds `-PlainTestStore`), and the app honors these in Debug and Release (`TestIsolation` in BrowserCore). An isolated run uses a temporary database, tab state, thumbnails, downloads and TipKit store, a separate defaults suite, its own website data store (never the default one, so the owner's cookies and logins are never read or changed) and a private pasteboard. It never changes the Home Screen icon or adds to Photos. Browse for Me's hidden pages (results and sources) always load in a non-persistent store made for each run, in tests and in real use, so they never touch the tabs' store; UI tests run them scripted (`-PlainTestSummaries`: no network, a scripted model) and the engine tests read saved pages from a local server. Apple Intelligence's availability is fixed in isolated runs too: an ineligible phone, or the states listed by the Debug `-PlainAIAvailability off,available` (one per check, the last kept; `OnDeviceAI` in ShellUI). Only WebKit's compiled blocking lists stay shared: a cache built from the bundled lists, with no user data.
`IsolatedApplication` refuses to launch without the argument and terminates the app if no `plainTestIsolation` marker shows. Once the database is open, migrated and attached, the marker's value gains `store:ready` (`waitForStoreReady()`): tests wait for the store with it instead of driving the UI, so it works in every layout.
The system hooks are isolated too: an isolated run's App Group is a folder of its own
(`AppGroup.containerURL`), and it never clears Spotlight, reloads widgets or offers Handoff
(`SystemSync.live` gives it stand-ins, and
`CoreSpotlightIndex`, `WidgetCenterReloader` and Handoff check `TestIsolation.isActive` again).
The hosted unit tests (`PlainTests`) get `-PlainInMemoryStore` for their host app from
`Smoke.xctestplan` and `Check.xctestplan`, and stop if the host is not isolated. `SystemCaptureTests` runs on simulators
only: it adds widgets to the Home Screen.
`scripts/test.sh` and `scripts/perf-gate.sh` run `scripts/lib/check-isolation.zsh` first and stop when any test could launch Plain another way, or when app code reaches owner state (standard defaults, general pasteboard, default website data, icon, Documents, scene state, Photos, Spotlight, widgets, App Group container and defaults, Handoff, App Shortcuts and donations) outside the files that route it through `TestIsolation`, or when a plan runs `PlainTests` without isolating the host.

WebKit tests (`WebEngineTests`, `ContentBlockingTests`) need an iOS simulator; on macOS only their
pure parts run. `scripts/check.sh` runs them on an iPhone 17 simulator (`scripts/test.sh
--package-ios`). Never use a set simulator by hand; to run one package target on a simulator, run
`scripts/test.sh --package-ios` through the queue so it claims and resets a set:

```sh
~/.claude/scripts/plain-remote.zsh <host> <lane> 'scripts/test.sh --swift none --package-ios <Target> --no-ui'
```

They serve pages from a local HTTP server on 127.0.0.1 and print timings as `[plain-measure]`
lines.

## Test Macs

Every build, test and perf job runs on a test Mac (test Mac 1 or test Mac 2), or in one of this
Mac's shared slots, so the owner can keep working here. Phone jobs (`device`) run on the test Mac named
by `PLAIN_PHONE_HOST` ("Device setup", below). Every job goes through the shared queue,
`~/.claude/scripts/plain-remote.zsh <host> <lane> '<command>'`: two job slots per test Mac (and one
or two on this Mac, `local`, nice'd), taken in arrival order, one job per lane at a time, build and tests
batched into one job. `scripts/check.sh` uses it for you.

The repo never names a machine. The test Macs are aliases in the gitignored `scripts/local.env`:
`PLAIN_BUILD_HOSTS="mac1=<ssh host> mac2=<ssh host>"`, in the order jobs prefer them (mac1 is the
default and the Device Hub host). Lanes and docs say `mac1` and `mac2` (test Mac 1 and 2); a test
Mac's ssh host name works too. Logs and the queue's messages show the alias (`remote` for an ssh host it does not list). When a worktree's
`local.env` has no `PLAIN_BUILD_HOSTS`, the main checkout's is used. Below, `<mac1>` stands for
test Mac 1's ssh host name (for plain `ssh` and `rsync`). Set `PLAIN_TEST_HOST` to an alias in
`scripts/local.env` or the environment, and `scripts/matrix.sh` runs there and brings the results
back:

```sh
scripts/matrix.sh --quick --out build/matrix        # on PLAIN_TEST_HOST when set
scripts/matrix.sh --quick --host <name>             # this run only
scripts/matrix.sh --quick --host auto:<name>        # one of this Mac's shared slots if free, else <name>
scripts/matrix.sh --quick --host local              # wait for one of this Mac's shared slots
scripts/matrix.sh --quick --local                   # on this Mac, outside the slot (avoid)
```

Every job, from an agent or a script, goes through one queue: `scripts/lib/plain-remote.zsh`,
installed as `~/.claude/scripts/plain-remote.zsh` (the path sessions call) by
`scripts/install-plain-remote.sh`, which checks the syntax and replaces the file atomically (jobs
already running keep their copy). `scripts/lib/remote.zsh` (`matrix.sh --host`),
`scripts/perf-ab.sh` and `scripts/check.sh` call the installed copy too (the repo copy only where
none is installed), so every lane runs the same queue whatever its checkout holds, and a new one
holds for all of them once it is installed.

```sh
~/.claude/scripts/plain-remote.zsh mac1 <lane> 'scripts/build.sh && cd Packages/PlainKit && swift test --filter X'
rsync -az <mac1>:plain-lanes/<lane>/build/<path> build/      # bring results back
ssh <mac1> 'rm -rf ~/plain-lanes/<lane>'                     # once, when the lane's work is done
```

- This Mac (`local`, or `auto:<name>` while a slot is free) has job slots shared by every lane,
  run with `nice -n 10` in the checkout itself: `/usr/bin/lockf` on `/tmp/plain-local.lock`
  (slot `local` in the log) and, once `PLAIN_LOCAL_SLOTS=2` is set in the main checkout's
  `scripts/local.env` (or the environment), `/tmp/plain-local-2.lock` (slot `local-2`). One job per checkout runs here at a time (they would
  share its `build/`), under a checkout lock taken with the slot. The jobs of a checkout keep their
  own order too (`<checkout lock>.line`): one that waits for its checkout goes before the
  checkout's next job, even one queued right after the running job ended. After the job the matrix removes
  its build output (`build/sim`, `build/build.log`) and shuts down its simulators. `auto:` falls back to the
  test Mac at once when the slots are taken or other jobs wait for them.
- It copies the checkout's sources to `<host>:~/plain-lanes/<lane>` with rsync (no `.git`, no
  build output, no `.claude`, no `local.env`), adds the gitignored signing config from the main
  checkout, and commits a snapshot there, since the scripts call git.
- **Keep one lane name per worktree** (its folder name; `PLAIN_LANE` for the scripts) and do not
  delete the lane or its `build/` after a job. The lane keeps `build/` and the package's `.build`
  between jobs, so only its first job builds clean (31 s); later ones build incrementally (2 to
  4 s). Remove the lane once, when the work is done. The queue
  itself removes lanes no job has used for 2 days (`.plain-lane` in the lane marks its last job).
- It runs the command in a login shell (for Homebrew's PATH) in one of the host's two job slots
  (`/usr/bin/lockf` on `/tmp/plain-sim-1.lock` and `/tmp/plain-sim-2.lock`): whichever frees
  first, polled every 20 s. A priority job also leaves a mark (`/tmp/plain-priority.<lane>`)
  holding its ticket, dated so that it lapses at most 2 minutes after the job starts, leaves the
  line to sync, or is killed. Expect to queue behind other lanes.
- Waiting jobs run in arrival order on each host. Before its
  first try a job puts a ticket in `/tmp/plain-queue` (this Mac's own slots: `/tmp/plain-queue/local`)
  on every host it may use and refreshes it each round; it takes a slot only when the jobs with
  live tickets ahead of it there, oldest first, each taking a free slot they can use, leave one it
  can use. A priority job goes ahead of the others (priority jobs in arrival order).
  The arrival time comes from the clock of the Mac that queues the job; every lane queues from this
  Mac, so one clock orders them all.
  A both-slot job (`PLAIN_REMOTE_SLOTS=2`) at the front keeps later one-slot jobs off that host
  until both slots are free, so it is never starved. A ticket not refreshed for 90 s is dead (its
  job was killed) and the next job removes it. A job removes its tickets when it starts or ends,
  on a signal too (a caller's time limit, SIGALRM: exit 142). The answer a job polls while it
  waits only says when to try: the one that decides is asked again from inside the slot once the
  job holds it, so a job whose go is old, or that an older job lined up behind meanwhile, lets the
  slot go and waits again. The slot locks still decide who runs, so a job never runs twice. There
  is no lock around a line, so a suspended job holds nothing but its ticket, which runs out.
- Simulator slots: `PLAIN_SIM_SLOTS` in the main checkout's `scripts/local.env` (or
  the environment), alias=count pairs (`"mac2=1"`; `local` is this Mac), says how many of a host's
  slots may run a simulator job; a host it does not name runs one in every slot. Test Mac 2 (16 GB)
  swaps with two simulators, so it gets `mac2=1`: its first slot runs any job, its second only
  build jobs. A job is a simulator job unless it says `PLAIN_REMOTE_KIND=build` (no simulator:
  builds, macOS package tests, lint); `scripts/check.sh` says so itself for a run of macOS package
  tests only. On a host with fewer simulator slots than slots, a build job runs only in the
  build-only slot and may go past an older simulator job that waits for a simulator
  slot (it never needs that slot). Two build jobs there run one after the other. A running build job says so beside its
  slot lock (`<lock>.build`, its pid and start time); any other running job counts as a simulator, so no new
  simulator job starts beside it.
- Each job in a slot has a temp folder of its own (`pjob<pid>` in the user temp folder), removed however
  the job ends: `TMPDIR`, and through `DIRHELPER_USER_DIR_SUFFIX` (undocumented by Apple) also what
  Foundation returns as the temp and cache folders. `mktemp -t`, simulators and phone jobs do not follow it.
- Every job appends one line to the host's `~/plain-lanes/.queue.log` (this Mac:
  `~/Library/Logs/plain-queue.log`), tab-separated: lane, host, slot, queued, started and ended
  (epoch seconds), wait and run (seconds), exit status. The job ends with
  `plain-remote: <host> slot <n>: waited Xs, ran Ys, exit N`.
- Options for scripts, in the environment: `PLAIN_REMOTE_SLOTS=2` takes both slots of the host at
  once or neither (never one while waiting for the other), `PLAIN_REMOTE_SYNC=0` skips the sync,
  `PLAIN_REMOTE_WAIT=<s>` gives up waiting after `<s>` seconds and `PLAIN_REMOTE_TRY=1` after one
  round (exit 75, nothing ran; a command's own exit 75 is passed on once, never retried). Inside
  a slot a command's 75 travels as 76 with a record beside it, so a 75 from the slot lock always
  means "taken, nothing ran"; a try that found the slot taken leaves a record saying so on the
  host. Without its record (a cleaned `/tmp`, a reboot) a command's 75 ends as 76, and a lost
  answer ends the job with 1 ("it may have run"): a job never tries again without proof.
  `PLAIN_PRIORITY=1` marks the job as priority.
- While the owner is using this Mac (keyboard or mouse in the last 10 minutes), a new `auto:` job does
  not line up here: the test Macs take it. `local` and `fold` jobs still run, one at a time and
  nice'd. `PLAIN_OWNER_IDLE=<seconds>` changes the limit, `0` turns it off.
  `PLAIN_LOCAL_SLOTS=0` in the main checkout's `scripts/local.env` closes this Mac: no `local`, `auto:`
  or `fold` job starts here (a `local` one ends with 75), and running ones go on.
- `scripts/matrix.sh` pulls `build/matrix-out` back into `--out`: shots, sheets, logs and
  `summary.txt`, without the result bundles. A host without ImageMagick makes no sheets; the Mac
  that pulls the results makes them.
- Device Hub needs the host's logged-in GUI session and Accessibility access for whatever runs
  `osascript` there (over ssh, `sshd`). Only the test Macs named in `PLAIN_FOLD_HOSTS` get the
  Duo's inner rows (`docs/device-matrix.md`, "Running it"); add one only after a real inner row
  was captured there. Without it ("osascript is not allowed assistive access",
  in `<row>/duo-fold.log`) the Duo's closed rows keep the simulator's default fold (closed), the
  inner rows are NOT captured (the run says so and exits 1; `--resizable` for the stand-in).
  A locked screen does the same: System Events sees no Device Hub window or menu. Granting it takes the host's
  System Settings (Privacy & Security > Accessibility), from its screen or Screen Sharing.
- Clean up when you finish: remove the lane (`remote_clean <host> <lane>`, or `ssh <host> 'rm -rf
  ~/plain-lanes/<lane>'`). Scripts shut down the set simulators they use; never delete set devices.

The test Macs need the newest Xcode with its iOS simulator runtime (`xcodebuild -downloadPlatform iOS`), XcodeGen and jq. Scripts take the newest installed runtime that runs a device (`sim_runtime_for`). After an update the older runtimes and their simulators are deleted (`xcrun simctl runtime delete <id>`, `xcrun simctl delete unavailable`).

## GitHub Actions

The queue's `actions` host runs a job on a GitHub-hosted Mac (what for: `docs/testing.md`, "CI").

- **The line is here.** A job takes one of `PLAIN_ACTIONS_SLOTS` slots (1 to 4, default 4; the account
  gets 5 Macs at once, shared with the owner's other repositories: when those run, a job may wait on
  GitHub and end with 75) on this Mac, in arrival order, one job per lane, and only then sends anything.
  So use it from this Mac only.
- **What goes up.** `scripts/ci.sh` pushes the tree committed when the job was queued, as one commit with no parents and no person's
  name to `ci/queue/<lane>`, then starts `.github/workflows/ci.yml` on that branch with the command.
  It refuses a commit with `scripts/local.env` or the signing config, and a change or a command that
  names this Mac, a test machine or a phone.
- **`main` stays as it is.** GitHub starts a workflow by hand only when `main` has a file of that name
  with `workflow_dispatch` (or, by its docs, when the workflow has run once), but it runs the file of the branch, its inputs too. So keep the name
  `ci.yml`.
- **API calls.** One status call every 20 s until a Mac starts, then every 30 s, every minute after 10
  minutes. Under 1,000 calls left in the hour, no job starts.
- **Cleaning up.** A client that ends cancels its run and deletes its branch, also when it is killed
  (the queue's watchdog does it). Each job first clears what dead clients left, and failures over 2
  days old. It touches only `ci/queue/` branches and their runs.

`.github/workflows/testflight.yml` makes the builds for TestFlight and the App Store ("TestFlight"). It
needs up to two of the account's 5 Macs, one after the other.

`.github/workflows/uptime.yml` asks the production addresses every 10 minutes from `main`.

## Device setup

The device is the spare test iPhone (an iPhone 14 Pro); device jobs go through the queue's `device`
host (`~/.claude/scripts/plain-remote.zsh device <lane> '<cmd>'`), one at a time. The owner's own Duo
is never used unless he says it is free; then Plain Dev only, launched silently, no settings changed,
nothing deleted (the queue's `duo` host, always on the owner's Mac).

`PLAIN_PHONE_HOST` in the main checkout's `scripts/local.env` names the test Mac that runs the device
jobs, so they need nothing from the owner's Mac but its queue. That Mac must be paired with the phone
(cable or Wi-Fi), have a development certificate of our team in its login keychain, and be logged in on
its screen. Not set, or `PLAIN_PHONE_HOST=` before one command: the job runs on this Mac, in the
worktree, with the phone here. On a test Mac:

- The job takes one of the host's build places and the phone's lock there (`/tmp/plain-device.lock`).
  A job that waits for the phone keeps no other job from a place.
- It runs in that Mac's desktop session, as a one-off LaunchAgent (`plain.desk.<random>`, its files in
  `/tmp/plain-desk.<random>`): over ssh the login keychain is locked, and `codesign` fails with
  `errSecInternalComponent`. Nothing is installed; when the job ends, is stopped or loses its client,
  the agent, its command and its files go before the phone is free (after a crash of all of them, the
  next phone job removes the files). Its output comes back as one stream.
- `PLAIN_REMOTE_OUT=<dir>` brings results home. The command writes to `"$PLAIN_REMOTE_OUT"`; the
  folder arrives in `<dir>` when the job ends, whatever its exit, and a file named `verdict` in it as
  soon as it is written. When it cannot (no answer, or a newer run took `<dir>`), the queue says where
  the results are; they stay there for a day. Everything else stays in the lane on the test Mac: copy it with `rsync`, also
  the row `scripts/perf-gate.sh --device` adds to the lane's `docs/perf-log.md`, before the lane's next job.
- `scripts/phone-smoke.sh` does not run there (`docs/testing.md`, "Phone smoke").

The device scripts read the phone's UDID from `PLAIN_DEVICE`, or from `scripts/local.env`
(gitignored):

```sh
cp scripts/local.env.example scripts/local.env   # then set PLAIN_DEVICE
```

Signing is automatic. The team ID is personal, so it lives in the gitignored
`Config/Signing.local.xcconfig`:

```sh
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig   # then set DEVELOPMENT_TEAM
```

Simulator builds work without it. The device scripts pass `-allowProvisioningUpdates
-allowProvisioningDeviceRegistration`. For perf runs keep the phone awake and unlocked
(Settings > Display & Brightness > Auto-Lock > Never).

## Widgets and App Group

The app embeds three extensions: `PlainWidgets` (the search widget and the Control Center
controls), `PlainNotifications` (opens a message push for display) and `PlainShare` ("Plain" in
every app's share sheet). `xcodegen generate` builds and embeds them; every script builds them with
the app, nothing extra to run.

Everything that names the app follows `PLAIN_BUNDLE_SUFFIX` (project.yml), so Plain Dev and the
TestFlight app never share a group, a widget or a link:

| | TestFlight / Xcode Cloud | Plain Dev (`PLAIN_BUNDLE_SUFFIX=.dev`) |
|---|---|---|
| App | `dev.abrahamgonzalez.plainbrowser` | `dev.abrahamgonzalez.plainbrowser.dev` |
| Widget extension | `dev.abrahamgonzalez.plainbrowser.widgets` | `dev.abrahamgonzalez.plainbrowser.dev.widgets` |
| Notification extension | `dev.abrahamgonzalez.plainbrowser.notifications` | `dev.abrahamgonzalez.plainbrowser.dev.notifications` |
| Share extension | `dev.abrahamgonzalez.plainbrowser.share` | `dev.abrahamgonzalez.plainbrowser.dev.share` |
| App Group (`PLAIN_APP_GROUP`) | `group.dev.abrahamgonzalez.plainbrowser` | `group.dev.abrahamgonzalez.plainbrowser.dev` |
| Link scheme | `plainbrowser:` | `plainbrowser.dev:` |

Both entitlements files (`Plain/Plain.entitlements`, `PlainWidgets/PlainWidgets.entitlements`) take
the group from `$(PLAIN_APP_GROUP)`; both Info.plists carry it as `PlainAppGroup`, and the scheme as
`PlainLinkScheme`, which `PlainShared.AppGroup` and `PlainLink` read at run time.

**Signing.** The App Groups need explicit App IDs (the team's wildcard profile can't hold a group),
and the App Store Connect API key can't register a group. Xcode registered all four IDs and both
groups from a device build with `-allowProvisioningUpdates` while signed in with the
team's Apple ID (Xcode > Settings > Accounts); the App Store profiles are made by an archive and
export with the API key. Nothing more to do unless an ID is
deleted. If a new variant ever stops with "doesn't include the App Groups capability", sign in to
Xcode with the team's Apple ID and build it once for the device with `-allowProvisioningUpdates`
(for a new extension, first register its ID and switch App Groups on through the API).
Xcode Cloud's managed signing uses the registered IDs. A Mac whose Xcode has no account needs the
development profiles copied from one that has (`~/Library/Developer/Xcode/UserData/Provisioning
Profiles`). Over plain ssh a test Mac's login keychain is locked (`errSecInternalComponent`), so
archives never run there.

Simulator builds sign without a team, and the group works there too. Tests:

- `PlainTests` (hosted in the app, in the Check and Smoke plans): performs every App Intent and checks the
  command it sends.
- `PlainUITests/SystemTests` (Smoke): the `plainbrowser:` links end to end, with the scheme of the
  app under test (`PlainLinkScheme` in `PlainUITests/Info.plist`), so a Plain Dev run never sends a
  link to the TestFlight app.
- `SystemIntegrationTests` (PlainKit): links, the shared file, the sync and its one-time
  Spotlight clear against a fake index (nothing ever indexed) and the widget timeline run with `swift test`; on a simulator they also render the widget
  faces to PNGs:
  `TEST_RUNNER_PLAIN_WIDGET_SHOTS=$PWD/build/widgetshots xcodebuild test -scheme PlainKit-Package -destination id=<udid> -only-testing:SystemIntegrationTests`.
- `PlainUITests/SystemCaptureTests`: the widgets on the Home Screen and Plain's actions in
  Spotlight, screenshots only, with `TEST_RUNNER_PLAIN_CAPTURE=1` (like `CaptureTests`). Simulators
  only. The app runs isolated, so the Home Screen widget shows its empty face; the faces with
  favorites come from `SystemIntegrationTests`.
- `PlainUITests/IconCaptureTests`: for each App Icon choice, in the appearance `simctl ui` set,
  the real Home Screen icon after Settings > App Icon changed it, the splash on the next cold launch, Settings > App
  Icon after that relaunch and the intro. With `TEST_RUNNER_PLAIN_CAPTURE=1`, simulators only. It
  changes the real icon through `-PlainRealAppIcon`, a Debug, simulator-only hook in `AppIcons`;
  without it an isolated run never changes the Home Screen icon. Put the Home Screen shots beside
  the previews in `Packages/PlainKit/Sources/FeatureUI/Resources/AppIcons`.

## Perf gate

`scripts/perf-gate.sh` runs `PlainUITests/PerfTests` through `Perf.xctestplan` in a Release build,
reads the metrics with `xcrun xcresulttool get test-results metrics`, and appends one row to
`docs/perf-log.md` with the date, the git SHA, the target and the OS build it ran on. The ratchet
(device) and the regression check (simulator) compare only with rows of the same OS build, so an
iOS update starts a fresh baseline.

Budgets (target, fail, ratchet slack) and the reason for each are in `perf/budgets.json`. The gate reads the metrics, their tests and their
log columns from `perf/budgets.json`, in its order, and stops when `docs/perf-log.md`'s header
does not match.

How the metrics that need explaining are measured (the full list is `perf/budgets.json`; the tab close,
card close, sheet drag, bar collapse and long chat hitch ratios are device only):

| Metric | Test |
|---|---|
| `launchMs` | `testLaunch`: the `launch.firstFrame` interval, `main` to the first display-link callback after the first window is visible (the turn that showed it is done, the main thread running again). Not `XCTApplicationLaunchMetric`: on iOS 27 it records nothing for Plain on the device and only in some simulator runs. Pre-`main` time is not in it. |
| `searchFieldMs` | `testLaunchToSearchFieldReady`: the `launch` signpost interval |
| `hitchMsPerS` | `testPageScrollHitches`: `XCTHitchMetric` while scrolling a Wikipedia article (needs network). Device only: the simulator reports no hitch data. |
| `galleryMs` | `testGalleryOpen`: the `gallery.show` interval, from the tabs button's action (the gallery made ready and the page snapshotted inside it), ending when the page is within 0.5 pt of its card and moving less than 0.5 pt a frame (not at Core Animation's settle of the spring's tail); also reports `gallery.showFirstFrame`, the tap to the first frame the page moves (not budgeted) |
| `swipeMs` | `testBarSwipe`: the `tab.swipeSettle` interval, the finger lifting until the page is visibly at rest on the neighbour (within 0.5 pt, moving less than 0.5 pt a frame) and the new tab has taken the page (`tab.swipeHandoff`, also reported). The test's scripted drag is left out. Each iteration waits out the settle before it ends: the metric drops an interval that ends after the measure block. |
| `lastTabMs` | `testLaunchToLastTab`: `launch.firstFrame` with a last tab, its picture and resting bar on the first frame |
| `focusMs` | `testAddressBarFocus`: `urlBar.ready`, a tap on `addressPill` until `keyboardDidShow` (the system keyboard's rise is inside). The test also reports `urlBar.keyboardStart`, the tap until `keyboardWillShow`: the part before the rise starts (not budgeted) |
| `suggestionsMs` | `testKeystrokeToSuggestions`: `search.suggestions`, one keystroke (the "t" of "Plain Test") until its local rows are applied; measuring stops before the letter is deleted |
| `linkPaintMs` | `testLinkTapToFirstPaint`: the pages measure it (TestServer `/paint-start`, `/paint-target`): the link's touchend until the next page's first contentful paint (Paint Timing), both on the page's clock (the tap's time rides in the link's address), handed to XCTest by `PageReportedMetric`, which matches each value to its iteration by the runner's mach clock |
| `galleryTabMs` | `testGalleryTabOpen`: `gallery.openTab`, a card tapped until its page rests (the tap lands on the part of the card that shows); also reports `gallery.openTabFirstFrame`, the tap to the first frame the card moves (not budgeted) |
| `newTabMs` | `testNewTabToSearchField`: `tab.newReady`, the tabs menu's New Tab until `keyboardDidShow`; also reports `tab.newKeyboardStart`, New Tab until `keyboardWillShow` (not budgeted) |
| `memoryMB` | `testMemoryWithTenTabs`: `XCTMemoryMetric`'s absolute physical footprint of the app process with ten local pages in tabs, after the gallery shows them. WebKit's processes are not counted. |
| `heavyHitchMsPerS` | `testHeavyPageScrollHitches`: `XCTHitchMetric` while scrolling TestServer `/big` (6,300 elements, 4,000 rules) with Appearance set to Dark, so dark pages darken it. Device only. |

- **Simulator (default):** trend only; the A/B below is the simulator check. Claims a simulator set, runs on its iPhone Duo (reset before the run), and shuts it down afterwards. Fails on a test failure or on a regression of more than 20%
  (`simRegressionTolerance` in `perf/budgets.json`) against the previous `sim` row for the same
  metric. Simulator numbers are not comparable to the device budgets.
- **Device:** `scripts/perf-gate.sh --device` or `PLAIN_PERF_TARGET=device`. Fails when a metric
  reaches its `fail` budget, or on the ratchet: more than 10% (`ratchet.tolerance`) or its `slack`,
  whichever is larger, worse than its best value in the last 5 passing device rows. Each value is
  the median of 5 iterations; the gate prints each metric's relative standard deviation (RSD), and
  a test whose metric spreads more than 10% (`ratchet.rsdLimit`) reruns once
  (`test-without-building`), its numbers then counting. A spread whose standard deviation is under
  the metric's `slack` (`ratchet.rerunFloorSlacks`) is not rerun: a tiny median's jitter reads as a
  large RSD but stays inside the ratchet's noise floor. A locked or unreachable phone exits 2 with
  a message instead of hanging.

Every perf test runs isolated (see "Test isolation"). The tab tests (`testGalleryOpen`,
`testBarSwipe`) add `-PlainTestStore -PlainResetStore`: an empty store on disk in the app's
temporary folder, so each run starts from the same two tabs. Only the compiled blocking lists stay
shared with the owner's app: a read-only cache built from the bundled lists, the same for every
run, holding no user data (which sites have blocking off lives in the isolated database). The
interaction tests (focus, suggestions, link paint, new tab, memory, heavy page) use the in-memory
store and local TestServer pages; the heavy page test sets Appearance to Dark in that store only.

A metric with no measurement fails the gate with its test's first failure lines from the run's
log, so a device run says why (the result bundle stays in `build/perf/`).

**The perf reference** (not budgeted): `TEST_RUNNER_PLAIN_PERF_REFERENCE=1 scripts/perf-gate.sh
[--device]` also runs `testReferenceLaunch`, `testReferenceLaunchUnfocused`, `testReferenceFocus`,
`testReferenceKeystroke` and `testReferenceMemory`, and `testMemoryWithTenTabsLeanField` (the
ten-tab memory test with the address field's prediction traits off, `-PlainPerfLeanField`, an
experiment for an owner decision). The references launch a bare UIKit screen instead of the
browser (`-PlainPerfReference`, isolated runs only, `Plain/PerfReference.swift`): one text field
with the address field's traits and two buttons, measured by the same signposts and metrics. Its
numbers are the floor UIKit, the keyboard and the test runner set on that device. The gate prints
them, with the keyboard-start parts of focus and New Tab, under "report only". Without the variable they skip.

Exit codes: 0 pass, 1 budget breach, regression or test failure, 2 device not ready.

## Perf A/B

`scripts/perf-ab.sh perf-baseline` measures a change against the tag `perf-baseline` (not
`origin/dev`, not the last release). The lead runs it alongside the merge and the TestFlight build:
it never holds either, and a metric it finds worse gets a quick follow-up build, so nothing slower
stays on `dev` (`docs/workflow.md`, "Perf and devices"). `perf-gate.sh --device` runs once at the
end of a body of work (`docs/device-matrix.md`, "Device pass").

**How it decides.** One round, both builds measured in turns, is the unit: a metric's difference is
the mean over the rounds of (candidate median minus base median), and its interval is a 95% Student t
interval over those rounds, whose spread is the larger of the rounds' own variance and one round's
bootstrapped variance. *Worse*: the whole interval is above 0 and the difference is past the margin.
*Same*: the whole interval lies inside the margin. The order of the builds flips each round, and the
warm-up launch is not counted.

**What a simulator cannot tell:** hitch ratios, the absolute budgets and the ratchet, heat, touch
latency, haptics and the cellular radio. Its launch reads about 2 to 3 times the phone's; animations
and the keyboard read about the same.

```sh
scripts/perf-ab.sh perf-baseline                    # HEAD against the baseline: what the diff can move
scripts/perf-ab.sh perf-baseline --dry-run          # only print what it would measure
scripts/perf-ab.sh perf-baseline HEAD --host mac2   # pin the test Mac (default auto, picked once)
scripts/perf-ab.sh perf-baseline --tests testLaunch,testKeystrokeToSuggestions --rounds 4
```

- Run it from this Mac (it only ships trees and waits) or any checkout with both refs; it never
  measures here or on the device. Commit first: the candidate is a ref, not the working tree.
- **Scope** (`perf/budgets.json`, `simAb.appCode`, `simAb.launchOnly`, why in `scopeWhy`): it
  compares the two trees (`git diff base candidate`). No app code changed (only tests, scripts,
  docs, server or tools): it measures nothing and exits 0. Only launch-path code changed (the
  extensions, WidgetUI, BrowserImport, Intelligence, the icons): the four metrics marked `launch`
  (launch, field, last tab, memory). Any other app code: every simulator metric. `--tests` or
  `--metrics` pick by hand; `--force` measures a diff without app code.
- **Two queued jobs** (`scripts/lib/plain-remote.zsh`, no sync): the builds in one job slot
  (Release, `~/plain-lanes/<lane>-ab-<stamp>`), then the rounds holding both of that Mac's slots,
  taken together or not at all, on the Mac's simulator set's iPhone Duo (reset before use). It never holds one
  slot while it waits for the other; past `simAb.quietWaitSeconds` (40 min) without both free it
  refuses (exit 3) and can be run again. `PLAIN_PRIORITY=1` keeps other lanes' new jobs off the
  host until it starts (it drains the host), for when an A/B must run on a busy host.
- **Base cache**: the base build is kept per base commit on each test Mac
  (`~/plain-lanes/.perf-base/<sha>/`, `simAb.baseCacheMB` in all, least recently used out first)
  and reused only when its key matches: the commit, the build settings, the Xcode and simulator
  SDK builds. A/Bs against the same base (the `perf-baseline` tag) then build only the candidate.
- Time: every simulator test takes about 10 min per build per round, so 3 rounds of all of them
  take about 60 min plus extra rounds for inconclusive metrics; the four launch tests alone take
  less than half of that. The builds take 1 to 2 min each, the candidate's only on a cache hit.
- Rounds alternate the order (base first, then candidate first). Defaults and limits are in
  `perf/budgets.json` under `simAb`: 3 rounds, up to 8 for inconclusive metrics (their tests
  only), margin max(slack, 5% of the base), a 95% t interval over the rounds' differences, load
  under 0.75 per core, at most 10 min waiting for the load. `PLAIN_AB_WAIT` (seconds, default
  3600) bounds the wait for the build slot. Every step has a time limit, the rounds
  `simAb.deadlineSeconds` (2.5 h).
- Output: a table per metric (base median, candidate median, difference, interval, margin,
  verdict: better, same, worse or inconclusive), `build/perf-ab/<stamp>/` (report, samples, logs),
  and two `sim-ab` rows in `docs/perf-log.md` (`--no-log` skips them; metrics not measured show
  `—`). It shuts down the simulator and removes its folder on the test Mac when it ends.
- Exit codes: 0 nothing worse (or nothing to measure), 1 a metric worse or a test the candidate
  failed and the base passed, 2 build or setup failure, 3 the host stayed busy (refused, try again
  or the other Mac) or the deadline passed, 4 a metric still inconclusive after the last round or
  a test the base failed. 1 and 4 call for a quick follow-up fix; they never hold a merge or a
  release. The report and `docs/perf-log.md` name the test Mac by its alias.

## Simulators

Every Mac keeps one fixed set of simulators per test slot, managed by `scripts/lib/sim.zsh`. Never
create, delete or boot simulators by hand, and never delete set devices.

- **Naming.** Set 1 uses each device type's own name (`iPhone 17`, `iPhone Duo`, `iPad Pro 13-inch
  (M5)`). Set `n > 1` appends ` (<n>)`, such as `iPhone 17 (2)`. Set 1 adopts Xcode's stock devices
  when name, device type and runtime match; missing devices are created on first use. Jobs never
  delete simulators: an unavailable device from a removed runtime is left alone, and a new available
  device with the same plain name is created and pinned instead.
- **Pin file.** `~/Library/Developer/plain-sim-set.json` holds the set count (`sets`, default 2, at most 8)
  and each pinned UDID per set and device type, written atomically under `/tmp/plain-simset-pin.lock`
  after validating the JSON before and after writing. A broken (corrupt or empty) pin file makes
  claims fail closed; recover with `scripts/sim-set.sh --sets <n>`, which moves the broken file
  aside to `plain-sim-set.json.bad-<epoch>` and writes a new one (pins are then re-found by name
  on the next job). A pinned UDID is accepted only when its exact name, device type, runtime and
  availability match and no other set or type pins it; the locked writer refuses a UDID already
  pinned to another set or type.
- **Claim lock and reconcile.** A job calls `sim_set_claim`, which holds an exclusive `zsystem flock`
  on `/tmp/plain-simset-<n>.lock` for the life of the shell (`sim_set_claim_extra <n>` claims a
  second set for two-device jobs such as `nearby-pair.sh`). Each claim attempt takes
  `/tmp/plain-simset-maint.lock` shared while acquiring its set lock so `--cleanup-old` cannot race
  a new claim. Lock creation or open errors fail the job at once; only a held lock waits. On claim,
  any device pinned to that set (validated for exact name, device type, availability and sole
  ownership) that was left booted by an earlier job is shut down (`_sim_set_shutdown`) before use. Operational errors reading the pin file or querying `simctl`
  fail the claim and release the set lock. After claiming its set, `sim_set_claim` also tries each
  other configured set once without waiting (under the same shared maintenance-lock rule),
  reconciles any free set with a device left booted, and releases that lock at once (errors print a
  line and do not fail the claim). On exit (including `INT`, `TERM` and `HUP`),
  `sim_set_release_devices` shuts down every device the job used and puts its clean copy back, so the
  space returns at once (reporting any failure on stderr while preserving exit status). Every script shutdown uses `_sim_set_shutdown` (bounded and
  checked) or `sim_set_release_devices` on exit. If a job is killed, the kernel frees the set lock when the claiming
  shell exits; orphaned children do not hold the lock and are stopped by the next claim's shutdown.
- **Reset by restore (erase fallback).** Before touching a device's folder, `sim_set_reset` confirms
  it is shut down (`_sim_set_shutdown`, polling `simctl` up to 120 s with 30 s per-call timeouts;
  the job fails if shutdown is not confirmed). All device-folder file operations run directly in the
  claiming shell, never inside a subshell, pipeline or background job. It removes stale `data.restore.*` and `data.old.*`
  folders, clones `plain-clean/` into `data.restore.<pid>` with `cp -cR`, moves live `data/` aside
  to `data.old.<pid>`, moves the staged copy into `data/`, and then removes `data.old.<pid>`, so a
  kill mid-publish is fully repaired by the next reset while keeping stable UDIDs and no extra
  simulators. The clean copy is primed once per runtime build (`sim_set_prime`, staged through
  `plain-clean.new.<pid>` before replacing `plain-clean/` and writing `plain-clean-ready`; any
  invalidation removes `plain-clean-ready` before `plain-clean/`): erase, first boot until setup
  settles, quiet the daemons, confirmed shutdown and staged clone of `data/`. Restore is an APFS
  clone and needs no free space, so the 25 GB free-space threshold applies to priming only: reset
  falls back to `xcrun simctl erase` when priming is needed with under 25 GB free, when priming or
  the restore copy fails (removing any partial or bad clean copy), or when `PLAIN_SIM_RESET=erase`.
  A device put back at the end of a job carries a mark (`data/.plain-clean-now`) and is not reset
  again; the next `sim_set_reset` removes the mark before anything boots, and any doubt (a boot since,
  other data, another runtime build) means a full reset.
- **Quiet daemons.** Kept from the earlier template work: before saving `plain-clean/`,
  `sim_set_prime` disables background daemons no job needs (`SIM_QUIET_LABELS`: Apple Intelligence,
  Siri, speech, Fitness, photo analysis) with `launchctl disable` and turns off the wallpaper
  (poster) extensions the runtime keeps relaunching with `pluginkit -e ignore`. Every
  restore inherits these settings, while Settings, the Home Screen, Spotlight, App Intents and
  screenshots keep working. An idle booted simulator went from 178 to about 8 CPU-seconds per
  minute.
- **Overrides.** `PLAIN_SIM_SET=<n>` (1..8) claims only set `n`; `PLAIN_SIM_SETS=<n>` (1..8) overrides the set
  count; `PLAIN_SIM_RESET=restore|erase` picks the reset mode (default `restore`). `PLAIN_SIM_SET`
  and `PLAIN_SIM_SETS` apply on the Mac that runs the job (`check.sh`, remote `matrix.sh` runs and
  `perf-ab.sh` forward only `PLAIN_SIM_RESET`).
- **Managing sets.** `scripts/sim-set.sh --list` shows this Mac's sets (set, name, UDID, state,
  primed: `yes`, `stale`, or `no` via `_sim_set_clean_ok`); `--sets <n>` writes the set count (1..8) to the pin file; `--cleanup-old` holds all four queue
  slot locks unconditionally, takes `/tmp/plain-simset-maint.lock` exclusive, and holds every set
  lock for the whole check and deletion (refusing if any lock is held or unless every `plain-*` simulator is
  shut down), and deletes legacy `plain-*` simulators only.

Duo simulator: device type `iPhone Duo`, runtime as `sim_runtime_for` finds it.
Set the fold state from the Device Hub (Closed / Partially Open / Open); `simctl` has no command
for it. `scripts/duo-fold.sh <simulator name> Open` presses Device Hub's buttons for you
(`Closed`, `"Partially Open"`, `Open`, `"Rotate Right"`; it needs Accessibility access for the
terminal). Screenshots per screen: `xcrun simctl io <udid> enumerate`, then
`screenshot --display=<id>` (the inner screen is the 2007x2853 one). The Duo layout UI tests
(`DuoTests`) skip unless the window is wide; they run in the Wide plan on an iPad simulator
(`docs/testing.md`), and on the Duo after `duo-fold.sh ... Open`. Their iPad counterpart,
`IPadSplitTests`, skips on iPhone and rotates the iPad itself: the Wide plan runs it on an iPad
Pro 13"; run it by hand on an iPad mini too (a split in landscape and in portrait).
The launch splash: an isolated run plays it only with `-PlainSplash` (any build; the perf launch
tests pass it). Debug builds also take `-PlainSplashIcon Dawn|Night|Coral|Paper` (that icon's
world, without changing the Home Screen icon), `-PlainSplashSlow <factor>` (the rise, the fold and the dive that many
times slower, for frame strips), `-PlainSplashHold <seconds>` (the still splash that much longer)
and `-PlainSplashPath iris` (Core Animation's iris instead of the GPU dive). `-PlainSplashPath dive`
leaves the fold to Core Animation and the dive to the GPU. `-PlainSplashStall <ms>` blocks the main thread
where the GPU renderer takes over, `-PlainSplashStallAt before|busy|after|renderer` (before the swap; after it
with other layer changes of the turn still open, the default; after it; the renderer's own thread instead of
the main one). Debug builds also take `-PlainIntroSplashHold`: the intro's own splash waits for a tap instead of ending when the mark has assembled, so a UI test can tell the tap's work from the clock's. How it ended is in
the `launch.splash` signpost's message and, in an isolated run, in the value of the
`plainLaunchSplash` accessibility element in the app's window ("metal", "iris", "crossfade",
"skipped", "left", "missed"), then who drew the fold ("fold gpu", "fold ca") or "fold missed" ("cut short" added when a touch
ended it before the dive), the main thread's time in the splash's own steps,
followed after a GPU dive by its frame timing. The same timing goes to the
log: `log stream --level debug --predicate 'subsystem == "dev.abrahamgonzalez.plainbrowser" AND
category == "launch"'` (on a simulator: `xcrun simctl spawn <udid> log stream ...`).
Debug builds take `-PlainOpen <url>,<url>`, `-PlainOpenPrivate <url>,<url>`, `-PlainSplit`,
`-PlainTabLayout above|left|right` and `-PlainSidebar rail|expanded|hidden` (none saved) to reach
a split or a tab layout for screenshots without driving the UI; more than four pages open one
after another so each gets its title and site icon. `-PlainPrivate` opens an empty private tab,
or `-PlainOpen`'s pages in private tabs. `-PlainSidebarWalk <seconds>` then walks the
tab list through its motions (titles in and out, a tab picked, opened and closed, the sidebar
hidden and back) for a screen recording. `-PlainSeedFavorites` and `-PlainSeedHistory` fill an isolated store for
screenshots of the focused address bar (`FocusCaptureTests`, with `TEST_RUNNER_PLAIN_CAPTURE=1`;
`TEST_RUNNER_PLAIN_CAPTURE_FAVORITES=1` and `TEST_RUNNER_PLAIN_CAPTURE_HISTORY=1` pick the seeds).
`-PlainDefaultBrowserKept believed|closed` (isolated runs) puts what an older build left on a stuck phone in
place and lets the default-browser reminder's real rules decide (`DefaultBrowserKept`). Why the reminder shows or
not: `log show --predicate 'category == "default-browser"'`, in a TestFlight build's sysdiagnose too.
On a Duo `XCUIScreen.main` is the outer screen; `XCUIScreen.screens` can list both screens,
and the one that is off is black. The capture tests shoot every screen (the inner one is 2853x2007
px). For frames between shots, record the
inner display with `simctl io <sim> recordVideo --display=<id>` while the capture runs. Device Hub can't be driven while the Mac is locked. Then a resizable
window stands in for the inner screen: launch the app, run `xcrun devicectl device appResize start
--device <sim> --preferred-size 951x669` (or `669x951`) and capture `simctl io <sim> screenshot
--display=Resizable`; add `-PlainIgnoreOcclusions`, since that window still reports the outer
screen's sensor regions, and `-PlainStatusRegion 807,0,144,82` (landscape; `525,0,144,82` in
portrait) to stand in for the status items' region the unfolded Duo reports, so the status row
reads it as the device does. Limits in `docs/research/notes.md`.

A UI test that waits 60 s per step ("App animations complete notification not received"):
XCUITest calls the app idle only when UIKit's animation states have stopped as often as they
started (it counts `UIViewAnimationState`'s `animationDidStart:` and `animationDidStop:finished:`;
plain Core Animation such as the caret's blink is not in that count). Run the test with
`TEST_RUNNER_PLAIN_MATRIX_ARGS=-PlainIdleProbe`, or `scripts/matrix.sh --app-arg -PlainIdleProbe`, which also brings the log back as `<out>/<row>/plain-idle-probe.log` (Debug builds): once a second the app writes
`tmp/plain-idle-probe.log` in its data container (`xcrun simctl get_app_container <udid>
dev.abrahamgonzalez.plainbrowser data`) with each UIKit animation state still open after 2 s (its
animations' key paths, layers and the stacks that added them), each property animator still
active, each layer animation older than 2 s in any window, and each display link still unpaused
or update link still enabled (`Plain/IdleProbe.swift`). What it found so far is in `docs/decisions.md`, "UI test
idle stalls". The two causes it found are handled for tests only: in an isolated Debug run the
software keyboard never minimizes for XCUITest's typing (`Plain/TestKeyboard.swift`), and a UI
test that long-presses for a menu but drags nothing passes `-PlainUITestNoMenuDrag` (isolated
runs only: no drag lift under the menu).

## TestFlight

Every TestFlight build keeps the version in `project.yml` (`MARKETING_VERSION`) with a new build number: a new version puts its first build through a full Beta App Review, while later builds of a known version pass at once. `dev` carries a higher version than any release branch, because TestFlight hides a lower version behind a live higher one. Internal testers get every upload at once, external testers (Public Beta) only after beta review, which a known version passes immediately. App Store Connect takes no more builds of an approved version or a lower one.

Ship when the tests pass: the perf A/B runs alongside and never holds a build. A bug testers hit gets a small hotfix lane: the fix, `dev`, and a TestFlight build from `dev`, quickly. TestFlight builds come from `dev`; a release's builds come from its `release/<version>` branch (`AGENTS.md`, "Git").

**Every push to `dev` that changes the app becomes a TestFlight build, on GitHub's Macs**
(`.github/workflows/testflight.yml`). None of our Macs is used. The jobs:

| Job | Where | Holds | What it does |
|---|---|---|---|
| plan | Linux | a read-only token | Ship, nothing to ship, not set up, or stop with the reason (`scripts/lib/tf_rules.py`) |
| lint | Mac | nothing | `scripts/check.sh --lint` |
| ship | Mac | the App Store Connect key, in its Apple steps only | Number, archive, checks, signing, upload |
| record | Linux | a token that can write to the repository, no Apple key | Tag `tf/<build>`, then the note and the bot's help on `dev` (`scripts/lib/tf_record.py`) |
| testers | Linux | the key | What to Test, Beta App Review, both groups (`scripts/tf-apple.mjs`) |

- **Time,** measured on GitHub's Mac (Xcode 27.2): lint 6 minutes, 2 to 3 of them the tools' own tests, which run only when `scripts/` or `.github/` changed since the last build; archive 17. Signing, upload and Apple's side come on top.
- **Before you push:** `scripts/tf.sh before` gives the pipeline's own answer: ship or not, and whether the server must be promoted first. The approval of the help's text (`help-build.sh --approve`) lives on one Mac, so here **the merge is the approval**: read `scripts/help-build.sh --diff` first.
- **After:** `scripts/tf.sh status`, `scripts/tf.sh phone` (`docs/testing.md`, "The phone check"), and pull `dev`, which has the record's commit.
- **Pushes close together.** One run at a time; a run is never stopped half way. GitHub keeps one run waiting, the newest, and its build holds everything since the last one.
- **Nothing to ship.** A push that changed only docs, `server/`, `tools/`, `scripts/`, tests or workflows since the last build makes none: testers would get the same app, and Apple would review it again. Every other path ships, a new folder too. What a tool or script writes for the app (`tools/autoconsent`, `tools/blocklists`, the soundtrack, the strings) is committed under `Packages/` and ships from there; `project.yml` has no script phases. Files under those folders that do change a build ship: `docs/help/*.md` and its phrases, `scripts/help-build.sh`, `help_build.py`, `tf-ship.sh` and the workflow itself.
- **Again, by hand.** "Re-run all jobs" on a run ships its commit again under a new number ("Re-run failed jobs" is only for the record and testers jobs; a build it stops, because the plan would be an old one); `gh workflow run testflight.yml --ref dev` ships `dev`'s head. Both skip only the "nothing to ship" test. A run whose commit is older than a build testers have stops: they would go back.
- **The number** is the time in New York (yyMMddHHmm), or one more than the highest number Apple has, uploads in flight included. It is looked at again right before the upload; when a higher one went up meanwhile, the run stops and asks for a re-run.
- **A closed version.** Apple takes no build of a version that is approved or out, or of a lower one. The run asks Apple first and stops before the archive, naming both versions. So `main` into `dev` and the higher `MARKETING_VERSION` go in one push.
- **Production only:** TestFlight and App Store builds always use the production server. The archived app and its three extensions are opened and checked before signing, and the signed ones again before the upload: production's bundle ids (they pick the server, `FixedChoices.MessagesServer`), a Release build, `PlainMessagesAPI`, domains, groups, push and entitlements. The dev address itself is in every correct build, because one list holds both, so looking for the text would prove nothing.
- **Notes.** What to Test is this build's lines of `next.md`, as plain sentences. Without a line the build still goes, the run warns, and testers read that nothing is new.
- **Waiting for Apple.** An hour at most for Beta App Review (a known version passes in minutes). When a newer build of the same version is ready while an older one still waits for its turn, the older one stays with the internal testers and its run says so. Then the run is red and says how to go on; internal testers have the build already.

**The server first.** A build must not reach testers before the server it needs. A run stops ("Held") when, since the commit production runs (Railway's last successful deployment on GitHub), both the server's code and app code that talks to it changed. That is `Messages` (Site Comments, notices, reports, accounts, push), `MessagesCore`, `Nearby`, the share and notification extensions, the wire fixtures, and any other app file that names the server or a `/v1/` route. Promote `server-prod` (`docs/messages-prod-deploy.md`, section 9), wait for the deploy, and re-run all jobs. When the app works with today's server, a commit with the trailer `Server: not needed` clears everything up to itself.
What it cannot see:
- an app change that needs a server change which was merged and shipped in different halves: the app part went out while the server had not changed yet;
- an app file that uses a new server feature through an unchanged client and does not name the server;
- pages the server itself draws (`/@handle`, `/join`, the policy pages) that a new link in the app expects;
- a wrong trailer, a server setting or key that production lacks, and the bot (`plain-team`).
So a lane still says in its handover when it needs the server.

**A red run.** GitHub tells the person whose push started it, here the owner's account, by email or on the web if Actions notifications are on (github.com/settings/notifications, "Actions"; "Only notify for failed workflows" is enough). That does not reach the lead, so the lead runs `scripts/tf.sh status` after every push to `dev`: it ends with 1 when the newest finished run failed.

**If the record fails** the build is up all the same, and the run is red with the command that finishes it: `scripts/tf.sh record <build> <commit>`. It never forces: when `dev` moved, it starts again from the new `dev`, six times.

### App Store build

Started by hand on the release branch, after the branch is pushed:

```sh
gh workflow run testflight.yml --ref release/<version>
```

The same jobs, and also: the branch's name must be the version in `project.yml`, the run must be of the branch's pushed head, and App Store Connect must have that version open for edits. The owner gets a notification, opens the run, presses **Review deployments**, ticks `app-store` and presses **Approve and deploy**: once a build, because one job alone names that environment. Then the build goes on the App Store version, in place of the one there, and to the testers. No code here submits to App Review or releases; the owner does both in App Store Connect. If GitHub refuses to start the workflow on the branch, the file has to be on `main` first. If something after the upload fails, do not re-run the job (it would build again, harmless but slow): `scripts/testflight.sh <notes-file> --skip-upload --build <n> --app-store` finishes it.

### The key, and who can reach it

- **Three secrets,** `ASC_KEY_P8`, `ASC_KEY_ID` and `ASC_ISSUER_ID`, in two GitHub environments and nowhere else: `testflight` (branch `dev` only) and `app-store` (branch `release/*` only, the owner as required reviewer). Never a repository secret.
- **Apple signs; no private signing key is stored.** `xcodebuild -exportArchive` with the key uses Apple's cloud-managed distribution certificate and makes the four App Store profiles. The archive before it is signed ad hoc, without the key, so no development certificate is made on each fresh Mac.
- **The key needs the role Admin.** Apple's role table gives cloud-managed distribution certificates to Admins; for an App Manager it is a separate permission of a person, which the page that makes keys does not offer.
- **What a leak would allow:** everything an Admin can do in App Store Connect for all of the team's apps: upload, submit and release builds, change prices and texts, invite and remove people, make and revoke certificates. "Never submits" is a property of our code and of the approval, not of the key. Two keys would both be Admin, so one serves both environments; it is not the key on the owner's Mac, so revoking it never stops a local cut.
- **Revoke:** App Store Connect > Users and Access > Integrations > App Store Connect API > Team Keys > Revoke. It stops at once. **Replace** (once a year, and after any doubt): make a new key, run `scripts/tf-secrets-setup.sh` again, then revoke the old one.
- **Who cannot reach it.** GitHub gives an environment's secrets only to a job that names it, on a ref its branch rule matches (GitHub docs, "Deployments and environments"). A run on `ci/queue/*` or a pull request (`refs/pull/<n>/merge`) never matches, even with a changed copy of the workflow; runs from forks get no secrets at all; `pull_request_target` runs on `main`, which matches neither. The queue's jobs have a read-only token, so they cannot push to `dev`.
- **Who can:** whoever can push to `dev`, today the owner's account alone, and whatever runs on that account's Macs.
- **A missing environment** would be made by GitHub, open to every branch, by the first job that names it. So `plan` asks for it first and also refuses one with a wrong limit. Until it exists, a push gets a notice and nothing runs. Once it exists, a missing or refused key is a red run.
- **The log is public.** The three secrets and the team id are masked; `xcodebuild` and `altool` write to files that go with the runner, and only error lines are shown. No archive, `.ipa` or dSYM is kept: the symbols go to Apple with the build, which is where Xcode's Organizer reads crash reports from. There is no cache and one action, `actions/checkout`, pinned to its commit.
- **The owner's setup,** once: `scripts/tf-secrets-setup.sh`. It opens the page, takes the file and the issuer id, asks Apple whether the key is an Admin key, and sends the values to GitHub without showing them.

### Rules for `main` and `dev`: a proposal, nothing is set

Today the ruleset "protect release branches" forbids deleting and force-pushing `dev`, `main`, `release/*` and `server-prod`, with no exception. The owner's account is the only one that can push. Proposed, in this order:

1. **Tags `tf/*`: no change, no deletion, no exception.** The pipeline and `tf.sh` read from them what has shipped. It costs nothing: the pipeline only ever adds one.
2. **`main`: a pull request with `lint` passing, the owner may bypass.** `main` moves once a release.
3. **`dev`: leave it without the pull request rule** while the lead merges there directly. With the owner's bypass those merges would go on as now, so the rule would stop nobody who can push today. But the record job pushes with the workflow's own token, which has no bypass: every build's record would end red and be finished by hand. If a second person ever gets push rights, add the rule, and first decide how the record gets in.

A check that can be required has to run on pull requests, and none does today (`ci.yml` starts only from the queue). It would be a new workflow with a read-only token and no secret, apart from `testflight.yml`. What fits: `scripts/check.sh --lint` and the Go server's tests. The simulator sets do not: hosted Macs are too slow for them ("GitHub Actions", above).

### On a Mac: the fallback

`scripts/testflight.sh` works as before, for when GitHub or the pipeline is down. While the pipeline is on it refuses a cut of `dev`, so one commit does not go out twice: `gh workflow disable testflight.yml` first, `gh workflow enable testflight.yml` after. It also refuses the app of the newest build, unless `--build N` asks for it. When GitHub does not answer it says so and goes on, because that is what it is for; look at App Store Connect first then. A store build from `release/<version>` needs neither.

`scripts/testflight.sh <notes-file> [--build N] [--skip-upload] [--cloud | --auto] [--app-store] [--dry-run]` ships the current checkout:

1. It archives a Release build on this Mac (or on Xcode Cloud, see below) and uploads it with the App Store Connect API key.
2. It waits until App Store Connect marks the build `VALID` (up to 45 minutes).
3. It sets "What to Test" from the notes file.
4. For an external group, it submits the build to Beta App Review and waits for approval (up to 2 hours).
5. It adds the build to the group.

`--app-store` also puts the build on the App Store version: after step 2 it finds the iOS version whose string is `MARKETING_VERSION`, refuses unless that version is open for edits (Prepare for Submission, or rejected) and the build's own version matches, replaces the build that was there, and reads it back. It never submits for review and never releases; the owner does both in App Store Connect (`docs/app-review-guide.md`). With `--dry-run` it prints the version and the build it has now.

It reads `ASC_KEY_ID`, `ASC_ISS`, `ASC_KEY`, `TESTFLIGHT_APP_ID` and `TESTFLIGHT_GROUP_ID` from the environment or `scripts/local.env` (see `scripts/local.env.example`). `--dry-run` checks the key, app and group with read-only calls. `scripts/asc.mjs METHOD PATH [BODY]` makes one App Store Connect API call for anything else.

**Notes for testers** (a cut on a Mac). Short and plain: one line per change that this build adds since the previous upload, in plain words, nothing else. No headings, bullets, "what to test" or "not in yet" sections, and no internal work (refactors, tests, scripts, docs). Lines come from `git log --first-parent $(git describe --tags --match 'tf/*' --abbrev=0)..HEAD` (the script tags each upload `tf/<build>`).

The API can't create the app record, so a person makes it once in App Store Connect. Every other step runs through the API.

## Xcode Cloud

Xcode Cloud builds for TestFlight when this Mac is busy. It uses only the 25 compute hours a month included in the Apple Developer Program. Never subscribe to an Xcode Cloud plan. Without a subscription Apple has nothing to bill: at 25 hours, Xcode Cloud stops running builds until the next month.

- `scripts/testflight.sh <notes> --cloud` builds on Xcode Cloud. `--auto` does so only when this Mac is busy: two or more `xcodebuild` processes, or a 1-minute load above 1.5 × the core count. `--auto` builds locally when the Mac is free, when Xcode Cloud is not set up, when the checkout is not the pushed head of its branch, or when Xcode Cloud can't start (for example, the budget guard says no). Without either flag, nothing changes.
- Xcode Cloud archives and uploads the build itself, for internal testing only. So a cloud build goes to `TESTFLIGHT_INTERNAL_GROUP_ID` (it must be an internal group), never to an external one. The script waits for the run and stops unless Apple reports that it built this `HEAD`. Then it tags `tf/<build>`, sets the notes, and adds the build to the group: Xcode Cloud builds never join a group by themselves, even one set to all builds.
- Xcode Cloud builds the branch head on GitHub, so push first. `ci_scripts/ci_post_clone.sh` generates the project there: it installs XcodeGen, writes `DEVELOPMENT_TEAM = $CI_TEAM_ID`, and sets `CURRENT_PROJECT_VERSION`. Plain has no remote packages, so there are no package pins to copy.
- **Build numbers.** Xcode Cloud replaces `CFBundleVersion` with its own counter (1, 2, 3...) on every build it uploads, whatever the project says. Local builds use `yyMMddHHmm`, so cloud builds sort below them in TestFlight. App Store Connect accepts this for iOS (each version and build pair only has to be unique). To keep them in order, set Xcode Cloud > Settings > Build Number > Next Build Number in App Store Connect above the latest local build; the API can't set it.
- The workflow `TestFlight` starts only by hand: no branch, pull request, tag or schedule trigger. It has one Archive action (any iOS device, scheme Plain, Release, internal-only TestFlight upload), no tests, and a clean build.

`node scripts/xcode-cloud.mjs` (settings from the environment or `scripts/local.env`):

| Command | What it does |
|---|---|
| `setup [--dry-run]` | Checks the workflow (`XCODE_CLOUD_WORKFLOW_ID`) against the settings above and repairs what differs, after disabling the product's other workflows. Changes nothing when all is right. Creates the workflow only if it is gone. |
| `usage` | Compute hours used across all the team's Xcode Cloud products: this calendar month and the last 31 days. |
| `start [branch] [--dry-run]` | Starts the workflow on the branch (default `dev`) and prints the run id. Exit 3: budget guard refused. Exit 4: not set up. |
| `wait <run-id>` | Polls until the run ends, then prints the commit it built and its App Store Connect build number. Fails unless the run succeeded. |

**Budget guard.** `start` refuses when the hours used in the last 31 days plus 0.25 h for the new run would pass 20 h, leaving 5 h of margin under the 25. The API has no usage endpoint, so the script adds up the time every action of every run spent inside the window. It counts 31 days back because Apple does not say on which day the month resets, and those 31 days contain any monthly cycle. `start` also refuses while another run of the workflow is still going.

**One-time setup by the owner** (done; repeat only if the Xcode Cloud product is deleted). The API can't create the product:

1. Run `xcodegen generate` and open `Plain.xcodeproj` in Xcode, signed in with the team's Admin or Account Holder Apple Account.
2. Choose Integrate > Create Workflow (or Product > Xcode Cloud > Create Workflow) and select the Plain app.
3. Keep the default workflow and continue. Grant Xcode Cloud access to the GitHub repo `theabecaster/plainbrowser` only, and pick the existing Plain app record in App Store Connect.
4. Stop there. Don't press Start Build, and push nothing until the next step: the default workflow builds on every change to the default branch.

Then right away put the product and workflow ids in `scripts/local.env` and run `node scripts/xcode-cloud.mjs setup`. It disables any other workflow first, then makes this one manual-only. Check with `scripts/testflight.sh <notes> --cloud --dry-run`.

## Site Comments

- **The top-level domain list.** `CommentHost` (the app) and the server's check read the same
  IANA list. Refresh both with each release: replace
  `server/internal/handles/tlds-alpha-by-domain.txt` with
  `https://data.iana.org/TLD/tlds-alpha-by-domain.txt`, then rewrite the names in
  `Packages/PlainKit/Sources/BrowserCore/SiteComments/CommentHostTLDs.swift` (lowercase,
  separated by spaces). `SiteCommentsRulesTests` fails while the two differ.
- **Shared fixtures.** `docs/messages-fixtures/comment-*.json` (host keys, links, the index and
  the wire answers) are read by the Go tests and by `SiteCommentsRulesTests` and
  `SiteCommentsClientTests`.
- **The sheet on a scripted client** (Debug builds): `-PlainTestComments <state>` (the states of
  `SiteCommentsFixture`), with `-PlainTestCommentsOpen` to open it once a page has loaded and
  `-PlainTestCommentsHost <host>` to name the host. Captures:
  `PLAIN_CAPTURE=1 scripts/matrix.sh -only-testing:PlainUITests/SiteCommentsCaptureTests`.
