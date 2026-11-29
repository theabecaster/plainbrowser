# Polish backlog

Findings left after a feature's review rounds (docs/workflow.md), and known gaps to pick up later.

Triaged 2026-11-28 against dev (fc519cd6): items already fixed or made obsolete were removed. What
is left is in three groups. **Open** items are grouped into buckets B1–B6. No two buckets share a
file, so each bucket can run in its own worktree and merge cleanly. **Wait** items fall in an area
an active lane owns right now; pick them up when that lane lands. **Device pass** items can only be
judged on the owner's Duo.

Active lanes (their files are off limits to the buckets): private mode entry and exit and the
strip/sidebar Private | Tabs switch (`TabStripViewController`, `SideTabsViewController`,
`EmptyTabView`, `GalleryChrome`); Page Appearance (`DarkPages*`, `PageAppearance*`); the tab
switcher's open and close motion and gallery timing (`TabGalleryViewController`,
`TabGalleryTransition`, `TabCardView`, `BrowserViewController+Gallery`, `Motion.swift`, the
gallery's `FixedChoices`); the tab strip collapse in the top band (`TopChrome`, `TopBand`,
`BrowserViewController+TopBar`).

New items go at the end of the matching bucket, or under "New" if no bucket owns their files.

## Open

### B1: Shell values, signposts and gestures

Owns `BrowserCore/FixedChoices.swift` (every other bucket asks B1 for a new value), `PerfSignposts/Signposts.swift`,
and in ShellUI `ChromeModel`, `ChromeScrim`, `ProgressBar`, `TabsMenuTip`, `TabSwipe`,
`OpenerEdgeSwipe`, `BrowserViewController+Tab`, `BrowserViewController+Tabs`, `SearchSheet`,
`BrowserViewController+SearchSheet`, `DuoLayout`, `AddressPill`, `ButtonBar`; also
`FeatureUI/Downloads.swift`, `WebEngine/LinkMenuRules.swift`, `WebEngine/PageExport.swift`.

- [B1] **Shell constants.** Move the pull-to-refresh threshold (80), the collapse distance and the
  compact pill scale (0.75) from `ChromeModel` to `FixedChoices`, with reasons. Verify:
  ShellUITests' ChromeModel and pull-to-refresh tests.
- [B1] **Snap and glass values.** The snap's clear velocity (0.2 pt/ms), speed cap (8 progress/s)
  and the glass merge spacing (4 pt) in `ChromeModel`: move the product decisions to
  `FixedChoices`. Verify: ShellUITests' settle and snap tests.
- [B1] **Tuning values outside FixedChoices.** The glow's size and opacity (`ChromeScrim`), the
  progress creep (`ProgressBar`) and the link preview's sizing (`LinkMenuRules`): move the
  product decisions to `FixedChoices`. Verify: ShellUITests, LinkMenuRulesTests.
- [B1] **Tip, bump and edge-swipe values.** The tabs tip's trigger (2 opens) and display count
  (`TabsMenuTip`), the bump's travel (`TabSwipe`, 24) and the edge swipe's commit (`OpenerEdgeSwipe`,
  a third of the width or 600 pt/s) go to `FixedChoices`. Verify: BrowserCoreTests, GestureTests.
- [B1] **Find poll and favorites fade.** The find bar's close check (0.25 s,
  `BrowserViewController+Tab`) and the favorites strip's edge fade (28 pt, `SearchSheet`) go to
  `FixedChoices`. (The held page's 12 pt overshoot waits: gallery lane.) Verify: PageFeatureTests
  Find, SearchSheetTests.
- [B1] **Pill margin in book pose.** Shifted off the crease, the pill keeps the 12 pt margin of a
  phone-width lane. Give the crease side a wider margin (`DuoLayout`, value in `FixedChoices`).
  Verify: a new DuoLayoutTests book-pose case.
- [B1] **Share in Downloads has no signpost.** `ShareLink` gives no hook: use a button that emits
  the share signpost and presents the share sheet. Verify: the event in a trace; Downloads UI test.
- [B1] **Signposts: a reused empty tab and the tabs tip.** New Tab reusing an empty tab emits no
  `tab.open` (`BrowserViewController+Tabs`); the tip's display and retirement emit none. Add the
  events. Verify: NewTabTests reuse path, events in a trace.
- [B1] **Save as PDF on very long pages.** The long-page cue shows only after the page count is
  known, so the layout wait (about 0.4 s for 121 pages) shows nothing. Show the cue after a
  ~150 ms delay (`PageExport`, delay in `FixedChoices`). Verify: PageExportTests on a 121-page
  fixture.
- [B1] **Download Linked File wraps** in the link menu beside a preview. Shorten to "Download
  File" (`LinkMenuRules`). Verify: LinkMenuRulesTests, CompletenessTests, link preview capture.
- [B1] **Spin the mark with the keyboard up.** The clear search sheet takes the touches over the
  mark, so a tap there closes search. Pass hits inside the mark's frame through to it; other taps
  still close. Verify: NewTabTests UI test (drag on the mark spins it, search stays open).
- [B1] **Back to the opener by the edge swipe** still slides the page over paper, then switches.
  Put the opener's live view under the page when the swipe begins, as the Back button does
  (`OpenerEdgeSwipe`, `BrowserViewController+Tab`). Verify: GestureCaptureTests mid-swipe frame,
  GestureTests. (Motion work: Fable.)
- [B1] **A long host on a bar swipe beside Reload** can land a few points to the side when the swipe
  commits. Lay the incoming label out with the resting label's frame (`AddressPill`). Verify: a new
  PillReloadTests case.
- [B1] **The bar buttons' long-press menus lift a blurred backing** ("+" and Tabs). Give the menu
  a targeted preview of the button's own glass shape so `ChromeScrim` is not lifted (`ButtonBar`).
  Verify: a capture of the "+" long press over body text; the look on the Duo.

### B2: Engine

Owns in WebEngine `WebViewPool.swift`, `UserScripts`, `LinkMenu`, `TabWebViewHandler`,
`AccessRequestWatch`, `PageFind`; in ShellUI `ReaderPresenter`, `BrowserViewController+EngineHost`,
`PageStateView`; `PlainUITests/TestServer.swift`, `PlainUITests/SystemAccessTests.swift`, WebEngineTests.

- [B2] **Visits on pushState and reloads.** History records a visit only when loading ends, so a
  `pushState` never records. Report a visit from the URL observer on a same-document change with a
  new back-forward item; a reload adds none. Verify: a new WebEngineTests case.
- [B2] **Iframe images in the link menu.** The pressed-image lookup reads the main frame only, so
  an image inside an iframe gets no Save Image / Copy Image. Post the image source from subframes
  and use it in `LinkMenu`. Verify: a link-menu UI test on an iframe fixture (new test file, not
  PageFeatureTests).
- [B2] **Synthetic presses.** The press listeners accept untrusted `pointerdown` events, so a page
  can hide its own image items. Require `event.isTrusted` unless a test launch argument says
  otherwise. Verify: link-menu UI tests with the flag; a script-source unit test.
- [B2] **Reader web view ownership.** Two `ReaderPresenter`s now hold an auxiliary web view (the
  page and the side pane), which was the trigger. Give the pool one auxiliary slot per pane that
  holds and releases the view. Keep `ReaderPresenter`'s API so `SidePane.swift` (B4) needs no edit.
  Verify: a pool slot-release unit test; EngineTests reader open and back.
- [B2] **Find's first result can start with a heading number** ("…3 Papermaking"). Trim leading
  list and heading numbers from the context (`PageFind`). Verify: a new PageFind unit test.
- [B2] **Frames already loaded** when a feature goes off are watched from their next load only.
  Record each slot's subframes and run the watch source in each. Verify: a new SystemAccessTests
  case (iframe loaded, feature off, iframe asks).
- [B2] **Screen Time per-website limits.** `STWebpageController` per web view slot would apply
  parents' website limits and cover a blocked page as Safari does. Large: it sits over every web
  view, so it needs the device perf gate. Do it last in the bucket. Verify: perf gate; a Screen
  Time limit on the Duo.

### B3: Translate and reader

Owns `Reader/*` (including `reader.css`), WebEngine `PageTranslation`, `WebViewPool+Translation`,
`WebViewPool+ContentMode`, `ContentModeRules`; ShellUI `PageTranslators`,
`BrowserViewController+PageFeatures`, `PageSheet`; ReaderTests, TranslationTests,
`PlainUITests/PageFeatureTests.swift`. A state-rules change (§4) goes to the lead with the hand-back
(B5 owns docs/state-rules.md).

- [B3] **Reader kicker and deck.** Opening blocks some sites put before the article (Ars'
  "Biz & IT —" kicker and bold deck) read as two extra headings. Tag them `.eyebrow`/`.dek` during
  extraction and style them. Verify: ReaderExtractorTests on the Ars fixture.
- [B3] **Reader latest-show race.** No test where an older `ReaderSchemeHandler.show` finishes after
  a newer one. Add one (a delay seam in the handler if needed). Verify: the new ReaderRendererTests
  case.
- [B3] **Reader and Reduce Transparency.** WebKit has no `prefers-reduced-transparency`, so the
  reader keeps its texture. Set a root class from the setting and update it on change while the
  reader is open. Verify: a ReaderRendererTests case; a reader capture with Reduce Transparency.
- [B3] **Reader in the side pane at 250 pt.** Infobox tables look clipped; the publisher line,
  large title and rule fill the first screen. Add a narrow-width reader style. Verify: SidePaneTests
  reader capture on the inner screen.
- [B3] **Reader line length at Full Width.** About 95 characters a line across the inner screen.
  Cap the measure near 70 characters. Verify: the pane reader capture at Full Width; phone reader
  unchanged.
- [B3] **Translate: sentence context across links.** Each text node is translated alone. Translate
  a block as one `AttributedString` with a run per node and map the runs back. Verify: a
  TranslationTests split-sentence case; the Duo.
- [B3] **Translate: frames and shadow roots.** Only the main document is translated. Walk open
  shadow roots and same-origin frames. Verify: TranslationTests fixtures.
- [B3] **Translate: attributes.** `placeholder`, `title`, `alt`, `aria-label` and button values
  stay in the original language. Translate them and restore them on Show Original. Verify: a
  TranslationTests case.
- [B3] **Translate: the reader.** Translate Page is hidden under the reader. Run the translator in
  the reader's web view and offer it there. Verify: a PageFeatureTests case with the reader open.
- [B3] **Translate tile loses its language pair.** The captioned tile drops "French to English"
  (state rules §4 asks for it). Show the pair as a second caption line. Verify: PageFeatureTests;
  the page sheet on the Duo outer screen.

### B4: Duo panes and side pane

Owns ShellUI `PanesController`, `BrowserViewController+Panes`, `BrowserViewController.swift`,
`SidePane`, `BrowserViewController+SidePane`, `SidePaneDivider`,
`BrowserViewController+SidePaneDivider`; `FeatureUI/HistoryView.swift`; `TabGalleryUI/TabDrag.swift`;
`PlainUITests/DuoTests`, `SidePaneTests`, `SidePaneDividerTests`, `IPadSplitTests`. Not `DuoLayout`
(B1).

- [B4] **Split divider** runs up behind the top bar. Stop it under the bar. Verify: duo-inner split
  capture.
- [B4] **Split focus ring** reads as a strong box. Try 1 pt at about half the accent. Verify:
  duo-inner split captures, light and dark; design review.
- [B4] **Integration coverage.** Unit tests cover the inset values only. Add UI checks for the
  hidden edge effects and the split's other pane insets (a debug probe). Verify: a new DuoTests case.
- [B4] **History and Find search fields differ** in height and fill inside the pane. Make them one
  style. Verify: SidePaneTests capture.
- [B4] **History in the side pane: "Clear…"** sits tight against the trailing edge. Match the
  pane's card margin. Verify: the pane History capture on the inner screen and iPad.
- [B4] **Book pose gutter.** The 40 pt fold gap between the page and the pane reads as a blank
  column. Let the pane's paper run to the page's edge with its controls off the fold. Verify:
  `scripts/duo-fold.sh` book pose capture; the look on the Duo.
- [B4] **Landscape side bars.** In compact height the page is pillarboxed with paper bars beside
  the safe area. Let the web view run edge to edge with horizontal obscured insets. Verify: the
  landscape iPhone matrix row.
- [B4] **Drop a tab on the other pane to split** (plan, side tabs). Add a drop target on the page
  area that opens the dragged tab (`TabDrag`) in the other pane. Verify: a new IPadSplitTests case.
- [B4] **Frozen header during a divider move.** While the pane widens the picker keeps its old
  size; while it narrows, expand and close slide off the edge. Keep the trailing controls in view
  and grow the picker with the settle. Verify: SidePaneDividerTests; a recording. (Fable.)
- [B4] **Portrait header spacing.** At Narrow in inner portrait the picker is packed tight with a
  wide gap before expand and close. Verify: iPad portrait capture at Narrow.

### B5: Blocking, privacy, permissions and widgets

Owns `ContentBlocking/*`, `tools/blocklists`, `tools/autoconsent`, `BrowserCore/ControlRules.swift`,
`BrowserCore/SystemAccess.swift`, `ShellUI/BrowserSession.swift`, `ShellUI/FeatureSheets.swift`,
`ShellUI/SiteStores.swift`, `Storage/SiteSettings.swift`, `PlainShared/SharedFavorites.swift`,
`SystemSync/SystemSync.swift`, `WidgetUI/*`, `PlainWidgets/*`, `Plain/Info.plist`,
`scripts/testflight.sh`, docs/state-rules.md, docs/workflow.md, docs/privacy.md,
docs/research/permissions-states.md.

- [B5] **Blocking per site in private tabs.** Hidden because the allow-list is saved to disk. Add a
  memory-only private allow-list (as cookie banners have) and show the toggle; the toggle reads
  `ControlRules`, so `BrowserViewController+Tab` (B1) should not need an edit. Update state rules.
  Verify: ContentBlockingTests (not persisted); StateRulesTests.
- [B5] **Cookie list in its own compiled list.** Turning cookie banner blocking off for a site
  stops the answering, but the EasyList Cookie List's hiding stays with the blocking switch. Compile
  it as its own rule list and leave it out where cookie banner blocking is off. Verify: a
  ContentBlockingTests case.
- [B5] **Cookie banners: rules updates.** autoconsent ships rule fixes almost daily. Add a version
  check or bump to the TestFlight flow and the land step in docs/workflow.md. Verify: a dry run warns
  on a stale autoconsent.
- [B5] **"Not Allowed" in Site Settings** reads without its scope. Use "Not Allowed on This Site"
  if it fits without wrapping. Verify: a label test; Site Settings capture on the outer screen and
  the SE.
- [B5] **Clear History and Data keeps site permissions** (docs/privacy.md says site settings go
  with it). Clear site settings in Storage and reset the in-memory site stores. Verify: a new
  SiteSettings clear test.
- [B5] **Local network.** No `NSLocalNetworkUsageDescription` yet. Add it; then check on the device
  whether a LAN load asks and what a denial fails with, and record it in permissions-states.md.
- [B5] **Site icons in the widget.** Favorites have icons above the keyboard but monograms in the
  widget, and a favorite never visited keeps its letter. Write the icon into the shared favorites
  and fetch it when a favorite is saved. Verify: a SharedFavorites round-trip test; widget capture.

### B6: Intro, the mark, scripts and UI tests

Owns `FeatureUI/Intro/*`, `TabGalleryUI/MarkView.swift`, a new DesignSystem mark file,
`DesignSystem/Palette.swift`, docs/ui-reference.md, `scripts/lib/check-isolation.zsh`;
`PlainUITests/CaptureTests`, `IntroTests`, `SystemTests`, `IPadCaptureTests`, `FocusCaptureTests`.

- [B6] **CaptureTests close menus with a tap near the top**, which lands on the address bar on the
  Duo's inner screen: `testCaptureStateRules` (lines ~411, 449, 464) and `testCapturePolish`
  (~606). Use `app.tapOutsideOverlay()`. Verify: both tests on the Duo inner simulator and an
  iPhone.
- [B6] **Reader captures.** Add reader captures at an accessibility text size and on the Duo outer
  screen. Verify: matrix quick reader screens.
- [B6] **The focus rim.** The field's mint-to-blue rim reads as a second accent. Record it as a
  brand exception in docs/ui-reference.md, or make it accent only. Verify: FocusCaptureTests.
- [B6] **Splash-skip UI test proves little.** Add a Debug argument that holds the splash until a
  tap; `testTapSkipsTheSplash` uses it. Verify: the test fails with the tap handler removed.
- [B6] **Icon step on tall screens.** The 2 x 2 grid leaves a large empty middle on an iPhone 17.
  Lower or enlarge the grid there; keep the Duo's arrangement. Verify: IntroTests capture, iPhone 17
  and Duo outer.
- [B6] **The intro's vertical gaps on regular windows.** The picture, headline and Next sit far
  apart on iPad. Cap the content height there; keep the compact layout. Verify: IPadCaptureTests
  intro capture.
- [B6] **Duo cluttered demo.** The cookie wall covers most of the photo on the outer screen. A
  shorter wall or smaller masthead in compact height. Verify: IntroTests blocking step, Duo outer.
- [B6] **Two Stem mark views.** The intro's `StemMarkView` and the start screen's `MarkView` were
  built in parallel. Move one shared mark (geometry from `Brand/tools/gen_icon.py`) to DesignSystem
  and use it in both. Do not touch `EmptyTabView`. Verify: SplashTests; intro and start screen
  captures unchanged. (Opus.)
- [B6] **Cold-launch command sequences.** Show Tabs then another command during restore has no UI
  test. Add one: the later command wins. Verify: the new SystemTests case.
- [B6] **Isolation check limits.** The guard check skips `//` lines but not `/* … */` comments, and
  the App Shortcuts check uses a three-line window. Strip block comments and match the closure.
  Verify: the script on a fixture.
- [B6] **Side pane in portrait: the pill's short "Not Secure"** is not captured. Add an http page
  with the side pane in portrait (`-PlainSidePane`) to IPadCaptureTests.

### Page appearance, both ways (2026-11-28) — bucket B7 (unassigned)

- **Shadows through RGB-channel variables keep their opacity toward light.** `--rgb: 0 0 0;
  box-shadow: 0 2px 8px rgb(var(--rgb) / .8)` is not softened (the channels' twin can't carry
  an alpha); plain colors and color variables are. Fix at the enclosing color expression.
- **Dark direction: white text on a mid-tone button is "fixed" to dark.** A site's white label on
  #2973FF (4.2:1) fails the 4.5 target and is pushed dark (TestServer `/light-site`'s header).
  Toward light the site's own pair on a surface it made stands (`asMade`); the same rule would
  fix this, left out here to keep Dark as it was.
- **A converted single-page app that had no background of its own** keeps the default ground
  past its edges when a later view adds one.
- **The suggestion card's saturated glass and the pill's halo over dark pages** (design review):
  chrome, not this lane's.
- **The gallery check counts hidden pictures of the same size** (code review 8). Two pictures
  over the check points are a gallery when a third of their size follows; the scan of
  `document.images` doesn't skip one that is `visibility:hidden` or faded out, so an article that
  opens on two illustrations and hides a third of the same size stays dark under Light. Fails
  safe (the page as made). Check `checkVisibility` before counting.
- **The gallery and article fixtures run at one pane size** (code review 5): 390 x 780 in the
  engine tests, in viewport units. The device rows cover the screens through the UI tests' pages
  only; a wide and an iPad pane for `/dark-large-gallery`, `/dark-captioned-gallery` and
  `/dark-illustrated` would pin the rule there.
- **An article with three or more pictures of one size, two of them filling the first screen**
  reads as a gallery and stays dark under Light. Rare, and safe; prose against pictures was
  tried and dropped (captions and footers are paragraphs too).
- **Capture test on the iPad Pro simulator:** a run's first launch there takes a minute to go
  idle, and the suggestion card can be gone before the capture test looks, so that shot is
  taken only when the card is up. The suggestion's own tests pass there.

## Wait (active lanes)

- [WAIT gallery] **Decided gallery values outside FixedChoices.** `TabGalleryChoices` (Reopen toast
  4 s, 64 MB preview cache, 180 pt minimum card) and `TabGalleryMetrics.gridAspect` (0.55–1.1).
- [WAIT gallery] **Drop the gallery snapshot at the visual settle.** `gallery.show` ends within
  0.5 pt of the card, but the snapshot and transition run to the spring's tail.
- [WAIT gallery] **Context menu on a partly hidden card** lifts its preview over the next card.
  Scroll the card into view before the menu lifts.
- [WAIT gallery] **Duo outer: the camera bubble overlaps the cascade card** right of the focus.
  Feed `reservedRegions(kind: .occlusion)` into the gallery's top inset.
- [WAIT gallery] **Grid pages give no hint of the next page** on the inner screen. Page dots in
  the gallery bar, or a narrow peek.
- [WAIT gallery] **Signposts: reorder lift and cancel, VoiceOver page scrolls.**
- [WAIT gallery] **A new tab's zoom** grows the card picture, then the start screen appears. Grow
  the mark instead.
- [WAIT gallery] **Unused motion values.** Drop `Motion.throwClose` and `throwCloseTiming`.
- [WAIT gallery] **A new tab's card after an appearance change** keeps a stale paper until
  configured again. Re-run the placeholder on the window scene's style change (`TabCardView`).
- [WAIT gallery] **A sparse gallery on a 13-inch screen.** Center a bounded grid with larger cards.
- [WAIT gallery] **Another profile's archive from the switcher.** Count each profile's archive and
  present the shown one's (`BrowserViewController+Gallery`).
- [WAIT gallery] **Appearance crossfade** (0.3 s, `AppAppearance`): move to `Motion`.
- [WAIT gallery] **Polish lane's overshoot.** The held page's 12 pt top overshoot
  (`TabGalleryTransition`) to `Motion`.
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
- [WAIT appearance] **Dark pages engine limits.** Anonymous `@layer` twins, in-place CSSOM edits,
  one late large sheet, border shorthands from one variable, grey-`fill` SVG outlines, theme class
  on a large subtree, closed shadow roots, `about:srcdoc`/`about:blank` frames, non-CORS pictures,
  a logo whose `src` changes after judging.

## Device pass (owner)

On the Duo unless noted. Each is a look, a feel or a number the simulator cannot give.

- **Gestures:** the edge swipe back and forward; the bar swipe at 120 Hz with a live neighbour, on
  a page still loading; the swipe-up gallery with the vertical bar; the swipe-up and close numbers
  (40% card size, 30% or 600 pt/s commit, cascade curve); the "+" tap and untouched return, both
  screens; the edge swipe against WebKit's swipe forward.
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
  side.
- **Look:** the hard edge and pill/bar glass merge mid-collapse; text in the 6 pt gap under the
  glass; the system's soft top edge on phones (not a band); the status items over a red header
  during motion (no flash); the collapse and reveal over a fixed header; the expanded sidebar's
  shadow edge, light and dark; private tint in dark mode; dark supporting text at 76 % paper at
  night; a blank frame when a tab moves between panes.
- **Page features:** long-press menus and the live preview on real links and images; the find bar
  above the keyboard with the bottom pill; PiP and fullscreen with a real video; `<input
  type=file>` and `capture` pickers; location and camera prompts; Translate's download sheet,
  `.lowLatency` quality and timings; HTTPS-first on a `.local` or intranet name; WebKit removing a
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
- The New Tab card's entrance and fade items were dropped with the card (removed 2026-11-27).

## Paper texture (2026-11-26)

- **Reader and Reduce Transparency.** The app's Paper surfaces go flat under Reduce Transparency,
  but WebKit has no `prefers-reduced-transparency`, so the reader page keeps its texture. Bridge the
  setting into the reader (a class on the root, or a flat stylesheet), including changes while it
  is open. (Code review, round 1.)
- **Duo start screen wash.** The start screen's bottom wash (`EmptyTabView`'s glow) ends at the
  start screen's edge, so on the Duo it stops in a hard vertical line at the vertical bar's lane.
  Pre-existing; extend the wash under the lane or fade it out before the edge. (Design review,
  round 1.)
- **Render-pass check on the device.** The simulator test checks the layer gets a pattern color
  with no contents, mask, shadow or rasterizing. Confirm no offscreen pass with Instruments' Core
  Animation instrument on the Duo during the device perf gate.

## Polish lane (2026-11-26)

- **Fixed values outside FixedChoices.** The find bar's close check (every 0.25 s,
  `BrowserViewController+Tab.swift`), the favorites strip's edge fade (28 pt, `SearchSheet.swift`)
  and the held page's top overshoot (12 pt, `TabGalleryTransition.swift`) live in their files;
  move them to `FixedChoices` or `Motion` when those files are free of other lanes' edits. (Code
  review, round 1.)
- **Thumbnail memory on the device.** Thumbnails are now 3x at card width (about 5 MB decoded
  each, 40 MB cache). Check memory with many tabs on the Duo and lower the cache if it pushes the
  app toward a memory warning.

## Sheets on paper (2026-11-26)

- **Supporting text in dark.** Raised to 76 % paper (90 % with Increase Contrast) and readable,
  but the reviewer still finds footers, addresses and times subdued at night. Check on the Duo
  before going higher, which flattens the hierarchy. (Design review, round 2.)

## v0.2 page features: translate, print and PDF, cookie banners (2026-11-27)

- **Translate: sentence context across links.** Each text node is translated alone, so a sentence
  split by a link or bold run loses context. Try `TranslationSession.translate(_: AttributedString)`
  (iOS 26.4) with one run per text node, and map the runs back.
- **Translate: frames and shadow roots.** Only the main frame's document is translated; open
  shadow roots and same-origin frames could follow (Firefox translates each frame on its own).
- **Translate: attributes.** `placeholder`, `title`, `alt`, `aria-label` and button values stay in
  the original language (VoiceOver reads `aria-label`).
- **Translate: the reader.** Translate Page is hidden under the reader; translating the article
  view itself would be the better answer for a foreign article.
- **Translate on the device.** The framework doesn't run in the simulator: the real download sheet,
  `.lowLatency` quality and timings need a check on the Duo.
- **Save as PDF on very long pages.** The first page waits for the page's process to lay out the
  whole document (about 0.4 s for 121 pages on the simulator). Show a small progress cue past
  ~150 ms, or build the pages from `createPDF` off the main thread.
- **Cookie list in its own compiled list.** "Turn Off Cookie Banner Blocking" stops the answering
  but the EasyList Cookie List's hiding stays with the blocking switch. Split the cookie list out
  in tools/blocklists so one switch shows a site's banner as the site made it.
- **Cookie banners: rules updates.** autoconsent ships rule fixes almost daily; bump
  `tools/autoconsent` each release (no remote config).
- **Cookie switch wording.** Design review suggests "Cookie Banner Blocking" with a checkmark
  instead of "Turn Off / On …"; it follows the blocking switch's wording today. Change both
  together if at all.
- **Zoom row's 100%.** Design review: the current value reads as disabled; use secondary text.

## Duo inner screen top bar (2026-11-27)

- **Check on the device.** Built while the Mac was locked: captured in the simulator's resizable
  window, which has no fold and no vertical bar. On the Duo: the vertical bar really goes away on
  unfold and comes back on fold; the status bar's height; where the inner camera's occlusion sits
  against the row; book pose with the bar on the focused pane's side; the unfold motion (pill from
  the bottom to the top).
- **Edit in place at the top?** The pill still rises above the keyboard to edit, a long move from
  the top bar. Safari on iPad edits in place with suggestions under the field.
- **Strip in the row.** With the strip the chrome is 17% of the landscape screen at rest. A Safari
  compact-style row (tabs beside the address) would bring it near 11%, at the cost of short titles.
- **Split divider** runs up behind the top bar; it could stop under the bar.
- **Split focus ring** reads as a strong box around the page (design review, round 2); a lighter
  ring or a tint on the bar's address could mark focus more quietly.
- **Strip overflow cue.** With many tabs the fade at the strip's edge is the only sign of more
  tabs; a count or a scroll position hint may help (design review, round 2).
- **Existing installs keep Left.** Above is the new default, but a stored Tab Layout is kept;
  the owner's Duo may need Settings > Tab Layout > Above once.

## Follow-ups: reveal inset, page menu, cookie probe, History search (2026-11-27)

- **Translate Page in the captioned row** loses its visible "French to English" subtitle (VoiceOver
  reads it); "Translating…" no longer shows in the row either.
- **Top bar reveal on the inner screen.** Same `PageInsetState` path as the bottom bar, unit-tested,
  but not frame-checked: the fold can't be set from the command line and XCUITest can't drive the
  simulator's resizable window. Check a fixed page header against the top bar on the Duo.
- **Sheet bar hides on the Duo's outer screen.** Scrolled far down, History's title, Clear and Done
  leave the screen there (iOS 27; the same with the old bottom search field, before this change).
  `.toolbarVisibility(.visible, for: .navigationBar)` doesn't keep it. Swipe down still closes the
  sheet and scrolling back up brings the bar. Design review called it blocking; check on the device
  whether the vertical bar is meant to take the items there.
- **Footer step at a reveal.** A fixed page footer now moves up in the frame the bar starts back
  (one motion with the bar, not after it), but in one step: WebKit doesn't animate an inset change,
  and changing it per frame would relayout the page during the spring (engine rule 4).

## System integration (v0.2b, 2026-11-27)

- **Small widget hierarchy.** The dawn window still outweighs the Search field; try a shorter
  window (about 55% of the height) once seen on the device and in StandBy. (Design review, round 2.)
- **Tinted, clear and StandBy.** The `.accented` outline drawing and StandBy (background removed)
  are built but not captured; check them on the device. Lock Screen accessories were rendered
  without the system's accessory background; check spacing there. (Design review, round 2.)
- **Shortcuts app capture.** iOS 27's new-shortcut screen opens on "describe a shortcut", which
  the capture test can't drive, so Plain's actions in the Shortcuts editor are unverified by
  screenshot (the App Intents metadata lists all seven intents and six App Shortcuts, and
  PlainTests performs each). Check once by hand.
- **Spotlight App Shortcut tiles.** Spotlight on the simulator showed the favorite but not Plain's
  App Shortcut tiles; check on the device after a day of use.
- **Cold-launch command sequences.** Show Tabs then another command during restore is handled
  (the later one cancels the wait) but has no UI test; add one if it ever regresses.
- **Site icons in the widget.** Favorites are monograms in the widget and above the keyboard; if
  favorites ever get site icons, do both together. (Design review, round 1.)
- **Isolation check limits** (landing review, round 2). The guard check ignores `//` lines but not
  `/* … */` comments, and an App Shortcuts update counts as inside `SystemSync.live`'s closure by
  being within three lines of it, not by parsing. Both are safe today; tighten if the files grow.
- **Widget captures on a device.** The widget extension is started by the system without the
  app's isolation arguments, so it reads the installed app's real App Group. That is why
  `SystemCaptureTests` runs on simulators only; a device capture would need a throwaway install.
## Duo inner: no band at the top (2026-11-27)

- **Header fill at rest.** Done: the page's top inset never follows the bar (docs/decisions.md,
  "The page's top inset never follows the bar").
- **Portrait strip, three tabs.** The selected tab ends tight against the strip's "+" and its
  close button looks clipped where the strip stops beside the status corner (design review,
  round 1). Done: the strip no longer stops beside the corner; it runs under the status items to
  the screen's margin (docs/decisions.md, "Duo inner screen: the strip runs under the status
  items, the buttons sit beside them").
- **Integration coverage.** Unit tests cover the inset values only; add UI checks for the hidden
  edge effects and the split's other pane insets (code review, round 1).

## Polish lane 2: dark pages, page menu, cookie banners (2026-11-27)

- **Dark pages limits.** Closed shadow roots, `about:srcdoc` and `about:blank` frames (no user
  script reaches them) and pictures from another origin that doesn't allow CORS stay as made. A
  logo whose picture changes `src` after it was judged keeps the first verdict.
- **Logo reads on the device.** Each picture read is one idle-time draw of a 64 px copy;
  simulator numbers were taken with the Mac's load average at 200-900. Check `logoMs` in
  `DarkPagesTests/blackAndWhiteLogosAreInverted` on the Duo.
- **Page menu with a download this session.** Still open, left to the address-focus lane's
  Arc-style menu redesign (lead's call, 2026-11-27): on the Duo's outer screen a Downloads row on
  top of a readerable foreign page with a closed tab puts the last row about 45 pt past the
  menu's edge. Tried and measured here, then reverted: Downloads as a third tile in the tabs row
  ("Private Tab", "Reopen Tab", "Downloads") fits with no scroll.
- **Zoom row's 100%** still reads as disabled: a `UIAction` title can't be drawn in secondary
  text, and an enabled 100% would be a button that does nothing.


## Profiles (v0.2, 2026-11-27)

- **Another profile's archive from the switcher.** Archived Tabs shows the window's profile's
  archive, so it is offered only on that profile's list; a profile whose tabs were all archived
  needs a tab opened there first. Count each profile's archive and present the shown one's.
- **A split showing two profiles records each visit in its own profile**, but the favorites and
  suggestions follow the focused pane. Check on the Duo that this reads as expected.
- **Device checks:** that WebKit removes a deleted profile's store on the first try with real
  pages, and the cost of a second profile's first web view (its store's Networking session).

## The page's top inset never follows the bar (2026-11-27)

- **Smooth scroll to the very top.** A page's animated `scrollTo({top: 0, behavior: "smooth"})`
  ends at WebKit's top (offset 0) and then steps 72.5 pt down to rest under the bar. Rare; if it
  shows, ease the last step instead of setting it.
- **Status bar over the page on phones.** The system's soft top edge effect is back there for
  the clock's legibility (Safari's look); check on the device that it doesn't read as a band.
- **Fixed header behind the controls mid-page.** Revealed mid-page, the controls float over a
  site's fixed header (its buttons are reachable once the bar hides or at the page's top).
- **Gallery thumbnails** now include the status bar's strip of the page on phones (the inner
  screen already did, UX audit item 25).
- **Motion on the device.** The simulator's recorder dropped every in-between frame of the
  collapse under the machine's load (1.4 s gaps), so the strips show only rest states: the header
  moves with the page in each, and the inset no longer changes at all. Check the collapse and
  reveal over a fixed header on the Duo (design review, round 2).
- **Status items over a colored header.** On the inner screen the system's status items turn black
  over a red header at rest and while reading; check on the device that the switch doesn't flash
  during motion (design review, round 1).
## Side pane and windows (2026-11-27)

- **Find's first result can start with a heading number** ("…3 Papermaking"): context crosses
  into the table of contents' numbering. Trim leading list numbers from the context. (Design
  review, round 2.)
- **History and Find search fields differ** in height and fill inside the pane; make them one
  style. (Design review, round 2.)
- **Book pose gutter:** the 40 pt fold gap between the page and the pane reads as a blank column;
  try letting the pane's paper run to the page's edge with its controls kept off the fold.
  (Design review, round 2.)
- **Reader at 250 pt:** infobox tables scroll sideways (by design) and look clipped; the
  publisher line, large title and accent rule take much of the first screen in the pane. A
  narrower reader style for the pane. (Design review, round 1.)
- **Device checks:** two windows side by side in Split View, a fold with two windows, the edge
  swipe against WebKit's swipe forward, and the pane's header beside the real status corner.

## UX audit leftovers: shell and engine (2026-11-27)

- **Ground under the glass.** Now only under each glass shape (design review, two rounds), so a
  line of page text can show in the 6 pt gap between the pill and the bar. Check on the Duo.
- **Start screen captions.** "Regular Tab" (and "Private Tab") read lighter than their blue
  symbol; the design review asked for ink secondary (start screen, polish).
- **Landscape side bars.** In compact height the page is still pillarboxed with paper bars beside
  the safe area (audit item 12); that is the page area's inset (top/inner insets lane).
- **Back to the opener by the edge swipe** still slides the page over paper, then switches; the
  button now shows the opener underneath. Give the swipe the same live opener under the page.
- **Download Linked File wraps** in the link menu beside a preview (the system sizes the menu).
- **Fixed footer color under the bar.** WebKit fills the obscured strip under the bar with a
  fixed footer's color; the footer itself sits above the bar (design review read it as behind).
- **Tuning values outside FixedChoices.** The glow's size and opacity (`ChromeScrim`), the
  progress creep (`ProgressBar`) and the link preview's sizing (`LinkMenuRules`) live beside
  their code, like the other shell constants in `ChromeModel`; move any that count as product
  decisions to `FixedChoices` (code review, rounds 1 and 2).
- **Duo inner screen, by hand.** Checked on the resizable-window stand-in only (Device Hub
  could not be driven on the test Mac): the top bar's ground, a local page, the refused page. The
  link preview, Back to the opener and the empty sheets were checked on the outer screen, the
  iPhone 17e, 17 and 17 Pro Max. Check them unfolded on the Duo.
- **HTTPS-first wait.** Not reproduced for IP addresses on the simulator; check a `.local` or
  intranet name on the device to confirm WebKit no longer tries HTTPS there.

## Switched-off features (2026-11-27)

- **Screen Time per-website limits.** `STWebpageController` per tab would apply parents' website
  limits in Plain and cover a blocked page as Safari does. It sits over every web view, so it
  needs its own lane and the perf gate (docs/research/permissions-states.md, "Open").
- **Local network.** Whether a load of a LAN address asks iOS's local network permission, and
  what it fails with when denied, is unverified; no `NSLocalNetworkUsageDescription` yet.
- **"Not Allowed" in Site Settings** reads without its scope; the design review suggested "Not
  Allowed on This Site" if it fits the menu without wrapping.
- **Frames already loaded** when a feature goes off are watched from their next load only (the
  main document is watched at once).
- **Duo simulator tests:** its synthesized long press opens no link menu and Home doesn't
  background the app, so Save Image and the summary-ends test skip there.
- **Clear History and Data keeps site permissions** (docs/privacy.md says site settings are
  deleted with it); pre-existing, found while reading the code.
## Duo inner sidebar and site icons (2026-11-27)

- **The widgets still show letters:** the icon would have to be written into the shared
  favorites file. A favorite never visited since site icons shipped keeps its letter until it
  is visited; fetching icons for favorites at save time would close that.
- **Pinned tabs in the rail:** no control pins a tab yet; when one does, pinned tabs go first as
  tiles without a close button (Arc's top grid).
- **Drag a tab onto the other pane** to split (plan, section 6): the rows reorder within their
  list only.
- **Device checks:** the rail's first row against the real status corner with Right in landscape
  and both sides in portrait; the drawer over the bar in portrait; 120 Hz while scrolling 50
  tabs (Instruments, `favicon.decode` off the main thread); a fold and an unfold with the rail
  showing; icons after a relaunch without network.
- **Tab list tuning values beside their code** (code review, round 3): the strip's entrance
  offset and scale (`BrowserViewController+TopBar.stripAway`) and the plates' 0.5 pt hairline
  (`TabStripCell`, `SideTabCell`) are motion and drawing constants, like `ChromeScrim`'s; move
  any that become product decisions to `FixedChoices`.
- **The strip's width budget counts one gap per tab,** not per pair: 6 pt of extra glass before
  New Tab. Tighten if it reads as loose on the device.
- **Side pane open in portrait, the pill:** the short "Not Secure" form was not captured (no
  launch argument opens the side pane); check on the device or add a capture.
- **Tab strip, from design review round 2:** the tab on screen reads as outlined more than
  raised: try a more solid card or a soft shadow. The strip's glass over a saturated page (a
  purple one under private tabs) picks up a brassy tint: the chrome's glass, shared with the top
  bar (the inner-top lane's material). (Done since: the strip rests on whole tabs.)
- **UI tests on the inner screen are slow** (a minute per step while XCUITest waits for the app
  to idle): `DuoTests` took an hour on a loaded Mac. Find what keeps the app from idling there.
  Checked 2026-11-28 on dev (2f04c3cb) and on the iPad lane's tip (85a1c6b8): not reproduced.
  With the search sheet open on the Duo's inner screen (951 pt, regular width), an iPad mini
  (756 pt), the outer screen and an iPhone 17, each XCUITest action took 0.4 to 1.4 s, its wait
  for idle included (`SearchSheetIdleTests`, which fails past 15 s). A probe in the app saw no
  layout passes, about one run loop wakeup a second, no animation of Plain's own (only the
  caret's blink and Liquid Glass's match animations, the same set on every screen, never
  re-added) and 0.3 to 1.5% CPU with the sheet open. In the lanes' logs each 60 s wait follows
  XCUITest's "Ignoring failure to get hierarchy for remote element ... kAXErrorServerNotFound";
  a hypothesis, not shown: the wait is XCUITest losing its accessibility link to a process,
  not motion in the app. If the waits come back, read the step before them in the log first.

## New Tab in the bar (2026-11-28)

- **The bar buttons' long-press menus lift a blurred backing** (the "+" and Tabs): over body text
  the lifted capsule's backing reads muddy (Codex design review). It is UIKit's button-menu lift;
  check whether `ChromeScrim` under the glass is carried into the preview and, if so, keep it to
  the preview's own shape.
- **Motion on the device:** the "+" tap and the untouched return were checked in simulator
  recordings; check them on the Duo, both screens.
- **Private tabs: lock and auto-close.** Safari and Chrome can lock private tabs behind Face ID;
  Firefox closes them when you leave the app. Both would be a setting or a behaviour change;
  revisit if the owner asks (docs/research/private-mode.md).
- **Private search sheet.** In light mode the focused field of a private tab sits on the warm
  paper sheet; a private tint for the sheet would carry the mode into that state (design review,
  private mode lane). The sheet is the search-bar lane's; do it with them.
- **Private, Duo inner: the tab strip stays paper under the violet top bar;** a matching private
  treatment would read as one context (design review round 2). The strip is the Duo top-bar
  lane's.
## iPad (2026-11-28)

From the iPad design review (Codex, round 1), on iPad captures; each also applies to the Duo's
inner screen, whose design the iPad inherits, so it belongs to the lane that owns the piece:
- **Strip tabs truncate early on wide windows:** "Plain Long Read" reads "Plain Lo…" with most
  of a 1376 pt strip empty. Tabs could grow to show useful titles (strip lane).
- **A sparse gallery on a 13-inch screen:** two small cards top-left, far from the centered bar.
  A centered, bounded grid with larger cards would read as intentional (gallery).
- **The intro's vertical gaps on regular windows:** the picture, the headline and Next sit far
  apart on an iPad; tighten the composition there, keep the compact one (intro).
- **History in the side pane:** "Clear…" sits tight against the trailing edge beside Search
  (side pane).
- **The page sheet hides Forward until there is a page to go forward to** (ControlRules), which
  the reviewer read as missing; the state rules decide it, not the iPad.
- **Window rows' first launch:** a restored full-screen scene ignores `-PlainWindowSize` until
  it relaunches (the UI test relaunches it, `IsolatedApplication.holdMatrixWindow`).


## The side pane's divider (2026-11-28)

- **Frozen header during a move.** The pane moves as a card with its header frozen, so while it
  widens the picker keeps its old size and while it narrows the expand and close buttons slide
  off the edge; at the rest the picker grows to its width in one step. Design review 1: keep the
  trailing controls in view (or fade the card's edge) and grow the picker with the settle.
- **Bar glide at the rest.** The top bar's capsules fade for a few frames while they glide to
  their new lane (the glass container morphing). Keep their opacity steady.
- **Portrait header spacing.** At Narrow in the inner portrait the picker is packed tight with a
  wide gap before the expand and close buttons.
- **Reader line length at Full Width.** The reader's text runs about 95 characters a line across
  the inner screen; cap the measure while the pane has the whole width.
- **Rotation through XCUIDevice.** It doesn't rotate the Duo's inner screen, so the UI test
  skips there; the lane's job rotated through Device Hub and checked shots (Half, portrait Narrow,
  Half again). An iPad simulator runs the test.
- **A long host on a bar swipe beside Reload.** The incoming host is laid out centred with
  Reload's room at both ends; a long resting host gives up its centre toward the free side
  instead, so a long host can land a few points to the side when the swipe commits. Short hosts
  (the common case) land exactly (code review 3, pill reload lane). Lay the incoming label out
  with the resting label's constraints.

## Strip collapse (2026-11-28)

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
- **The address's text handoff (design review).** Through the collapse the pill's text fades out
  by 40% and the host fades in over the same span, leaving the capsule nearly empty for a frame or
  two; overlap the two curves so the host stays legible. Top band lane's motion, not the strip's.
- **The band's blur of big headings (design review).** Large dark headings ghost through the
  resting band on the Duo; check on hardware, and if muddy raise the band's material, not a
  surface.
- **The page's own top under a collapsed bar in the simulator.** In the recordings the bar
  collapses a few frames before the page's content moves, leaving the page's top inset as white
  under the slim band for those frames (before this change too). Check on the device.
