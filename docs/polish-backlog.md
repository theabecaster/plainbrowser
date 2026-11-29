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
