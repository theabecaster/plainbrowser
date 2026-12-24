# The tab strip collapses with the address (wide screens)

Owner, 2026-11-28 (Duo inner screen and iPad): "the tab bar in the Duo inner screen and iPad is
great now, however the bar under it can shrink a bit along with the text field like it does now,
giving us a bit more screen for the page."

Scope: the top bar on wide screens (`DuoLayout.chromeOnTop`: the Duo's inner screen, iPad windows
regular both ways), Tab Layout Above with two or more tabs, where the strip sits under the row on
the top band's glass (`TopBand`, `TabStripViewController`). Research: `docs/research/notes.md`,
"Tab bars when the toolbar collapses".

## What dev does today (measured before the change)

Captured on the Duo simulator's real inner screen (Device Hub, landscape 951 x 669) and an iPad
Pro 13" in landscape, three tabs, a long page, real finger drags (`StripCollapseTests`):

| State | Duo inner | iPad Pro 13" |
|---|---|---|
| Page top, bar expanded | band 0–117 pt: row 26–70, strip 80–114 | band 0–112: row 26–70, strip 74–108 |
| Reading (field collapsed) | band 0–73, strip gone | band 0–54, strip gone |
| Mid-page after a move up | band 0–73, row back, no strip | band 0–74, row back, no strip |

The strip leaves while reading, but not *with the field*. Three timelines run at once:

- The field: 1:1 with the finger over 56 pt (`ChromeCollapse.distance`).
- The strip and the band's lower part: the page's own offset over 44 pt (`stripReveal`, the
  distance from the expanded inset to the slim band), whichever of the two is further.
- The strip's fade: gone by 60% of that (`ChromeGeometry.barAlpha`), so after about 26 pt.

So the strip blinks out in the first half of the field's shrink, ahead of it, and a release that
snaps the field back leaves the strip half faded at whatever the page's offset says. In the status
zone it may rise only 6 pt (it must not pass over the clock), so it leaves almost entirely by
fading. That fade is the weak point on the device: Liquid Glass does not follow its superview's
alpha reliably (`ChromeGeometry.hiddenClearance`: "glass ignores the fade", the reason the phone's
pill sinks off screen instead of fading). A strip whose glass lingers at alpha 0 is a 34 pt empty
glass bar under the slim band, which matches the owner's "bar under it" that should shrink and
give the page room. The simulator draws the fade cleanly, so the captures can't show it; the
fix must not depend on alpha either way.

## Design

**The strip is part of the bar: it tucks under the row's band on the field's own progress, and
nothing of it is drawn while reading.**

1. **One driver.** The strip's progress toward tucked is the field's collapse progress `p`
   (`ChromeCollapse.progress`, 1:1 with the finger, then the snap's spring), not the page's
   offset. Field, band and strip finish together; a snap back brings all three back together.
   The band's bottom keeps its one formula (`bandTranslation(reading:strip:)`) fed the strip's
   progress.
2. **Tucked, not faded.** The strip slides up glued to the band's bottom edge (it takes the
   band's own translation, row part included, so its bottom stays `gap` above the band's at every
   frame: no page shows between them and it never hangs below the glass) and goes *under*
   the row's band line (`rowBandBottom`: 73 pt on the Duo, 74 on iPad), where a clip cuts it. It
   reads as the band swallowing the strip, the way Safari's tab bar tucks under its toolbar. No
   alpha, no squash: the tabs keep their shape until they are under the line. Once fully under,
   the strip is hidden (`isHidden`), so no glass renders while reading. In the status zone the
   clip line is the status row's bottom, so the strip never shows over the clock at any frame.
3. **Superseded 2026-12-18 for the reader's move up** (docs/decisions.md, "The tabs come back on
   a move up"): a finger moving up mid-page now brings the strip back with the bar; the latch
   below still holds for the page moving on its own. **Mid-page, the bar comes back without the strip (kept rule).** A fixed or sticky header rests
   at the slim band's bottom (the page's obscured inset is the slim band in every state,
   docs/decisions.md); the strip would cover it. So once the field has fully collapsed with the
   page's top out of view, the strip is *latched* tucked: a move up brings the row back alone,
   and the strip comes out from under the band only as the page's top comes back into view,
   1:1 with the page (the existing `stripReveal` follow). The latch is the only place the page's
   offset matters: `s = latched ? max(p, 1 - reveal) : p`. A page that is off its top with
   no finger on it and the field out, or springing back out, latches too: a short nudge let go
   (the field snaps back, the strip stays where the finger left it), a coast after it, a page
   that comes back scrolled (Back, a reload) or scrolls itself. Nobody asked for the strip
   there, so from where it is it follows the page: under as the page leaves, out with the
   page's top. Nudge after nudge ends with the row alone, never with the strip out mid-page
   (Codex code review). Under the finger from the top this never applies (the field follows the
   finger in the same frame), nor while the field snaps to collapsed (it arrives with the field).
4. **Explicit asks bring the tabs back anywhere.** A tap on the slim band, the pointer moving
   onto it (iPad) and a drag (a tab or a link) arriving at it release the latch: the bar and the
   strip come back together with the bar's spring. The strip starts from where it is and arrives
   out with the field (`StripTuck.release`: its progress becomes the field's times the ratio at
   the release), so it never jumps, even when the band is tapped part way back (Codex reviews).
   The latch closes only as the field *arrives* at collapsed (or the page leaves its top while
   collapsed), so a release at the slim band is not undone by the next frame. The header under
   the strip is covered until reading resumes, as any chrome the reader asked for. Showing
   another tab keeps the strip as it is on screen: a strip that shows stays out for the new page
   wherever it is (a tab picked from the strip never slips under the band), a tucked one stays
   tucked unless the new page is at its top.
5. **Page insets don't move.** Nothing about the page's insets changes: the obscured top stays
   the slim band's bottom, the page's first line rests under the expanded band. The strip's
   pocket (44 pt on the Duo, 38 on iPad) is the page's while reading, as before; with the glass
   gone rather than faded, nothing is left in it on the device.

### What brings it back

| Trigger | Bar | Strip |
|---|---|---|
| Scroll up, page top out of view | expanded (1:1, then the snap) | out with the bar: joins after 8 pt, then the band's bottom moves with the page (2026-12-18) |
| Scroll up to the page's top | expanded | slides out with the page's top, 1:1 |
| Top of page (status bar tap) | expanded as the page scrolls up | out with the page's top |
| Tap on the slim band | expanded | out, with the bar's spring (latch released) |
| Pointer onto the band (iPad) | expanded | out (latch released) |
| A tab or link dragged onto the band | expanded | out, so the drop lands on the strip |
| Another tab shown while the strip shows | expanded | stays out |
| Another tab shown while it is tucked | expanded | out if that page is at its top, else tucked |
| New page loads in the tab | expanded (`expandForNewPage`) | out once the page is at its top |
| A page comes back scrolled (Back, a reload) or scrolls itself | expanded | tucked, unless the reader asked for it; out with the page's top |
| Find, keyboard from a page form | expanded | stays as it is (latched or not) |

### Edge cases

- **Split panes:** one band spans both; `reveal` is the lower of the shown panes'
  (`currentStripReveal`), so the latch follows the pane furthest from its top.
- **Side pane open:** the band and the clip end at the pane; nothing else changes.
- **Sidebar layout (Left, Right) and the rail:** no strip. The sidebar stays: it sits beside the
  page at full height, and narrowing it would relayout the pages; the row and band collapse as
  before.
- **Private (Night), dark pages, Reader:** the same motion; the strip's glass keeps its tint.
  Reader's scroll view drives the bar and the reveal as a page's does.
- **Fullscreen video:** the native player covers everything; nothing to do.
- **Keyboard up:** the bar comes back (`keyboardWillShow`); the strip follows the latch.
- **VoiceOver:** the strip's tabs leave the accessibility tree once more than half under the
  line; the collapsed band is a button that shows the toolbar, and its activation is the tap's:
  the strip comes back with the bar. A move up that brings the row back mid-page leaves it
  tucked; Tabs and the switcher list every tab.
- **Reduce Motion:** no slide. The strip follows the bar's resting state (expanded or not), and
  changes inside the bar's crossfade; under the finger it stays as it is until the release. A
  latched strip is out or tucked, never between: the page's top coming into view crossfades it
  in (Codex code review).
- **Rotation or fold mid-collapse:** the progress is kept and the geometry recomputed; the clip
  line and the strip's rest move with the layout, the translation is a pure function of both.
- **A page shorter than the screen:** the bar never collapses (`collapse.distance * 2`), so the
  strip stays.
- **The second tab arriving, the last but one closing:** the strip's entrance and exit spring
  (`animateTabListPresence`) run inside the clip, so the strip emerges from under the band line.

## Performance

- Per frame: one `transform` on the strip (as today), the band's transform (as today). No
  constraint changes, no layout pass, no alpha on glass.
- The clip is a plain rectangular `clipsToBounds` on a static container sized once per layout.
- While reading the strip is `isHidden`: its glass, plates and fade mask stop rendering, so the
  reading state draws less than today (where the strip sat at alpha 0).
- Signposts: the existing `toolbar.collapse` / `toolbar.snap` intervals cover the motion;
  `scroll.step` now spans the whole scroll callback on the page on screen, the band and strip
  update included (it started after it before; Codex plan review).

## Numbers (pt)

| Screen | Chrome at a page's top | Reading | Pocket the strip gives back |
|---|---|---|---|
| Duo inner, landscape (device geometry) | 117 | 45 (73 before 2026-12-01) | 44 (+28 from the row) |
| Duo inner, portrait | 117 | 45 (73 before 2026-12-01) | 44 (+28 from the row) |
| iPad Pro 13", landscape | 112 | 54 | 38 (+20 from the row) |

### The status items go with the collapse (owner, 2026-12-01)

On the Duo's inner screen the clock and battery share the bar's row, so the collapsed band could
not rise above them (73 pt): the owner found it "a lot of wasted space up top" and asked that "the
bar reduce animated along with the whole collapse animation". Safari hides its status bar there
and keeps a 45 pt band. Now, as the collapse begins (`FixedChoices.topBarStatusItemsHideAt`, 0.06
of the field's progress) the status items fade out (`prefersStatusBarHidden`, the system's fade,
`Motion.statusItemsFade`), and the band's bottom rises from the status row's 73 to 45 on the
collapse's own progress, the same drive as the pill, the buttons and the strip: 1:1 with the
finger, the same spring on release and reveal, and the reverse on the way back, where the items
fade in once the band is back past them. The host settles in the slim band (center 26).

Nothing laid out from the safe area moves: while the items are hidden the bar and the panes are
laid out from the safe area top and the status corner they had while the items showed
(`statusLatch`, `layoutSafeTop`); the safe area itself is never set. The page's
obscured top is the slim band's bottom (45) in every state, as iPad's is its 54: the page never
moves when the bar collapses or comes back. Mid-page with the bar expanded, a fixed header rests
under the expanded band's lower 28 pt, as it does on iPad. iPad keeps its status bar (it spans the
width; the band already shrinks 74 to 54 there).

### The bar coming back mid-page pushes the page (owner, 2026-12-01)

"When I am down on a page and I start scrolling up, the page goes under the tab bar, when it
regrows." With the status items gone the slim band is 45 pt on the Duo (54 on iPad) and the row
band 73 (74): mid-page the row's part grew back over a page that stood still, in the bar's
spring, so the reader's lines slid under it. Now each frame of that growth moves the shown pages
down by the same amount (`TopChromeGeometry.bandGrowth`, `pushedOffset`,
`pushPagesUnderGrowingBand`): the first visible line stays just under the band and moves with
the bar's own spring. Under the finger nothing is pushed (the page outruns the band's edge, 1
against 0.5), nor past the page's top, nor when the band goes away (it only uncovers). The insets,
the latch and the table above are unchanged: the strip stays tucked mid-page and the push never
reaches it. `StripCollapseTests.testRegrowMidPageKeepsTheFirstVisibleLine` holds it;
`testCaptureRegrowMidPage` records a slow drag, a short move, a flick, a tab switch mid-spring
and the way back to the top.

### A fixed header follows the band (owner, 2026-12-02)

"The app bar of the page hides for a while until the tabs bar shows and the page goes under our
tab bar." The obscured top was the slim band in every state, so with the bar back mid-page a
site's fixed or sticky header sat under the row band (Duo: header 45, band 74; iPad 54 under 74),
and under the whole bar when the strip was asked back. Now the page's obscured top is the band's
visible bottom every frame (`pageObscuredTop`, `followBandWithPages`), as Safari feeds WebKit
its bar's live height: the header sits just under the bar collapsing, under the finger, in the
regrow spring and its push, and with the strip out. The viewport insets and the scroll range are
unchanged, so nothing relays out; the push and the latch are unchanged. `StickyHeaderTests`
holds it (header top = band bottom ±1 pt); point 5 of the design above ("Page insets don't move")
is superseded for the obscured top.

## Plan review (Codex, round 1) and what changed

1. *The request may mean the band, not the strip.* Both readings lead to the same code: the band
   already shrinks with the field; what the device can leave behind is the strip's glass, which
   this removes from the reading state geometrically (clip, then `isHidden`). To confirm on the
   device (the simulator draws glass fades cleanly).
2. *Explicit reveal could jump when the bar is already out.* Release only while collapsed.
3. *Latch lifecycle.* The latch clears whenever the page's top is fully in view (`update`), so a
   return to the top resets it; partial reveal with the bar out is intended (the page's top
   pulls the strip out 1:1). Split panes take the lowest reveal, as before.
4. *Reparenting.* `pageAreaTopView` returns the clip; the tab list's entrance and exit pictures
   go into the clip and the entering strip's frame is in its coordinates; the clip gets its
   resting frame before the spring so it never grows from nothing.
5. *Hit testing.* The clip's empty area passes touches through; it only cuts at its top, its
   bottom sits under the tabs' touch outset. Hover and drop are on the band.
6. *Reduce Motion.* The clip crossfades with the band; the strip follows the bar's rest.
7. *iPad glue.* The strip takes the band's full translation (row part included).

## Design review (Codex, round 1, with the 60 fps strips)

The strip reads as part of the collapsing band; no gap between strip and band, no pop; "row back,
strip tucked" mid-page reads as a deliberate compact toolbar. Fixed: the strip's last sliver (the
selected tab's ring under the line) now softens over the last third (`stripAlpha`), and it is
hidden only once all of it is under. Logged, not this change: the address text's crossfade into
the host leaves a near-empty capsule for a frame or two, and the band's blur of large headings
(docs/polish-backlog.md).

## Design review (Codex, round 2, strips of the final code)

Fresh 60 fps strips on the Duo's inner screen and iPad Pro 13" (slow collapse, a flick while
reading, a move up mid-page, the flicks back to the top). Verdict: approved, no must-fix. The
last-third softening is right (the tabs keep their shape through most of the tuck, no hairline or
ring left, no pop when the strip hides or comes back), the collapse reads as one motion, and the
strip comes out from under the row at the page's top. Polish, logged in round 1 already: the
address text's handoff and the heading's blur through the band.

Found in the same captures, fixed: after a pull to refresh the page came back scrolled with the
bar out and the strip stayed out over it (dev hid it there, by the page's offset). `StripTuck`
now latches whenever the page is off its top untouched with the field out or on its way there
(design point 3; Codex code reviews 5 to 7: a coast during the snap back, short nudges that add
up and a drag reversed mid-page count too).

## Measured (simulator, 2026-11-28)

Interleaved A/B on one test Mac (A: dev without the change, B: the change; runs A B A B, five
iterations each, `StripCollapseTests/testCollapsePerf`: a slow drag that collapses the bar and
strip from the page's top, a drag on, a move up mid-page, flicks back to the top), Debug builds:

| Screen | `toolbar.scrollStep` A | B | Scroll drag + deceleration A | B |
|---|---|---|---|---|
| Duo inner (Device Hub, landscape) | 0.008 ms | 0.038 ms | 1185 ms | 1184 ms |
| iPad Pro 13" landscape | 0.012 ms | 0.080 ms | 1669 ms | 1668 ms |

- B's `scroll.step` spans the whole callback (band and strip included); A's started after it, so
  the two are not the same span. Either is far under a 120 Hz frame (8.3 ms).
- `XCTHitchMetric` records nothing in the simulator; the device gate's `testPageScrollHitches`
  is the hitch check.
- Recordings at 60 fps: every frame of the slow collapse is a new frame (Duo: 30 of 30; dev
  before it: 29 of 29), no repeats while the strip tucks.
- UI tests: `StripCollapseTests` (collapse and back at the top, band tap mid-page) pass on the
  Duo's inner screen and iPad Pro 13"; `DuoTests` pass. `TabReorderTests` failed the same way on
  dev without the change ("the strip lists five tabs"): the test was stale. It opened three
  regular and two private tabs and waited for five in one strip, but the strip lists one mode's
  tabs since "Private as a clear mode on wide screens" (docs/state-rules.md), so it showed two.
  The test now drags among the regular tabs, then among the private ones, and checks each list.

## Implementation map (for the implementer)

Status 2026-11-28: built on branch `agent/agent-a18b565717cb8dda4` (commits 492e74cd..2931fd11),
Codex code review clean at round 4, design reviews 1 and 2 folded in, `matrix.sh --quick` run.
Left to do: the device check (glass under the clip). To rebuild from this doc instead, change
exactly these:

**Progress mapping** (`TopChrome.swift`, pure, `swift test`):
- `p` = the field's collapse progress, clamped 0...1 (`ChromeCollapse.progress`, or the bar's
  rest under Reduce Motion). `r` = `TopChromeGeometry.stripReveal(offset:)`, the lowest over the
  shown panes (`currentStripReveal`).
- `StripTuck.update(collapse: p, reveal: r, pageAlone:) -> s`: `r >= 1` unlatches; `p >= 1`
  arriving (last `p < 1`, or last `r >= 1`) latches with the page's part `q = 1 - r`; so does
  `pageAlone` (no finger on the page and the bar's rest or snap target is expanded:
  `isPageAloneUnderExpandedBar`) with `r < 1` and no release since (`isAsked`), with `q` = the
  strip's last progress. While latched `q` goes on with the page from where it is: `r` falling,
  `q = 1 - (1 - q) * r / last r`; rising, `q = q * (1 - r) / (1 - last r)` (both are `1 - r` on
  the reading latch's line); at `r == 0` it is 1, reached with the field's way out when the
  latch closed there mid-snap (`settleStrip`, `settleField`). `s = latched ? max(p, q) : min(1, p * lead)`; `lead` resets to 1
  when `p == 0`. `release(current: s, collapse: p)`: unlatch, asked, `lead = max(1, s / p)`.
- Band: `bandTranslation(reading: p, strip: s)` (unchanged formula).
- Strip: `stripTranslation(reading:strip:)` = the band's translation (glued, bottom `gap` above
  the band's). `stripClipTop = rowBandBottom`. `stripVisibleTop`, `stripVisibleFraction`
  (1 for a geometry with no strip). `stripAlpha(visible:)`: a smoothstep over
  `FixedChoices.stripTuckFade` (1/6 to 0.6; was `clamp(visible / 0.35)`, 2026-11-30).
  A release with the field out adds `releaseCarry` (its spring's progress): `s = max(s, carry)`.
- Removed: `stripProgress(collapse:reveal:)`.

**UIKit** (ShellUI):
- `BrowserViewController+TopBar.swift`: `TopBarLayout` gains `tuck`, `stripProgress`,
  `stripWell`, `stripWellTop`, `stripWellBottom`; new `StripWell` (clipsToBounds, empty area
  passes touches). `applyTopBand(_:reading:reveal:editing:)` computes `s`, sets the band, the
  strip's transform, alpha, `well.isHidden` (visible == 0), touches (visible > 0.5) and
  `accessibilityElementsHidden`; under Reduce Motion `s` is 0 or 1 and a change crossfades the
  well and the band. `revealWholeBar(_:)` and `releaseStripTuck()`. Band callbacks: tap, pointer,
  drag. `applyTopBarPlacement` sets the well's constants. `animateTabListPresence`: the entering
  strip's frame in well coordinates (offset by `-stripClipTop`); the leaving strip's picture in a
  `StripWell` copy over the old well (`outer` removed on completion).
- `BrowserViewController+SideTabs.swift`: `applyStripLayout` inserts the well where the strip was,
  the strip inside it, constraints to the root, resting frame set at once; teardown removes the
  well and resets the tuck. `stripWellBottom(_:)`. `pageAreaTopView` returns the well.
- `BrowserViewController+Tab.swift` `show(_:)`: a strip on screen (`stripProgress < 1`) is
  released, so a tab picked from the strip never slips under the band.
- `BrowserViewController.swift`: `chromeRestProgress`; the Reduce Motion crossfade also
  crossfades the well; the "already there" settle reapplies under Reduce Motion; `scroll.step`
  spans the whole `scrollViewDidScroll` on the page on screen.
- `TopBand.swift`: `onPointer` (UIHoverGestureRecognizer, `.began`, collapsed only),
  `onDragArrived` (UIDropInteraction: `canHandle` while collapsed, `.cancel` proposal).
- `ChromeModel.swift`: `ChromeRevealReason.pointer`, `.drag`.
- `TabStripViewController.swift`: `touchOutset` public.

**Tests:**
- Unit (`Packages/PlainKit/Tests/ShellUITests/StripTuckTests.swift`, `@MainActor`, arguments as
  nonisolated strings): follows the field unlatched; latch mid-page and release at the top;
  release at 1 stays released; release part way never jumps; collapsed bar whose page leaves its
  top latches; strip glued to the band on 3 screens; all under the line when tucked, never drawn
  above it; alpha; page numbers (Duo 117/73, clip 73; iPad 112/54, clip 74).
  `DuoLayoutTests` clock tests now read `stripVisibleTop`.
- UI (`PlainUITests/Wide/StripCollapseTests.swift`, `-PlainTabLayout above -PlainOpen /a,/b,/long`):
  `testStripCollapsesWithTheFieldAndComesBackAtThePageTop`, `testBandTapBringsTheStripBack` (the
  bar state read from the pill's height: under 40 collapsed, over 42 expanded),
  `testCaptureStripCollapse` (`PLAIN_CAPTURE=1`), `testCollapsePerf` (`PLAIN_PERF=1`: hitch, scroll
  frame stats, `toolbar.scrollStep`, `toolbar.snap`). Run on the Duo unfolded by Device Hub
  (`plain-remote.zsh fold`) and an iPad Pro 13" (`TEST_RUNNER_PLAIN_MATRIX_ORIENTATION=landscape`).

**Capture plan:** record the inner display (`simctl io enumerate`, the 2007 px port) or the iPad's
main display while `testCaptureStripCollapse` runs; cut 60 fps frames of the top 480 px with
ffmpeg (test Macs: test Mac 2 has ffmpeg), keep the frames that change: the slow drag (about 6 s into
the test's step log offset), the flick, the move up mid-page, the flicks back to the top. Stills
come from the test's attachments (Duo PNGs are stored rotated: `magick -auto-orient`). A/B: build
dev without the change by reversing the branch's `Packages/PlainKit/Sources` diff, run
`testCollapsePerf` A B A B on one host, read `xcresulttool get test-results metrics`.
