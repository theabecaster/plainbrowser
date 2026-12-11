# Swipe up into the switcher: why it felt like an Android app (2026-12-08)

Owner, on the Duo, after the edge-flicker fix shipped: "animation of the cards when I swipe up to
go the switcher still isn't smooth, I'd describe feeling like an Android app, it just moves
weird." The gesture is the swipe up on the address bar into the tab gallery. The reference is the
system app switcher: the card is glued to the finger, the release hands the finger's pace to a
spring with no hitch, and nothing pops.

## 1. How it was measured

- **A trace in the app.** `-PlainGalleryTrace` (isolated runs only, `TransitionTrace`) records,
  on every tick of the transition's display link: the time, the display's frame length, the
  finger's translation, the page as asked (model) and as shown (presentation layer), the card under
  the page as shown, and the cost of the gesture update on the main thread. Each run's table
  becomes the value of a hidden accessibility element; nothing is written on the phone.
- **"Behind the finger".** What shows is read as a frame starts, so it is the page as drawn in
  the last frame. With nothing animating it equals the page as asked in that row or the row
  before (the finger's update falls on either side of the read). The gap is taken to the nearer
  of the two, before and after alike, and divided by the finger's pace.
- **Scripted fingers.** `GalleryFeelCaptureTests.testTraceTheSwipeUp` (runs with `PLAIN_FEEL=1`)
  swipes up from the pill six ways, twice each: slow (150 pt/s), medium (500 pt/s), a flick
  (1800 pt/s over 200 pt), a drag to half way held 0.5 s, a long drag past the card's size, and a
  short one that goes back. Then the Tabs button and a tap on a card, with no finger, for the
  choreography alone. `TabGalleryFeelTests.testTraces` (package test, `PLAIN_FEEL_OUT`) drives
  the transition alone with paths XCUITest cannot make: stop and go, up then down, an eased
  stop past the card's size.
- **Where.** iPhone 14 Pro (ProMotion, iOS 27.2.1), Release, Plain Dev: frame pacing, hitches.
  iPhone 17 and iPhone Duo (closed) simulators, light and dark: the logic, at 60 Hz.
- **Hitches.** `XCTHitchMetric` over the swipe and its settle on the 14 Pro
  (`testSwipeUpHitches`, `testSlowSwipeUpHitches`, five runs each), with `gallery.show` and
  `gallery.showFirstFrame`.
- **Recordings.** `simctl io recordVideo` beside the simulator runs, cut into frame strips. The
  recorder writes a frame only when the screen changes and drops frames under load, so the
  strips show the choreography, not the pacing: the tables are the measure of that.
- Scripts and every table: `build/tab-gallery-feel-proof/` in the main checkout (`analyze.py`,
  `summary.py`, `pacing.py`, `device-run.sh`, `sim-run.sh`, `strips.py`).

## 2. What was wrong, by how much it hurt

**1. The finger's page moved at 60 Hz on a 120 Hz screen.** Every gesture update ran
`UIView.animate(Motion.tracking) { apply(...) }`: a new 0.06 s interactive spring per touch.
UIKit steps a spring given as a SwiftUI `Animation` itself, on the main thread, and on the 14 Pro
it steps it at 60 Hz for about the first second (then 120). The display was at 120 Hz and the
touches arrived at 120 Hz (one per 8.3 ms frame), but the page changed in every other frame:

```
   t_ms  touches  asked bottom  shown bottom   moved
   16.7     1       841.33        846.21       -5.79
   25.0     1       840.00        846.21        0.00
   33.4     1       839.00        841.38       -4.83
   41.7     1       837.67        841.27       -0.12
```

A medium swipe (0.5 s) showed a change in 29 of 56 frames: 58 Hz. A flick: 40-60 Hz. Only a slow
two-second drag reached 120 Hz, after its first second. The button and the card tap, which run
a Core Animation spring, changed in 30 of 30 frames. So everything else on the phone (scrolling,
the system, Plain's own taps) ran at 120 Hz and this one gesture at 60: the "Android" feel.
`CADisableMinimumFrameDurationOnPhone` is set, and the transition's display link already asked
for 80-120 Hz; neither reaches UIKit's own stepping of these springs.

**2. The page chased the finger.** With that spring between them the page was 18 ms behind a
moving finger on the 14 Pro (median; 27 ms at the 95th percentile; in a flick the page was
100 pt short when the finger lifted) and 24-26 ms on the simulators. The 2026-11-28 audit
had modelled 16 ms (2ζ/ω of the spring); the model left out UIKit's own one to two frames before
a new spring moves.

**3. The release ran at 60 Hz too, and started late after a rest.** The release was
`UIView.animate(Motion.galleryZoom)`, the same bridge: 60 Hz for a flick (17 of 34 frames
unchanged), 87-92 Hz for a medium swipe. After a rest, the page stood still for up to four more
frames on the phone and three on the simulator (50 ms) before the spring moved. Release to rest:
267-334 ms.

**4. Layers moved on frames of their own.** Each animated property had its own spring. On the
phone the page's scale changed every other frame while its place crept 0.12-0.16 pt in the
frames between; the card under the page showed up to 0.4 pt from the page (2.8 pt on the Duo
simulator, 4 pt in one drag). This is the 0.5 pt drift the edge-flicker lane noted. The page's
bar (`setChromeGalleryProgress`) was set directly, a frame or two ahead of the page.

**5. The pace was uneven under a steady finger.** At a steady 150 pt/s (2.33 pt a frame at
60 Hz) the page's steps on the simulator ran from 0.84 to 4.31 pt. Each update restarted a
spring from wherever the last had got to.

**6. Two bends in the mapping.** Past the card's size the progress went on a rubber band that
began at 0.55 of the finger's pace: 351 pt up, the bottom edge's pace changed by 0.23 pt per
point of travel in one step (now 0.03). The top's resistance began the same way.

**7. A jump at the start, hidden by the lag.** The recognizer needs about 10 pt of travel to
begin and reported it in its first update: the page was asked to move 9-14 pt in its first frame.
The spring smeared that over three frames.

**8. A rest before lifting still threw the page.** After half a second at rest the recognizer
still reported its last move's speed; with the pace now handed to the springs, a held page left
at 320 pt/s. It also decided the landing from that speed.

**Not the cause.** Hitches: 0 ms/s, 0 hitches, in all ten runs before the fix (the render server
drew every frame; half of them were the same picture). Set-up at the start:
`gallery.showFirstFrame` 21-41 ms on the phone (after the fix; not taken before). Main-thread work per update: 0.48 ms median.
The choreography itself (a tap's zoom is smooth and monotone at 120 Hz). The Info.plist key (it
is there).

## 3. The fix

- **Under the finger nothing animates.** `track(translation:)` and `update(progress:)` set the
  page, the cards, the held cards and the fades to one pose, with no animation
  (`SwitcherSwipe.pose`: a pure function of the finger's translation). Touches arrive at the
  display's rate, so the page moves in every frame, where the finger is.
- **The release is sampled, not animated.** `SwitcherSettle`: three springs on one clock (the
  progress and the two axes of the finger's offset), `Motion.galleryZoomSpring` (0.3 s, bounce
  0.1, unchanged), each starting at the pace the finger gave it
  (`SwitcherSwipe.poseVelocity`). The transition's display link, which already ran every frame
  at 80-120 Hz to watch for rest, now evaluates them for the time the frame will show and sets
  the same pose: every layer in the same frame, no presentation-layer reads, no layer
  animations. The first step lands in the frame after the finger's last, with no gap. A
  turn-around (a tap on the moving page) starts from the place and the pace on screen.
- **One owner for the bar.** The run reports its progress each frame (`onProgress`); the shell
  moves the page's bar with it to the end, instead of starting a spring of the bar's own.
- **The release never starts ahead of the frame being drawn.** On the simulator the display
  link's callback runs after the frame time it names; springs started at the clock's "now" stood
  still for their first frame there. (Counting the springs' time in frames instead stepped twice
  into the first frame on the phone: measured, and dropped.)
- **No bend in the mapping** past the card's size or at the top (`SwitcherSwipe.resist`: the
  resistance starts at the finger's pace). Below the start the page is at full size, an edge the
  eye sees, and resists at once as before.
- **From rest under the finger.** The recognizer's start travel is dropped
  (`setTranslation(.zero)` as the pan begins), as a scroll view does. The commit line is the same
  share of the way; the finger travels about 10 pt more to reach it.
- **A rest before lifting hands on no pace** (no update for 0.1 s).
- A button or a tap still runs the Core Animation spring: nothing is under a finger there, and it
  starts in the render server. Reduce Motion is unchanged (a crossfade; nothing follows a finger).
- `Motion.tracking` is gone; docs/ui-motion.md says what replaces it.

Cost: the gesture update is cheaper (0.17 ms median on the phone, was 0.48: no springs to
start). The release sets one pose per frame for about 0.26 s, the same work as one gesture
update, in the display link callback that already ran.

## 4. Before and after

iPhone 14 Pro, Release, 120 Hz. "Frames with a change" counts display frames in which the page's
scale or place changed while the finger moved (or the release ran).

| | Before | After |
|---|---|---|
| Frames with a change, medium swipe | 28 of 56 (60 Hz) | 62 of 62 (120 Hz) |
| Frames with a change, flick | 40-60 Hz | 100-120 Hz (4 of 4, 5 of 6) |
| Frames with a change, slow drag | 181 of 241 (90 Hz) | 242 of 243 (119 Hz) |
| Frames with a change, release (flick / medium / after a rest) | 60 / 87 / 120 Hz | 120 / 120 / 120 Hz |
| Page behind the finger, median (95th) | 18 ms (27 ms) | 0 (0) |
| Largest gap, page as shown to page as asked | 100 pt (flick) | 0.00 pt |
| Page to the card under it, largest | 0.42 pt | 0.00 pt |
| Still frames at a release, most | 4 | 0 |
| Release to rest | 267-334 ms | 234-275 ms |
| Gesture update on the main thread, median (95th) | 0.48 (0.99) ms | 0.16 (0.34) ms |
| Hitch time ratio, swipe and settle | 0 ms/s | 0 ms/s |
| `gallery.showFirstFrame`, swipe | not measured | 21-41 ms |
| `gallery.show`, medium swipe (the finger's 0.56 s inside) | not measured | 800-833 ms |

Both columns read the presentation layers. (A first after run read the model in a finger's run
and so proved nothing; the review caught it, and the numbers above are from the last run.) The
one frame without a change in a slow drag and in a flick is a frame with two touches or none.

On the Duo simulator a read that falls between a touch and its commit can return the page's size
from one frame and its place from the frame before. So "page to the card under it" is checked
per property: each shows a value that was set, in that frame or the one before, never one in
between (0.00 pt after; up to 39 pt before, the springs' in-between values).

Simulators (60 Hz; iPhone 17 and Duo closed, light and dark give the same numbers within a
frame): behind the finger 24-26 ms before, 0 after; still frames at a release up to 2 before, 0
after; release to rest 296-350 ms before, 233-283 ms after; a steady finger's steps 0.84-4.31 pt
before, 2.33 pt every frame after.

The release, medium swipe on the phone (points per 120 Hz frame, bottom edge):

```
before   0.00 -5.88  0.00 | -5.48  0.00  3.00  0.00  9.71  0.00 11.98  0.00 12.04
after   -2.67 -2.67 -2.67 | -2.00 -1.55  2.50  4.39  5.66  6.44
```

After a rest of half a second (the page starts from rest; before, it stood still for two to four
frames, then jumped):

```
after    0.00  0.00  0.00 |  0.00 -0.41 -1.07 -1.52 -1.80 -1.97
```

## 5. What could not be measured

- **A real finger.** XCUITest's touches come at the display's rate with an even pace. A finger's
  touch rate and jitter on the 14 Pro and the Duo were not measured; the page now shows each
  touch as it comes, as a scroll view does.
- **The Duo itself.** Not touched. Its display rate, and whether UIKit steps these springs at
  60 Hz there as on the 14 Pro, are inferred from the owner's report.
- **Touch to light.** The trace starts at the gesture update; the time from the touch to the
  frame on the glass needs a high-speed camera.
- **Other animations on the same bridge.** Every `Motion.animate(Animation)` in the app goes
  through the UIKit stepping measured here at 60 Hz for a run's first second. Only this gesture
  was measured.

## 6. Left as it was

The design review of the frame strips (Codex) called two things that this change did not touch,
both there before and after:

- **The page's bar fades in place.** As the page lifts, its bar stays at the bottom of the screen
  and fades there, over the backdrop, instead of leaving with the page.
- **The cards show before their controls.** The cards behind the page are there from the start;
  the switcher's bar and the cards' titles fade in later, so a held half-way pose shows a
  switcher with no controls.

Both are choreography, not pacing. They are the owner's and the design lead's call.

## 7. Tests

- `SwitcherSwipeTests` (TabGalleryLayoutTests): the pace never jumps under a steady finger; the
  pose is the finger's alone; the release starts at the finger's pace; a turn-around keeps the
  place and the pace; a hard flick lands without a wobble.
- `TabGalleryFeelTests`: under a finger the page shows (presentation layer) where it was asked
  to be on every frame and the card under it with it; a release animates no layer and reports
  its progress every frame; a turn-around moves nothing itself; only a finger that moved the
  page drives the chrome; a rest before lifting hands on no pace.
