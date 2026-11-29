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

- [B2] **Privacy in the content-rules seam** (from B5). `UserContentRules.apply` carries no tab,
  so the shell finds a private web view by scanning its private tabs (`SessionContentRules`); a
  link preview's web view is in no tab and gets the regular choice. Add `isPrivate` to the seam
  (the pool knows it at every call) and drop the scan. Also: after Clear History and Data the
  pool's remembered permission answers (`siteAnswers`) show the old ones until the page commits
  again, and the private session's own choices the pool keeps (permissions, zoom, desktop or
  mobile, page appearance) stay until it ends; drop them on
  `LiveBrowsingDataClearer.siteSettingsCleared`. Verify: WebEngineTests.
### B3: Translate and reader

Owns `Reader/*` (including `reader.css`), WebEngine `PageTranslation`, `WebViewPool+Translation`,
`WebViewPool+ContentMode`, `ContentModeRules`; ShellUI `PageTranslators`,
`BrowserViewController+PageFeatures`, `PageSheet`; ReaderTests, TranslationTests,
`PlainUITests/PageFeatureTests.swift`. A state-rules change (§4) goes to the lead with the hand-back
(B5 owns docs/state-rules.md).

All ten items done 2026-11-28 (B3 lane). What only the Duo can tell is under Device pass
("Translate's block runs").

### B4: Duo panes and side pane

Owns ShellUI `PanesController`, `BrowserViewController+Panes`, `BrowserViewController.swift`,
`SidePane`, `BrowserViewController+SidePane`, `SidePaneDivider`,
`BrowserViewController+SidePaneDivider`; `FeatureUI/HistoryView.swift`; `TabGalleryUI/TabDrag.swift`;
`PlainUITests/DuoTests`, `SidePaneTests`, `SidePaneDividerTests`, `IPadSplitTests`. Not `DuoLayout`
(B1).

- [B4] **The split's dim has no pixel assertion.** DuoTests and IPadSplitTests check focus and
  attach screenshots; none fails if the veil stops showing or stays on a lone pane. Sample each
  pane's brightness from the screenshot (or a debug probe). Verify: a new IPadSplitTests case.

- [B4] **The side pane's header in a right-to-left layout while the divider moves.** The pane's
  code works in physical x throughout (`SidePaneDivider`, `setVisibleWidthWhileMoving`); mirrored,
  the header would follow the wrong edge mid-move. Mirror the pane as a whole, not the header
  alone. Verify: SidePaneDividerTests with a right-to-left launch argument.
- [B4] **A tab drag's end comes from the drag item's release** (`TabDrag.EndMark`), which can
  trail the drop by a moment. The strip and the side tabs know the end at once
  (`dragSessionDidEnd`); have them post `TabDrag.didEnd` (their files belong to the strip's lane).
  Verify: IPadSplitTests' drop case.

- [B4] **After two panes trade places the simulator's accessibility frames for the pages stay
  where they were** (Swap Panes and a drop on the other pane; the screen is right). Check with
  VoiceOver on a device; if real, nudge WebKit after the web views change parents. Verify:
  IPadSplitTests' drop case reading the pages' frames again instead of the pane probe.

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
- [B6] **CaptureTests still stop on the Duo's inner screen** after the four menu taps were moved to
  `tapOutsideOverlay`/`closeStartSheet`: `testCaptureStateRules` goes on to the blind taps at the
  top of the screen near its "more" sheets (the `0.5, 0.1` taps in that test), and
  `testCapturePolish` stops at `galleryNewTab` after the pill's pull (the switcher does not open
  there). `tapOutsideOverlay` itself picks the bottom-left corner on an iPhone 17 in some states
  (the first-run page, the more sheet), where it did not close the sheet; do not swap the other
  taps until its bar-on-top check is fixed (SmokeTests, not B6's file). Two `IntroTests` icon
  tests also fail on the Duo inner screen on dev (`testSettingsOffersAppIconWhereTheIconCanChange`,
  `testNoIconPickerWhereTheIconCannotChange`).

### Page appearance, both ways (2026-11-28) — bucket B7

Seven of the eight items were fixed on 2026-11-28 (docs/decisions.md, "Page appearance: polish
bucket B7"). Left: one of them, and one found on the way.

- **The suggestion card's saturated glass and the pill's halo over dark pages** (design review):
  chrome, looked at by B7 and left. In a light Plain over a dark page the card reads gold: its
  glass is `Palette.cardGlassTint` (Paper's warmth at 0.88, which `InkContrastTests` pins at
  4.5:1 for the card's words over any page), and the glass saturates it over black. A calmer
  card needs another tint or a paper ground under the glass, which is the palette's call for
  every glass control, not a change inside the card. The halo is the pill's `ChromeScrim`
  (shell). Capture: `DarkPagesUITests/testCapturePageThemes`, `pt-app-light-0-suggestion`.
  Judge both on the Duo over a dark page before changing either.
- **Engine test captures come out blank** (found by B7). `DarkPagesTests.capture`
  (`TEST_RUNNER_PLAIN_CAPTURE_DIR`) writes a white picture for every page on the test Macs, the
  older tests' pages too: `takeSnapshot` in the package's test host draws nothing. Not checked
  on dev. The fixtures that exist only in the engine tests (galleries, shadows, borders) have
  no picture to read until it is fixed (`drawHierarchy` after a frame, or a hosted test app).

## New

### Strip collapse (2026-11-28)

- **Check on the device.** Liquid Glass under a clipping parent (`StripWell`) and the reading
  state with the strip hidden: the simulator draws glass fades cleanly, so the "bar under it"
  the owner saw can only be confirmed gone on the Duo and an iPad.
- **Pointer and drag reveals have no UI test.** XCUITest has no iPad hover, and a drag held over
  the band is not scriptable there; both run the band tap's path (`revealWholeBar`).
- **A strip shown part way (the page's top part in view) and a tab switch** releases it to the
  field's progress, which can move it the rest of the way out in one frame.
- **A pull to refresh can bring the page back scrolled.** In the Duo capture the reloaded page
  came back a few paragraphs down (WebKit restores the place), with the bar out. The strip now
  tucks there; whether a pull to refresh from the top should land at the top is the reload's
  question, not the strip's.
- **An animation that sometimes never ends on iPad simulators.** `FocusCaptureTests` on the iPad
  mini (and once on the iPad Pro) can wait 60 s per step ("App animations complete notification
  not received") from the moment the search sheet is open over a page, then run out of time. It
  happens with and without the strip's change (1 of 7 runs before the page-alone latch, 1 of 6
  after "no strip, no page-alone check", and on another lane's dev build), more often on an idle
  host than a loaded one, so it is a race in the sheet or the keyboard, not the strip. Asking
  the page's scroll view for its state on every band update with no strip made it frequent
  (9 of 16), which is why the band no longer asks without a strip. Find what keeps animating.
- **The address's text handoff (design review).** Through the collapse the pill's text fades out
  by 40% and the host fades in over the same span, leaving the capsule nearly empty for a frame or
  two; overlap the two curves so the host stays legible. Top band lane's motion, not the strip's.
- **The band's blur of big headings (design review).** Large dark headings ghost through the
  resting band on the Duo; check on hardware, and if muddy raise the band's material, not a
  surface.
- **The page's own top under a collapsed bar in the simulator.** In the recordings the bar
  collapses a few frames before the page's content moves, leaving the page's top inset as white
  under the slim band for those frames (before this change too). Check on the device.

### Page sheet popover motion (2026-11-29, sheet motion lane)

- **Wide-screen UI tests that fail on `dev` too** (iPad Pro 13" and Duo inner, origin/dev
  b1f6a37b, same results with the motion): `FeatureSheetTests` `testAddedFavorite…` ("Remove
  from Favorites" is not a button in the page sheet: Favorite is a captioned chip there),
  `testHistoryShows…` and `testSheetDoneSits…` (History opens in the side pane on a regular
  width; the tests wait for `historySheet`); on the Duo inner screen only, `PageFeatureTests`
  `testPrintAndSaveAsPDF` and `testTranslatePageAndShowOriginal` (next item) and
  `testPageMenuFitsTheScreen`
  (menu.history ends 4 pt below the 669 pt window: the popover scrolls by 4 pt there).
- **iPhone 17 tests that fail on `dev` too** (origin/dev c3d4a513, test Mac): `EngineTests`
  `testBlockingTurnsOffAndOnForTheSite` and `testDesktopSiteIsRememberedAcrossReloads` ("Reload"
  matches two buttons: the pill's and the page sheet's), `MediaTests`
  `testNativePlayerRotatesToLandscapeAndBack` (the page never says "Left native player, scroll
  kept"). On GitHub's runners 9 more Smoke tests timed out at 120 s and passed on a test Mac;
  the runners' third shard stopped at once ("tests the shards don't know: PlainTests").
- **Taps from the app's frame miss on the Duo's inner screen.** XCUITest reports the app's
  frame there in the screen's portrait axes (669 × 951) while the window and its elements are
  in the interface's landscape ones (951 × 669), so `app.coordinate(withNormalizedOffset:)`
  lands off the screen and closes nothing; the next More tap then closes the menu instead of
  opening it. `tapOutsideOverlay` now takes its point from the window (the "tap outside doesn't
  close the popover on the Duo inner" report: a test bug, not the app's). About 20 other tests
  still tap from `app.coordinate` (`PageFeatureTests.closeMenu`, `AppearanceTests`,
  `PillReloadTests`, `SuggestionTests` and others); move them to the window too.
- **Hit testing during the popover's growth** (code review): taps land where the menu rests,
  not where its 0.36 s growth shows it, like every UIKit transform animation. A tap in the first
  ~0.15 s on a row near the card's far corner could hit its neighbor. Not seen; check on the
  device.
- **Share from the page sheet on iPad crashed** ("UIPopoverPresentationController should have a
  non-nil sourceView or barButtonItem"): Share pointed from the More toolbar item, which is not
  on screen under the wide top bar. It now points from the view the sheet hung from, and
  `testPrintAndSaveAsPDF` passes on iPad (on `dev` it failed: no share sheet cells; why `dev`
  didn't raise is not known).

### Phone bar (2026-11-29)

- **The Page Appearance glyph yields often on a 6.3" phone.** The rule (measured, the host keeps
  the room) leaves no moon on an iPhone 17 for `developer.apple.com` with Reload showing; the Pro
  Max keeps it. Site Settings keeps the control, so nothing is lost, but the glyph comes and goes
  by site. If the owner wants it steadier: cut the host at its head as a private page does, down
  to `FixedChoices.privatePillKeepsHostCharacters`, before the glyph yields.
- **White status strip over a darkened page (design review of the phone bar captures).** With
  Plain light and a page darkened by Page Appearance, the status bar area stays white above the
  dark page on SE, 17 and Pro Max. Not the bar's change; the status area could follow the page's
  top edge color. Page Appearance lane.
- **The link menu's idle wait on iPhones.** `PrivateModeTests.testOpenLinkInPrivateTab` waits
  60 s three times ("App animations complete notification not received") after the long press
  on a link, so it takes about 215 s on an iPhone 17 simulator (allowance raised to 240 s in the
  phone bar lane's runs). The same on origin/dev b1f6a37b (213 s, three misses), so not the bar.
  2026-11-29 (private stay lane): it also runs past a 180 s allowance on the Duo's inner screen,
  on origin/dev 151ae4d5 too, so not the switcher's list either.
- **VoiceOver's order of the phone bar and the top bar is not checked.** The UI test's tree lists
  the pill before Back (the pill sits a little higher), and an explicit `accessibilityElements`
  on the chrome glass and its content view did not change that tree. VoiceOver sorts by place,
  so it likely reads Back, Forward, the address, Tabs, More, but only VoiceOver on a device can
  say. If it reads the address first, order the row in a plain container view of its own.

### The held tab without its × (2026-11-29)

- **The dark strip's menu lift draws two rings** around the tab on screen: its own Lagoon ring and,
  just inside, a second edge (iPad captures, before and after this change). Seen on Night and
  Deep Lagoon; light looks right. Check whether the lifted cell's border and the preview's
  visible path disagree by a hairline.
- **The × goes once the tab moves, not at the lift.** The lift and the menu's lift are the same
  moment, so the × shows there and UIKit crossfades to the held picture when the drag begins. On
  purpose; a device pass should confirm the crossfade does not read as a flicker.

### Empty tabs are tabs (2026-11-29, empty-tab lane)

- **⌘⇧\ from a New Tab with its field up opens no switcher** (seen on the iPhone 17 simulator):
  the key reaches the shell but the switcher stays shut while the search sheet is up. Tabs and
  the swipe up are hidden while editing, so the switcher from a fresh New Tab is reached once its
  field closes; a hardware keyboard should reach it directly. `allowsShortcut` refuses every key
  while a view controller is presented (the search sheet is one), and `presentGallery` has the
  same guard.
- **A New Tab card drawn under the open field** (the switcher opened while editing, the wide top
  bar or a hardware keyboard) uses the mode's resting start screen, drawn at idle
  (`prewarmGallery`). Before the first idle draw it is the editing-state screen (keyboard up), and
  the tab's card keeps that picture until it next leaves the screen at rest.
- **Start pictures go stale** after a change of appearance, Dynamic Type, profile name or
  shortcuts (Reopen Closed Tab appearing), until the tab next leaves the screen, as page
  thumbnails do. The mode's fallback picture is keyed by mode, appearance, size and profile.
- **Failing on origin/dev too (b4f2ada7, simulator, 2026-11-29):**
  `SplitEntryTests/testSidebarShowsTheSplitAsOneRow` and
  `testMenuOfAParkedEntrySeparatesWithoutTouchingThePage` time out on the Duo's inner screen and
  the iPad Pro 13"; `StateRulesTests/testPrivateCardCloseOffersNoReopen` stalls on "App animations
  complete" on the iPad Pro now and then (failed on dev, passed on this lane, in one back-to-back
  run). `PrivateWideTests/testASplitEndsWhenTheModeChanges` and `testOwnerStepsStayPrivateWide`
  stalled the same way once in a long iPad run, and passed alone on this lane and on dev
  (b047f07d). Not caused by the empty-tab lane.
- **After a relaunch an empty tab's card** shows the mode's start screen once one was drawn this
  session, else the paper and mark; its first open draws the live start screen for the card's
  stand-in, so the first card-to-page grow from that fallback swaps pictures at its start.

## Wait (active lanes)

- [WAIT private] **Bar over a dense grid.** In the inner-landscape grid, titles and close buttons
  show through the gallery's bar; give it a paper ground like the shell's (`GalleryChrome`).
- [WAIT private] **Hosting the empty-tab default-browser card** on the start screen
  (`EmptyTabView`), replacing its mark and sentence, behind `showsEmptyTabCard()`.
- [WAIT private] **Default-browser prompts back to back.** Once hosted, skip the card in the first
  session after the intro.
- [WAIT private] **Start screen recede values** (94 % scale, drift in `EmptyTabView.setReceded`) to
  `Motion`.
- [WAIT private] **Duo start screen wash** ends in a hard line at the vertical bar's lane. Extend it
  under the lane or fade it before the edge.
- [WAIT private] **Start screen captions** read lighter than their symbols; use ink secondary.
- [WAIT private] **Tab strip reloads twice per action.** Skip the reload when items, focus and mode
  are unchanged.
- [WAIT private] **Strip overflow cue.** With many tabs the edge fade is the only sign of more.
- [WAIT private] **Strip width budget** counts one gap per tab, not per pair (6 pt extra).
- [WAIT private] **Tab list hairline.** One DesignSystem hairline token for `TabStripCell` and
  `SideTabCell`.
- [WAIT private] **Strip tabs truncate early on wide windows.** Grow tabs to fit their titles up to
  the maximum width.
- [WAIT private] **Pinned tabs in the rail.** No control pins a tab yet; when one does, pinned tabs
  go first as tiles.
- [WAIT top band] **Strip in the row.** A Safari compact-style row (tabs beside the address) in
  inner landscape would bring the chrome from 17% to about 11%.
- [WAIT top band] **Smooth scroll to the very top** ends at offset 0, then steps 72.5 pt down. Ease
  the last step.
- [WAIT top band] **Bar glide at the side pane divider's rest.** The top bar's capsules fade for a
  few frames; keep their opacity steady.
- [WAIT appearance] **Dark pages engine limits** (looked at by B7, 2026-11-28; two fixed: a
  border shorthand from one variable, a logo whose `src` changes). Left, each for a reason:
  anonymous `@layer` twins (CSS can't add rules to an existing anonymous layer); in-place CSSOM
  edits (no event, and reading every rule to notice costs more than it saves); one late large
  sheet rewritten in one go (slicing it leaves new content unconverted for longer, the worse
  trade); a grey `fill` from CSS in a colored SVG logo (kept dark, a grey wordmark in the logo
  would vanish); a theme class on a large subtree (taking fixes off one by one restyles on every
  body class change, which pages do while scrolling); closed shadow roots, `about:srcdoc` and
  `about:blank` frames, non-CORS pictures (out of a user script's reach).

## Device pass (owner)

On the Duo unless noted. Each is a look, a feel or a number the simulator cannot give.

- **Panes and the side pane (B4):** the split's dim on the Duo's panel, by day and at night
  (`FixedChoices.paneUnfocusedDim` 0.10, `paneUnfocusedDimDark` 0.14: enough to tell, never
  harder to read), and its 0.15 s move on a tap; the gutter behind the top bar over a page with a
  colored header (it takes the page's background, not the header's color); book pose with the
  side pane open: the pane's paper across the fold, its hairline at the page's edge, its controls
  clear of the crease; dragging a tab from the strip onto the pages with a finger (the lift, the
  wash over the pane it would take, the drop) and the same drag ending back on the strip; the
  side pane's header while the divider moves at 120 Hz (the picker lays out each frame: no
  hitch); a phone on its side: the page's own background beside the camera, a fixed header and a
  full-bleed page (`viewport-fit=cover`) at the edges.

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
- **Profiles:** a split showing two profiles (favorites and suggestions follow the focused pane).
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

## Split tab entry (2026-11-29, docs/research/split-tab-entry.md)

- A parked split reopened from a closed batch (Close All Tabs, a closed window) comes back with
  its left half focused, not the half that had the focus: the batch records the window's focus,
  not each split's.
- The switcher shows a split as two neighbouring cards. One card would need a composed thumbnail
  and a zoom into two panes.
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
