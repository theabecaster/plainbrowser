# Polish backlog

Small things that are still open, and features that are wanted later. Bugs and follow-ups with more weight are in
`docs/feedback.md`, Messages' known gaps in `docs/messages-followups.md`, speed in `docs/perf-log.md`. Remove an item
when its fix lands.

## Open

### Launch

- **The search field takes its focus before the first frame, and iOS's keyboard set-up races that frame's
  callback.** The focus is taken in `BrowserViewController.viewIsAppearing`, about 30 ms of the main thread before
  the frame is handed over. In about half the starts the keyboard's set-up then lands before the callback, and the
  opening's first motion comes about 30 ms later. The first picture does not wait for it. Idea: take the focus in the
  first frame's callback. Against it: "search field ready" comes later, keys typed on a hardware keyboard in that
  moment could be lost, and the first frame must be drawn in the editing layout without focus. Judge it by the screen
  and by the search field's time, not by `launchMs` alone.
- **A launch after a crash or a memory kill in the foreground opens to search, not to the last tab.** The launch hint
  is written only in `sceneWillResignActive` (`rememberForLaunch`). Idea: keep it current while the app runs, for
  example on each committed page, off the main thread.
- **Coming back to Plain can leave a UIKit animation open for up to two minutes**, so XCUITest waits 60 s at the next
  step. It starts in `sceneWillEnterForeground`, where the start page recedes for typing before the scene is active.
  Next: make that change without animation while the scene is not active, then look at it on a device.

### Panes, sidebar and strip

- **The page can move late in an unfold** (simulator, about a third of unfolds): the new layout shows at its old
  scroll place for 0.2 to 0.4 s. The page itself is right from its first frame. Look at it on a device first.
- **A control can move under a resting finger:** a press held through the end of the side pane's slide-in can end on
  another section of its picker. A quick tap lands on what is drawn (`SidePaneSlideTapTests`).
- **The side pane's Find shows a hint** ("Type to find on this page.", `SidePane.swift`) before anything is typed.
  Plain has no explanatory hints: drop the line and its Localizable entry.
- **The side pane's expand and close symbols touch at the largest text size.** Their size comes from the system's text
  size, not from the button's cap. Fix: a point size from the capped traits, as `SidePanePicker` does.
- **The sidebar moves on the plain spring** (`Motion.sidebarTrack`): uneven steps at 120 Hz, its edge trailing the
  finger a little, and a finger that takes it while it settles starts from its rest. It needs a frame-by-frame spring
  (`SpringDriver`).
- **A split's half closing on screen has no close motion.** `beginPaneCollapse` animates frames and takes no
  leaving-page cover. Give it the cover's rise, shrink and fade (`docs/ui-motion.md` §3), and a crossfade under Reduce
  Motion.
- **The strip's close shows a stray outlined box for about one frame** (iPad): most likely the neighbour's own outline
  caught while its width animates.
- **iPad's tabs menu says "Or swipe up on the bar"** where the bar is at the top and the gesture does not apply.
- **On Other Devices** lists devices newest first in the tabs menu, but in reverse in the switcher's More menu, which
  opens upward. Pick one order for both.
- **A page at its top that a zoom or wide content keeps from fitting** its new width is held at its top for up to 1 s
  (`FixedChoices.pageTopHoldLimit`): the page's own small scroll in that second is undone.
- **A bar swipe out of a split** lands on the neighbour alone. Turning the swipe off while a split shows is the
  alternative.
- **Right-to-left, open Duo beside a pane:** the address pill is only 28 pt wide upright and 55 on its side. Fix it
  before the first right-to-left language.

### Sheets, keyboard and menus

- **A tap outside the page menu on the sideways iPad Pro 13-inch simulator sometimes leaves it open,** and sometimes
  also follows the link under the finger. Seen in 4 of 29 rounds on a loaded Mac, when the tap reached the app late.
  Neither Plain nor iOS is proven at fault: a bare popover never failed, but had few late taps. To go on: compare both
  under real load, and count only rounds whose tap came late.
- **A keyboard shows over Settings when a row's menu opens,** on simulators only and not every time. Not the cause: a
  focused field, the launch search, or the test keyboard patch. On a phone, open Settings, then Appearance: a keyboard
  there makes it Plain's bug.
- **Edit Profile's sheet does not move when dragged** by its header with the keyboard up. The other Passport screens do.
- **Site Comments' sheet** takes its height from geometry under the keyboard (`SiteCommentsView`, `sheetHeight`), the
  loop that made the sign-in stutter. Trace it with `-PlainSheetTrace` and fit it like `KeyboardFittingSheet`.
- **A dragged keyboard sheet that springs back ends editing.** Check whether every UIKit sheet does.
- **The report's note can end under the keyboard's suggestion bar** at XXXL text: its second line is cut.
- **Add Friends' first tap can miss its field** just after the Passport's screen changed from loading to home. Check
  whether a person's early tap is dropped too.
- **Passport's found card is full screen on a phone on its side:** SwiftUI has no edge-attached setting for a sheet
  sized to its content in compact height. Its Done button closes it.
- **The pill's Reload, Page Appearance and Listen at the accessibility sizes:** the large-content viewer holds their
  menus back, so they are likely out of reach by touch. Rule to apply: a glyph with a hold menu shows no viewer
  (`docs/decisions.md`, "Large Content Viewer").
- **A rotation or fold in the 0.3 s of the search sheet's opening** runs the rest of that motion from the old screen's
  place. It ends right. Fix: `layOutSearchSheet` measures again while opening, as it does while closing.
- **A short swipe back over a chat is sometimes not picked up** (closed Duo simulator, a busy Mac): the touch reaches
  the chat's stack and nothing moves. `SwipeBackTests.testContentSwipeBesideTheirBubblePops` is flaky for it. Not tried
  on a phone.
- **Open Copied Link:** at the accessibility sizes the title is cut beside Paste. A two-line title needs a rule for all
  rows of that list.
- **Settings:** at the SE's accessibility sizes the glyphs in the AutoFill rows and the Import summary nearly touch
  their text; a saved card's chevron is darker than other rows'; the dimmed Tab Layout value is faint in dark.

### Messages

- **A held row can change shape under its menu:** a measure for another reason during the hold (a read receipt, a
  reaction) applies a countdown's new phase at once. Hold the phase change back until the row lands.
- **Emoji alone under a card or photo is outside the lift** and goes blank under the menu. Add the emoji text's frame
  to `liftPath()`.
- **Two measures after a long history's hold at zero:** let the countdown's flag (`countdownMeasureWaits`) ride on the
  release's own measure.
- **A photo pile's second swipe is cut off** when it begins while the last photo still flies off
  (`ChatMediaView.endStackDrag`).
- **A photo or video opened with the keyboard up on a sideways phone or an open Duo:** the keyboard goes in one frame.
  A later end of the transition and a picture of the keyboard did not help.
- **Report… on a group member reads the loaded window only:** a member whose only act is more than 60 messages back gets
  "No messages to report." and Block. The engine should find the latest item it can report, whatever the window.
- **A chat's "on screen" said just before an account switch can reach the next account.** It matters only for a group
  both accounts are in. The word should carry its session.
- **Leaving Plain and coming back at once** can land an older `MessagesService.setActive` after a newer one, and leave
  Messages connected in the background, or not in front, until the next change. Fix: an order, as `setVisible` has.
- **A card answered late opens its post behind the chat** after a fold (`openPostViewer` picks its place from a pane
  that no longer shows).
- **What once left a chat's screen counted as on screen is not known.** It no longer matters for reading. A Debug build
  logs "chat screen dropped" (category `chatScreens`): start there.
- **Passport card:** the swap from the live card to the drawn one at rest differs by a hair at the stamp's rotated rings
  and the outline. Fix if wanted: draw both from one source, as `PassportMark` does.

### Motion

- **One still frame after a release:** a page let go in a swipe stands still for one frame before its spring moves it,
  on every spring UIKit steps itself. A Core Animation spring has none, but with it XCUITest waited 60 s at every step.
- **An animation never settles under Reduce Motion at `-PlainAnimationSpeed 0.05`,** so frame strips on the `17-motion`
  row time out. `PageCloseCoversTests` covers that close until it is found.

### iCloud sync

- **After an account switch, the new account's own older visits** fall before the switch's date (`eligibleSince`), so its
  later clears leave them. Track each visit's account instead.
- **The first sync marks every existing thing in one write transaction.** Page it if a device shows a slow writer.

### Tests and tools

- **ShellUITests' process sometimes dies in a layout commit:** `EXC_BAD_ACCESS` in `objc_msgSend` under
  `-[UIView(CALayerDelegate) layoutSublayersOfLayer:]`, with no Plain frame in the report. Smallest set known to die:
  `BarItemGateTests`, `DatabaseMemoryReleaseTests`, `HostLabelDrawingTests`, `CommentMentionsClearTests` and
  `ChromeHideTests` together. The tests it names are those that ran at that moment, not failures of their own.
- **Test Mac 2 cannot capture the Duo's inner rows:** Device Hub shows Accessibility no window there. Those rows go only
  to this Mac and the Macs in `PLAIN_FOLD_HOSTS`. The `--resizable` stand-in draws black there.
- **`IPadCaptureTests.shot(_:)` captures the closed outer display on an open Duo** and comes back black. Use the largest
  screen, or `attachScreens` as the other capture suites do.
- **The slide-to-type tip can cover the keyboard's Done bar:** `scripts/matrix.sh` turns it off, the reset in
  `scripts/lib/sim.zsh` does not.
- **The long-chat hitch test scrolls a fixture, not the store,** so it never runs `MessagesThread`'s reads.
- **Chat scroll tests leave gaps:** a row under a finger held across an arrival is not checked during the hold
  (`ChatSendScrollTests`); the throw tests drive the delegate, not a real deceleration (`ConversationPinTests`);
  `MessagesAdapterCostTests` calls `convert` directly; `ChatMeasureCacheTests` compares part of each row; the bubble is
  measured against the field, not the composer's top.
- **The sheet trace** can call a settled sheet's keyboard move a moving one on sparse frames, and missed two drags on the
  iPad's form sheet (`SheetDragTrace`).
- **When equal panes trade places without a resize,** WebKit keeps the moved page's text at its old place for
  accessibility. Tests that compare places after such a move read the web views' frames.

## Later, still wanted

- **Comments on other sites:** a list that leads people to sites that have comments. After 1.1, designed with the owner.
  Its name must say "other sites".
- **Plain Team's welcome in Spanish** for people whose Plain is in Spanish, from the app itself.
- **Background uploads:** a background `URLSession` for Messages uploads, so a large one goes on after iOS ends the
  app's extra time.

## Needs the owner

- **Right's New Tab row under the status items** (Duo's inner screen): Left's first row sits on the bar's row, Right's
  cannot, since the status items stand over its column. Options: keep each where it is clear, as now; or start Left's
  under the status zone too, with 80 pt of empty paper above its New Tab.
- **The strip in the row** (inner landscape): tabs beside the address would bring the chrome from 17% of the screen to
  about 11%. Options: keep the strip under the row, as now; or tabs in the row in inner landscape only.

## Device pass

The lead checks these on a real device once per release; they are not a list for the owner. On the Duo unless noted.
Each is a look, a feel or a number the simulator cannot give.

- **Gestures:** the edge swipe back and forward, and against WebKit's; the bar swipe at 120 Hz on a page still loading;
  the swipe-up gallery with the vertical bar; the numbers for the swipe-up and the close; the edge swipe back to an
  opener; two fast photo-pile swipes.
- **120 Hz and hitches:** the chrome's snap; the splash; the gallery and transitions; scrolling 50 tabs in the rail; the
  address and sheet springs; `SidebarBarTests/testSidebarPerf` with `PLAIN_PERF=1`.
- **Dark pages:** `AppearanceTests/testScrollHitchesDarkened` and `testScrollHitchesDarkPagesOff`
  (`TEST_RUNNER_PLAIN_DARK_PERF=1`); `DarkPagesTests/largePageCost` (over about 33 ms, defer the sheets below the fold);
  thumbnail memory with many tabs.
- **Unfolded:** the unfold motion; the vertical bar going and coming back; the row against the status corner and the
  camera; the rail's first row and the drawer; a fixed page header on reveal; status items over a red header.
- **Top bar upright, Left or Right:** the bar sits beside the clock and the page starts 74 pt down. If it is taller, the
  `duo` log's `top chrome:` line says why. Back and Forward never swap or leave their row in an unfold.
- **Book pose:** pills and toasts off the fold; the bar on the focused pane's side; whether the pill's clearance from the
  crease (`chromeCreaseClearance`) is enough; the private lock's centred column on the crease.
- **Panes and the side pane:** the split's dim by day and at night (`paneUnfocusedDim`); the pane's header while the
  divider moves; the capsules as the bar settles after it; the collapse as a half closes; a tab dragged from the strip
  onto the pages; two windows in Split View; VoiceOver's box on each page after Swap Panes.
- **Sidebar and strip by hand:** a tab dragged onto another's row or middle arms with a tick and drops on release; a
  split's row pinched apart; Undo with ⌘Z or a shake; the ring, icons and slot read around a real finger; a held tab's ×.
- **Tabs on the bar, beside Safari:** the hairline, the plate, shrink then scroll at about 140 pt, three closes in a row
  under one finger, titles over a white, a black and a busy page; how fast an opened tab grows.
- **Site icons:** black logos in dark and private; sparse marks beside solid squares; icons after a relaunch offline.
- **Bar and page:** the collapse and reveal over a site's own header (github.com, a Medium article, x.com); the pill
  shrinking on a green page; the hard edge and glass merge mid-collapse; the address handoff in a slow scroll at the
  top; dark headings under the resting band; no white inset under the slim band; the status items' fade.
- **The switcher:** the zoom's first step under load; a long press on a covered card; cards under the outer screen's
  camera; a split card dragged to a new place; a card after Appearance changed.
- **Private lock, Face ID and Touch ID:** the app switcher's card shows the private mark; coming back asks once by
  itself, and a cancel stays locked with no second ask; the passcode after a failed look; "Unlock with Touch ID" on an
  SE; a private video in picture in picture across leaving and coming back; a relaunch comes back locked and signed out.
- **Hardware keyboard:** ⌥⌘W asks "Close 2 Other Tabs" on an iPhone; ⌘⇧\ opens the switcher from a page, an empty tab
  and a private tab; Escape and Command-period on a message's menu, against a stock menu.
- **Page features:** Hide Distracting Items with a finger; a Full Page screenshot from the middle of a page, in the
  reader and on Start; Save as PDF on a long page; long-press menus on links, images and images inside iframes; the find
  bar; file pickers and camera prompts; Translate's sheet and a sentence that crosses a link; HTTPS-first on a `.local`
  name.
- **Video on the inner screen:** YouTube, Vimeo and an X post play the page Safari plays, fullscreen is the system
  player, and picture in picture floats across Home, a fold and an unfold.
- **Listen to Page:** its pace at 0.75×, the lock screen and AirPods controls, a call, and the hand-over to a page's
  own sound.
- **Downloads:** a few hundred megabytes with Plain left for a minute: it finishes, says so on return, and is listed
  after a relaunch.
- **Import through the system's sheet** (TestFlight app only): Settings › Import from Another Browser lists Safari and
  brings its counts back; also from Safari's own Export Browsing Data.
- **Local network:** a router's page in a regular tab: does iOS ask, and what does the page fail with after Don't Allow?
  Record it in `docs/research/notes.md`, "Permissions".
- **Screen Time:** a website limit covers the page with the system's view, the tab's card has no thumbnail, and Plain
  counts once.
- **Widgets and system:** the small widget in StandBy; tinted and clear modes; Plain's actions in the Shortcuts editor;
  Spotlight's tiles after a day. Widget captures need a throwaway install: the extension reads the real App Group.
- **Intro:** the blocking demo on the outer screen at its real pace; the icon step's grid on an iPhone 17.
- **iCloud sync, two devices on one Apple Account:** a favorite, a reading list page and a visit show on the other
  within a minute; its open tabs show under On Other Devices; a deleted entry, Clear History and a deleted profile reach
  the other; no doubled favorites after an update; with iCloud off Plain works as before.

## Won't fix

Nothing here can be done with what the platform offers.

- **The vertical bar's menus don't report to `MenuPresence`:** the system toolbar's buttons give no will-display or
  will-end hook, so the Page Appearance offer can't wait for them.
- **Pointer and drag reveals of the strip's collapse have no UI test:** XCUITest has no iPad hover. Both run the band
  tap's path (`revealWholeBar`), which `StripCollapseTests` covers.
- **A width between frame and insets at a page sheet turn's start:** WebKit hears of a web view's new frame and its new
  insets in two messages, so a page can show for a frame or two at the width between them. `PageTurnAnchor` keeps the
  place.
- **A rounded shape under the clock with the sidebar open** (Duo's inner screen): a capsule around the status items
  reaches about 1 pt below the bar. It is the system's own backing.
- **Escape leaves a context menu open; Command-period closes it.** Stock iOS.
