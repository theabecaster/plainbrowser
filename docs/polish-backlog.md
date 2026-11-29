# Polish backlog

Findings left after a feature's review rounds (docs/workflow.md), and known gaps to pick up later.
Newest feature last.

## M1 shell (Lane A, 2026-11-26)

- **Edge swipe in UI tests.** `allowsBackForwardNavigationGestures` is on and the swipe tracks
  under XCUITest, but a synthesized release never commits it, so the UI test checks Back and
  Forward through the buttons only. Check the swipe by hand on the Duo.
- **Landscape iPhones.** Done (UX audit leftovers): one bottom row in compact height.
- **Duo inner screen.** The plan turns the vertical bar off in inner landscape (Safari's
  precedent); the shell follows `verticalBarEdge` everywhere for now (M3).
- **Shell constants.** The pull-to-refresh threshold, collapse distance and compact pill scale live
  in `ShellUI/ChromeModel.swift`. Move any that count as product decisions to `FixedChoices`.
- **Sheet close.** While the sheet fades out, the favorites briefly overlap the page coming back.
  Fade the favorites out first. (Design review, round 3.)

## Integration 1: sheets and history wiring (2026-11-26)

- **The focus rim.** The field's mint-to-blue rim reads as a second accent. Either adjust or
  record it as an exception in docs/ui-reference.md. (The sheets' grouped-list radius is now a
  recorded exception: "Sheets on paper" in docs/decisions.md.)
- **Visits on commit, pushState and reloads.** History records at load end per back-forward item.
  Same-document navigations and reloads are not new visits until WebEngine's navigation delegate
  reports commits (Lane C).

## Reader (lane F)

- Opening blocks some sites put before the article (Ars' "Biz & IT —" kicker and bold deck) read
  as two extra headings. Could normalize them into `.eyebrow`/`.dek` during extraction.
- No controlled test where an older `ReaderSchemeHandler.show` finishes after a newer one; the
  latest-show guard is covered by a cancellation test only.
- Screenshots so far come from simulator Safari loading the rendered page (an SPM test bundle has
  no window server). Recheck in the app once reader mode is wired, including accessibility text
  sizes and the Duo outer screen.

## Shell audit (lane H, 2026-11-26)

- **Fixed values.** The snap's clear-velocity (0.2 pt/ms) and speed cap (8 progress/s) and the glass
  merge spacing (4 pt) live in `ShellUI/ChromeModel.swift` with the other shell constants; move
  any that count as product decisions to `FixedChoices` (BrowserCore, outside the shell lane).
  (Code review, round 1.)
- **Duo inner screen.** Not captured: the fold state is set only from the Device Hub and the Mac
  was locked. Check the bar, the edge effect and the footer inset on the inner screen.
- **Device checks.** On the Duo: 120 Hz during the snap (Animation Hitches trace), how the hard
  edge looks while the bar moves, and the merge of pill and bar glass mid-collapse.
- **Other springs.** Only the snap asks for 80–120 Hz. The URL-focus and sheet springs run through
  `UIView.animate(Animation)`, which takes no frame-rate range; move them to `SpringDriver` if the
  device trace shows them below 120 Hz.
- **Hard edge look.** With the hard edge, page text still shows blurred below and beside the
  resting pill, and the edge's full-width hairline reads as a shelf behind the floating pill,
  mostly when collapsed. Try the soft style again on the device (it left text refracting through
  the pill on the simulator), or a stronger glass tint. (Design review, round 3.) Done for legibility (UX audit leftovers): a soft paper glow under each glass control
  (`ChromeScrim`).

## Tab model (lane M2a, 2026-11-26)

- Both items (state files kept on close and archive, thumbnail pruning) are done in the M2 shell
  wiring.

## M4 completeness (lane M4, 2026-11-26)

- **Downloads sheet styling.** The gap under the toolbar and the bold empty-state sentence come
  from the system `List` and `ContentUnavailableView`, shared with History. The card's radius is
  now a recorded exception ("Sheets on paper" in docs/decisions.md). (Design review, round 1.)
- **Share in Downloads** uses `ShareLink`, which has no signpost hook. (Code review, round 1.)
- **Iframe images in the link menu.** The pressed-image lookup reads the main frame only, so an
  image inside an iframe gets the link items but not Save Image / Copy Image. A press in an iframe
  does hide an older main-frame image. (Code review, round 1-2.)
- **Synthetic presses.** The press listeners accept untrusted `pointerdown` events (tests depend
  on them), so a page can hide its own image items. Iframe press messages are throttled to one per
  100 ms. (Code review, round 3.)
- **Check on the Duo:** long-press menus and the live preview on real links and images (WebKit's
  element info for an unlinked image), the find bar above the keyboard with the bottom pill, PiP
  and fullscreen flags with a real video, `<input type=file>` and `capture` pickers.

## M2b tab gallery (2026-11-26)

- **Decided values outside FixedChoices.** `TabGalleryChoices` (Reopen toast 4 s, 64 MB preview
  cache, 180 pt minimum grid card) and `TabGalleryMetrics.gridAspect` (0.62–1.1) belong in
  `FixedChoices`. (The gallery signposts moved to `PerfSignposts` with the M2 shell wiring.)
- **Bar over a dense grid.** In the inner-landscape grid, titles and close buttons still show
  through the floating bar; the scroll edge effect could suppress more there. (Design review,
  round 2.)
- **XCUITest after a card's long press.** With drag-to-reorder on, XCUITest reports "App
  animations complete notification not received" after the context menu (60 s waits; the app's
  CPU stays at 0). Without the drag interaction it does not happen. Check on the Duo that no drag
  lift animation stays open.
- **Not captured yet.** Duo inner screen on the device (simulated with a 951x669 / 669x951
  container on an iPad simulator; Device Hub has no CLI), Reduce Motion crossfade, accessibility
  text sizes, a tap that reverses a moving page (unit-tested only: XCUITest waits for idle), and
  the 120 Hz hitch numbers on the device.
- **Context menu on a partly hidden card** lifts its preview over the next card. System
  behavior; scrolling the card into view first would avoid it.

## Integration 2: shell on the engine (2026-11-26)

- **Reader web view ownership.** The pool makes the reader's web view (`makeAuxiliaryWebView`) but
  `ReaderPresenter` holds it while it shows. Move holding and release into the pool (an
  auxiliary slot per pane) if a second auxiliary view appears. (Code review, round 1.)
- **Geolocation and motion prompts on the simulator.** WebKit never asked the UI delegate for
  `http://localhost` test pages (not a secure context), so the captured prompt is the camera one,
  shown through a debug launch argument. Check location and camera prompts on the device.
- **Duo inner screen captures.** The simulator's fold state is set only in Device Hub, so this
  round has iPhone 17 and Duo outer screenshots only.

## M2 shell wiring: tabs, gallery, bar swipe, private (2026-11-26)

- **Zoom from the Duo's vertical bar.** UIKit gives no way to update an open `UIBarButtonItem`
  menu, so there each zoom step closes the menu (the pill's and the glass bar's menus stay open
  and update).
- **Blocking per site in private tabs.** Hidden: the allow-list is persistent. A memory-only
  private allow-list in `ContentBlocker` would bring the toggle back. (Code review, round 1.)
- **Drop the gallery snapshot at the visual settle.** `gallery.show` now ends when the page is
  within 0.5 pt of its card (budget 650/800 ms), but the snapshot and the transition still run to
  Core Animation's settle of the spring's tail.
- **Gallery selection ring weight.** The blue ring reads strong in the calm gallery; try a thinner
  ring or the on-glass blue. (Design review, round 1.) Now 2 pt (app-switcher gallery, below).
- **Inner screen and device checks.** No Duo inner screen captures (fold not settable from the
  CLI). Check on the device: the bar swipe at 120 Hz with a live neighbour, a swipe started on a
  page still loading, the swipe-up gallery with the system's vertical bar, private tint in dark
  mode.

## Tab gallery as the app switcher, start screen (2026-11-26)

- **Tune on the Duo.** The swipe-up numbers (card-sized at 40% of the height, commit at 30% or
  600 pt/s), the cascade curve and the close thresholds come from the research and the simulator.
  Feel them on the device; 120 Hz and hitches need the device perf gate (simulator p95 is 1.4–1.6 ms
  of main-thread work per scroll frame with 100 tabs).
- **Duo outer screen.** The status bar's camera bubble overlaps the top corner of the card to the
  right of the focus. Safe area does not include it; `reservedRegions(kind: .occlusion)` could.
- **Grid pages give no hint of the next page.** The inner screen's grid pages fill the width
  exactly (columns even, the fold in the middle gap), so nothing peeks. Consider a page indicator
  in the bar, or a narrow peek on both sides.
- **Corner radius.** Cards keep `Radius.large` (10 pt, ui-reference). The app switcher's cards
  follow the display corners (about 24 pt at card size); revisit with the reference rule.
- **Spin the mark with the keyboard up.** The clear search sheet takes touches over the mark, so a
  tap there closes search (as in Arc: tap the background, then spin). Route touches on the mark to
  it if spinning with the keyboard up is wanted. (Code review, round 2.)
- **Signposts.** Drag lift and cancel in a reorder, and VoiceOver page scrolls, have none. (Code
  review, round 1.)
- **A new tab's zoom.** Opening a new tab's card grows the shell's card picture (`cardPicture`:
  the thumbnail or plain surface), then the start screen appears. Grow the mark instead.
- **Unused motion values.** `Motion.throwClose` and `Motion.throwCloseTiming` no longer have a
  user; drop them once no lane needs them.
- **XCUITest after a long press** still waits for idle up to a minute (M2b item above).
- **A new tab's card after an appearance change.** Its paper resolves from the window scene's
  appearance when shown; switching the system appearance while the always-dark gallery is open
  leaves it stale until the card is configured again. (Code review, round 3.)

## First-run intro (2026-11-26)

- **Splash-skip UI test proves little.** `testTapSkipsTheSplash` can pass even without the tap
  handler when launch synchronization outlasts the 1.12 s splash. A Debug launch argument that
  holds the splash until tapped would make it a real test. (Code review, rounds 1–2.)
- **Icon step on tall screens.** The 2 x 2 grid leaves a large empty middle above Next on an
  iPhone 17; lower or enlarge the grid on tall layouts, keep the Duo's tighter arrangement.
  (Design review, round 3.)
- **Default-browser prompts back to back.** With the prompts on, "Not Now" on the intro's default
  step is followed by the empty-tab card on the start screen. When the start screen hosts the card,
  skip it for the first session after the intro. (Design review, round 3.)
- **Duo cluttered demo.** The cookie wall still covers most of the photo on the Duo's outer
  screen. Fine as a picture of clutter; a shorter wall or a smaller masthead would show more.
  (Design review, round 3.)
- **Hosting the empty-tab card.** `DefaultBrowserCard` lives in FeatureUI. ShellUI installs the
  start screen (TabGalleryUI's `EmptyTabView`) and already imports FeatureUI, so it can add the
  card there behind `DefaultBrowserPrompts.showsEmptyTabCard()`. The card shows its own mark, so
  hosted on the start screen it should replace that screen's mark and sentence, not stack on them.
- **Two Stem mark views.** The intro's `StemMarkView` (FeatureUI, animated assembly) and the start
  screen's `MarkView` (TabGalleryUI, spinnable) were built in parallel lanes. Move one shared mark
  (geometry from `Brand/tools/gen_icon.py`) to DesignSystem and have both use it.
- **Device numbers.** Splash frame rate and hitches are measured on the simulator only (60 Hz);
  check 120 Hz and the `intro.splash` animation interval on the Duo.
## M3 Duo layouts (2026-11-26)

- **Top pills on the inner screen.** The plan's table gives each pane its own top pill in inner
  landscape; M3 kept the one bottom pill and moved it over the focused pane (the brief: keep the
  existing chrome). Decide on the device whether the inner screen wants top pills. (Design
  review, round 1.)
- ~~**Open in New Window** needs one app-wide `TabStore` shared by scenes.~~ Done 2026-11-27
  (docs/decisions.md, "Open in New Window: one tab store, a scene per window").
- **Drop a tab on the other pane to split** (plan, side tabs) and drag a tab between panes are not
  built; Open in Other Pane covers it from the menus.
- **Site icons in the rail.** Rows show a letter tile until Storage's favicons reach the shell.
- **Inner portrait split.** Off by design (two 334 pt panes); a stacked second pane is not built.
- **A tab moving between panes** (Open in Other Pane on the page itself, Swap Panes) re-parents its
  web view with no snapshot cover; check on the device for a blank frame.
- **Expanded sidebar floating** casts a light shadow; check its edge on the device and in dark mode.
- **Pill margin in book pose.** Shifted off the crease, the pill keeps the 12 pt side margin of a
  phone-width lane, which reads tight next to the centered 640 pt pill when flat. (Design review,
  round 1.)
- **Tab strip reloads twice per action.** A tap, close or reorder reloads the strip at once (for
  instant feedback) and again on the store's change notification; fold them into the one
  notification if profiling shows it. (Code review, round 3.)
- **Above and Right on the device.** Both were built after the Mac locked: unit-tested
  (`DuoLayoutTests`) and UI-tested only as far as the simulator allowed; check the strip's look
  and the Right sidebar's drag on the inner screen.

## State rules (state lane, 2026-11-26)

- **Book pose.** Pills and toasts avoiding the fold (§8 "Book pose") are the M3 layout's, not
  `ControlRules`'; check them on the device with the state rules in mind.
- **Fixed choices.** The tabs tip's trigger (2 gallery opens) and display count, the bump's
  travel and the edge swipe's commit distance live in their files; move them to `FixedChoices`
  when that file is free of other lanes' edits. (Code review, round 1.)
- **Start screen recede values.** The 94 % scale and the drift live in `EmptyTabView.setReceded`;
  move them to `Motion` with the other motion values. (Code review, round 3.)
- **Signposts.** New Tab reusing an empty tab emits no `tab.open`; the tip's display and
  retirement emit none. (Code review, round 1.)

## Appearance and dark pages (2026-11-26)

- **Device hitch numbers for dark pages.** The simulator has no hitch metric; its in-page frame
  proxy showed no difference (docs/research/dark-mode.md, section 8). Run
  `AppearanceTests/testScrollHitchesDarkened` and `testScrollHitchesDarkPagesOff` on the Duo
  (`TEST_RUNNER_PLAIN_DARK_PERF=1`). If darkened is worse by a measurable margin, switch the
  darkening to Dark Reader's dynamic mode (MIT; research, section 4) behind the same judgement.
- **Filter fidelity.** Fixed 2026-11-27: the root filter was replaced by per-role darkening
  (emoji, pictures and colored headers now keep their colors; see decisions).
- **Device numbers for per-role darkening.** Script cost and first-frame time were measured in
  the simulator (docs/research/dark-mode.md, section 9). Take `DarkPagesTests/largePageCost` and
  the scroll hitch tests on the Duo; if the first frame on `/apple-big` passes ~33 ms there,
  move the sheet rewrite of sheets below the fold behind the first paint.
- **Engine limits accepted in review (code review, rounds 1–2):** rules in an anonymous `@layer`
  get a twin in a new anonymous layer, after the page's named layers (unlayered rules still win
  as before); a rule's declarations edited in place through the CSSOM, with no change in rule
  count or first/last rule size, keep the old twin; one very large sheet arriving late is
  rewritten in one go; a border shorthand set from one variable keeps its light color (repeating
  the shorthand would reset widths); a multicolored SVG logo whose outline comes from a grey
  CSS `fill` gets a light outline; a theme class on a large subtree (over 300 elements) keeps its
  old element fixes until each is replaced. Page scripts can read the darkened computed colors
  and the `data-plain-dark` attribute (Safari hides its changes; an app cannot).
- **Crossfade duration** (0.3 s) lives in `AppAppearance`; move it to `Motion` when the
  DesignSystem lane is free. (Code review, polish.)
- **Settings polish seen in captures, not this lane's:** the dark sheet's Done capsule reads low
  contrast. (Design review, polish.) Rows' radius: a recorded exception ("Sheets on paper" in
  docs/decisions.md).

## One-tab switcher (2026-11-26)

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

## Page appearance, both ways (2026-11-28)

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

