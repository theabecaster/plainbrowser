# Device matrix

Plain is designed for the iPhone Duo first and must work on every iPhone and iPad that runs it. Every UI
change runs `scripts/matrix.sh --quick` for the screens it touches, and the lead reads the contact
sheets before the change lands. The full matrix runs before each TestFlight release when the
machine allows. See steps 2, 3 and 6 of "The loop" in `docs/workflow.md`; the wide-screen behavior tests are the Wide plan (`docs/testing.md`).

## What Plain supports

The deployment target is iOS 27.2. Apple's list of iPhones that run it (support.apple.com, "iPhone
models compatible with iOS 27", read 2026-11-27): iPhone 11, 11 Pro, 11 Pro Max; 12 mini, 12, 12
Pro, 12 Pro Max; 13 mini, 13, 13 Pro, 13 Pro Max; 14, 14 Plus, 14 Pro, 14 Pro Max; 15, 15 Plus, 15
Pro, 15 Pro Max; 16, 16 Plus, 16 Pro, 16 Pro Max, 16e; 17, 17 Pro, 17 Pro Max, 17e; iPhone Air;
18 Pro, 18 Pro Max; iPhone Duo; iPhone SE (2nd and 3rd generation).

This Mac's iOS 27.2 runtimes have a simulator for every one of them (`xcrun simctl list runtimes
-j`, `supportedDeviceTypes`). The Duo has its own runtime, `iOS-27-2-iPhone19-4`.

These phones fall into a few screen classes, in points: 375x667 with a Home button (SE); 375x812
with a notch (12 mini, 13 mini, 11 Pro); 390 to 402 wide (12 to 17e, 15 to 18 Pro, with a notch or
the Dynamic Island); 414 to 420 wide (11, 11 Pro Max, Air); 428 to 440 wide (Plus and Pro Max);
and the Duo's two screens. The matrix has one row per class, and one per setting that changes
layout.

## Rows

| Row | Simulator | Screen | Setting | Run | Why |
|---|---|---|---|---|---|
| `se` | iPhone SE (3rd generation) | 375x667 portrait | default | quick | The narrowest and shortest screen, with no safe area at the bottom (Home button). Bars, sheets and menus must fit here. |
| `17` | iPhone 17 | 402x874 portrait | default | quick | The standard phone: most supported iPhones are 390 to 402 wide. |
| `max` | iPhone 18 Pro Max | 440x956 portrait | default | quick | The largest iPhone: nothing should look stretched or lost. |
| `duo-outer` | iPhone Duo, closed | 466x678 outer | default | quick | The Duo as most people hold it: Plain's primary phone layout. |
| `duo-inner` | iPhone Duo, open | 950x668 inner, landscape | default | quick | The inner screen: regular width and height, the vertical system bar, split panes and tab layouts. |
| `mini` | iPhone 13 mini | 375x812 portrait | default | full | The narrowest screen with a notch and a Home indicator (12 mini, 13 mini, 11 Pro). |
| `se-land` | iPhone SE (3rd generation) | 667x375 landscape | default | full | The shortest and narrowest phone on its side: the phone bar's pill at its tightest height. |
| `mini-land` | iPhone 13 mini | 812x375 landscape | default | full | The mini on its side: the notch takes the row's leading end. |
| `air` | iPhone Air | 420x912 portrait | default | full | The 414 to 420 class (iPhone 11, 11 Pro Max, Air), between the standard and the largest. |
| `17-land` | iPhone 17 | landscape | default | full | iPhone landscape with compact width and height. |
| `max-land` | iPhone 18 Pro Max | landscape | default | full | Landscape with regular width and compact height: the only iPhone with that size class pair. |
| `duo-inner-portrait` | iPhone Duo, open, rotated | 668x950 inner, portrait | default | full | The inner screen held upright: horizontal system bars. |
| `17-xxxl` | iPhone 17 | portrait | text `extra-extra-extra-large` | full | The largest standard Dynamic Type size (above XL), which many people use. |
| `se-ax3` | iPhone SE (3rd generation) | portrait | text `accessibility-extra-large` | full | An accessibility size on the smallest screen: the worst case for text that wraps or clips. |
| `17-ax3` | iPhone 17 | portrait | text `accessibility-extra-large` | full | An accessibility size on the standard phone: forms with the keyboard up (the keyboard pass, 2026-12-05). |
| `duo-outer-ax3` | iPhone Duo, closed | 466x678 outer | text `accessibility-extra-large` | full | An accessibility size on the outer screen, where the keyboard takes most of the height. |
| `17-dark` | iPhone 17 | portrait | Dark appearance | full | The dark theme on the standard phone. |
| `se-dark` | iPhone SE (3rd generation) | 375x667 portrait | Dark appearance | full | The dark theme on the smallest screen. |
| `duo-outer-dark` | iPhone Duo, closed | 466x678 outer | Dark appearance | full | The dark theme on Plain's primary phone layout. |
| `duo-inner-dark` | iPhone Duo, open | inner, landscape | Dark appearance | full | The dark theme on the Duo's inner screen, where most chrome differs. |
| `duo-inner-portrait-dark` | iPhone Duo, open, rotated | inner, portrait | Dark appearance | full | The dark theme on the inner screen held upright (its one-column layouts, such as the intro's). |
| `17-motion` | iPhone 17 | portrait | Reduce Motion | full | Plain's transitions crossfade instead (`Motion.prefersCrossfade`); the captures still reach every state. |
| `duo-inner-motion` | iPhone Duo, open | inner, landscape | Reduce Motion | full | The side pane's crossfade under Reduce Motion (it opens and closes beside the page, nothing slides). |
| `17-contrast` | iPhone 17 | portrait | Increase Contrast | full | Glyphs and text on the glass, light and private, with the system's higher contrast (`simctl ui increase_contrast`). |
| `17-dark-contrast` | iPhone 17 | portrait | Dark appearance, Increase Contrast | full | The same in the dark theme. |
| `se-ax5` | iPhone SE (3rd generation) | portrait | text `accessibility-extra-extra-extra-large` | full | The largest text size on the smallest screen: what wraps, clips or falls below the screen at its worst (the Messages setup view and the Passport's questions failed here first, 2026-12-10). |
| `17-ax5` | iPhone 17 | portrait | text `accessibility-extra-extra-extra-large` | full | The largest text size: what switches form at the accessibility sizes (Plain's question sheet for Start Fresh, Sign Out and Delete Account) at its worst. |
| `17-dark-ax3` | iPhone 17 | portrait | Dark appearance, text `accessibility-extra-large` | full | An accessibility size in the dark theme: alerts over Plain's dark screens. |
| `17-dark-contrast-ax3` | iPhone 17 | portrait | Dark appearance, Increase Contrast, text `accessibility-extra-large` | full | The same with the system's higher contrast. |
| `17-transparency-ax3` | iPhone 17 | portrait | Reduce Transparency, text `accessibility-extra-large` | full | Materials drawn opaque (`EnhancedBackgroundContrastEnabled`): alerts and sheets with nothing showing through. |
| `duo-inner-ax3` | iPhone Duo, open | inner screen | text `accessibility-extra-large` | full | The first accessibility size on the widest phone screen. Test Mac with Device Hub only. |
| `duo-inner-ax5` | iPhone Duo, open | inner screen | text `accessibility-extra-extra-extra-large` | full | The largest text size on the widest phone screen. Test Mac with Device Hub only. |
| `ipad-mini` | iPad mini (A20 Pro) | 744x1133 portrait | default | quick | The smallest iPad: the Duo inner screen's layout (top bar, strip) on its narrowest regular window. |
| `ipad-mini-land` | iPad mini (A20 Pro) | 1133x744 landscape | default | full | The mini on its side: regular both ways, the rail and a split fit. |
| `ipad-mini-motion` | iPad mini (A20 Pro) | 744x1133 portrait | Reduce Motion | full | The side pane's crossfade under Reduce Motion on the smallest iPad. |
| `ipad-mini-dark` | iPad mini (A20 Pro) | 744x1133 portrait | dark | full | The side pane's narrow width in dark (its headers, the paper and the hairlines). |
| `ipad-air` | iPad Air 11-inch (M4) | 820x1180 portrait | default | full | The common iPad size, upright. |
| `ipad-air-land` | iPad Air 11-inch (M4) | 1180x820 landscape | default | full | The common iPad size on its side. |
| `ipad-pro` | iPad Pro 13-inch (M5) | 1032x1376 portrait | default | full | The largest iPad, upright: nothing stretched or lost. |
| `ipad-pro-land` | iPad Pro 13-inch (M5) | 1376x1032 landscape | default | quick | The largest screen Plain runs on: the pill's cap, the strip, a split with the rail. |
| `ipad-pro-half` | iPad Pro 13-inch (M5) | window 684x980, landscape | window | full | A Split View half: still regular, the inner layout in a narrower window with the window controls at its top left. |
| `ipad-pro-third` | iPad Pro 13-inch (M5) | window 440x980, landscape | window | full | A Split View third or Slide Over: compact width, so the phone's layout. |
| `ipad-air-half` | iPad Air 11-inch (M4) | window 586x780, landscape | window | full | A half on the smaller iPad: compact, the phone's layout. |
| `ipad-stage-small` | iPad Air 11-inch (M4) | window 520x620, landscape | window | full | A small Stage Manager window: compact both ways. |

The default setting is light appearance, text size `large` (the iOS default) and Reduce Motion
off. The script sets text size and appearance with `simctl ui`, Reduce Motion with
`ReduceMotionEnabled` in the simulator's `com.apple.Accessibility` defaults, orientation through
`XCUIDevice` in the UI tests (`PLAIN_MATRIX_ORIENTATION`), and the Duo's fold and rotation with
`scripts/duo-fold.sh`.

The iPad windows run in a real system window: after each launch the UI tests drag the system's
resize grabber at the window's bottom trailing corner to the row's size (`PLAIN_MATRIX_WINDOW`,
`IsolatedApplication`), and the app holds its scene there with `-PlainWindowSize` (Debug builds,
`UIWindowScene.sizeRestrictions`). A new install's first scene comes up full screen whatever its
restrictions say, so `IPadCaptureTests.testCapture0WindowWarmUp` spends that launch; a window
row's other tests fail when the window is not their size, so their shots never show another
layout. Known gap (2026-11-28): the first test after the warm-up can still come up in a large
window (1376x865 on the 13-inch iPad); the row's later tests get the size. So the window rows are
`--full` only, and their shots of the start, page and sheets are read with the size in mind.
The grabber drags and the tiling keys can also leave the app short of idle, so a window row's
test can pass its allowance (2026-11-28, iPad Pro third on test Mac 2). The window rows are for
reading the layout in a real window, not a pass/fail gate. SpringBoard's windowing defaults written with `simctl spawn`
change nothing. Known gap (2026-11-28): in a regular window (the Duo's inner screen, an iPad)
XCUITest waits 60 s for the app to go idle before each step while the search sheet is open, so
`FocusCaptureTests` and `IPadCaptureTests/testCaptureBrowsing` can pass their 5-minute allowance
there; the shots before that point are kept. `devicectl device appResize` does not work on iPad simulators
("Resizable App Management is not supported"). The shots are the whole screen with the window in
it, so the window controls and the window's edges show.

Left out on purpose: the 390 to 393 wide phones (between `mini` and `17`, nothing in Plain's
layout changes there), the Plus and Pro Max models other than the 18 Pro Max (the same 428 to 440
class), and the Duo partly open (the fold only moves split panes, which `DuoTests` checks). Increase
Contrast runs on the standard phone only (`17-contrast`, `17-dark-contrast`); Plain's colors
come from its design system, checked in `AppearanceTests`.

## Running it

```sh
scripts/matrix.sh --quick --out build/matrix                    # the seven quick rows
scripts/matrix.sh --rows se,duo-inner -only-testing:PlainUITests/CaptureTests/testCaptureSheets
scripts/matrix.sh --full                                        # every row, before a release
```

- `--quick` (default) runs `FocusCaptureTests/testCaptureAddressFocus`; `--full` runs
  `CaptureTests` and `FocusCaptureTests`. `-only-testing:` picks other tests; without a capture
  test among them, the default capture test runs too.
- Output: `<out>/<row>/<screen>.png`, a contact sheet per screen in `<out>/sheets/` (that screen
  on every row, side by side, labeled with the row and pixel size), the logs and result bundles,
  and `<out>/summary.txt` (pass or fail per row, and how the Duo's fold was set).
- One device per row from the Mac's set (`scripts/lib/sim.zsh`), one at a time: reset before each
  row and shut down after it (never deleted); the exit trap shuts down any left. Every launch is
  isolated (`scripts/lib/check-isolation.zsh` runs first).
- The rows that fold the Duo open (every Duo row but the closed ones) need Device Hub, and they
  run only where it can be driven: this Mac, and the test Macs named in `PLAIN_FOLD_HOSTS`
  (`scripts/local.env`; none since 2026-12-17, when both test Macs failed every inner row).
  `--host fold` sends the run there (the queue's `fold` host is the same set). `--host auto:<test
  Mac>` waits for this Mac's slot instead; a test Mac named outright stops the run at once with a
  message. On the Mac that runs it, `scripts/duo-fold.sh --probe` checks Device Hub before the
  build; a Mac that can't drive it ends the run there (exit 2).
- `scripts/duo-fold.sh` presses the fold buttons in the device's action bar (help text Closed,
  Partially Open, Open, Rotate Right). Until the canvas is up after a boot, that spot holds the
  device's header, whose button has no help text; reading it failed the press with -1728 "Can't
  get attribute AXHelp". Now every label is read on its own, the button is waited for (up to
  20 s), then looked for in the whole window by a bounded walk (never `entire contents`: with the
  Duo booted it ran past 150 s). The sidebar row is found by the simulator's id. A run that finds
  no button lists the labels it saw in `<row>/duo-fold.log`.
- When Device Hub can't be driven (the Mac's screen is locked, or the terminal has no
  Accessibility access), a Duo inner row is NOT captured: `summary.txt` and the run's output say
  "<row>: NOT captured: <reason>" ("screen locked" when it is) and the run exits 1. A silent
  stand-in is how unproven rows were read as proven (2026-12-10). The resizable window at the
  inner screen's size (`devicectl device appResize`, with `-PlainIgnoreOcclusions`) runs only
  with `--resizable`. That window is not the Duo: no fold and no vertical bar. There the largest
  screen is the whole Resizable display (2560x1440 pt) with the window in its top left corner;
  the sheets step cuts the shots to the window. Known gaps (2026-11-27): a session sometimes never
  takes the app (the shots are then the outer screen, and `summary.txt` says so), and when it
  does, `FocusCaptureTests` stops at step 5: a tap on the pill opens no search in that window.
- With `PLAIN_TEST_HOST` set (or `--host <name>`) the matrix runs on that test Mac and the results
  come back to `--out`; see "Test Macs" in `docs/development.md`.
- `XCUIScreen.screens` can list both of the Duo's screens, and the one that is off is
  black. `CaptureTests` and `FocusCaptureTests` attach every one; the sheets step keeps
  the largest screen that shows something. `scripts/matrix.sh --sheets-only --out <dir>` remakes
  the sheets of an earlier run.
- Timing (2026-11-27, a loaded Mac, the quick capture test): about a minute and a half for each
  iPhone row and the Duo's outer screen. The inner screen was slower: XCUITest waited 60 s for the
  app to go idle before each step there ("App animations complete notification not received").
  On 2026-11-28 each step there took under 1.5 s, its wait for idle included
  (`SearchSheetIdleTests`; see the polish backlog). The full run, with every capture test,
  takes more than an hour.

## Phone smoke (before a Messages feature's first TestFlight)

Not part of the device pass: a 3-minute run on the spare test iPhone whenever a lane changes
Messages' notifications or countdowns, before that work's first TestFlight build.
`scripts/phone-smoke.sh` through the queue's `device` host; what it proves and what it cannot see
are in `docs/testing.md`, "Phone smoke". It changes nothing on the phone but terminating Plain Dev
(launched again at the end if it was running); never on the owner's Duo.

## Device pass (once, at the end)

Device tests come last. Lanes use simulators (the perf A/B, `scripts/perf-ab.sh perf-baseline`,
docs/research/sim-accuracy.md) and never wait for a device. At the end of a body of work the lead
runs these once, in this order, on the spare test iPhone (an iPhone 14 Pro) wired to the owner's
Mac, through the queue's `device` host; nothing else needs a device. The owner's own Duo is used
only when he says it is free, and then with Plain Dev only, launched silently, no settings changed,
nothing deleted: it adds the Duo's hardware (step 5) to the pass.

1. `scripts/perf-gate.sh --device`: the absolute budgets and the ratchet, and the two hitch ratios
   (page scroll, heavy dark page), which a simulator cannot record.
2. Launch on the phone: the cold-launch numbers in that run are the real ones (the simulator reads
   them 2 to 3 times slower and moves them with host load).
3. A long session (10 minutes of browsing and tab switching): thermal throttling and sustained speed.
4. Feel by hand: bar swipe, gallery, pull gestures and scrolling under a real finger (touch
   latency), haptics on the Taptic Engine, the 120 Hz cadence on both screens. With a hardware
   keyboard: Return sends and Shift-Return makes a new line in a chat and in Site Comments (the
   simulator can't deliver the key to the text view; `KeyboardReturnTests` skips that half).
5. The Duo's hardware: folding and unfolding on the real hinge, both screens (Device Hub only
   simulates them).
6. Memory pressure: many heavy tabs until iOS warns or reclaims WebKit's processes (no jetsam on a
   simulator).
7. Cellular: a page load and a sync on cellular, and in Low Data Mode.
