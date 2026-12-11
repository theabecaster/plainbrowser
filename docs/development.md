# Development

Xcode 27.2+, XcodeGen (`brew install xcodegen`) and `jq`. Every script runs from any directory.

## Commands

| Command | What it does |
|---|---|
| `scripts/build.sh` | `xcodegen generate`, then a Debug simulator build of the app and UI tests (no simulator needed), for this Mac's architecture only (arm64). Log: `build/build.log`. |
| `scripts/check.sh [--merge\|--all] [--dry-run] [--wide] [--host <name>]` | The way to test a change: picks the tests it needs and runs them on a test Mac through the job queue. Tier 1 by default, `--merge` before `dev`, `--all` nightly and before TestFlight. See `docs/testing.md`. |
| `scripts/test.sh` | What `check.sh` runs on the test Mac: `swift test`, PlainKit's tests on an iOS simulator (`--package-ios`), and a test plan (`--plan`, `--only`) on `plain-duo`, `plain-17` or `plain-ipad` (`--devices`). Failed tests run once more; a pass then is reported FLAKY. With no options: all of `swift test`, then the Smoke plan on the Duo and iPhone 17. Simulators are clones of the Mac's templates (see "Simulators"), deleted afterwards; `KEEP_SIMS=1` keeps them; `PLAIN_SIM_PREFIX=plain-x` renames them. |
| `scripts/perf-ab.sh <base> [<candidate>]` | The simulator perf A/B, run against the tag `perf-baseline`: both builds measured in turns on one simulator of a test Mac. It runs alongside a merge or a release and never holds one. Measures only what the diff can move. See "Perf A/B". |
| `~/.claude/scripts/plain-remote.zsh <host> <lane> '<cmd>'` | The shared job queue every build and test job goes through (source: `scripts/lib/plain-remote.zsh`; install with `scripts/install-plain-remote.sh`). See "Test Macs". |
| `scripts/perf-gate.sh` | The perf tests (Perf test plan, Release). `--device` for the phone: the device gate, once at the end of a body of work, on the spare test iPhone. The simulator mode (the default) is trend only since 2026-12-04. Appends a row to `docs/perf-log.md`. See below. |
| `scripts/install-duo.sh [--no-launch] [build]` | Release build for the device as "Plain Dev" (`dev.abrahamgonzalez.plainbrowser.dev`), installed beside the TestFlight app, never over it, then launch. `perf-gate.sh --device` uses the same id. Best effort: an install that fails (phone locked or unreachable) prints a note and exits 0; launch is skipped on a locked phone. `--no-launch` installs only. |
| `scripts/matrix.sh [--quick\|--full] [--rows <ids>] [--out <dir>] [--host <name>\|--local] [-only-testing:<test>]` | The device matrix (`docs/device-matrix.md`): the capture tests, and the UI tests you name, on one `plain-matrix-<lane>-<row>` simulator per screen class and setting, one at a time; a contact sheet per screen in `<out>/sheets/`. Runs on the test Mac (`PLAIN_TEST_HOST`) when one is set; see "Test Macs". |
| `scripts/ci.sh [--tests '<test> ...'] [--matrix quick\|full] [--rows <ids>] [--no-smoke] [--no-unit]` | The same checks on GitHub's free hosted runners instead of a test Mac: `swift test`, the Smoke plan sharded over several runners on the Duo and iPhone 17 simulators, and, when asked, matrix rows (one runner each; sheets made here in `build/ci-matrix`). Pushes HEAD's tree as one parentless commit to `ci/<lane>`, waits, then deletes the branch and the run when it passed (a run that did not pass is kept, with its URL printed). See "GitHub Actions". |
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
(`AppGroup.containerURL`), and it never indexes into or clears Spotlight, reloads widgets, offers
Handoff or updates the App Shortcuts' parameters (`SystemSync.live` gives it stand-ins, and
`CoreSpotlightIndex`, `WidgetCenterReloader` and Handoff check `TestIsolation.isActive` again).
The hosted unit tests (`PlainTests`) get `-PlainInMemoryStore` for their host app from
`Smoke.xctestplan` and `Check.xctestplan`, and stop if the host is not isolated. `SystemCaptureTests` runs on simulators
only: it adds widgets to the Home Screen.
`scripts/test.sh` and `scripts/perf-gate.sh` run `scripts/lib/check-isolation.zsh` first and stop when any test could launch Plain another way, or when app code reaches owner state (standard defaults, general pasteboard, default website data, icon, Documents, scene state, Photos, Spotlight, widgets, App Group container and defaults, Handoff, App Shortcuts and donations) outside the files that route it through `TestIsolation`, or when a plan runs `PlainTests` without isolating the host.

WebKit tests (`WebEngineTests`, `ContentBlockingTests`) need an iOS simulator; on macOS only their
pure parts run. `scripts/check.sh` runs them on an iPhone 17 simulator (`scripts/test.sh
--package-ios`); by hand, on one of your own `plain-*` simulators:

```sh
cd Packages/PlainKit
xcodebuild test -scheme PlainKit-Package -destination id=<udid> -only-testing:WebEngineTests
```

They serve pages from a local HTTP server on 127.0.0.1 and print timings as `[plain-measure]`
lines.

## Test Macs

Every build, test and perf job runs on a test Mac (test Mac 1 or test Mac 2), never on this one,
so the owner can keep working here. Every job goes through the shared queue,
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
  `scripts/local.env` (or the environment), `/tmp/plain-local-2.lock` (slot `local-2`; owner,
  2026-12-10: 14 cores and 36 GB free for it). One job per checkout runs here at a time (they would
  share its `build/`), under a checkout lock taken with the slot. The jobs of a checkout keep their
  own order too (`<checkout lock>.line`): one that waits for its checkout goes before the
  checkout's next job, even one queued right after the running job ended. After the job the matrix removes
  its build output (`build/sim`, `build/build.log`) and its simulators. `auto:` falls back to the
  test Mac at once when the slots are taken or other jobs wait for them.
- Turn the second slot on (`PLAIN_LOCAL_SLOTS=2`) only when both hold: no job is waiting or
  running on this Mac that started before the switch (a queue copy from before 2026-12-10 knows one
  slot and no checkout lock, so a job of its checkout could start beside it; a newer one started
  with one slot holds its place in line for a slot it cannot use, until it runs), and every lane that queues jobs here runs scripts
  from this change or later: the Device Hub lock in `duo-fold.sh` (no `PLAIN_SIM_PREFIX` makes up
  for it) and the lane-unique simulator names in `test.sh`, `matrix.sh` and `perf-gate.sh`. Until
  then two jobs here could press Device Hub at the same time or share a simulator. Unset it to go
  back.
- It copies the checkout's sources to `<host>:~/plain-lanes/<lane>` with rsync (no `.git`, no
  build output, no `.claude`, no `local.env`), adds the gitignored signing config from the main
  checkout, and commits a snapshot there, since the scripts call git.
- **Keep one lane name per worktree** (its folder name; `PLAIN_LANE` for the scripts) and do not
  delete the lane or its `build/` after a job. The lane keeps `build/` and the package's `.build`
  between jobs, so only its first job builds clean (31 s); later ones build incrementally (2 to
  4 s). Before 2026-12-06 every job paid the clean build, because jobs ended with `rm -rf build/...`
  or used a new lane name each time. Remove the lane once, when the work is done. The queue
  itself removes lanes no job has used for 2 days (`.plain-lane` in the lane marks its last job).
- It runs the command in a login shell (for Homebrew's PATH) in one of the host's two job slots
  (`/usr/bin/lockf` on `/tmp/plain-sim-1.lock` and `/tmp/plain-sim-2.lock`): whichever frees
  first, polled every 20 s. A priority job also leaves a mark (`/tmp/plain-priority.<lane>`)
  holding its ticket; an empty mark under 3 hours old (from a queue copy older than 2026-12-10)
  keeps the other lanes off that host, as before. Queue copies from before 2026-12-10 honor any
  mark for 3 hours, so a mark of this version is dated 2 minutes short of that and written again
  every round while its job waits: it lapses at most 2 minutes after the job starts, leaves the
  line to sync, or is killed. Expect to queue behind other lanes.
- Waiting jobs run in arrival order on each host (2026-12-10; before, a lane that queued its next
  job right after one ended took the slot ahead of jobs that had waited for hours). Before its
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
  Copies of the queue from before 2026-12-10 that
  are still waiting have no ticket and take any free slot, as they did: they can go ahead of newer
  jobs until each has run or hit its caller's time limit (not every caller sets one), and an old
  both-slot waiter (perf A/B) can wait as long as one-slot jobs keep a slot busy, as before. Arrival
  order holds fully once those have drained.
- Simulator slots (2026-12-10): `PLAIN_SIM_SLOTS` in the main checkout's `scripts/local.env` (or
  the environment), alias=count pairs (`"mac2=1"`; `local` is this Mac), says how many of a host's
  slots may run a simulator job; a host it does not name runs one in every slot. Test Mac 2 (16 GB)
  swaps with two simulators, so it gets `mac2=1`: its first slot runs any job, its second only
  build jobs. A job is a simulator job unless it says `PLAIN_REMOTE_KIND=build` (no simulator:
  builds, macOS package tests, lint); `scripts/check.sh` says so itself for a run of macOS package
  tests only. A build job takes the build-only slot first and may go past an older simulator job
  that waits for a simulator slot (it never needs that slot). A running build job says so beside its
  slot lock (`<lock>.build`, its pid and start time); any other running job counts as a simulator, a job of a
  queue copy from before 2026-12-10 too, so no new simulator job starts beside it. Those copies know
  no kinds, though: until the ones still waiting have drained, one of them may start a simulator in
  the second slot beside a new simulator job.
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
- `scripts/matrix.sh` pulls `build/matrix-out` back into `--out`: shots, sheets, logs and
  `summary.txt`, without the result bundles. A host without ImageMagick makes no sheets; the Mac
  that pulls the results makes them.
- Device Hub needs the host's logged-in GUI session and Accessibility access for whatever runs
  `osascript` there (over ssh, `sshd`). Without it ("osascript is not allowed assistive access",
  in `<row>/duo-fold.log`) the Duo's closed rows keep the simulator's default fold (closed), the
  inner rows are NOT captured (the run says so and exits 1; `--resizable` for the stand-in).
  A locked screen does the same: System Events sees no Device Hub window or menu. Granting it takes the host's
  System Settings (Privacy & Security > Accessibility), from its screen or Screen Sharing.
- Clean up when you finish: delete your `plain-*` simulators on the host (the matrix deletes its
  own) and remove the lane (`remote_clean <host> <lane>`, or `ssh <host> 'rm -rf
  ~/plain-lanes/<lane>'`).

The test Macs need Xcode with the iOS 27.2 runtimes (and the Duo's), XcodeGen and jq.

## GitHub Actions

`.github/workflows/ci.yml` runs on GitHub's standard hosted runners (`xcode-27`: Xcode 27.2,
the iOS 27.2 and iPhone Duo runtimes, 3-core M1, 7 GB). They are free for a public repository;
never use a larger runner label (`-large`, `-xlarge`), which is billed. Why and the numbers:
`docs/research/build-test-speed.md`.

- It runs on a push to `dev` (tier 2: `swift test`, the package tests on iOS, the Check plan),
  nightly on `dev` (tier 3; GitHub starts schedules only from `main`), and on a push to a `ci/**`
  branch. See `docs/testing.md`, "CI". Never on pull requests, so a fork can't start it, and it
  has no secrets: nothing there signs, uploads or reaches the device.
- `scripts/ci.sh` is the way in. It pushes one commit with no parents (HEAD's tree, plus
  `.github/ci-request.json` with the options) by "Plain CI" to `ci/<lane>`, so no history and no
  author email goes up; uncommitted changes are not included. It waits for the run, prints each
  job's result and the Smoke tests' times, lists per device the tests that did not pass (failed,
  timed out, or never ran), brings matrix rows back into `build/ci-matrix` (sheets
  made here). When the run passed it deletes the branch and the run (`--keep` keeps them). A run
  that did not pass (failed, cancelled, interrupted, or not confirmed) is kept so its logs can be
  read; ci.sh prints its URL and the two commands that delete it and the branch once you are done.
  The branch is the lane's (`ci/<lane>`): the lane's next ci.sh run replaces it, the run stays.
  A run that did not pass, or passed with a FLAKY test, is also saved here, logs, failing tests
  and every artifact, to `build/ci-runs/<lane>-<run>/`; a passed run whose save fails is kept.
  Flaky tests are added to `build/flaky.log`. ci.sh looks at the run once every
  `PLAIN_CI_POLL` seconds (default 600): every lane shares the GitHub API limit.
- The default run: `swift test`, then the Smoke plan on the Duo and the iPhone 17, three runners
  each (`scripts/lib/smoke-shards.zsh` splits it by test class and checks that every class is in
  exactly one shard). The same tests as `scripts/test.sh` with no options, with the runners' own
  time limits (`--allowance 300`: 300 s a test, 750 s at most, against 120 s and 300 s on a test
  Mac: the 3-core runners are about twice as slow). `--tests` runs only the
  tests you name; `--matrix quick|full` (with `--rows`, `--matrix-tests`) adds matrix rows.
- Every test job runs `scripts/test.sh`, as a test Mac does: a failure runs once more alone, a
  pass then is FLAKY (an annotation on the run and a line in the job's summary), and a test that
  fails twice fails the run. The quarantine applies as on a test Mac. A hosted failure is a
  verdict: when a test Mac passes a test the runner fails, find the difference (`docs/testing.md`,
  "CI").
- Each job readies its new simulator before its tests (`scripts/lib/sim.zsh`): its first boot
  with the idle daemons switched off (`sim_prepare`, `PLAIN_SIM_QUIET=1`, the same list the test
  Macs' templates use), then, after the build, Screen Time's first answer
  (`sim_warm_screen_time`). Why (lane ci-green, 2026-12-10): every
  web view asks Screen Time whether a restrictions passcode is set, a synchronous call made from a
  Swift task thread. On a new simulator `ScreenTimeSettingsAgent` answers only once the first
  boot's background work is done, 0.5 to 18 minutes later. On 3 cores, three such calls are the
  whole cooperative pool, so Plain stopped: downloads, the reader and private tabs never
  finished, and the same tests failed on every hosted run from 2026-12-06 to 2026-12-10 (the
  runner's spindump showed only ScreenTime frames). `sim_warm_screen_time` runs one test that
  loads a page in Plain's web view until it passes (5 minutes a try, 25 in all), so the wait ends
  when a page has loaded, not on a guess. Each try runs in a process group of its own, ended
  whole at its limit, and has its own log (`build/warm-<try>.log`, uploaded when the job fails);
  a try whose test never started stops the warm-up, since waiting can't fix it. Safari can't stand in: a page opened there left no
  answer in the agent's log in 25 minutes. The test Macs never saw it: their templates
  finished that work long ago, and their pools are wider.
- The app and package builds use Xcode's compilation cache (`PLAIN_BUILD_SETTINGS`, folder
  `PLAIN_CAS`), kept between runs with `actions/cache`: one entry per job kind and commit, saved
  by `dev`'s pushes, the nightly run (on `main`, whose caches every branch can read) and a lane's
  `--tier2` run. A `ci/<lane>` branch reads only its own and `main`'s, so a lane's tier-2 run saves
  for its next one, and `scripts/ci.sh` deletes all but the lane's newest entry of each kind, so
  lanes never fill the repository's cache space.
- Logs and artifacts are public while the run exists. Print and upload only what the repository
  already shows. Failure results are kept 3 days at most.
- What stays on the test Macs and this Mac: anything that needs Device Hub (the Duo's real inner
  screen; hosted matrix rows use the resizable window), the perf gate, the device, signing and
  TestFlight (`plain-release.zsh`).

## Device setup

The device is the spare test iPhone (an iPhone 14 Pro) wired to the owner's Mac; device jobs go
through the queue's `device` host (`~/.claude/scripts/plain-remote.zsh device <lane> '<cmd>'`), one
at a time. The owner's own Duo is never used unless he says it is free; then Plain Dev only,
launched silently, no settings changed, nothing deleted (the queue's `duo` host).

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
groups on 2026-11-27, from a device build with `-allowProvisioningUpdates` while signed in with the
team's Apple ID (Xcode > Settings > Accounts); the App Store profiles were made by an archive and
export with the API key, as `scripts/testflight.sh` does. Nothing more to do unless an ID is
deleted. If a new variant ever stops with "doesn't include the App Groups capability", sign in to
Xcode with the team's Apple ID and build it once for the device with `-allowProvisioningUpdates`.
Xcode Cloud's managed signing uses the registered IDs.
On 2026-12-06 the Messages extensions needed the same: `.share` was registered and App Groups
switched on for `.notifications` and `.share` through the API, then a device build with
`-allowProvisioningUpdates` on test Mac 2 (Xcode signed in there) attached the group and made their
development profiles. This Mac's Xcode has no account, so those two profiles were copied from
Test Mac 2's `~/Library/Developer/Xcode/UserData/Provisioning Profiles`; the archive then signs here.
Over plain ssh, test Mac 2's login keychain is locked (`errSecInternalComponent`), so archives stay
on this Mac.

Simulator builds sign without a team, and the group works there too. Tests:

- `PlainTests` (hosted in the app, in the Check and Smoke plans): performs every App Intent and checks the
  command it sends.
- `PlainUITests/SystemTests` (Smoke): the `plainbrowser:` links end to end, with the scheme of the
  app under test (`PlainLinkScheme` in `PlainUITests/Info.plist`), so a Plain Dev run never sends a
  link to the TestFlight app.
- `SystemIntegrationTests` (PlainKit): links, the shared file, the Spotlight sync against a fake
  index and the widget timeline run with `swift test`; on a simulator they also render the widget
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

Budgets (target, fail, ratchet slack) and the reason for each are in `perf/budgets.json`; the
sources are in `docs/research/perf-goals.md`. The gate reads the metrics, their tests and their
log columns from `perf/budgets.json`, in its order, and stops when `docs/perf-log.md`'s header
does not match.

| Metric | Test |
|---|---|
| `launchMs` | `testLaunch`: the `launch.firstFrame` interval, `main` to the first display-link callback after the first window is visible (the turn that showed it is done, the main thread running again). Not `XCTApplicationLaunchMetric`: on iOS 27 it records nothing for Plain on the device and only in some simulator runs. Pre-`main` time is not in it. |
| `searchFieldMs` | `testLaunchToSearchFieldReady`: the `launch` signpost interval |
| `hitchMsPerS` | `testPageScrollHitches`: `XCTHitchMetric` while scrolling a Wikipedia article (needs network). Device only: the simulator reports no hitch data. |
| `galleryMs` | `testGalleryOpen`: the `gallery.show` interval, from the tabs button's action (the gallery made ready and the page snapshotted inside it, since 2026-11-27), ending when the page is within 0.5 pt of its card and moving less than 0.5 pt a frame (not at Core Animation's settle of the spring's tail); also reports `gallery.showFirstFrame`, the tap to the first frame the page moves (not budgeted) |
| `swipeMs` | `testBarSwipe`: the `tab.swipeSettle` interval, the finger lifting until the page is visibly at rest on the neighbour (within 0.5 pt, moving less than 0.5 pt a frame) and the new tab has taken the page (`tab.swipeHandoff`, also reported). The test's scripted drag is left out. Each iteration waits out the settle before it ends: the metric drops an interval that ends after the measure block. |
| `lastTabMs` | `testLaunchToLastTab`: `launch.firstFrame` with a last tab, its picture and resting bar on the first frame |
| `focusMs` | `testAddressBarFocus`: `urlBar.ready`, a tap on `addressPill` until `keyboardDidShow` (the system keyboard's rise is inside). The test also reports `urlBar.keyboardStart`, the tap until `keyboardWillShow`: the part before the rise starts (not budgeted) |
| `suggestionsMs` | `testKeystrokeToSuggestions`: `search.suggestions`, one keystroke (the "t" of "Plain Test") until its local rows are applied; measuring stops before the letter is deleted |
| `linkPaintMs` | `testLinkTapToFirstPaint`: the pages measure it (TestServer `/paint-start`, `/paint-target`): the link's touchend until the next page's first contentful paint (Paint Timing), both on the page's clock (the tap's time rides in the link's address), handed to XCTest by `PageReportedMetric`, which matches each value to its iteration by the runner's mach clock |
| `galleryTabMs` | `testGalleryTabOpen`: `gallery.openTab`, a card tapped until its page rests (the tap lands on the part of the card that shows); also reports `gallery.openTabFirstFrame`, the tap to the first frame the card moves (not budgeted) |
| `newTabMs` | `testNewTabToSearchField`: `tab.newReady`, the tabs menu's New Tab until `keyboardDidShow`; also reports `tab.newKeyboardStart`, New Tab until `keyboardWillShow` (not budgeted) |
| `memoryMB` | `testMemoryWithTenTabs`: `XCTMemoryMetric`'s absolute physical footprint of the app process with ten local pages in tabs, after the gallery shows them. WebKit's processes are not counted. |
| `heavyHitchMsPerS` | `testHeavyPageScrollHitches`: `XCTHitchMetric` while scrolling TestServer `/big` (6,300 elements, 4,000 rules) with Appearance set to Dark, so dark pages darken it. Device only. |

- **Simulator (default):** trend only since 2026-12-04; the A/B below is the simulator check. Runs on the `plain-<lane>-perf-duo` simulator (iPhone Duo; `PLAIN_SIM_PREFIX`
  renames it), shut down afterwards and deleted when the run created it. Fails on a test failure or on a regression of more than 20%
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
them, with the keyboard-start parts of focus and New Tab, under "report only"
(docs/research/perf-pass-3.md). Without the variable they skip.

Exit codes: 0 pass, 1 budget breach, regression or test failure, 2 device not ready.

## Perf A/B

`scripts/perf-ab.sh perf-baseline` measures a change against the tag `perf-baseline` (not
`origin/dev`, not the last release). The lead runs it alongside the merge and the TestFlight build:
it never holds either, and a metric it finds worse gets a quick follow-up build, so nothing slower
stays on `dev` (`docs/workflow.md`, "Perf and devices"). `perf-gate.sh --device` runs once at the
end of a body of work (`docs/device-matrix.md`, "Device pass"). Why and how it decides:
`docs/research/sim-accuracy.md`.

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
  taken together or not at all, on one `plain-<lane>-ab-<stamp>` simulator. It never holds one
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
  `—`). It removes its simulator and its folder on the test Mac when it ends.
- Exit codes: 0 nothing worse (or nothing to measure), 1 a metric worse or a test the candidate
  failed and the base passed, 2 build or setup failure, 3 the host stayed busy (refused, try again
  or the other Mac) or the deadline passed, 4 a metric still inconclusive after the last round or
  a test the base failed. 1 and 4 call for a quick follow-up fix; they never hold a merge or a
  release. The report and `docs/perf-log.md` name the test Mac by its alias.

## Simulators

Create your own, named `plain-*`, and never touch others: other agents share the machine. The
scripts use `plain-<lane>-duo`, `plain-<lane>-17`, `plain-<lane>-perf-duo` and
`plain-matrix-<lane>-<row>` (the lane: `PLAIN_LANE` or the checkout's folder name, so two jobs on
one Mac never share one); set `PLAIN_SIM_PREFIX` (e.g. `plain-r`) to choose the prefix. Delete yours when you finish
(`xcrun simctl delete <udid>`).

Templates: a brand-new simulator spends its first boot setting itself up, minutes of CPU on a
loaded test Mac. `scripts/test.sh` and `scripts/matrix.sh` therefore make their simulators with
`sim_new` (`scripts/lib/sim.zsh`): a clone of `plain-template-v3-<device type>-<runtime>`, a
simulator made once per Mac, booted once until its setup was done, and shut down. v3 templates
disable background daemons no job needs (Apple Intelligence, Siri, speech, Fitness, photo
analysis: `SIM_QUIET_LABELS`) and the wallpaper (poster) extensions the iOS 27.2 runtime keeps
relaunching; clones inherit it. An idle booted simulator went from 178 to about 8 CPU-seconds per
minute (test Mac 2, 2026-12-06), and Settings, the Home Screen and screenshots still work. Below 25 GB free no v3 is made and an existing v1 template is
cloned instead. Each clone is
its own full copy; nothing boots or changes a template after it is made, so no state is shared
between jobs. Your own scripts can do the same: `source scripts/lib/sim.zsh; udid=$(sim_new
plain-<you>-17 com.apple.CoreSimulator.SimDeviceType.iPhone-17
com.apple.CoreSimulator.SimRuntime.iOS-27-2)`, then `sim_boot $udid`. The templates stay on the
Mac on purpose: never delete a `plain-template-*` simulator in your cleanup (it is remade on
demand if you do, at the cost of one first boot). `PLAIN_SIM_TEMPLATES=0` makes every simulator
from scratch, as before; with `PLAIN_SIM_QUIET=1` too, each one gets a template's first boot and
quieting (the hosted runners, which have no templates). The perf gate keeps making its own simulator from scratch, so its
numbers stay comparable with the earlier rows of `docs/perf-log.md`.

Duo simulator: device type `iPhone Duo`, runtime `com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4`.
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
world, without changing the Home Screen icon), `-PlainSplashSlow <factor>` (the dive that many
times slower, for frame strips), `-PlainSplashHold <seconds>` (the still splash that much longer)
and `-PlainSplashPath iris` (Core Animation's iris instead of the GPU dive). Debug builds also take `-PlainIntroSplashHold`: the intro's own splash waits for a tap instead of ending when the mark has assembled, so a UI test can tell the tap's work from the clock's. How it ended is in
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
`TEST_RUNNER_PLAIN_MATRIX_ARGS=-PlainIdleProbe` (Debug builds): once a second the app writes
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

Every TestFlight build keeps the version in `project.yml` (`MARKETING_VERSION`) with a new build number: a new version puts its first build through a full Beta App Review, while later builds of a known version pass at once (owner, 2026-12-07). TestFlight builds from `dev` stay at `0.1.0` until the App Store release is out (owner, 2026-12-09, final: "bring it all back to 0.1.0 in dev and we don't go into 1.0 until prod is out"). `1.0` is set only on the release candidate merged into `main` for the App Store. Three builds were uploaded as 1.0 on 2026-12-09 and expired the same day; internal testers get every upload at once, external testers (Public Beta) only after beta review, which a known version passes immediately. Change it only when App Store Connect closes a version: once 1.0 is approved, it takes no more builds of 1.0 or lower, so the next build needs `1.0.1` (a hotfix) or `1.1`, with a matching App Store version.

Ship when the tests pass: the perf A/B runs alongside and never holds a build. A bug testers hit gets a small hotfix lane: the fix, `dev`, and a TestFlight build from `dev`, quickly. TestFlight builds are cut from `dev`; `main` moves only for an App Store release candidate (owner, 2026-12-09).

`scripts/testflight.sh <notes-file> [--build N] [--skip-upload] [--cloud | --auto] [--app-store] [--dry-run]` ships the current checkout:

1. It archives a Release build on this Mac (or on Xcode Cloud, see below) and uploads it with the App Store Connect API key.
2. It waits until App Store Connect marks the build `VALID` (up to 45 minutes).
3. It sets "What to Test" from the notes file.
4. For an external group, it submits the build to Beta App Review and waits for approval (up to 2 hours).
5. It adds the build to the group.

`--app-store` also puts the build on the App Store version: after step 2 it finds the iOS version whose string is `MARKETING_VERSION`, refuses unless that version is open for edits (Prepare for Submission, or rejected) and the build's own version matches, replaces the build that was there, and reads it back. It never submits for review and never releases; the owner does both in App Store Connect (`docs/app-store-submission.md`, "The 1.0 build"). With `--dry-run` it prints the version and the build it has now.

It reads `ASC_KEY_ID`, `ASC_ISS`, `ASC_KEY`, `TESTFLIGHT_APP_ID` and `TESTFLIGHT_GROUP_ID` from the environment or `scripts/local.env` (see `scripts/local.env.example`). `--dry-run` checks the key, app and group with read-only calls. `scripts/asc.mjs METHOD PATH [BODY]` makes one App Store Connect API call for anything else.

**Notes for testers.** Short and plain, like Pteron's: one line per change that this build adds since the previous upload, in plain words, nothing else. No headings, bullets, "what to test" or "not in yet" sections, and no internal work (refactors, tests, scripts, docs). Lines come from `git log --first-parent $(git describe --tags --match 'tf/*' --abbrev=0)..HEAD` (the script tags each upload `tf/<build>`).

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

**One-time setup by the owner** (done 2026-11-26; repeat only if the Xcode Cloud product is deleted). The API can't create the product:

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
