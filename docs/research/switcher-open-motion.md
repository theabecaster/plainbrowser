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

- **One stacking order, from the first frame to the last.** The moving page rides in the gallery's
  scroll view, with a `zPosition` just above its own card (`transitionStandInZ`). Its frame there is
  its card's rectangle for the whole run, so it moves on the stack's one spring, exactly over its
  card. Zoomed to the page's width, the card is the page less the strip its thumbnail leaves out;
  that strip (at the page's bottom edge, under the fading bar) is the live page under the gallery,
  the same pixels. A first version animated the page's height in the zoomed stack's units instead:
  its edge then moved as the product of two springs and came to rest about two 120 Hz frames later
  (`gallery.show` and `gallery.openTab` 16 to 18 ms slower on the simulator).
- **Later cards stand aside.** At full size no card may cover the page, so the cards later than the
  page's card are pushed right (`transitionPush`) until they clear the page's right edge by a third
  of a card. The push springs with the zoom: on open they slide in over the shrinking page and come
  to rest on top of it, as they lie; on close they part and slide off as the page grows. Which cards
  show, and the title masks and close buttons, come from the resting places, so nothing toggles.
- **The card stays.** Its preview, shadow and edge stay under the moving page the whole run; the
  shadow fades in with the zoom and the page draws the card's edge over the last stretch.
- **The close's top strip** takes the thumbnail's top row, stretched (`cardPicture`), so the strip
  shows the page's own color, and the stand-in keeps the page's appearance inside the always-dark
  gallery.
- **Nothing left in flight.** Ending a run removes the springs on the page, the stack and the
  pushed cards before putting them back.
- Reduce Motion is unchanged: the page crossfades in place over everything. No haptic on open.

Cost: one `layoutCards()` per run step (start, end, each finger update of the bar swipe) for the
few cards on screen, and a few layer values. No layout pass, no new views, transform and alpha only
during the motion. The grid keeps the page in screen points over the cards (they never overlap),
as before.

## After

Same captures after the fix: on open, tab 4 enters from the right edge over the shrinking page and
stays on top through the landing; on close the page grows above its card and below the later cards,
which slide off to the right. No frame changes the stacking order. Strips per configuration are in
the lane's report.
