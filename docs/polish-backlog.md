# Polish backlog

Findings left after a feature's review rounds (docs/workflow.md), and known gaps to pick up later.

Triaged 2026-11-28 against dev (fc519cd6): items already fixed or made obsolete were removed. What
is left is in three groups. **Open** items are grouped into buckets B1–B6. No two buckets share a
file, so each bucket can run in its own worktree and merge cleanly. **Wait** items fall in an area
an active lane owns right now; pick them up when that lane lands. **Device pass** items can only be
judged on the owner's Duo.

Active lanes (their files are off limits to the buckets): private mode entry and exit and the
strip/sidebar Private | Tabs switch (`TabStripViewController`, `SideTabsViewController`,
`EmptyTabView`, `GalleryChrome`); Page Appearance (`DarkPages*`, `PageAppearance*`); the tab strip collapse in the top band (`TopChrome`, `TopBand`,
`BrowserViewController+TopBar`).

New items go at the end of the matching bucket, or under "New" if no bucket owns their files.

## Open

### B1: Shell values, signposts and gestures

Owns `BrowserCore/FixedChoices.swift` (every other bucket asks B1 for a new value), `PerfSignposts/Signposts.swift`,
and in ShellUI `ChromeModel`, `ChromeScrim`, `ProgressBar`, `TabsMenuTip`, `TabSwipe`,
`OpenerEdgeSwipe`, `BrowserViewController+Tab`, `BrowserViewController+Tabs`, `SearchSheet`,
`BrowserViewController+SearchSheet`, `DuoLayout`, `AddressPill`, `ButtonBar`; also
`FeatureUI/Downloads.swift`, `WebEngine/LinkMenuRules.swift`, `WebEngine/PageExport.swift`.

No open items (done 2026-11-28; what only the Duo can judge is under "Device pass").

### B2: Engine

Owns in WebEngine `WebViewPool.swift`, `UserScripts`, `LinkMenu`, `TabWebViewHandler`,
`AccessRequestWatch`, `PageFind`; in ShellUI `ReaderPresenter`, `BrowserViewController+EngineHost`,
`PageStateView`; `PlainUITests/TestServer.swift`, `PlainUITests/SystemAccessTests.swift`, WebEngineTests.

### B3: Translate and reader

Owns `Reader/*` (including `reader.css`), WebEngine `PageTranslation`, `WebViewPool+Translation`,
`WebViewPool+ContentMode`, `ContentModeRules`; ShellUI `PageTranslators`,
`BrowserViewController+PageFeatures`, `PageSheet`; ReaderTests, TranslationTests,
`PlainUITests/PageFeatureTests.swift`. A state-rules change (§4) goes to the lead with the hand-back
(B5 owns docs/state-rules.md).

All ten items done 2026-11-28 (B3 lane). What only the Duo can tell is under Device pass
("Translate's block runs").

### B4: Duo panes and side pane

- **Place after an unfold (2026-12-01, duovideo lane):** with the mobile site on both screens an
  unfold no longer reloads, so a reflowed page keeps WebKit's own scroll place: on the fold test
  page the line read at the top of the outer screen ends 113 pt above the top of the inner one.
  Compare with Safari on the device; if Safari keeps the line, reuse the content-mode switch's
  anchor (`ContentModeScripts.probe`) for a resize without a reload.

Owns ShellUI `PanesController`, `BrowserViewController+Panes`, `BrowserViewController.swift`,
`SidePane`, `BrowserViewController+SidePane`, `SidePaneDivider`,
`BrowserViewController+SidePaneDivider`; `FeatureUI/HistoryView.swift`; `TabGalleryUI/TabDrag.swift`;
`PlainUITests/DuoTests`, `SidePaneTests`, `SidePaneDividerTests`, `IPadSplitTests`. Not `DuoLayout`
(B1).

No open items (done 2026-11-29, gaps-panes lane; docs/decisions.md, "Panes and side pane: the last gaps").

### B5: Blocking, privacy, permissions and widgets

Owns `ContentBlocking/*`, `tools/blocklists`, `tools/autoconsent`, `BrowserCore/ControlRules.swift`,
`BrowserCore/SystemAccess.swift`, `ShellUI/BrowserSession.swift`, `ShellUI/FeatureSheets.swift`,
`ShellUI/SiteStores.swift`, `Storage/SiteSettings.swift`, `PlainShared/SharedFavorites.swift`,
`SystemSync/SystemSync.swift`, `WidgetUI/*`, `PlainWidgets/*`, `Plain/Info.plist`,
`scripts/testflight.sh`, docs/state-rules.md, docs/workflow.md, docs/privacy.md,
docs/research/permissions-states.md.

No open items: the seven were done on 2026-11-28 (the local network prompt's device check is in
"Device pass (owner)").

### B6: left over

Done 2026-11-29 (gaps-tests lane, docs/decisions.md "Test and tooling gaps").

### Page appearance, both ways (2026-11-28) — bucket B7

Seven of the eight items were fixed on 2026-11-28 (docs/decisions.md, "Page appearance: polish
bucket B7"). Left: none (the blank engine captures were fixed on 2026-11-29; the card's glass
and the pill's halo over dark pages are under "Device pass").

## New

### Sidebar tab rows at accessibility sizes (2026-12-01, polish lane captures)

- **A tab row's × grows unbounded** (`SideTabCell.closeButton`, footnote glyph with no size cap):
  at the largest accessibility size it is as tall as the row and crowds the title. Cap it with
  the title (`.extraExtraExtraLarge`), as the footer rows' glyphs now are. Left alone here: the
  tab close paths belonged to the tabmenus lane.

### The sidebar in right-to-left (2026-12-01, polish lane RTL captures, Duo inner)

- **Its rows don't mirror.** The rows lay out in left-based frames (`SideTabCell`,
  `SideActionRow`) inside a content view anchored to the leading edge at the expanded width. In
  right-to-left the rail (52 pt) shows the content's far end, so the rail is empty paper; expanded
  shows the tile on the left and the title flush right. Mirror the rows' frames (or force the
  sidebar left-to-right with its separator and drag flipped to the screen side). Found by
  `testTheEdgeSwipeAndTheFooterInRightToLeft`'s captures; the bar's side of it is fixed.

### Tab menus (2026-12-01, tab-menus lane design review)

- The close question's button (the system action sheet; Close All's too) reads pale on the
  private dark ground in the capture. Check on the device; restyle only if it is.
- The phone's tabs menu is tall: the three gesture hints wrap to two lines each. Shorter hints?
- The Page Appearance offer stayed up behind a sidebar row's menu (iPad, dark): defer it while a
  menu is open.

### Strip collapse (2026-11-28)

- **Pointer and drag reveals have no UI test.** XCUITest has no iPad hover, and a drag held over
  the band is not scriptable there; both run the band tap's path (`revealWholeBar`).
- **Two rows near the collapse's end** (2026-12-02, portraitbar design review): the fading buttons
  and status items sit lower than the shrinking pill for a few frames, so the bar briefly reads
  as two rows. Fade them earlier or tighten their rise.

### Page sheet popover motion (2026-11-29, sheet motion lane)

- **A width between frame and insets at a turn's start.** WebKit hears of a web view's new
  frame and of its new insets in two messages; a page can show for a frame or two at the width
  between them (278 pt on an iPhone 17 turning upright, 298 on the Duo's outer screen; not every
  turn). The place is kept to the point anyway (`PageTurnAnchor`). Setting the insets first only
  moves the passing width to the other side (the old frame with the new sides); public API has no
  way to hand WebKit both at once. Unchanged by the side-insets fix of 2026-11-29.
- **GitHub's runners are slow for Smoke**: on origin/dev c3d4a513 nine Smoke tests timed out at
  120 s there and passed on a test Mac. CI is advisory; raise the runners' allowance if it
  matters.

### Sidebar split gestures (2026-12-02, dragsplit lane review)

- **Strip combine, the landing** (stripsplit design review, polish): the whole lifted tab
  shrinks into the split's right icon; fading its title and plate early would let the icon carry
  the landing.
- **The armed look while pinching:** the split's plate stays whole while its right icon is already
  a row below; a parting outline at the threshold would say what letting go does.
- **Combine's armed look on device:** XCUITest's synthetic drag keeps the lift's menu up until the
  drop, so the armed row and the preview's flight into the slot were never captured; check both
  on the Duo.
- **Undo and redo:** Undo Split / Undo Separate register no redo.

### Switcher site cards and archive notice (2026-12-01, cards-archive lane design review)

- **Cascade, a never-shown card's title:** the next card covers most of the focused one, so a
  never-shown card in the cascade shows its icon and the start of its title only ("Plain Test B"
  loses its "B"). Consider the title nearer the leading edge or a shorter first line.
- **Dark site card's edge** fades into the switcher's ground on the iPad grid; a finer, visible
  boundary (as the light card's) without a heavier shadow.
- **Archive footer wording** ("Leave 30 days later") is vague: "Tabs you haven't opened in a week
  move here and are deleted after 30 days."
- **A black page card after a week-away relaunch** (CardsArchiveTests captures, iPhone 17): the
  tab on screen behind the fresh search showed a black thumbnail in the switcher. Seen in the
  test's relaunch only; not checked on origin/dev.

## Needs the owner

- **Right's New Tab row under the status items** (Duo inner, 2026-12-01, polish lane): Left's
  first row sits on the bar's row; Right's can't, since the status items stand over Right's
  column (the 52 pt rail lies wholly under them). Options: (a) keep each where it is clear of
  the status items, as now; (b) start Left's under the status zone too, leaving an 80 pt band of
  empty paper above its New Tab.

- **Strip in the row** (inner landscape): a Safari compact-style row, the tabs beside the address,
  would bring the chrome from 17% of the screen to about 11%. A visible design change.
  Options: (a) keep the strip under the row, as now; (b) tabs in the row in inner landscape only,
  the strip under it everywhere else.

## Device pass (owner)

- **Strip combine, armed under the finger (2026-12-02, stripsplit lane):** the lifted tab covers
  most of the armed tab in the simulator (XCUITest rests at its center). On the Duo's inner
  screen, rest a dragged tab on another's middle: check the Lagoon ring, joined icons and dashed
  slot read around a real finger, with a tick as it arms and a drop on release.
- **Private lock with real Face ID and Touch ID (2026-12-02, privlock lane):** on the Duo (Face
  ID), open a private page, swipe up to the app switcher: the card shows the private mark, not
  the page. Leave and come back: "Unlock with Face ID"; the first tap asks to allow Face ID
  (`NSFaceIDUsageDescription`), then Face ID; looking away falls back to the passcode. Cancel stays
  locked. On a Touch ID iPhone (SE) the button reads "Unlock with Touch ID". With Face ID turned
  off for Plain in Settings the button reads "Unlock" and the passcode asks. The simulator has no
  passcode, so these run on a device only. Media: play a private video in picture in picture, or audio, leave and come back: still open; compare the app-switcher card with Safari's in the same state (Plain shows the private cover).

- **Sidebar drag to split, pinch to separate (2026-12-02, dragsplit lane):** on the Duo's inner
  screen, drag a tab onto another tab's row and rest: a tick as the row arms, a drop on release,
  the two side by side. Rest on a split's row: one bump. Pinch a split's row apart: a firm tap as
  it arms, silent release, two rows. Then ⌘Z (keyboard) or a shake: the split comes apart again /
  back together. XCUITest's ⌘Z reached no key command on the iPad simulator, so undo is unchecked
  there.

- **A site's header follows the top bar (2026-12-02, stickytop lane):** on github.com, a Medium
  article and x.com, scroll down, then up mid-page, then tap the slim band: the site's bar sits
  right under Plain's at every moment, with no stutter at 120 Hz. Design review polish: with the
  header no longer under it, the expanded band over plain page reads flatter (less tint).

- **Duo inner upright, Left or Right (2026-12-02, portraitbar lane):** the bar sits beside the
  clock and battery and the page starts 74 pt down, also right after launch and after a
  rotation. If it is still tall, the `duo` log's `top chrome:` line (source `assumed` or
  `statusRegion`, the row) says why. Also: unfold with Tab Layout Above and watch Back and
  Forward; they must never swap or leave their row.

- **⌥⌘W on an iPhone (2026-12-01, tab-menus lane):** with a hardware keyboard on the Duo, three
  tabs open, ⌥⌘W asks "Close 2 Other Tabs". The iPad simulator passes; XCUITest's typed ⌥⌘W
  reached no key command on the iPhone simulator.

- **Sidebar perf hitches (2026-12-01):** run `SidebarBarTests/testSidebarPerf` with
  `PLAIN_PERF=1` on the Duo: the simulator reports no hitch metric (clock and signposts only).

- **Duo inner screen video (2026-12-01, duovideo lane):** on the inner screen, upright and on its
  side, open `https://www.youtube.com/watch?app=desktop&v=aqz-KE-bpKQ&ra=m`, then
  `https://www.youtube.com/watch?v=aqz-KE-bpKQ`, `https://vimeo.com/76979871`,
  `https://www.w3schools.com/html/html5_video.asp` and an X post with a video. Each is the same
  page as in Safari beside it (mobile), no "doesn't support full screen", and fullscreen is the
  system player. In it: picture in picture, then Home: the PiP window floats; fold and unfold
  with it up: it stays and keeps playing; close it with the return button: back in the tab. Play
  inline and go Home: PiP starts by itself only where Safari's does.

- **Downloads (2026-12-01):** on the Duo, download a large file (a few hundred MB) and leave Plain
  for a minute: it finishes, its toast shows on return, and Files shows no partial file meanwhile.
  Relaunch: the Downloads row is in the page sheet and lists it.

- **Sidebar layouts (2026-12-01):** Left and Right on the inner screen: the compact pill reads
  well and Reload is easy to hit; with the sidebar hidden the left edge still goes back,
  and shows the sidebar once there is nothing back; the footer (Private, All Tabs, More) feels complete.

- **Tabs on the bar (2026-11-30):** on the Duo's inner screen and an iPad, with Safari 27 beside
  it (the 10-minute recording, tab-model doc 1.5): one tab shows the row; the hairline between
  flat tabs; the plate's fill; shrink then scroll at about 140 pt; × three times in a row keeps
  the next tab under the finger, then the row shares out after 1.5 s; titles centered in wide
  tabs. Each is one `FixedChoices` line. Flat titles over a white, a black and a busy page.
- **Site icons and the bar coming back (2026-12-01, above lane):** in dark and private, black
  logos (Apple, GitHub, NYT) show on a small light plate and nothing else has a box; mid-page, a
  move up brings the bar back with the first line staying under the band, no line sliding under
  it, the status items fading in with it.
- **Collapse, owner's green page:** the pill shrinks into the host with round ends and nothing
  dark past them, light and dark.

On the Duo unless noted. Each is a look, a feel or a number the simulator cannot give.

- **New Tab on a phone without the pill** (2026-11-30, type-in-place lane): typing over a page now loads in the same tab, so the pill no longer opens a new tab. Check on the outer screen that New Tab feels close enough from the page sheet's chip, the tabs menu and the card past the last tab, with no "+" in the bar.

- **⌘⇧\ with a hardware keyboard** (2026-11-30, switcher lane): on the Duo or an iPad with a keyboard attached, ⌘⇧\ opens the switcher from a page, from an empty tab and from a private tab. The macdesk simulator drops key events after the first test, so the tests can't prove it there.

- **Bar glide at the side pane divider's rest** (band lane, 2026-11-30): the top bar's capsules
  were seen fading for a few frames as the bar glides to its new lane. Not seen in 30 fps
  simulator strips (iPad Pro 13", every rest of a divider drag: pill and buttons at steady
  opacity). Check: drag the side pane's divider to Half and back on the inner screen, watching the
  pill and the button capsules as the bar settles.
- **The address handoff's swap** (band lane, 2026-11-30): the pill now goes in one frame at 0.4
  over a host with its exact shell, text place and size. If the swap of the two glass shells
  still shows on the Duo, draw the host's text above the pill during the handoff (a label in the
  chrome's row) and fade again. Check: a slow scroll at the top of a page, watching the address.

- **Panes and the side pane (B4):** the split's dim on the Duo's panel, by day and at night
  (`FixedChoices.paneUnfocusedDim` 0.10, `paneUnfocusedDimDark` 0.14: enough to tell, never
  harder to read), and its 0.15 s move on a tap; the gutter behind the top bar over a page with a
  colored header (it takes the page's background, not the header's color); book pose with the
  side pane open: the pane's paper across the fold, its hairline at the page's edge, its controls
  clear of the crease; dragging a tab from the strip onto the pages with a finger (the lift, the
  wash over the pane it would take, the drop) and the same drag ending back on the strip; the
  side pane's header while the divider moves at 120 Hz (the picker lays out each frame: no
  hitch); a phone on its side: the page's own background beside the camera, a fixed header and a
  full-bleed page (`viewport-fit=cover`) at the edges. VoiceOver after Swap Panes: swipe through
  both pages and check the cursor's box lands on each page where it shows (the simulator's frames
  needed a nudge, `WebViewPool.webViewDidMove`). In a right-to-left language: WebKit's swipe back
  comes from the right edge, as Plain's swipe back to an opener does (synthesized edge drags never
  reach WebKit's swipe in the simulator), and the side pane opens from the left edge.

- **Local network (B5):** load a LAN address (a router's page) in a regular tab: does iOS ask for
  local network access (Plain now has `NSLocalNetworkUsageDescription`), and what does the page
  fail with after Don't Allow? Record both in docs/research/permissions-states.md. The simulator
  never asks.

- **Gestures:** the edge swipe back and forward; the bar swipe at 120 Hz with a live neighbour, on
  a page still loading; the swipe-up gallery with the vertical bar; the swipe-up and close numbers
  (40% card size, 30% or 600 pt/s commit, cascade curve); the "+" tap and untouched return, both
  screens; the edge swipe against WebKit's swipe forward; the edge swipe back to an opener (its
  live page under the leaving one, the parallax and shadow, a third or 600 pt/s to commit).
- **120 Hz and hitches:** the chrome snap (Animation Hitches trace); the splash and its
  `intro.splash` interval; the gallery and transitions; scrolling 50 tabs in the rail
  (`favicon.decode` off the main thread); the URL-focus and sheet springs.
- **Perf numbers:** `AppearanceTests/testScrollHitchesDarkened` and `testScrollHitchesDarkPagesOff`
  (`TEST_RUNNER_PLAIN_DARK_PERF=1`); `DarkPagesTests/largePageCost` (if `/apple-big`'s first frame
  passes ~33 ms, defer below-the-fold sheets); `logoMs` in
  `DarkPagesTests/blackAndWhiteLogosAreInverted`; thumbnail memory with many tabs (3x thumbnails,
  40 MB cache); no offscreen pass for paper (Core Animation instrument); a second profile's first
  web view cost.
- **Inner screen (unfolded):** the bar, the edge effect and the footer inset; the vertical bar
  going away on unfold and back on fold; status bar height and the inner camera's occlusion against
  the row; the unfold motion (pill to the top); a fixed page header against the top bar on reveal;
  the strip's look with Above, the Right sidebar's drag; the rail's first row against the status
  corner (Right in landscape, both sides in portrait), the drawer over the bar in portrait, a fold
  and unfold with the rail; the link preview, Back to the opener and the empty sheets; top pills
  per pane or one bottom pill (decide); the Duo's stored Tab Layout: set Settings > Tab Layout >
  Above once.
- **Book pose:** pills and toasts off the fold with the state rules; the bar on the focused pane's
  side; the 24 pt the pill keeps from the crease (`chromeCreaseClearance`), enough or too much.
- **Look:** the hard edge and pill/bar glass merge mid-collapse; text in the 6 pt gap under the
  glass; the system's soft top edge on phones (not a band); the status items over a red header
  during motion (no flash); the collapse and reveal over a fixed header; the expanded sidebar's
  shadow edge, light and dark; private tint in dark mode; dark supporting text at 76 % paper at
  night; a blank frame when a tab moves between panes.
- **Intro and the mark:** the blocking demo on the Duo's outer screen (compact page: no masthead,
  a smaller photo, a one-line cookie wall: does the wall still cover too much of the photo while
  the demo plays, at the real pace?); the icon step's lowered grid on an iPhone 17. The two Stem
  marks (`StemMarkView`, the intro's animated one, and `MarkView`, the start screen's spinnable
  one) share only their box (`DesignSystem/MarkGeometry`): they differ in ring (inner radius
  212 vs 210), crease, web, gradients and motion, so one view for both would change a look the
  owner asked to keep. Decide whether the start screen's mark should take the intro's drawing.
  night; a blank frame when a tab moves between panes; the long press on "+" and Tabs lifting only
  the button's round slot on Paper (or Night), light and dark, over a colored page.
- **Screen Time:** a website limit (Settings > Screen Time > App Limits, a site) covers the page
  with the system's view once reached (WebKit's own controller, docs/decisions.md "Screen Time
  website limits"); the tab's card has no thumbnail then; Plain shows once in Screen Time's
  website usage, not twice; whether a private tab's visits show there.
- **Page features:** Save as PDF on a very long page ("Saving as PDF…" shows through the first
  page's wait, about 0.3 s on the simulator for 121 pages); long-press menus and the live preview
  on real links and images, and on images inside iframes (Save Image, Copy Image); the find bar
  above the keyboard with the bottom pill; PiP and fullscreen with a real video; `<input
  type=file>` and `capture` pickers; location and camera prompts; Translate's download sheet,
  `.lowLatency` quality and timings; Translate's block runs (a sentence across a link goes as one
  `AttributedString` with a link mark per run: whether the framework keeps the marks and their
  order, so each part returns to its node; the log line "blocks lost their runs" says when it
  falls back to run by run), on a French page with links mid-sentence; HTTPS-first on a `.local` or intranet name; WebKit removing a
  deleted profile's store with real pages.
- **Duo tests the simulator skips:** Save Image and the summary-ends test (no synthesized long
  press or Home on the Duo simulator); after a card's long press with drag-to-reorder, that no
  drag lift stays open (XCUITest's idle wait).
- **Side pane:** two windows side by side in Split View, a fold with two windows, the pane's header
  beside the real status corner.
- **Widgets and system:** the small widget's hierarchy (try a ~55% window) on the device and in
  StandBy; tinted, clear and StandBy modes and Lock Screen accessory spacing; Plain's actions in the
  Shortcuts editor (once by hand); Spotlight App Shortcut tiles after a day of use; widget captures
  need a throwaway install (the extension reads the real App Group).
- **Icons:** site icons after a relaunch without network.
- **Switcher (2026-11-28, gallery lane):** the zoom's first step under load (on a loaded
  simulator the first frame after the tap can show a larger step than the next, since the Core
  Animation spring keeps the wall clock; if the Duo shows it, a `beginTime` at the first frame
  trades it for one frame of dead time); the vertical bar's buttons on a card's open (they fade in
  on the system's own `setToolbarItems(animated:)`, started at the tap and done ~80 ms after the
  page rests; the only other choice is no fade at all, so judge it on the device); a long press on
  a covered cascade card (the stack brings it to the middle as the menu lifts; the Duo simulator
  synthesizes no long press); the cascade under the outer screen's camera (the cards start under
  any sensor region the system reports below the safe area: check the card right of the focus);
  a new tab's card after Settings > Appearance changes while the switcher is up.
- **Band blur:** big dark headings under the resting top band on the Duo: if they ghost through muddy, raise the band's material, not a surface.
- **Page top under a collapsing bar:** no white inset under the slim band for a few frames before the page moves (the simulator shows it).
- **Card glass and halo over dark pages (B7):** in a light Plain over a dark page (`pt-app-light-0-suggestion`), does the suggestion card read gold or the pill's halo heavy? If so it is the palette's call for every glass control.
- **Popover growth taps:** a tap in the page sheet's first ~0.15 s on a row near its far corner lands on that row, not its neighbour.
- **Held tab's ×:** a held strip tab shows its × at the lift and crossfades it away once it moves, with no flicker.

## Tabs on the bar (2026-11-30, strip-on-band lane)

- Design review (Codex, iPad captures): flat titles and the hairlines between them read faint,
  most in dark on the grey band; a step stronger secondary ink would scan better.
- Design review: a tab closed by × narrows to a small outlined remnant with cramped content for
  a few frames; fade its content out earlier than its width.
- Opening a tab grows it in the collection view's own update animation (about 0.3 s), not
  `Motion.quick`: inside a `Motion` spring the diffable apply misbehaved (decisions, "Tabs on the
  bar"). Try a custom layout animation if the device shows it slow.
- The status items fade with the system's own status bar fade, a little slower than the band:
  in the Duo strips the clock is still faint for a frame or two as the band passes it. A shorter
  `FixedChoices.topBarStatusItemsHideAt` or a custom fade if the device shows it.
- Design review (2026-12-01, above lane): the "+N" chip at the strip's cut edge sits over the
  cut tab, and with no tile under the icons a sliver of that tab's icon shows beside the chip.
  Fade the cut tab's icon under the chip, or give the chip its own room.
- Design review (2026-12-01, above lane): sparse marks (Google's G) read a little smaller than
  solid squares (Stripe, Vercel) at 16 pt. An optical size step for marks with much clear
  space, decided from the pixels with the style, if it shows on the device.

## Split tab entry (2026-11-29, docs/research/split-tab-entry.md)

- A parked split reopened from a closed batch (Close All Tabs, a closed window) comes back with
  its left half focused, not the half that had the focus: the batch records the window's focus,
  not each split's.
- The switcher's split card does not drag (Separate Tabs first); the strip and the sidebar move
  a split whole.
- The sidebar rail's split row: the two icons fill the rail; slightly smaller icons with more
  inset would show the row's plate (design review, 2026-12-01).
- A page in a narrow pane renders its text smaller than full width (WebKit's pane layout), so a
  split card's halves read smaller than a whole-page card although drawn at the pane's own scale.
  Check on the device whether the panes themselves should keep a page's text size.
- No drop of a tab onto a split's entry to replace a half (the strip's drag is the system
  reorder session).
- A bar swipe to a neighbour out of a split lands on the neighbour alone: the page slides in the
  focused pane and then takes the window. Check the feel on the device; turning the swipe off
  while a split shows is the alternative.
- Close Pane (page sheet) ends the split without `beginPaneCollapse`'s motion (it lives in the
  pane lane's file); the entry's Close and Separate Tabs, Close Tab and the switcher have it.
- Private tabs opened in the first moment before the saved session loads come back without
  their split.
- UI tests: a long press on a strip tab or a split's entry leaves XCUITest waiting 60 s for the
  app to idle while the menu is up (seen before this lane too: the strip's drag interaction).
  `SplitEntryTests` pays it once or twice a test.
- Device pass: the collapse motion when a half closes (the page widens, the closed pane's picture
  closes toward its edge) and the strip staying put through it, on the Duo's inner screen.

- The page-top hold through a resize (`PageScrollMark.holdsTop`) ends when the page fits its new
  width. A page at its top that a user zoom or wide content keeps from fitting is held until
  the reader moves it, a move past the chrome, or `FixedChoices.pageTopHoldLimit` (1 s): a
  page's own small scroll at its top in that second is undone. Codex review, round 2.
- UI tests: WebKit keeps a moved page's text at its old place for accessibility when equal
  panes trade places without a resize (iPad Swap Sides). Tests that compare pages' places
  after a move without a resize read the web views' frames.
- A half of the split on screen can no longer be dragged onto the other pane to trade places
  (B4's drop): the split is one strip entry, which drags as one and does nothing on the pages.
  Swap Sides in the entry's menu (and Swap Panes in the page sheet) trades them. A drag that
  names a half would need the strip's custom drag.
- Design review (Codex, captures Duo inner and iPad, light, dark, private): nothing must-fix.
  Should-fix: in the dark sidebar rail the unfocused half's tile letter nearly disappears at
  `splitEntryUnfocusedAlpha` (the rail has no titles to name it); keep more contrast on the tile
  there. Should-fix: the parked split's row in the light sidebar has so faint a plate that the
  pair reads as two stacked tabs; strengthen its hairline or veil a little. Polish: the hairline
  between the halves of a parked entry in the light strip almost disappears.
