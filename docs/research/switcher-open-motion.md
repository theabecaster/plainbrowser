# Switcher open and close: why cards jumped and flickered (2026-11-28)

Owner, on the public beta (Duo): "When I open the tab switcher, some tab panes seem to jump on top
of the previous one, but it isn't smooth. It flickers a bit. The transition motion isn't properly
set up."

## How it was captured

- `SwitcherMotionCaptureTests` (runs only with `PLAIN_MOTION=1`) seeds tabs with `-PlainOpen` and
  TestServer's `/tab<n>` pages (one strong color and a big number per tab, so every card reads apart
  in a frame), visits each with the bar swipe so each has a thumbnail, then opens the switcher from
  the Tabs button, opens the same card, opens the switcher again and opens its left neighbour. It
  prints a timestamp before each tap.
- `xcrun simctl io <sim> recordVideo` ran beside it; ffmpeg cut 60 fps frames around each tap.
- Slow motion: scaling the window layer's `speed` does nothing to this transition. The zoom runs
  on `UIView.animate(Motion.galleryZoom)`, a SwiftUI `Animation`, which UIKit steps in-process each
  frame, outside Core Animation's clock. The 60 fps frames were enough: the faults are single-frame
  changes.
- iPhone 17 simulator, 6 tabs, the middle tab on screen. Frame numbers below are the frame files
  of each cut (`f_0001.jpg` on, 60 fps).

## What the frames show (before)

**Open (page into its card):**

- Frames 11 to 37: the page shrinks toward its card. The card to its right (tab 4, a later tab,
  which lies on top of it at rest) is drawn *under* the moving page; only a cyan sliver shows past
  the page's right edge.
- **Frame 37 to 38: tab 4 jumps over tab 3** in one frame, covering the right 22% of the card that
  had just landed. This is the "pane jumps on top of the previous one".

**Close (card into its page):**

- **Frame 1 to 2: the tapped card jumps above tab 4**, which covered its right 22% a frame earlier.
- Frames 3 to 30: a band of card paper (white in light mode) rides at the top of the growing page:
  the thumbnail leaves out the strip under the status bar, and the stand-in filled it with paper.
- **Frame 30 to 31: the band cuts to the live page's color** as the gallery leaves: the flicker.

**Also found in the code** (smaller, same family): the tapped card's preview and shadow were hidden
for the whole run and came back on the landing frame (the shadow at 0.16 opacity in light mode, 0.5
in dark, and the dark appearance's 1 pt edge), and a run cut short (`cancel()`, a second tap before
the first zoom landed) left UIKit's additive springs running on the cards after they were put back.

## Root cause

The moving page (`TabGalleryTransition`'s wrapper) was added to the browser's view, above the whole
gallery. In the cascade, later tabs lie on top of earlier ones, so whenever the tab on screen had a
later neighbour, the stacking order during the motion (page above every card) differed from the
order at rest (the next card above the page's card). The swap happened in the one frame where the
wrapper was removed (open) or added (close).

Ruled out by the frames and the code: cards appearing at their final place before the motion (they
zoom from the first frame), cell reuse mid-run (the visible set is fixed at the start), a second
layout pass after appear (`prepareToShow` lays out once before the first frame), a scroll offset
correction (the offset is set before the first frame), corner radius snapping (animated with the
frame), and the card close button's 50% visibility gate (it is computed from resting places and
fades with the title row, which is hidden while the cards are zoomed).

## The fix

- **One stacking order, from the first frame to the last.** The moving page still moves over the
  gallery in screen points, exactly as before (same frames, same spring, so `gallery.show` and
  `gallery.openTab` measure the same). In the cascade, the cards later than the page's card (on top
  of it at rest) are held above the page for the run: they leave the scroll view for a clip view
  over the page (the same frame and clipping as the gallery's cards), at the same place on screen,
  and go back at the end, again at the same place.
- **Later cards stand aside.** At full size no card may cover the page, so a held card waits
  beside the zoomed stack, past the page's right edge by a third of a card
  (`FixedChoices.switcherStandAsideClearance`), and moves to where it rests on the zoom's spring,
  in screen points: on open it slides in over the shrinking page and comes to rest on top of it, as
  it lies; on close it slides off as the page grows. The title masks and close buttons keep their
  resting state, so nothing toggles.
- **The card stays.** Its preview, shadow and edge stay under the moving page the whole run; the
  shadow fades in with the zoom and the page draws the card's edge over the last stretch.
- **The close's top strip** takes the thumbnail's top row, stretched (`cardPicture`), so the strip
  shows the page's own color, and the page keeps the page's appearance over the always-dark
  gallery.
- **The cards hold still** while a run is under way (no scroll by finger or VoiceOver), and
  **nothing is left in flight**: ending a run stops the springs on the page, the stack, the held
  cards and the card's shadow before putting them back.
- Reduce Motion is unchanged: the page crossfades in place over everything. The grid's cards never
  overlap, so nothing is held there. No haptic on open.

Cost: per run step (start, end, each finger update of the bar swipe), a center and a scale for the
one or two held cards, and a few layer values; moving those cards between views twice per run. No
layout pass, transform and alpha only during the motion.

**Rejected on the way.** The page first rode inside the zoomed scroll view, sorted by `zPosition`
just above its card (the stack's stand-aside done by moving the later cards in `layoutCards`). The
order was right, but the page's frame was then read through the stack's zoom transform: it followed
the same spring at the same times, yet crossed the settle rule's half point one or two 120 Hz ticks
later than the frame the old page read from position and bounds (an instrumented pair: identical
samples, with the old page's top edge stalling 0.46 pt short on its last tick), so `gallery.show`
measured about 16 ms more on the simulator. Holding the later cards above an unchanged page keeps
the measurement as it was.

## After

Same captures after the fix: on open, tab 4 enters from the right edge over the shrinking page and
stays on top through the landing; on close the page grows above its card and below the later cards,
which slide off to the right. No frame changes the stacking order, and nothing moves after the
landing (the last changing frame of the page's region is the last changing frame of the screen).
Strips per configuration are in the lane's report.

An intermediate build showed one more defect worth knowing: the held cards first sat in a clip view
in screen coordinates. UIKit's springs driven by a SwiftUI `Animation` keep running after
`removeAllAnimations()`, so when the cards went back into the scrolled stack, the spring's last
~100 ms applied screen coordinates inside the scrolled content and the stack jumped a card sideways
for 6 frames. The clip now shares the scroll view's content coordinates, so a card's center means
the same place in both views.

A probe on the simulator (a view on a `Motion.galleryZoom` spring, interrupted 120 ms in) settled
what stops such a spring: it adds no Core Animation keys; `removeAllAnimations()`,
`performWithoutAnimation` and a zero-duration block animation all leave it heading for its old
target and snapping to the model at its end; only a zero-length SwiftUI animation
(`.linear(duration: 0)`) that changes the value stops it at once (UIKit makes no animation for an
unchanged value). So a run's end stops everything it animated where it shows
(`stopSpringsWhereShown`: the stack and the bar's controls, the held cards, the backdrop, the cards'
title rows, close buttons and shadows), then sets the end values; a held card whose tab leaves
mid-run is stopped the same way before it goes back. A run cut short (a second tap mid-zoom, the
gallery leaving) now leaves nothing moving.

**Perf** (iPhone Duo simulator, Release, medians of 5 iterations, base and fix interleaved three
times on one simulator in one job, on one test Mac):

| Metric | Base | Fix |
| --- | --- | --- |
| Tabs button to gallery visibly settled (`gallery.show`) | 482.8, 482.8, 482.9 ms | 482.8, 483.0, 482.8 ms |
| Card tap to page settled (`gallery.openTab`) | 501.0, 494.2, 489.4 ms | 506.2, 489.1, 500.4 ms |

`gallery.openTab` iterations fall at about 487 or about 501 ms in both builds (whether the settle
lands one 120 Hz tick earlier or later), so its medians move with that split, not with the fix.

## Follow-ups (2026-11-28, later)

The backlog pass on this motion (docs/decisions.md, "The switcher's backlog pass"): a run turned
around tells the shell at the turn (`onReverse`), so the page's bar turns with the page; a run at
rest heading to the switcher leaves the gallery bar's delayed fade to finish; what the tab count
decides in the grid (a lone card centered, the sparse grid) waits for a run's end, since the run
measured the cards where they were. `TabGalleryViewTests` now covers the first-frame watch (a
tapped run, a finger's first move, a run dropped before moving, Reduce Motion). Interleaved A/B
against dev: every gallery signpost within a millisecond.
