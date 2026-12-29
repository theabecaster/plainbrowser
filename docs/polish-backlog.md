# Polish backlog

Findings left after a feature's review rounds (docs/workflow.md), and known gaps to pick up later.

Triaged 2026-11-28 against dev (fc519cd6), cleaned 2026-12-09: the buckets B1–B7 of that triage
held no open items but one (B4's, below), so their empty headers are gone. **Device pass**
items can only be judged on a real device; the lead checks them in the final device pass (the
owner keeps no manual checklists).

New items go under "Open" or "New".

## Open

### Launch

- **The search field takes its focus before the first frame, and iOS's keyboard set-up races that frame's callback**
  (launch-speed, 2026-12-28, open; for after 1.1; perf-baseline does the same). The focus is taken in
  `BrowserViewController.viewIsAppearing`, 30 to 33 ms of the main thread before the frame is handed over. iOS then
  finishes the keyboard's set-up (21 to 22 ms) when its own reply arrives, about when the display calls back. In the
  starts where the keyboard comes first (about half), the callback and the opening's first motion come about 30 ms
  later. The first picture does not wait for it. Idea, not built: give the field its focus in the first frame's callback.
  - For: no race, and the focus work leaves the way to the first frame.
  - Against: the work moves, it does not vanish: the main thread is busy right after the first frame, and "search field
    ready" comes later. Keys typed on a hardware keyboard in that moment could be lost. The first frame has to be drawn in
    the editing layout without focus. In starts without the splash the keyboard may rise later.
  - It changes what `launchMs` holds, so judge it by what the screen shows and by the search field's time as well.

### Duo panes and side pane

- **The page can be seen moving late in an unfold (2026-12-25, unfold-place):** in about a third of
  unfolds on the simulator (5 of 15 before the line was held, 4 of 15 after) the screen shows the new
  layout at its old scroll place for 0.2 to 0.4 s, then the right place. The page itself is right from
  its first frame; the status icons, the window's corners and the page change in the same screen
  frame. Look at it on a device first.
- **A control moving under a resting finger (2026-12-16, fix-pane-tap-in-slide):** a press held
  through the end of the side pane's slide-in has its picker move under the finger and can end on
  another section; a quick tap lands on what is drawn (`SidePaneSlideTapTests`). The tab
  switcher's card zoom and the sidebar's arrival may have the same case (not proven).

## New

### A tap outside the page menu on the iPad (2026-12-27, for after 1.1)

- **Open, cause not proven.** On the sideways iPad Pro 13-inch simulator a tap outside the open page
  menu sometimes left it open, and sometimes also followed the link under the finger: 2 of 15 rounds
  with Site Settings and a zoom step first, then 2 of 14 with the menu alone. Not seen on a device,
  and not tried on one.
- **What was different in the two bad rounds of the menu alone:** the finger reached the app 0.36 s
  and 0.67 s late (0.07 s or less in 11 of the 12 good ones; one good round was 0.91 s late). The
  screen update around it took 350 and 672 ms for the same amount of work that good rounds did in 14
  to 67 ms. No Plain signpost and no hang line in the 10 s before. iOS's system gesture recognizer
  then succeeded and its recognizer that closes a popover failed. The test Mac's load was about 56 on
  12 cores just after the run.
- **What did not fail, and why it settles nothing:** the menu on 1.0 (0 of 14) and a bare UIKit
  popover over a web view (0 of 14) had no late tap. With the main thread held for 0.7 s around the
  tap, the menu (0 of 56) and the bare popover (0 of 42) had one late tap each; both closed. The bare
  popover never failed, so this is not shown to be an iOS fault; nor is it shown to be Plain's.
- **To go on:** compare the menu and the bare popover on a Mac under real load, and count only rounds
  whose tap came late. A main thread held in the app does not bring them reliably: XCUITest waits for
  the app before it taps, and the finger lands about 0.1 s later.

### Motion (2026-12-21, motion-audit)

- **One still frame after a release:** a page let go in a swipe stands still for one frame (8 ms at
  120 Hz) before its spring moves it, on every spring UIKit steps itself (docs/perf-log.md,
  "Motion audit"). A Core Animation spring has no such frame, but with the swipe on one XCUITest
  waited 60 s at every later step (2 of 3 Release runs), cause not found.
- **A photo pile's second swipe is cut off:** a swipe begun while the last photo is still flying off
  loses the pile when that throw lands (`ChatMediaView.endStackDrag`'s completion lays the cards out
  again under the finger).
- **The sidebar still moves on the plain spring:** in uneven steps on a 120 Hz phone's or iPad's
  screen, its edge trailing the finger a little (`Motion.sidebarTrack`), and a finger that takes it
  while it settles starts from its rest, not from where it shows. `Motion.even` alone does not fix
  the last: set without an animation, the edge is held but the running spring goes on being drawn
  (simulator, 2026-12-21). It needs a frame-by-frame spring (`SpringDriver`).
- **Not checked for that wait:** the tap moves on Core Animation springs (`Motion.animate(spring:)`
  and direct `UIView.animate(springDuration:)`), which carry no finger's speed.
  The one place that hands a finger's speed to one, the photo viewer closing on a swipe, was: five
  closes on the iPhone 14 Pro, optimized build, no wait (2026-12-21).

### ShellUITests' process dies in a layout commit (2026-12-22, gesture-freeze)

- **Open, cause not found.** `EXC_BAD_ACCESS` on the main thread in `objc_msgSend`, called from
  `-[UIView(CALayerDelegate) layoutSublayersOfLayer:]` (+2744), under `-[CALayer layoutSublayers]`,
  `CA::Layer::perform_update_`, `CA::Context::commit_transaction` and the run loop's Core Animation
  observer. No Plain frame in all 28, so the report names neither the view nor who freed it.
- **Dates:** reports with that same whole stack from 2026-12-16 07:04, 12-21 06:34, and 12-22 13:17,
  13:46 and 14:21. The 14:21 one ran without the gesture-freeze change, so that change is not needed
  for it. Earlier ones (12-11, twice, and 12-13) are known by signature only.
- **Where it came on 12-22:** once in all of ShellUITests; twice in a short run of BarItemGateTests,
  DatabaseMemoryReleaseTests, HostLabelDrawingTests, CommentMentionsClearTests and ChromeHideTests
  (once with StaleTouchesTests too), which died in 2 of 10 runs. The smallest set known to die is
  those five classes.
- **Not measured: the rate,** and whether any change moves it. The tests it names are the ones
  running when the process died, not failures of their own.
- Reports and the runs' log: build/gesture-freeze-proof (`crash-without-the-change.ips`, `bisect.log`).

### Side pane (2026-12-16)

- **Find's empty line is a hint (2026-12-16, lead's design read of ui-pane-reader):** the side
  pane's Find shows "Type to find on this page." under its field before anything is typed
  (`SidePane.swift`, `count.text`, since the pane first shipped). The owner's rule is no
  explanatory hints: the field and its placeholder say it. Drop the line (leave the count empty
  until there is a search) in a small UI lane, with its Localizable entry.

### Message menu (2026-12-16, lead's design read of ui-reaction-rows)

- ~~**Two rows of reactions sit left**~~: gone with the rows themselves (any-emoji-reactions,
  2026-12-19): the menu's reactions are always one row, as many as fit, then the emoji button.

### Held messages and countdowns (2026-12-15, fix-countdown-hold-lift)

- **A held row can still change shape under its menu:** a countdown that reaches zero while its
  message is held is measured once the message lands (`countdownMeasureWaits`), but a measure
  for another reason during the hold (a read receipt, a reaction elsewhere) applies the rows in
  place (`.same` shape) with the countdown's new phase, so the held row closes up under the menu.
  Fix: hold back a phase change for the held row in every in-place apply until it lands.
- **Emoji alone under a card or photo is outside the lift:** a caption that is only emoji has
  `layout.text` and no bubble, the card or photo is the focus, and `liftPath()` adds a caption
  only when it has a bubble, so the emoji goes blank under the menu (as on dev). Fix: add the
  emoji text's frame to the outline when it is not the focus.
- **Two measures after a long history's hold at zero:** with rows held under the menu and a
  countdown measure waiting, `releaseRows` measures the long history again for the held rows and
  then once more for the countdown. Fix: let the countdown's flag ride on the release's own
  measure (and animate that one).
- **The open menu keeps I'm In, Late and Can't after zero:** the menu is built when it opens
  (`countdownActions`, `ConversationViewController+Countdown.swift`), so a menu opened before
  zero still offers the answers. A tap after zero does nothing: `answerCountdown` returns at its
  guard (`c.isRunning(at: Date())`, line 15) and nothing is sent or shown; the system only
  closes the menu. Fix: rebuild the menu's countdown section at zero (a deferred element), or
  dim the answers with "Now" once it is not running.

### Launch after the app died in the foreground (2026-12-11, phone-bar-plain)

- A launch after a crash or a memory kill in the foreground opens to search, keyboard up, over the
  last page, not to the last tab. The launch hint is written only in `sceneWillResignActive`
  (SceneDelegate, `rememberForLaunch`, its picture written asynchronously), so an app that dies
  while active leaves none, and `LaunchRules.opening(hint: nil)` is `.search`. Found through UI
  tests that terminated the app in the foreground (`terminateKeepingLastTab` fixes the tests). A
  later lane decides whether the hint should be kept current while the app runs (for example on
  each committed page, off the main thread).
- **The test runner's simulator reset leaves the slide-to-type tip on (2026-12-14,
  fix-autofill-private-keyboard):** `scripts/matrix.sh` sets `DidShowContinuousPathIntroduction` when it
  sets up a simulator, but the reset `scripts/test.sh` uses does not, so a phone test that needs the
  keyboard's Done bar can find the tip covering it. Set it in `scripts/lib/sim.zsh`'s reset.

- **The long-chat hitch test reads the fixture, not the store (2026-12-10, chat-send-scroll,
  Codex round 5):** `PerfTests.testLongChatScrollHitches` scrolls the made-up group with all
  3,000 messages read (`MessagesFixtureModel`, scenario `scrollDeep`, round 9), so it never runs
  `MessagesThread`'s reads or the ShellUI adapter's conversion (4.2 ms at 3,000 in Debug, off the
  measured rows' path). Seed a store-backed long conversation for it.
- **A real finger held across an arrival is not checked while it holds (2026-12-11,
  chat-send-scroll, Codex review on 3ed2fb811):**
  `ChatSendScrollTests.testAKeyboardDragWithAnArrivalUnderTheFingerThenASendShows` holds a drag
  over the next message and checks only the send after it; XCUITest's press-and-hold gives no
  look mid-gesture. The package tests check rows under the finger through the delegate calls,
  not UIKit's own drag state. Check a row's frame during the hold, from a recording's frames.
- **The throw tests drive the delegate, not UIKit's deceleration (2026-12-11, chat-send-scroll,
  Codex review on c532467f0):** `ConversationPinTests` calls `scrollViewDidEndDragging(_:
  willDecelerate: true)` and lands this screen's own move by hand, so it checks the screen's
  state changes, not that a real throw stops when a jump takes over. A UI test that flicks and
  then taps a quote, reading the offset after, would.
- **The adapter cost test calls `convert` directly (2026-12-11, chat-send-scroll, Codex review
  on 9931d0444):** `MessagesAdapterCostTests` times the conversion and checks counts; a change
  that made `messages(in:)` convert on the main actor again, or dropped reuse, would pass. Drive
  a `MessagesThread`'s derived hand-off through the adapter and bound the main actor's share
  against a same-run reference.
- **The measure-cache tests compare part of each row (2026-12-11, chat-send-scroll, Codex review
  on c18035c3d):** `ChatMeasureCacheTests.expectSame` compares the source row and the outer
  rectangles; nested media geometry, attributed text and footer state are not compared, and
  hidden covers, open edit history and text-size changes are not among the cases. Compare whole
  `ChatRowLayout` values (make it Equatable) and add those cases.
- **The keyboard-drag UI test checks only the send after the hold (2026-12-11, chat-send-scroll,
  Codex review on 32adceb57):** `ChatSendScrollTests` holds 1.8 s, then checks the next send; it
  never checks that a row under the finger stayed put during the hold while messages came in.
  Record an anchored row's frame during the hold and assert it.
- **The send-scroll UI test measures against the field, not the composer's top (2026-12-11,
  chat-send-scroll, Codex review on 6f6f4909e):** `ChatSendScrollTests` checks the bubble's
  bottom against `chat.composer.field`'s top; a bubble under the composer's bar but above the
  field passes. Give the composer an identifier XCUITest sees and compare with its top.

### Tab close motion (2026-12-14, tab-close-motion)

- **A split's half closing on screen has no close motion.** Closing the focused half of a split on
  screen collapses the split through `beginPaneCollapse` (BrowserViewController+SplitEntry.swift),
  which animates the panes' frames rather than transforms, and takes no leaving-page cover
  (`PageCloseCovers` skips it when the split layout changes). Under Reduce Motion the collapse
  drops its picture at once. Every other close now shrinks to `Motion.closeScale` and fades
  (docs/ui-motion.md §3). Fix: give the collapse the cover's rise, shrink and fade over the
  remaining page, transform and opacity only, with a crossfade under Reduce Motion. Found by Codex
  review round 1.
- **Frame-strip captures under Reduce Motion never go idle at `-PlainAnimationSpeed 0.05`.** On
  the `17-motion` matrix row, every XCUITest idle wait in `TabCloseCaptureTests` ran its full
  ~120 s (the long press at 14 s, the Close Tab tap at 136 s, the next tap at 267 s), and the test
  passed its 300 s allowance with no motion in the strip. Rows with normal motion go idle at once.
  Which animation never settles under Reduce Motion is not yet known. Fix: find it (an Instruments
  Core Animation trace on that row) and make it settle, or have captures under Reduce Motion run at
  normal speed. Until then the Reduce Motion close (a 0.2 s `Motion.crossfade`) is covered by
  `PageCloseCoversTests` and the strip and sidebar layout tests, not by a strip.
- **The strip close shows a stray outlined box for about one frame.** In the iPad frame strip,
  closing the selected tab C beside B: around the midpoint (frame 7 of 11), a second outlined box
  with a × sits inside B's widening frame. It is not C's: everything C draws (outline, plate,
  title, ×) lives in its `contentView`, which has already faded by then. It is most likely B's own
  outline caught mid-relayout while B's width animates. Fix: trace what draws it (an Instruments
  Core Animation capture of the strip close, or slowed frames with view debugging), then keep B's
  outline in step with its frame.

### Matrix tooling on test Mac 2 (2026-12-14, tab-close-motion)

- **The Duo's inner rows can't be captured on test Mac 2.** `scripts/duo-fold.sh` fails to drive
  Device Hub there with AppleScript error -1719, "Can't get menu bar 1 of process DeviceHub" (in
  duo-fold.log). Then `scripts/matrix.sh --resizable`, the documented stand-in, shows an all-black
  window: the capture tests find no controls ("menu.closeTab did not appear", "no hittable
  closeTab button in gallery"), and every attachment is black. Fix: give Device Hub what it needs
  there (an unlocked GUI session and Accessibility access for the runner, then a check), and make
  the resizable stand-in draw the app. Until then, run duo-inner rows on this Mac's simulator slot
  (`matrix.sh --host fold --rows duo-inner`). Since 2026-12-17 the matrix and the queue's `fold`
  host send those rows only to this Mac and the test Macs in `PLAIN_FOLD_HOSTS`. Since 2026-12-22
  test Mac 1 works: its Device Hub, up for a week with no menu bar, was restarted, and
  `duo-fold.sh` no longer needs the row's `selected` value, which it does not give. Test Mac 2 still
  fails: after a restart and with its system prompts closed, Device Hub runs but shows Accessibility
  no window and no menu bar. It has macOS 27.0.1, test Mac 1 has 27.2.1 (suspected, not proven).
- **`IPadCaptureTests.shot(_:)` captures the Duo's closed outer display when open (2026-12-14,
  perf-batch).** `PlainUITests/Capture/IPadCaptureTests.swift` calls `attachMainScreen`, which
  reads `XCUIScreen.main.screenshot()`. On an open iPhone Duo simulator (`duo-inner`),
  `XCUIScreen.main` is the powered-off outer display (`2034x1398`), so `focus-20-intro` and
  `focus-21-launch-splash` come back solid black on `duo-inner` (verified identical on `dev`
  `cc4b76d27` and `perf-batch` `00853f1e3`). Fix: pick the largest screen from `XCUIScreen.screens`
  (or use `attachScreens` like the other Duo-aware capture suites).

### Sheets on a phone on its side (2026-12-11, fix-page-sheet-landscape)

- **Passport's found card is full screen on a phone on its side** (2026-12-11, fix-page-sheet-landscape): a SwiftUI sheet sized to its content (`.presentationDetents([.height])`), and SwiftUI has no edge-attached setting for a sheet in compact height, so it fills the screen there; its Done button closes it. Kept as is (lead). UIKit sheets sized to their content go through `fitContent` (docs/decisions.md, "Content-sized sheets stay on the bottom edge").

### Holds at the accessibility sizes (2026-12-11, fix-page-sheet-landscape)

- **The pill's Reload, Page Appearance and Listen: the large-content viewer and a hold menu on the same glyph** (lead, 2026-12-11). The bar's buttons with a menu dropped the viewer (`BarButton.menu`; docs/decisions.md, "Large Content Viewer"): any viewer interaction on a button or above it holds its menu back to about 1.5 s at the accessibility sizes, even one that shows no item there. The pill's three still show the viewer first (`LargeContent.show` with their own interaction in `AddressPill.swift`), so their menus are likely out of reach by touch at the accessibility sizes too. Do after bar-scroll-followup merges (it rewrites `AddressPill.swift`): the same rule, a glyph with a hold menu shows no viewer, and a one-second hold in `LargeContentViewerTests` for each.

### Keyboard sheets (2026-12-10, signin-sheet-stutter)

- **Edit Profile's sheet does not move when dragged** from its header with the keyboard up (iPhone
  17 simulator, 220 pt and 160 pt drags): neither the sheet nor its page moves, on origin/dev
  (01ae568d) as on the branch, so `SheetDragTests` leaves the profile scene out. Not SwipeBack's
  full-width pop: with a direction check added in a probe its delegate was never asked during
  the drag. Cause not found yet; the other Passport screens drag.
- **Site Comments' sheet** (`SiteCommentsView.swift`, `sheetHeight` from geometry under SwiftUI's
  keyboard room) is the same per-frame loop the sign-in had while dragged with the keyboard up.
  Not measured; trace it with `-PlainSheetTrace` and fit it like `KeyboardFittingSheet`.
- **A dragged keyboard sheet that springs back ends editing** (the keyboard goes), on origin/dev
  as on the branch. Check whether UIKit's sheet does this for every sheet before keeping it.
- **The report's note can end under the keyboard's suggestion bar** at extra-extra-extra-large
  text (iPhone 17): its second line is cut in 3 of 5 captures on origin/dev (01ae568d) and in 3
  of 5 on the branch, whole in the rest; also seen on the SE and Duo outer matrix rows. The
  report keeps dev's keyboard handling (`followsKeyboardLive`), so this is dev's. Cause not
  traced; the captures differ only in timing. Fix: keep the caret's line clear of the keyboard's
  top, suggestion bar included.
- **Add Friends' first tap can miss its field on a loaded test Mac** (`KeyboardReturnTests.
  testAddFriendReturn`, the `kb-add-friend` capture; origin/dev too, 2 misses in 17 runs). Most
  misses were taps that landed as the Passport sheet's presentation ended; the tests now wait
  for it (Debug marks the sheet `presented`), which took the misses from 4-8 in 40 to 2 in 69.
  The rest: the touch reaches the sheet, but SwiftUI's hit test at the field's point returns the
  navigation stack's hosting view, not the text field, about 1.5 s after the Passport's screen
  crossed from loading to home (probe log, load 170-230). Not seen in 39 other taps of that
  run. Next: mark the sheet ready only once that screen change's transition has completed
  (`Transaction.addAnimationCompletion`), and check whether a person's tap that early is
  dropped too.
- **Done (2026-12-10): the Duo's inner screen traced no drag of the Passport's sheet** because
  the test's touches never reached the app there. On that screen (a second display in the
  simulator, through Device Hub) a point built from the app's own coordinate
  (`app.coordinate(withNormalizedOffset:)`) reached no view, not even as a tap, while a point of
  the window or of an element did (probe of the app's window touches, 2026-12-10). The sheet
  itself moves: dragged from the window's coordinate, UIKit's sheet pan began and the drag ran
  as an interactive dismissal that sprang back. `SheetDragTests` now starts its drag from the
  window, and passes on the inner screen: 8 drags, the sheet's page with no new height and no
  body while it moved.
- **On the iPad the sheet trace missed a drag the screen shows.** `SheetDragTests` on the iPad
  Pro 13-inch (not in any gate; 2026-12-10, signin-sheet-stutter): the first slow drag of the
  sign-in and of the code page published no run, while the recording shows the form sheet going
  down and springing back with the keyboard up. The other 6 drags were traced with no new height
  and no body. A guess, not checked: the trace reads the presented view's presentation layer and
  converts it into the window's model layer, and on an iPad's form sheet the layer that moves
  may be another. Find what moves there before the iPad joins the test's screens.
- **The sheet trace can call a settled sheet's keyboard move a moving one.** `SheetDragTrace`
  (2026-12-10, signin-sheet-stutter; Codex r23 minor): when the sheet's last frame back at rest
  and the keyboard's note come on the same tick (sparse frames on a loaded Mac), `keyboardMoved`
  reads 2 and `SheetDragTests` fails a good drag. Not seen in any run so far. Three rules from
  the sheet's positions alone were tried and each also passed a moving sheet (Codex r24 to r26: a
  spring crossing rest, a last step under 0.5 pt, a finger turning back at rest), so the reviewed
  rule stays. The fix needs the state at the note itself: the sheet's pan gesture (began or
  changed) and a running animation on the presented view.

### Launch on the test iPhone 14 Pro (2026-12-10, signin-sheet-stutter)

- **The first frame comes after the 300 ms launch budget on the iPhone 14 Pro, on dev too.** The
  first device gates on that phone (iOS 27.2.1, 24B156): origin/dev 841c7fd51 measured `launchMs`
  328.5 and the lane's e68259da7 322 (RSD 2.0 and 2.2%), every other metric within the budgets
  and the two runs within noise of each other. The Duo's rows on iOS 27.3 were 211 to 296. The
  budget was set from the Duo; whether the 14 Pro, an older chip, needs its own line or the
  launch needs a trim on it is open (perf-log rows of 2026-12-10).

### UI test stalls (2026-12-10, signin-sheet-stutter)

- **Coming back to Plain leaves a UIKit animation open for up to two minutes**, so XCUITest
  waits 60 s ("App animations complete notification not received") at a step after the app
  returns, and `LaunchTests.testReturnAfterALongTimeOpensAFreshSearchThatOpensANewTab` can run
  past the 2-minute allowance that tier runs set (tier-1 FLAKY on the signin-sheet-stutter
  branch). On origin/dev (602393076, run without that allowance) 12 of 15 runs waited 60 s and
  3 waited twice (130-166 s). The idle probe (`-PlainIdleProbe`) shows one open state each
  time, started in `sceneWillEnterForeground`: `appDidReturn` → `AddressPill.beginEditing` →
  `textFieldDidBeginEditing` → `queryChanged` → `updateStartForTyping` →
  `EmptyTabView.setReceded(_:animated:)` → `Motion.animate` (a SwiftUI animation through
  `UIView.animate`), begun before the scene is active. Next: run that change without animation
  while the scene is not yet active, then check on a device that the start page looks right
  on return.
### Escape and context menus (2026-12-11, hidden-rework lane)

- **Escape leaves a context menu open; Command-period closes it.** Stock iOS, not Plain: a
  Messages list row's plain context menu behaves the same as a message's menu (XCUITest keys on
  the iPhone 17, iPad and Duo outer simulators; build/menu-keys-close-proof/runs/first.log).
  Recheck with a real keyboard in the device pass; a fix only if stock menus close there and ours don't.
- **A keyboard showed over a message's menu in 2 matrix captures** (17 at c3c886378,
  duo-inner-portrait at 48f13f17f), never again: 18 menu opens on dev and on the lane head, with
  the first responder logged (`BrowserViewController`, no text input, keyboard down;
  build/menu-keyboard-diag-proof/runs/diag.log, diag-lane.log). Watch for it in the device pass.
- **A keyboard shows over Settings when a row's menu opens, seen only on simulators; the cause is
  open** (settings-keyboard, 2026-12-23). Opening Appearance's menu raised it on the closed and the
  open iPhone Duo and on the iPhone 17, on both test Macs, on `dev` before and after the Settings rows
  changed; it goes after a choice. It comes and goes: the same steps showed it in two runs and not
  in the third.
  - Not the cause: a field (none has the focus, and no responder asked for it between Settings
    opening and the keyboard), the launch search (the same with `-PlainNoLaunchSearch`), our
    test-only keyboard patch (`TestKeyboard`; the same without it).
  - iOS does post keyboard-will-show for it here, unlike in the runs docs/testing.md describes
    ("A keyboard with no first responder").
  - Not settled: whether an app with nothing of Plain in it gets it too. A window with one button
    and its menu showed none, but in that run Plain's own menu showed none either.
  - Next time it shows on a simulator, run both in the same launch order. On a phone, open
    Settings, then Appearance: a keyboard there makes it Plain's bug, in 1.0 too.
  - Pictures and logs: build/tidy-layouts-proof/keyboard-bug/.

### Open Copied Link (2026-12-09, copied-link-row design round)

- At the accessibility text sizes the title truncates beside Paste ("Open Copie…" at AX3, even
  with the button capped at XXXL). A two-line title there would keep "Link"; other rows keep
  one line, so it needs a rule for all of them, not this row alone.
- Wording: "Open Copied Link" with a "Paste" button can read as two outcomes (paste into the
  field vs open). Both open the link. The button is the system's (`UIPasteControl`, label only),
  so the row's title is the place to make one story; left as shipped.
- Device pass: the Paste button enabled (a link copied in another app), solid Lagoon with white
  text, on the Duo's outer screen; the simulator captures show it dimmed (inert fixture).

- **Settings and AutoFill (2026-12-09, autofill-quiet design round 2, minor, pre-existing):** the
  one-row cards and Page Appearance's "Off" are fixed on branch `settings-clean` (grouped cards;
  "Original"). Left: at the SE's accessibility sizes the AutoFill rows' and
  Import summary's glyphs nearly touch their text. A saved card's chevron is darker than the
  other rows' (it is a drawn glyph in a Button, the others are NavigationLink's).
- **Settings, simplified (2026-12-09, settings-clean design round 1, minor):** `apps.iphone`
  (App Icon) reads narrow and busy beside the other glyphs; the half-filled circle and shield
  carry more weight than the outlines (kept: they are the suggestion's and the report's own).
  The gaps above the person card and between cards make the SE's list long; trim modestly. At the
  accessibility sizes the signed-out person row grows tall with its line. The dimmed Tab Layout
  value is faint in dark (pre-existing). The Duo's inner screen was not captured in the after
  run (Device Hub not driven); the iPad mini stood in.
### iCloud sync (2026-12-03, sync lane reviews)

- After an account switch, history from before the switch is kept out of the new account's clears
  by date (`eligibleSince`). The new account's own older visits, fetched after the switch, fall
  before that date too, so its later clears leave them. Track each visit's account instead.

- On Other Devices lists devices newest first in the tabs menu, but the switcher's More menu (a
  menu opening upward) shows them in reverse. Pick one order rule for both (`preferredElementOrder`).
- The first sync marks every existing thing in one write transaction (an INSERT…SELECT per kind,
  milliseconds for tens of thousands of pages). Page it if the device gate shows writer contention.
- iPad's tabs menu says "Or swipe up on the bar" under Show All Tabs where the bar is at the top
  and the gesture does not apply (existing, seen in the sync lane's captures).

### Sidebar split gestures (2026-12-02, dragsplit lane review)

- **Combine's armed look on device:** XCUITest's synthetic drag keeps the lift's menu up until the
  drop, so the armed row and the preview's flight into the slot were never captured; check both
  on the Duo.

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

## Device pass (lead, final device pass)

The lead checks these on a real device in the final device pass; they are not a list for the owner.

- **Hide Distracting Items with a real finger (2026-12-03, pageclean lane):** on a news site, More ›
  Hide Items: the outline answers under the finger, a tap dissolves the item with a soft haptic,
  scrolling still works, a long press opens no link menu, links never open. Done, reload: still
  hidden. Check the outline's accent on dark and light sites, and that an ad iframe is taken whole.
- **Full Page screenshot (2026-12-03, pageclean lane):** take a screenshot on a long page scrolled
  halfway, tap the preview, Full Page: the editor opens where you were; in the reader it is the
  article; on the start screen, the switcher and the private lock there is no Full Page.
- **Import through the system's sheet (2026-12-03, import lane):** in the TestFlight app (it has
  the browser entitlement; the simulator can't show BrowserKit's sheet), Settings > Import from
  Another Browser > Choose Browser or File…: the system lists Safari; pick it, choose Bookmarks,
  Reading List and History. Plain comes back with the import screen showing the counts; Import adds
  them (favorites above the keyboard, History, Reading List). Also from Settings > Apps > Safari >
  Export Browsing Data > another app, if iOS offers Plain there.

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
- **Private polish (2026-12-03, privpolish lane):** on the Duo with Face ID: leave Plain from a
  private page and come back: Face ID asks by itself as the locked screen shows, once; cancel
  stays locked with no second ask; the button asks again. From a regular tab, the switcher's
  Private side asks the same way. Quit Plain from the app switcher with private pages open,
  launch: regular tabs, and the Private side is locked with the pages behind it (signed out).
  A news site's muted autoplay video: leave and return, locked. Close a private tab with others
  open (strip, ×, ⌘W): never asks.
  Also (lead, 2026-12-03): on the inner screen in landscape the locked screen's centred column
  sits on the crease (simulator capture); judge it in book pose. And a private split survives a
  relaunch as a split. The device perf gate did not run for build 2612031229 (owner away): run it
  on the next device session.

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

- **⌘⇧\ with a hardware keyboard** (2026-11-30, switcher lane): on the Duo or an iPad with a keyboard attached, ⌘⇧\ opens the switcher from a page, from an empty tab and from a private tab. The test Mac 2 simulator drops key events after the first test, so the tests can't prove it there.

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

### iCloud sync (2026-12-03, sync lane)

Needs the lead's account steps first (container, iCloud and push capabilities, then the schema
deployed to Production before TestFlight).

- Two devices on one Apple Account: a favorite, a reading list page and a visit made on one show on
  the other within a minute of opening Plain there.
- The tabs menu lists the other device ("On Other Devices") with its open tabs; a tap opens one here.
- Delete a history entry, then Clear History, on one device: both reach the other.
- Delete a profile on one device: it and its tabs go on the other.
- Updater with data on both devices: no duplicate favorites after the first sync.
- iCloud off for Plain in Settings: Plain works as before, nothing lost.

## Tabs on the bar (2026-11-30, strip-on-band lane)

- Opening a tab grows it in the collection view's own update animation (about 0.3 s), not
  `Motion.quick`: inside a `Motion` spring the diffable apply misbehaved (decisions, "Tabs on the
  bar"). Try a custom layout animation if the device shows it slow.
- The status items fade with the system's own status bar fade, a little slower than the band:
  in the Duo strips the clock is still faint for a frame or two as the band passes it. A shorter
  `FixedChoices.topBarStatusItemsHideAt` or a custom fade if the device shows it.
- Design review (2026-12-01, above lane): sparse marks (Google's G) read a little smaller than
  solid squares (Stripe, Vercel) at 16 pt. An optical size step for marks with much clear
  space, decided from the pixels with the style, if it shows on the device.

## Split tab entry (2026-11-29, docs/research/split-tab-entry.md)

- A page in a narrow pane renders its text smaller than full width (WebKit's pane layout), so a
  split card's halves read smaller than a whole-page card although drawn at the pane's own scale.
  Check on the device whether the panes themselves should keep a page's text size.
- No drop of a tab onto a split's entry to replace a half (the strip's drag is the system
  reorder session).
- A bar swipe to a neighbour out of a split lands on the neighbour alone: the page slides in the
  focused pane and then takes the window. Check the feel on the device; turning the swipe off
  while a split shows is the alternative.
- Device pass: the collapse motion when a half closes or Close Pane ends the split (the page
  widens, the closed pane's picture closes toward its edge) and the strip staying put through
  it, on the Duo's inner screen.
- Device pass: the switcher's split card dragged to a new place (it lifts as one picture of both
  pages and lands between them), on the Duo's inner screen.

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

## Won't fix

Kept for the record, not to pick up: nothing here can be done with what the platform offers.

- **The vertical bar's menus don't report to `MenuPresence`** (2026-12-03): the system toolbar's
  buttons give no will-display or will-end hook, so the Page Appearance offer can't wait for them.
  The bar's own buttons, the strip's, the sidebar's and the switcher's menus all report.
- **Pointer and drag reveals of the strip collapse have no UI test** (2026-11-28): not
  scriptable. XCUITest has no iPad hover, and a drag held over the band can't be scripted there;
  both run the band tap's path (`revealWholeBar`), which `StripCollapseTests` covers.
- **A width between frame and insets at a page sheet turn's start** (2026-11-29): a platform
  limit. WebKit hears of a web view's new frame and of its new insets in two messages, so a page
  can show for a frame or two at the width between them (278 pt on an iPhone 17 turning upright,
  298 on the Duo's outer screen; not every turn). Public API has no way to hand WebKit both at
  once; setting the insets first only moves the passing width to the other side. The place is
  kept to the point anyway (`PageTurnAnchor`).

- **Passport card: the swap from the live card to the drawn one at rest** (passport-flip-mesh,
  2026-12-16, lead accepted): p99 within 2 levels, but 0.6% of the card's pixels differ by up to
  111-117 levels, all at the stamp's rotated rings and letters and the card's 1 px outline:
  SwiftUI's live raster and `ImageRenderer` anti-alias rotated strokes differently (same shapes).
  It shows once per opening, 0.6 s after it, and on a fallback. Fix if wanted: the stamp and the
  outline from one source on both, as the mark is (`PassportMark`).
  Proof: build/passport-flip-mesh-proof/diff-rest-tilt0-iphone17.png, diff-rest-tilt045-iphone17.png.

- **Report… on a group member reads the loaded window only** (report-gaps review r1, 2026-12-20,
  open): a member whose only act is a rename or photo change more than a window (60 messages)
  back gets "No messages to report." and Block, as a member whose only message is that far back
  already did (ugc-report-block). Fix: the engine finds the member's latest reportable item
  (message or group line, evidence kept) whatever the window, and the sheet lists it.

- **A rotation or fold in the 0.3 s of the search sheet's opening** (field-focus-motion review,
  2026-12-23, open; the same before that change): where the pill rests is measured once, as the
  opening starts, so the rest of that one motion runs from the old screen's place. It ends right, and
  the close measures again. Fix: `layOutSearchSheet` measures again while opening, as while closing.

- **A rounded shape under the clock with the sidebar open** (private-look, 2026-12-22, lead accepted):
  on the Duo's inner screen, one row of chrome (74 pt), a capsule about 107 pt wide around the status
  items (x 821-928) reaches about 1 pt below the bar's edge: a small dent in it, clear on Pine, faint on
  Paper. Not Plain's: no view of ours is placed there (every glass view, the band and the page's edge
  effect, which is off under the top bar, checked in code); it follows the status items, so it reads as
  the system's own backing for them. It was there in the old grey private look too. With the tab row shown the bar is taller and it does not show.
  Fix if wanted: a bar that ends a few points lower there. Proof:
  build/private-look-proof/round3-duo/pl-10-sidebar-private.png.

- **A chat's "on screen" said just before an account switch can reach the next account** (unread-stuck
  review, 2026-12-23, open; the same before that change): the word goes to the engine on a task of its
  own, and one that runs after the switch counts for the new account. It matters only for a group both
  accounts are in, until that chat's screen goes. Fix: the word carries the session it was said in, and
  the engine drops one of another session.

- **What first left a chat's screen counted is not found** (unread-stuck, 2026-12-23, open; it no longer
  matters for reading: each opening reads, and a screen out of sight counts nowhere). On the code
  before the fix, none of these left one: a tap on a notice or notification (twice, over a hidden
  chat, during another chat's push, during Back, while Messages closes), a held notice closed or
  opened, Back and in again, a fold and an unfold, the switcher (`MessagesReadingTests`). Not tried:
  a notification from outside Plain on a phone, and a tap or a held notice over a sheet:
  a package test's window puts no sheet up, and a UI test can post a notice over one
  (`-PlainInAppNotices`), but on made-up Messages (`MessagesFixtureModel`) that read at each opening
  and count no screens, so it could not fail. Fix: let that model count its screens and show the
  number to a UI test. A Debug build logs "chat screen dropped" (category
  `chatScreens`) when a screen goes that UIKit never said had left: start there.
- **Leaving Plain and coming back at once could leave Messages in the wrong state** (messages-small-3,
  2026-12-23, open; read in the code, not reproduced): `MessagesService.setActive` starts a task of its own
  for each call, with no count of what was said last, so an older word could land after a newer one:
  Messages connected in the background, or not while Plain is in front, until the next change. Fix: an
  order, as `setVisible` has (`OnScreenReadTests.anOlderWordComesTooLate`).
- **A card answered late opens its post behind the chat** (covered-chat, 2026-12-23, open; older than that
  lane; shown by `MessagesReadingTests.aLatePostBehindTheChatCoversNothing`): tapped in the chat beside
  the page on an open Duo and answered only after a fold, its post opens on the page, under the
  full window's Messages, where nobody sees it. `openPostViewer` picks its place (`.pageArea`) from the
  pane's controller, which no longer shows. Fix: pick the place from where Messages is now.
- Open Duo, right-to-left layout, beside a pane: the address pill is only 28 pt wide upright, 55 on its
  side. Not seen today (Plain ships English and Spanish): fix before the first right-to-left language.
- **The side pane's expand and close symbols touch at the largest text size** (duo-bar-pairs review,
  2026-12-23, open; `SidePane.swift` is the same on dev): both buttons are capped at the largest regular
  size (`maximumContentSizeCategory`), yet their symbols draw larger, while the picker's beside them stay
  small. Likely cause, not tested: their images are made with a weight only, so the size comes from the
  system's text size as the image is made, not from the button. Fix: a point size from the capped traits,
  as `SidePanePicker` does, set again when the text size changes. Proof:
  build/duo-centering-proof/b2/review-side-pane-split.png, the middle row.
- **A photo or a video opened with the keyboard up, on a phone on its side or an open Duo: the keyboard still goes in
  one frame** (viewer-joins films, 2026-12-24, open; upright it slides since that lane): the chat and the field do slide.
  Tried without effect on the Duo: the transition ending late (0.3 and 0.6 s), no `endEditing` of our own. On its side
  only: the viewer's preferred and supported orientations, and a picture of the whole screen slid under the viewer
  in the keyboard's place (it showed no keyboard). On the Duo the picture is not proven either way.
- **A short swipe back over a chat is sometimes not picked up; cause not known** (release-swipe, 2026-12-28, open; older
  than that lane): `SwipeBackTests.testContentSwipeBesideTheirBubblePops` is flaky for it, and the chat does not move
  at all. Closed Duo simulator, by turns on one busy test Mac: 4 of 8 failed with the code before that lane, 0 of 8 with
  its code. Apart from that, under uneven load: 2 of 6 before, 3 of 8 after. In every run the gesture was on the chat's
  own stack with the same delegate, and the touch reached it. Seen once on the iPhone 17 simulator, then 16 of 16
  passed. Not tried on a phone.
