# Motion audit: every animation, what reads as fast, and the retune (2026-11-28)

Owner, TestFlight on the Duo: "The animation to go to the tab switcher is slow. Have it feel more
alive, accelerating faster or decelerating… Same for exiting the tab switcher too. And audit all
motion to feel snappier: it feels closer to a lag or a slow system to me." Then: "When I swipe
through the tabs in the tab switcher, the animation when I scroll with a flick feels weird, not very
natural or iOS-like; it looks fabricated."

Built on the switcher stacking-order fix (docs/research/switcher-open-motion.md): that lane changed
*what* moves (one stacking order, later cards standing aside); this one changes *how fast* and
*how* it moves. The timing lives in constants (`Motion`, `FixedChoices`), so the two merge apart.

## 1. Method

- **Model.** Every spring is SwiftUI's `Spring(duration:bounce:)` (stiffness (2π/duration)²,
  damping ratio 1 − bounce), sampled at 120 Hz with the app's own rest rule (within 0.5 pt and
  moving under 0.5 pt a frame, `Signposts.visualSettle`) over the motion's real travel. "90%" and
  "rest" in the tables are from the model unless marked *measured*.
- **Frames.** `MotionAuditCaptureTests` (runs with `PLAIN_MOTION_AUDIT=1`) drives each motion on
  an iPhone Duo simulator (outer screen, Release build, 8 colored `/tab<n>` pages) while
  `simctl io recordVideo` records the primary display; each touch prints a wall-clock mark.
  `testReferences` drives iOS's own app switcher (swipe up and hold, flicks inside it, a tap on a
  card) and Safari's tab overview the same way. The recordings are cut at 60 fps around each mark.
  Progress per frame is the image distance to the motion's final frame (1 − d(t)/d(before)): a
  proxy, not geometry, but the same proxy for Plain and iOS. The recorder's clock runs ~0.1-0.2 s
  off the test's marks, so onsets from video are not used; the dead time comes from signposts.
- **Dead time.** New signpost intervals `gallery.showFirstFrame` (the Tabs button's action, or
  the swipe up's pan starting, to the first frame whose page has moved ≥ 0.25 pt) and
  `gallery.openTabFirstFrame` (a card's tap to its first moved frame), reported by
  `PerfTests.testGalleryOpen` and `testGalleryTabOpen` beside their budgeted metric.
- **Load.** The simulator Macs ran other lanes' jobs throughout (load 4-130). Spring times do not
  depend on load; simulator milliseconds for set-up do.

## 2. What reads as fast and alive

**Apple's springs** [WWDC23 10158]. A spring takes two values: `duration` is a *perceptual*
duration, "chosen to be predictable and not move around, even as the other parameters of a spring
change"; the settling duration is separate, longer and unpredictable, so "you shouldn't wait for the
settling duration for user-facing changes". Pick the duration for the pace first, then the bounce
for the character: "a bounce of 0 feels like a smooth, gradual change", "a small bounce, like
around 15%, doesn't feel very bouncy yet, but the long tail feels a little more brisk"; around 30%
reads as bouncy; above 0.4 is exaggerated. Bounce "can also make sense when you want an animation
to feel more physical, like if it's going to be used at the end of a gesture". Springs keep
continuity with an initial velocity, so an animation "picks up right where the gesture ends", and a
retargeted spring keeps its velocity.

**Fluid interfaces** [WWDC18 803]. Answer the touch at once, follow the finger 1:1, hand the
release velocity to the spring, project a flick with the scroll view's deceleration to decide where
it lands, and let every motion be redirected mid-flight. No bounce without momentum; a little for a
motion a flick drives.

**Latency.** 0.1 s is the limit for a response to feel instantaneous [Nielsen]; RAIL asks for the
visible response within 100 ms [RAIL]. A motion that starts a frame or two late reads as lag
however quick its spring, because the eye times the response from the touch. A spring from rest
also starts slowly (its first frames move as t²: 0.7% of the way on the first 120 Hz frame for the
old 0.42 s spring): its *attack* is its stiffness, so a shorter duration is a faster attack, with
no jump at the start (an initial velocity on a tap would give one).

**Material, for contrast** [Material motion]. "Emphasized decelerate" (cubic-bezier 0.05, 0.7,
0.1, 1) for elements entering, over ~400-500 ms for large transitions; exits shorter and
accelerating. Fast attack, soft landing; exits no slower than entrances. Plain stays on springs
(interruptible, velocity carrying) and takes the shape: stiff start, no creeping tail.

**iOS itself, measured** (simulator, 60 fps, this audit's capture):

| iOS motion | 50% | 90% | visibly still |
|---|---|---|---|
| App switcher: tap a card, it grows into the app | ~70 ms | ~150 ms | ~180 ms (a faint settle to ~0.45 s) |
| Safari: tab overview back to the page | ~100 ms | ~150-180 ms | ~200 ms |
| App switcher: medium flick (one card) | — | most of it in the flick itself | ~0.4 s, a faint tail after |
| App switcher: hard flick (about four cards) | ~0.2 s | ~0.35 s | ~0.4 s, a faint tail to ~1.5 s |

Strips: [app switcher, card to app](img/motion-audit/ios-switcher-card.jpg), [app switcher, hard flick](img/motion-audit/ios-switcher-flick.jpg).

**The scroll view's physics.** A flick decelerates at `UIScrollView.DecelerationRate.normal`
(0.998 per ms: a ~500 ms time constant) and projects to `v · d / (1 − d)` [WWDC18 803]. Snapping
that rounds the projected stop in `scrollViewWillEndDragging(_:withVelocity:targetContentOffset:)`
stays one continuous native deceleration; the rate decides how far a flick carries and how long its
tail is. WebKit switches between `.fast` and `.normal` for CSS scroll snapping [WebKit r175827];
paged carousels commonly use a faster rate than a list.

## 3. Inventory (before → after)

Driven by: **UIView** = `UIView.animate` with a SwiftUI `Animation` (stepped by UIKit each frame;
retargets keep velocity), **SD** = `SpringDriver` frame by frame (grabbable, velocity in), **CA** =
Core Animation, **SwiftUI** = `withAnimation`, **system** = UIKit's own. "First frame" = the motion
starts on the frame after the touch's turn (✓) or later (measured, ms). "Vel." = carries gesture
velocity. "Int." = interruptible from what is on screen.

| Motion | Where | Curve before → after | Driven | First frame | Vel. | Int. | 90% / rest before → after |
|---|---|---|---|---|---|---|---|
| **Gallery open, Tabs button** | `TabGalleryTransition`, `Motion.galleryZoom` | spring 0.42 / 0.06 → **0.3 / 0.1** | UIView | 33 ms → see §6 (*measured*, two 60 Hz frames) | — | ✓ (tap the page) | 242 / ~490 ms → **167 / ~300 ms** |
| **Gallery open, swipe up** | same, `track(translation:)`, `Motion.tracking` | tracking `interactiveSpring(0.12)` → **0.06**; release as above | UIView | ✓ (pan began) | ✓ (from the tracking spring) | ✓ | finger lag ~35 → **~16 ms**; release as above |
| **Card open (tap)** | `galleryOpenTab`, same spring | 0.42 / 0.06 → **0.3 / 0.1** | UIView | 50 ms → see §6 (*measured*, three 60 Hz frames) | — | ✓ | 242 / ~490 → **167 / ~300 ms** |
| Card edge on landing | `animateRing`, `Motion.galleryEdge*` | ease-out at +0.24 s for 0.14 s → **+0.16 s for 0.12 s** | CA | — | — | ✓ | in by 0.38 → **0.28 s** |
| Chrome under the gallery | `setChromeHiddenForGallery` | `galleryZoom` (follows) | UIView | ✓ | — | ✓ | as the zoom |
| **Switcher scroll (cascade)** | `TabGalleryViewController`, `FixedChoices.galleryCascadeDeceleration` | `.normal` 0.998/ms → **0.995/ms**, snapped in `scrollViewWillEndDragging` | system | ✓ | ✓ | ✓ | medium flick 1.95 / 2.1 s *measured* → see §6 |
| Switcher scroll (grid, Duo inner) | same | `.normal`, ±1 page (unchanged) | system | ✓ | ✓ | ✓ | — |
| Flick past the first or last card | `scrollViewWillEndDragging` | target moved onto the end card → **system target kept** (rubber band) | system | ✓ | ✓ | ✓ | — |
| Card close (flick) | `CardDrag`, `Motion.cardThrowSpring` | 0.3 / 0 (unchanged) | SD | ✓ (1:1 from touch-down) | ✓ | ✓ | off screen ~0.2 s |
| Card return (not far enough) | `Motion.cardReturnSpring` | 0.32 / 0.12 (unchanged) | SD | ✓ | ✓ | ✓ | 175 / ~275 ms |
| Cards closing the gap | `CardMotion`, `Motion.cardReflow` | 0.35 / 0.1 → **0.3 / 0.1** | SD | ✓ | — | ✓ | 192 / 325 → **167 / 275 ms** (200 pt) |
| Gallery bar controls | `GalleryChrome`, `barGlide`, `quick` | 0.3 / 0; fades `snappy(0.15)` (unchanged) | UIView | ✓ | — | ✓ | 192 / ~400 ms |
| Gallery fade (no page to zoom) | `presentGallery`, `dismissGalleryFading` | `snappy(0.15)` (unchanged) | UIView | ✓ | — | ✓ | 83 / 125 ms |
| Bar swipe settle | `TabSwipe`, `Motion.tabSwitchSpring` | 0.28 / 0.08 (unchanged, retuned 2026-11-27) | SD | ✓ | ✓ | ✓ | 158 / ~290 ms; *measured* `tab.swipeSettle` 281 ms |
| Bar bump (nothing there) | `TabSwipe.releaseBump` | `tabSwitch` (unchanged) | UIView | ✓ | ✓ | ✓ | 158 / ~200 ms (24 pt) |
| Search sheet open / close | `SearchSheet`, `Motion.searchSheet` | 0.28 / 0 (unchanged; Arc's own, measured: docs/research/arc-address-expand.md) | SD, `fromFirstFrame` | ✓ (clock starts on the first frame) | ✓ (swipe down) | ✓ | 175 / ~390 ms |
| Suggestions | `SearchSheet`, `suggestionFade` | linear 0.12 s (unchanged) | UIView | ✓ | — | ✓ | 120 ms |
| Page sheet, Settings, History, summaries | `.pageSheet`, `.popover` | system sheet (unchanged) | system | ✓ | ✓ | ✓ | system |
| Toast in / out | `ShellToast` | in `snappy(0.3)` 12 pt; out `snappy(0.15)` (unchanged) | UIView | ✓ | — | ✓ | in 158 / ~225 ms |
| Back to the opener | `BrowserViewController+Tab`, `Motion.backToOpener` | 0.35 / 0 → **0.3 / 0** | UIView | ✓ | — | ✓ | 225 / 508 → **192 / 433 ms** (400 pt) |
| Opener edge swipe | `OpenerEdgeSwipe` | `tabSwitch` (unchanged) | UIView | ✓ | ✓ | ✓ | 158 / ~290 ms |
| Side pane open / close (Duo inner) | `+SidePane`, `sidebarSettle` | 0.35, bounce 0.12 when flicked (Duo top bar + sidebar lane: listed, not retuned) | UIView | ✓ | ✓ | ✓ | 192 / ~310 ms |
| Sidebar / strip (Duo inner) | `+SideTabs`, `sidebarSettle`, `sidebarTrack` | as above (that lane's) | UIView | ✓ | ✓ | ✓ | — |
| Top bar layout (Duo inner) | `+TopBar`, `quick` | `snappy(0.15)` (that lane's) | UIView | ✓ | — | ✓ | — |
| Bar collapse snap / reveal | `BrowserViewController`, `Motion.toolbarSnap` | `smooth(0.25)` (unchanged) | SD | ✓ | ✓ | ✓ | 158 / ~275 ms (60 pt) |
| Bar hide while reading | `Motion.toolbarHide` | `smooth(0.35)` (unchanged: a calm exit the user did not ask for) | SD | ✓ | ✓ | ✓ | 225 / ~380 ms |
| Page layout under the bar | `Motion.reflow` | `snappy(0.3)` (unchanged) | UIView | ✓ | — | ✓ | 158 / ~225 ms |
| Pull to refresh | `BrowserViewController` scroll callback | rubber band (the web view's), arms at 80 pt; the button's state `quick` | system | ✓ | ✓ | ✓ | — |
| Progress bar | `ProgressBar`, `quick` | `snappy(0.15)` (unchanged) | UIView | ✓ | — | ✓ | 83 / 125 ms |
| Reader in / out | `ReaderPresenter`, `urlFocus` | spring 0.3 / 0 fade (unchanged) | UIView | ✓ | — | ✓ | 192 / ~300 ms (opacity) |
| Launch cover, splash handoff | `+Launch`, `LaunchSplash` | cover `quick`; dive 0.56 s CA spring, iris (FixedChoices `splashDive` 0.66, `splashHandoff` 0.3; launch lane's, unchanged) | CA, Metal | ✓ | — | a touch skips (0.12 s fade) | dive at rest by ~0.66 s |
| Splash fold (first run only; taps on landing and through the dive) | `LaunchSplash.playFold`, `LaunchSplashView.playFold` | 0.36 s roll over the crease, ease in-out (0.33, 0, 0.67, 1), then 0.1 s before the dive (FixedChoices `splashFoldDuration`, `splashFoldSettle`); none under Reduce Motion | Metal (Pteron's peel), CA fallback | ✓ | — | a touch skips (0.12 s fade) | landed 0.34 s, mark in 0.36 s |
| Intro step change | `IntroModel`, `IntroMotion` | exit `smooth(0.38)` → **0.3**; parts `spring(0.52)` → **0.42**, delay 0.16 → **0.12** s, stagger 0.065 s; window `spring(0.5)` → **0.42**; dawn 0.85 s (ambient, unchanged); demo reflow 0.55 s (a demonstration, unchanged) | SwiftUI | ✓ | — | ✓ | last part in by 0.85 → **0.72 s** |
| Intro demos (press, pick) | `BrowseForMeDemo`, `LinkHandoffDemo`, `IntroSteps` | `snappy(0.15/0.3)`, `urlFocus` (unchanged) | SwiftUI | ✓ | — | ✓ | — |
| Summary, Reading List rows | `SummaryView`, `ReadingListView` | `snappy(0.3)`, `snappy(0.25)` (unchanged) | SwiftUI | ✓ | — | ✓ | 158 / ~225 ms |
| Fold / unfold | system | system bounds change | system | — | — | — | — |
| Reduce Motion | `Motion.crossfade` | 0.2 s crossfade everywhere (unchanged) | UIView | ✓ | — | ✓ | 200 ms |

## 4. Findings

1. **The zoom itself was slow, not late.** Its spring (0.42 s, bounce 0.06) took 242 ms to 90%
   and ~490 ms to rest; its first 120 Hz frame moved 0.7% of the way. iOS's own card zoom and
   Safari's overview reach 90% in ~150-180 ms. The *measured* open was 90% at 317 ms and at rest at
   483 ms (image distance, which includes the backdrop and the bars).
2. **Dead time is at the floor for the Tabs button, one frame over for a card.** `gallery.showFirstFrame`
   is 33 ms on the simulator (60 Hz): the tap's own turn takes 13 ms, so the first moved frame is
   the second one, the render pipeline's minimum for any UIKit animation. `gallery.openTabFirstFrame`
   is 50 ms: that turn takes ~22 ms, 16 of them in `show(tab)` (attaching the tab's web view, a
   layout pass, its insets) before the zoom starts. Temporary intervals measured the split (removed).
   Fixed later on (section 7): both now 33 ms, a card 33-50 ms.
3. **The swipe up trailed the finger by ~35 ms** (`interactiveSpring(0.12)`: 2ζ/ω behind a moving
   finger, four 120 Hz frames), where the card drag is 1:1.
4. **The two bars overlapped for ~100 ms** on every button- or tap-driven zoom: the zoom set both
   opacities inside its spring, so the page's bar faded over the whole 0.3 s while the gallery's
   faded in from the first frame (design review).
5. **The switcher's flick glided.** `.normal` deceleration (0.998/ms, a ~500 ms time constant)
   carried a medium flick three cards and then crawled ~1.5 s onto the last one (*measured*: 90% at
   1.95 s, at rest at 2.1 s); iOS's app switcher is still within ~0.4 s. A hard flick toward the
   first card braked onto it (the target was moved onto the end card), where iOS runs into the
   rubber band. The cascade's own layout never lagged the finger: cards are placed from the offset
   in `scrollViewDidScroll`, no per-card interpolation.
6. **The cascade's layout pass is cheap** (`testLayoutPassCostByTabCount`, simulator): median
   11 µs with 2 tabs, 34 µs with 10, 60 µs with 50, 191 µs with 200 (p95 201 µs). It grows about
   1 µs per tab (a walk over the slots), 2% of a 120 Hz frame at 200 tabs. `gallery.scroll100`: a
   scroll frame's work p95 1.95 ms, p99 3.0 ms with 100 tabs.
7. **Everything else was already quick** or deliberately calm (inventory above): the search sheet
   is Arc's own, measured; the bar swipe was retuned the day before; the bar's hide is a calm exit
   the user did not ask for. The slow ones left were small: cards closing a gap (0.35 s), Back to the
   opener (0.35 s), the intro's step change (a 0.38 s exit, then parts at 0.52 s after 0.16 s).

## 5. What changed and why

- `Motion.galleryZoom` 0.42 / 0.06 → **0.3 / 0.1**: twice the first-frame movement (1.4%),
  90% by ~170 ms, at rest by ~0.3 s, under a point of give on landing. Both ways, button, tap and
  swipe release. The card's edge on landing moved to `Motion.galleryEdgeDelay` (0.16 s) and
  `galleryEdgeIn` (0.12 s), timed to the new spring (were 0.24 / 0.14 in the transition).
- `Motion.tracking` `interactiveSpring(0.12)` → **0.06**: the swipe up trails the finger by ~16 ms.
- `Motion.galleryChromeLeave` (spring 0.1) and `galleryChromeArrive` (spring 0.2 after 0.12 s):
  on a button or tap, the leaving bar is gone before the arriving one shows; each opacity has one
  animation. A swipe keeps its finger-mapped fades. A zoom into the switcher turned back to the
  page fades the page's bar in instead of popping it.
- `FixedChoices.galleryCascadeDeceleration` = **0.99** (UIKit's `.fast`) for the cascade, `.normal`
  for the grid. 0.995 was tried first and measured exactly as `.normal`: UIKit honors only its two
  rates. A flick past either end keeps the system's target (rubber band, as iOS).
- `Motion.cardReflow` 0.35 → **0.3**, `Motion.backToOpener` 0.35 → **0.3**, `IntroMotion` exit
  0.38 → **0.3**, parts 0.52 → **0.42** after 0.16 → **0.12** s, window 0.5 → **0.42**,
  `stepSettle` 0.85 → 0.72.
- Measurement: `gallery.showFirstFrame`, `gallery.openTabFirstFrame` (tap to first moved frame;
  "none" when nothing moved), reported by `testGalleryOpen` and `testGalleryTabOpen`;
  `MotionAuditCaptureTests`; `testLayoutPassCostByTabCount`.
- Not changed, on purpose: nothing starts with an initial velocity on a tap (it would jump on the
  first frame; a stiffer spring gives the fast start without one); the search sheet, bar swipe,
  toolbar, toasts, splash and Reduce Motion; the Duo inner screen's top bar, strip and sidebar (the
  Duo lane's).

## 6. Before and after, measured

Simulator, iPhone Duo outer screen, Release. Frames at 60 fps; "90%" and "rest" are from the
first moved frame by image distance to the final frame (they include the backdrop and bar fades,
so they read a little longer than the page's own spring). Signposts are the app's own clock.

| Motion | Before: 90% / rest | After: 90% / rest | Strips (before, after) |
|---|---|---|---|
| Tabs button → switcher | 317 / 483 ms | 217 / 317 ms (page itself ~170 / ~300; bars handed over with no shared frame) | [before](img/motion-audit/open-before.jpg), [after](img/motion-audit/open-after.jpg) |
| Card tap → page | 267 / 467 ms | 200 / 300 ms (150 / 217 in an earlier run; the bar fade-in is inside it) | [before](img/motion-audit/card-open-before.jpg), [after](img/motion-audit/card-open-after.jpg) |
| Swipe up (flick) | 450 / 450 ms | 433 / 567 ms (the finger's own travel is inside both; not comparable run to run) | (scratch) |
| Switcher medium flick | 1950 / 2100 ms | see note | [before](img/motion-audit/flick-medium-before.jpg) |
| Switcher hard flick (into the first card) | 967 / 1217 ms | 417 / 467 ms (runs into the rubber band) | [before](img/motion-audit/flick-hard-before.jpg), [after](img/motion-audit/flick-hard-after.jpg) |
| Card flick away (reflow, toast) | 417 / 450 ms | 367 / 400 ms | (scratch) |
| Bar swipe | 350 / 483 ms | 333 / 467 ms (unchanged spring) | (scratch) |

Medium flick, after: the synthesized flick in the after run barely registered (the stack ended a
card short of a resting place from the slow drag before it, and settled there in 250 ms), so it is
no evidence either way; the hard flick and the TabsTests swipes (one fast swipe now moves one card)
show the `.fast` rate in effect.

| Signpost (median of 5) | Before | After |
|---|---|---|
| `gallery.show` (tap → page at rest on its card) | 499 ms | 333 ms (test Mac 2 under load 25-170: 333) |
| `gallery.openTab` (card tap → page at rest) | 514 ms | 346 ms (test Mac 2: 352) |
| `gallery.showFirstFrame` | 33 ms | 33 ms (unchanged: the pipeline floor) |
| `gallery.openTabFirstFrame` | 50 ms | 50 ms (unchanged: see §4.2) |
| `tab.swipeSettle` | 281 ms | 297 ms (unchanged spring) |

iOS, same capture (`before/refs-*`): app switcher card → app 90% ~150 ms; Safari overview → page
90% ~150-180 ms; app switcher hard flick at rest by ~0.4 s with a faint tail.

The other strips (swipe up, card flick, bar swipe, Safari) stayed with the lane's scratch captures.

**On the Duo** (predicted from the springs and the device's earlier rows): the open and the card
tap settle ~150-190 ms sooner than today (the device's 680 ms open was the old spring plus the
inner screen's longer travel); the first frames move about twice as far; the flick through the
cards stops where it lands instead of gliding. The device perf gate decides.

## 7. On the final stacking-order fix: timing A/B and the dead time (2026-11-28, later)

The stacking-order lane's final version (cards held above the moving page, a helper that stops
SwiftUI-driven springs) landed on dev; this lane was rebased onto it. Simulator, Release, one host.

**Timing A/B** (the old timing values patched back in, everything else equal):

| Duo outer, median | Old timing (0.42 / 0.06) | This lane (0.3 / 0.1) |
|---|---|---|
| `gallery.show` | 483 ms | 333 ms |
| `gallery.openTab` | 498 ms | 349 ms |
| medium flick, at rest (frames) | 2.1 s | 0.2-0.7 s |

**Dead time grew on dev.** Tap to the page's first moved frame read 50-66 ms (Tabs) and 66-84 ms
(a card), against 33 / 50 ms before. Temporary intervals (removed) split it: the tap's turn 13-17
ms (Tabs) and 15-25 ms (a card, `show(tab)` 7-17 ms of it); the held-card hold 0-1 ms; the
transition's set-up 1-2 ms; the first display tick ~23 ms after the set-up; then the page held
still for two more frames (16-33 ms): the zoom ran through UIKit's SwiftUI-animation bridge, which
steps the values from the main thread a frame or two behind the commit. A Core Animation spring
with the same values starts at the commit.

**Interleaved A/B** (A, B, A, B on one host; A = the SwiftUI-bridge zoom, B = the Core Animation
zoom for a button or a tap; medians of each run):

| | A Duo | B Duo | A iPhone 17 | B iPhone 17 |
|---|---|---|---|---|
| Tabs → first moved frame | 50-66 ms | 33 ms | 66 ms | 33 ms |
| card tap → first moved frame | 83-84 ms | 50 ms | 66-75 ms | 33 ms |
| first tick → first move | 16-17 ms | 0 | 33 ms | 0 |
| `gallery.show` | 333 ms | 300 ms | 350 ms | 317 ms |
| `gallery.openTab` | 339 ms | 304 ms | 335-340 ms | 303 ms |

Frames of B, 6 and 12 tabs on the Duo outer screen and iPhone 17: the page moves from the first
frame after the tap; the next card slides in from the right edge over the shrinking page and stays
on top through the landing (open), slides off as the page grows (close); no card changes order,
the bars never share a frame. Tabs, Haptics and StateRules UI tests pass on both devices.

## 8. Reviews

Codex, three rounds each. Code: no blocking findings in any round; polish fixed (first-frame ends
tagged "none" when nothing moved, no paused display link, one animation per opacity, a reversed
open fades the page's bar back) or in docs/polish-backlog.md (a focused test of the first-frame
watch; a small bar pop on a very quick reversal). Design: round 1 no blocking (bars overlapping
noted as polish); rounds 2 and 3 blocking on the bars overlapping ~50-150 ms, fixed by handing
them over apart in time (0.1 s out, in after 0.12 s), verified in the final frames (no frame shows
both); the flick accepted from round 2 ("more native… neither too stubby nor floaty").

Final round (rebased, Core Animation zoom): code review blocking on the Duo's top band not
following the bar on the staggered handoff (fixed: it fades with the bar); polish on a tapped zoom
turned back to the page (in docs/polish-backlog.md). Design review: no blocking; "fast, controlled,
and native"; no order swaps, flicker or rejoin pops with 6 and 12 tabs on the Duo outer screen and
iPhone 17; one polish note on a large first step on a loaded simulator (backlog).

## Sources

- [WWDC23 10158] Apple, "Animate with springs": https://developer.apple.com/videos/play/wwdc2023/10158/
- [WWDC18 803] Apple, "Designing Fluid Interfaces": https://developer.apple.com/videos/play/wwdc2018/803/
- [WWDC24] Apple, "Enhance your UI animations and transitions": https://developer.apple.com/videos/play/wwdc2024/10145/
- [Nielsen] J. Nielsen, "Response Times: The 3 Important Limits": https://www.nngroup.com/articles/response-times-3-important-limits/
- [RAIL] web.dev, "Measure performance with the RAIL model": https://web.dev/articles/rail
- [Material motion] Material Design 3, easing and duration: https://m3.material.io/styles/motion/easing-and-duration/tokens-specs ; tokens as used in code: https://github.com/material-components/material-components-android/blob/master/docs/theming/Motion.md
- [WebKit r175827] WebKit, scroll snap deceleration rate: https://trac.webkit.org/r175827
