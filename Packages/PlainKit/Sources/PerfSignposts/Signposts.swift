import os

/// The signposts every user-visible interaction emits (AGENTS.md rule 5). The app emits them and
/// the UI tests measure them by these exact names, so both sides read them from here.
///
/// See them live: Instruments > os_signpost, subsystem `dev.abrahamgonzalez.plainbrowser`.
public enum Signposts {
    public static let subsystem = "dev.abrahamgonzalez.plainbrowser"
    public static let category = "perf"

    public static let signposter = OSSignposter(subsystem: subsystem, category: category)

    /// Interval from `main` entering to the first screen ready: the search field first responder,
    /// or the last tab's picture and resting bar in place (message: the opening screen).
    public static let launch: StaticString = "launch"
    /// Interval from `main` entering to the first display-link callback after the first window
    /// became visible: the run loop turn that showed the window is done and the main thread runs
    /// the next frame's work. The perf gate's cold launch (`launchMs`): Apple's
    /// XCTApplicationLaunchMetric records nothing for Plain on the device and only some runs on a
    /// simulator. Time before `main` (dyld, static initializers) is not in it.
    public static let launchFirstFrame: StaticString = "launch.firstFrame"
    /// Event: the search field became first responder at launch.
    public static let searchFieldReady: StaticString = "launch.searchFieldReady"
    /// Interval: the pool creating the warm web view after the first frame.
    public static let webViewWarmUp: StaticString = "webView.warmUp"
    /// Interval: generating one paper texture tile (DesignSystem `PaperTexture`), off the main
    /// thread, once per appearance.
    public static let paperTile: StaticString = "paper.tile"
    /// Interval: making the paper's pattern color from a generated tile, on the main thread, once
    /// per appearance and display scale.
    public static let paperPattern: StaticString = "paper.pattern"
    /// Interval: the user submitting the address bar, until the load is handed to the web view
    /// (parsing the input, getting a web view, starting the load).
    public static let addressSubmit: StaticString = "address.submit"
    /// Interval from a navigation starting to its first content committing.
    public static let navCommit: StaticString = "nav.commit"
    /// Interval from a navigation starting to it finishing (or failing).
    public static let navFinish: StaticString = "nav.finish"
    /// Interval: the History screen asking for visits (opening or typing a search), until the
    /// grouped rows are ready to show.
    public static let historyLoad: StaticString = "history.load"
    /// Interval: a History "Clear" choice, until the visits are gone and the list reloaded.
    public static let historyClear: StaticString = "history.clear"
    /// Interval: Settings > Clear History and Data confirmed, until the data is cleared.
    public static let clearBrowsingData: StaticString = "settings.clearData"
    /// Event: the user changed a setting (search engine, tab layout, archive interval or appearance).
    public static let settingsChange: StaticString = "settings.change"
    /// Event: a window crossfades to new colors (Settings > Appearance).
    public static let appearanceChange: StaticString = "settings.appearance"
    /// Event: the user opened a page from History.
    public static let historyOpen: StaticString = "history.open"
    /// Interval: deleting a page from History, until it is gone from the store.
    public static let historyDelete: StaticString = "history.delete"
    /// Event: the user reordered, renamed or deleted favorites.
    public static let favoritesEdit: StaticString = "favorites.edit"

    /// Event: a haptic played (message: its kind). On the same timeline as the motion intervals
    /// (`tabSwipe`, `galleryCardClose`, …), which is how its sync with the picture is checked
    /// (docs/research/haptics.md §5).
    public static let haptic: StaticString = "haptic"

    // MARK: Shell (address bar, toolbar, page)

    /// Interval from a tap on the URL pill to the field being first responder with the search
    /// sheet's layout applied (the first visual response).
    public static let urlBarFocus: StaticString = "urlBar.focus"
    /// Interval: building the focused field's content (copied link, the page, recent and closed
    /// pages) from what is already in memory, before the frame that shows the field. Main thread;
    /// no disk.
    public static let focusContent: StaticString = "urlBar.focusContent"
    /// Interval: reading the favorites and recent pages for the focused field, off the main
    /// thread, ahead of the next focus.
    public static let focusContentLoad: StaticString = "urlBar.focusContentLoad"
    /// Event: a row the focused field offered before typing was used ("copy", "edit", "copied",
    /// "recent", "closed").
    public static let focusAction: StaticString = "urlBar.focusAction"
    /// Event: the page sheet opened (More, or a long press on the pill).
    public static let pageSheet: StaticString = "pageSheet.open"
    /// Interval from the page sheet being asked for (the tap on More) to it at rest: the popover's
    /// growth done on a wide screen (`Motion.popoverOpenRest` after the first frame), the system's
    /// presentation done otherwise.
    public static let pageSheetShow: StaticString = "pageSheet.show"
    /// Event: the page sheet's first frame is handed to the commit (its view is about to appear
    /// and, in a popover, its growth is added). From `pageSheet.show`'s start: the main thread's
    /// part of the tap's dead time, not the frame reaching the glass.
    public static let pageSheetFirstFrame: StaticString = "pageSheet.firstFrame"
    /// Event: the page sheet's popover starts shrinking back into its button.
    public static let pageSheetClose: StaticString = "pageSheet.close"
    /// Event: editing the page's address began (the page sheet's address, or the page's row).
    public static let editAddress: StaticString = "urlBar.editAddress"
    /// Interval from a tap on the URL pill to the keyboard at rest under the focused field
    /// (`keyboardDidShow`; `OpenIntervals`). The perf gate's `focusMs`: the system keyboard's own
    /// rise is inside it, so the app's part is what delays the rise's start.
    public static let urlBarReady: StaticString = "urlBar.ready"
    /// Interval: the search sheet growing from the pill ("open") or shrinking back into it
    /// ("close"), from the first frame of the motion to its rest. Ends "retargeted" when the other
    /// direction took over mid-flight.
    public static let searchSheetMorph: StaticString = "urlBar.sheetMorph"
    /// Event: how the open search sheet was closed without going anywhere ("outside": a tap on
    /// the dimmed page; "grabber"; "cancel"; "swipe"; "escape").
    public static let searchSheetDismiss: StaticString = "urlBar.sheetDismiss"
    /// Interval: a finger dragging the search sheet down, from the drag's start to its release
    /// ("collapsed" or "kept").
    public static let searchSheetDrag: StaticString = "urlBar.sheetDrag"
    /// Event: an option in the empty field was used ("mic", "micStop", "browseArm", "browseDisarm"), or
    /// the microphone acted by itself ("micNudge", "micEnd").
    public static let fieldOption: StaticString = "urlBar.fieldOption"
    /// Event: the address field's inline completion was used: "accept" (Right Arrow, End or Tab),
    /// "dismiss" (Escape or Forward Delete), "backspace" (taken away), "return" (Return opened it).
    public static let inlineCompletion: StaticString = "urlBar.completion"
    /// The part of `urlBar.ready` before the keyboard starts rising: a tap on the URL pill to
    /// `keyboardWillShow` (the shell's work, the commit of that frame and the keyboard's setup).
    /// The rest of `urlBar.ready` is the system keyboard's own rise. Reported beside `focusMs`.
    public static let urlBarKeyboardStart: StaticString = "urlBar.keyboardStart"
    /// The reference screen's tap to keyboard at rest (`-PlainPerfReference`, test runs only): a
    /// bare UIKit screen with one text field and a button, so `urlBar.ready` and `tab.newReady` can
    /// be read against what UIKit alone takes on the same device (docs/research/perf-pass-3.md).
    public static let referenceReady: StaticString = "reference.ready"
    /// The reference screen's tap to `keyboardWillShow`, as `urlBar.keyboardStart`.
    public static let referenceKeyboardStart: StaticString = "reference.keyboardStart"
    /// The reference field's keystroke: `.editingChanged`, a hop off the main thread and back, as
    /// `search.suggestions` without the database read or the rows.
    public static let referenceKeystroke: StaticString = "reference.keystroke"
    /// Interval from a keystroke in the address bar to its local suggestions (history and
    /// favorites) being on screen. Engine suggestions arrive later and are not part of it.
    public static let suggestionsShown: StaticString = "search.suggestions"
    /// Interval: the search sheet putting one suggestion list on screen (matching rows to
    /// suggestions, laying them out, starting their animation). Main-thread work per update; a
    /// keystroke makes one or more updates (local pages, then the engine's suggestions).
    public static let suggestionsApply: StaticString = "search.suggestionsApply"
    /// Event: the user began scrolling the search sheet's rows (one event per drag begin).
    public static let suggestionsScroll: StaticString = "search.suggestionsScroll"
    /// Interval from the toolbar starting to collapse or expand to it settling.
    public static let toolbarCollapse: StaticString = "toolbar.collapse"
    /// Interval: one toolbar snap, from the finger lifting (or a tap or load expanding the bar) to
    /// the bar at rest. Ends "settled", or "grabbed" when a new drag takes over mid-snap.
    public static let toolbarSnap: StaticString = "toolbar.snap"
    /// Event: the page's bottom inset followed the bar's resting state (expanded or collapsed).
    public static let pageInset: StaticString = "toolbar.pageInset"
    /// Event: the bar hides while reading (the pill sinks away). Message: what hid it.
    public static let toolbarHide: StaticString = "toolbar.hide"
    /// Event: a hidden or collapsed bar comes back whole. Message: what brought it back (scroll
    /// up, edge tap, status bar, page end, navigation...).
    public static let toolbarReveal: StaticString = "toolbar.reveal"
    /// Interval: from the push let go, or More's Hide Controls, to nothing of Plain's on screen.
    public static let framelessEnter: StaticString = "frameless.enter"
    /// Interval: from frameless ending to the bars at rest. Message: why it ended.
    public static let framelessLeave: StaticString = "frameless.leave"
    /// Event: the tab strip, part way under the top bar's band with the bar already out, comes the
    /// rest of the way out in its own spring (another tab shown, the reader asking for the tabs).
    public static let stripRelease: StaticString = "toolbar.stripRelease"
    /// Event: a move up the page under the top bar brings the tucked tab strip back with the bar
    /// (the reader's drag passed `FixedChoices.stripRevealDragTravel`, or an upward flick let go).
    /// Message: "drag" or "flick".
    public static let stripScrollReveal: StaticString = "toolbar.stripScrollReveal"
    /// Event: the status items fade out with the top bar's collapse, or back in as it expands
    /// ("hidden", "shown"; the Duo's inner screen).
    public static let statusItems: StaticString = "toolbar.statusItems"
    /// Interval: the shell's work in one page scroll callback (the toolbar's tracking, pull to
    /// refresh). Emitted only while a signpost recorder listens; the main-thread cost per scroll
    /// frame.
    public static let scrollStep: StaticString = "toolbar.scrollStep"
    /// Event: pull to refresh crossed its threshold and is armed.
    public static let pullToRefreshArm: StaticString = "ptr.arm"
    /// Event: pull to refresh was released armed and the page reloads.
    public static let pullToRefresh: StaticString = "ptr.refresh"
    /// Event: the page menu opened.
    public static let pageMenu: StaticString = "pageMenu.open"
    /// Event: Back or Forward from a button (the swipe gestures show up as navigations).
    public static let navBack: StaticString = "nav.back"
    public static let navForward: StaticString = "nav.forward"
    /// Event: the share sheet opened (message: what from, where it says: "download" from the
    /// Downloads list).
    public static let share: StaticString = "share.open"
    /// Events: page menu actions.
    public static let reload: StaticString = "page.reload"
    public static let findOnPage: StaticString = "page.find"
    /// Events: Hide Distracting Items ("begin", "hide", "refuse", "done", "cancel") and Show
    /// Hidden Items.
    public static let hideItems: StaticString = "page.hideItems"
    public static let showHiddenItems: StaticString = "page.showHiddenItems"
    /// Interval: the screenshot editor asked for the full page, to the PDF handed back (or none).
    public static let fullPage: StaticString = "page.fullPage"
    public static let copyLink: StaticString = "page.copyLink"
    public static let desktopSite: StaticString = "page.desktopSite"
    /// Event: a site's Dark Pages choice changed ("on", "off", "automatic"), from the indicator in
    /// the pill or Site Settings.
    public static let darkPagesToggle: StaticString = "page.darkPages"
    /// Event: the Dark Pages switch changed ("on", "off") from outside Settings (the suggestion).
    public static let darkPagesSwitch: StaticString = "page.darkPagesSwitch"
    /// Interval: a page's crossfade between its light and dark rendering, from the snapshot to
    /// the end of the fade.
    public static let darkPagesCrossfade: StaticString = "page.darkPagesCrossfade"
    /// Event: the Dark Pages suggestion "shown", then how it went ("turnOn", "noThanks",
    /// "timedOut", "hidden").
    public static let darkPagesSuggestion: StaticString = "page.darkPagesSuggestion"
    /// Event: the user turned cookie banner handling off ("off") or back on ("on") for a site.
    public static let cookieBannersToggle: StaticString = "page.cookieBanners"
    /// Event: the cookie banner engine answered a banner ("rejected"), only hid it ("hidden") or
    /// gave up ("failed").
    public static let cookieBannerAnswered: StaticString = "cookieBanners.answered"
    /// Event: the cookie banner engine went into a page, and why ("site rule", "host", "page").
    public static let cookieBannerEngine: StaticString = "cookieBanners.engine"
    /// Interval: reading the cookie banner engine and rules off the main thread after launch.
    public static let cookieBannersPrepare: StaticString = "cookieBanners.prepare"
    /// Interval: Translate Page, from the menu tap until the first translated text is on screen
    /// ("translated"), or until it failed or was cancelled.
    public static let translatePage: StaticString = "page.translate"
    /// Event: Show Original put the page back as the site wrote it.
    public static let showOriginal: StaticString = "page.showOriginal"
    /// Event: a page's language was detected (the name says whether it differs from the user's).
    public static let pageLanguage: StaticString = "page.language"
    /// Event: the page menu's Print opened the print sheet.
    public static let printPage: StaticString = "page.print"
    /// Interval: Save as PDF, from the menu tap until the share sheet has the file.
    public static let exportPDF: StaticString = "page.exportPDF"
    /// Event: Add to Favorites or Remove from Favorites in the page menu.
    public static let favoriteToggle: StaticString = "page.favorite"

    // MARK: Sheets the shell presents

    /// Event: Settings opened from the page menu.
    public static let settingsOpen: StaticString = "settings.open"
    /// Interval: Settings asked for (the page menu, ⌘,) until its sheet is on screen and settled.
    public static let settingsShow: StaticString = "settings.show"
    /// Event: Settings' first row opened the Passport (its own `passport.open` interval follows).
    public static let settingsPassport: StaticString = "settings.passport"
    /// Event: History opened from the page menu.
    public static let historyShow: StaticString = "history.show"
    /// Event: the Privacy Report opened (the page's, from Site Settings; the last 30 days, from Settings).
    public static let privacyReportOpen: StaticString = "privacyReport.open"
    /// A page's blocked loads were matched against the tracker index, off the main thread.
    public static let trackerMatch: StaticString = "privacyReport.match"
    /// Event: the favorites strip's long-press menu opened.
    public static let favoritesMenu: StaticString = "favorites.menu"
    /// Event: the favorites editor opened from the favorites strip.
    public static let favoritesEditorOpen: StaticString = "favorites.editorOpen"

    // MARK: Reading list

    /// Interval: Read Later in the page menu, from the tap until the page (and its reader copy,
    /// when it has an article) is saved. Message: "copy" or "link".
    public static let readingListSave: StaticString = "readingList.save"
    /// Event: Remove from Reading List in the page menu.
    public static let readingListRemove: StaticString = "readingList.remove"
    /// Event: Read Later or Add to Favorites in the Share extension (another app's share sheet).
    /// Message: "reading_list" or "favorites".
    public static let shareSave: StaticString = "share.save"
    /// Event: the Reading List sheet opened from the page menu.
    public static let readingListShow: StaticString = "readingList.show"
    /// Interval: the Reading List screen reading its rows (opening or a search), until they show.
    public static let readingListLoad: StaticString = "readingList.load"
    /// Event: the user opened a saved page from the Reading List.
    public static let readingListOpen: StaticString = "readingList.open"
    /// Event: a swipe or menu marked a saved page read or unread, or deleted it.
    public static let readingListEdit: StaticString = "readingList.edit"
    /// Interval: a saved page failed to load (offline, site gone), until its saved copy is handed
    /// to the reader.
    public static let readingListOfflineCopy: StaticString = "readingList.offlineCopy"

    // MARK: Reader

    /// Interval: a reader request, from asking for the page's article until it is returned (or
    /// found not readerable). Near zero for a repeat open of the same page.
    public static let readerExtract: StaticString = "reader.extract"
    /// Interval: showing an article in the reader view, from the request until the rendered page
    /// is handed to the reader web view.
    public static let readerShow: StaticString = "reader.show"
    /// Event: the button on a page that can't show (crashed, failed, form waiting): Reload or Try
    /// Again. The message says which.
    public static let pageStateAction: StaticString = "page.stateAction"
    /// Event: the lost page on an error page ("start", "puff", "end", "pause", "resume").
    public static let lostPage: StaticString = "page.lostPage"
    /// Interval: the lost page's still world, from the error page's first layout until it shows.
    public static let lostPageMake: StaticString = "page.lostPageMake"
    /// Interval: what only a run needs (the strips, the plane's poses), drawn right after the still world.
    public static let lostPageMakeRun: StaticString = "page.lostPageMakeRun"
    /// Interval: Play Instead or Play Again pressed, until the frame with the plane off the ground.
    public static let lostPageTakeOff: StaticString = "page.lostPageTakeOff"
    /// Event: Show Reader or Hide Reader from the page menu (or Back closing the reader).
    public static let readerToggle: StaticString = "page.reader"
    /// Event: the leading edge swipe in Reader began, or was let go short ("began", "cancelled");
    /// a committed one is `navBack` ("closes reader").
    public static let readerSwipe: StaticString = "reader.swipe"

    // MARK: On-device AI (Browse for Me, Summarize Page)

    /// Interval: a summary from the tap (Browse for Me or Summarize Page) until it is written,
    /// failed or closed. The message says which ("done", "failed", "cancelled").
    public static let summary: StaticString = "summary"
    /// Interval: loading one results page in its hidden view and reading its links (message: the
    /// engine and how many results).
    public static let summaryResults: StaticString = "summary.results"
    /// Interval: one source, from its hidden view's load to its text read and the view torn
    /// down (message: "read" or why it was skipped).
    public static let summarySource: StaticString = "summary.source"
    /// Interval: fitting the sources to the model's context (counting tokens off the main thread).
    public static let summaryFit: StaticString = "summary.fit"
    /// Interval: from the tap until the first words of the summary are on screen. The latency
    /// the perf test measures for summary start.
    public static let summaryFirstWords: StaticString = "summary.firstWords"
    /// Interval: the model writing, from the prompt sent until the last words.
    public static let summaryWrite: StaticString = "summary.write"
    /// Event: a summary recovering before it would fail (message: "loading", the page's text
    /// read again after its load; "busy" or "timeout", the model asked once more).
    public static let summaryRecovery: StaticString = "summary.recovery"
    /// Event: the summary screen opened for Browse for Me or Summarize Page.
    public static let summaryShow: StaticString = "summary.show"
    /// Event: Back from a source's first page brought its summary back.
    public static let summaryShowAgain: StaticString = "summary.showAgain"
    /// Event: a source opened from a summary (message: "new tab" or "background").
    public static let summaryOpenSource: StaticString = "summary.openSource"
    /// Event: the summary's Report row opened its sheet.
    public static let summaryReportOpen: StaticString = "summary.reportOpen"
    /// Event: a reason picked on the summary's Report sheet (message: its number), or the sheet
    /// cancelled (message: "cancel").
    public static let summaryReportChoice: StaticString = "summary.reportChoice"
    /// Interval: a summary report from Send until the server answered (message: "sent" or
    /// "failed").
    public static let summaryReportSend: StaticString = "summary.reportSend"

    // MARK: Content blocking

    /// Interval: loading the allow-list and every bundled rule list (lookups, compiles on a miss).
    public static let contentBlockingPrepare: StaticString = "contentBlocking.prepare"
    /// Interval: compiling one rule list (first launch, or an update that changed it).
    public static let contentBlockingCompile: StaticString = "contentBlocking.compile"
    /// Interval: Turn Off / Turn On Blocking on This Site, until every web view's lists follow.
    public static let contentBlockingSiteToggle: StaticString = "contentBlocking.siteToggle"
    /// Open Anyway on a page Plain blocked, or forgetting it in Site Settings: the pages list
    /// leaves (or rejoins) every page of the site.
    public static let openPageAnyway: StaticString = "contentBlocking.openPageAnyway"
    /// Interval: the tab restored at launch waiting for its rule lists before it loads
    /// (`ContentBlocker.firstRulesAttached`): about 1 ms on a normal launch; after a format change,
    /// until the priority list has compiled.
    public static let contentBlockingFirstRules: StaticString = "contentBlocking.firstRules"

    // MARK: Session restore

    /// Interval: after the first frame, reading the last session's tab and handing it to the
    /// page (its page then restores under `tab.restore`).
    public static let launchRestoreTab: StaticString = "launch.restoreTab"
    /// Interval: decoding the last tab's launch picture off the main thread, from the scene
    /// connecting (message: "decoded" or "none").
    public static let launchPictureDecode: StaticString = "launch.pictureDecode"
    /// Interval: the first frame waiting for that decode to finish (message: "ready" or
    /// "timedOut"); absent when it was already done.
    public static let launchPictureWait: StaticString = "launch.pictureWait"
    /// Interval: encoding and writing the launch picture off the main thread.
    public static let launchPictureSave: StaticString = "launch.pictureSave"
    /// Interval: the last tab's restored page shown under its picture, until the picture has
    /// faded and the live page is uncovered (message: "loaded", "timedOut" or "dropped").
    public static let launchPictureHandoff: StaticString = "launch.pictureHandoff"
    /// Event: a fresh search opened over the last tab (message: "launch" or "return").
    public static let freshSearch: StaticString = "launch.freshSearch"
    /// Interval, twice a launch: the launch splash's work on the main thread before the first
    /// frame ("prepare": the icon read and starting the off-main work as the scene connects;
    /// "show": its window and layers). Inside `launch.firstFrame`.
    public static let launchSplashBuild: StaticString = "launch.splashBuild"
    /// Interval: the launch splash on screen, from the app's first frame to the splash gone
    /// (message: how it ended: "metal", "iris", "crossfade", "skipped", "left", or "missed" when its pictures were not drawn in time and no splash showed).
    public static let launchSplash: StaticString = "launch.splash"
    /// Interval: the dive itself, from its first movement to the app filling the screen.
    public static let launchSplashDive: StaticString = "launch.splashDive"
    /// Event: the dive's frame timing (message: frames, intervals, late frames, CPU and GPU time).
    public static let launchSplashFrames: StaticString = "launch.splashFrames"
    /// Interval: the first-run launch's fold before the dive, from scheduling it to the corner
    /// landing (Core Animation's completion; message "landed", or "missed" as an event when its
    /// pictures were not drawn in time and the splash went on without it).
    public static let launchSplashFold: StaticString = "launch.splashFold"
    /// Event: a haptic cue with an animation (the fold's landing, the dive's build-up). Message:
    /// the cue, its taps and how far ahead it was scheduled (ms).
    public static let hapticCue: StaticString = "haptics.cue"

    // MARK: Tabs (TabStore). The shell emits these around its `TabStore` calls.

    /// Interval: a new tab, from the open request (new-tab button, link, popup) to its pane
    /// showing it (or, in the background, to it being in the list). Message: "shown",
    /// "background", "popup", or "reused" when New Tab found an empty tab of its kind on screen
    /// and opened the field on it.
    public static let tabOpen: StaticString = "tab.open"
    /// Interval from New Tab (a menu, the gallery, a swipe past the last tab) to the keyboard at
    /// rest under the new tab's focused search field (`keyboardDidShow`; `OpenIntervals`). The perf
    /// gate's `newTabMs`.
    public static let newTabReady: StaticString = "tab.newReady"
    /// Event: the bar's New Tab button, tapped ("tap") or its long-press menu's other kind ("menu");
    /// the page sheet's New Tab chip where the bar has none ("sheet").
    public static let barNewTab: StaticString = "bar.newTab"
    /// Event: Forward joined Back's capsule in the phone bar ("in") or left it ("out"), in one
    /// spring with the pill's end.
    public static let barForward: StaticString = "bar.forward"
    /// The part of `tab.newReady` before the keyboard starts rising (`keyboardWillShow`), as
    /// `urlBar.keyboardStart` for the pill. Reported beside `newTabMs`.
    public static let newTabKeyboardStart: StaticString = "tab.newKeyboardStart"
    /// Interval: closing a tab (button, flick in the gallery, `window.close()`), until the next
    /// tab is on screen.
    public static let tabClose: StaticString = "tab.close"
    /// Interval: a tab's close motion from the input to rest. The message names the surface:
    /// strip, sidebar, page (the gallery's is galleryCardClose).
    public static let tabCloseMotion: StaticString = "tab.closeMotion"
    /// Interval: choosing a tab (gallery, bar swipe, sidebar), until its page is on screen.
    public static let tabSelect: StaticString = "tab.select"
    /// Interval: the auto-archive check at launch or on returning to the foreground, until the
    /// due tabs are out of the store. The message holds how many moved.
    public static let tabArchive: StaticString = "tab.archive"
    /// Event: an archived tab restored from the archive screen or its search.
    public static let tabUnarchive: StaticString = "tab.unarchive"
    /// Event: Reopen Closed Tab.
    public static let tabReopen: StaticString = "tab.reopen"
    /// Event: Close All Tabs.
    public static let tabCloseAll: StaticString = "tab.closeAll"
    /// Event: Close Other Tabs (the surface it came from).
    public static let tabCloseOthers: StaticString = "tab.closeOthers"
    /// Interval: the tab session read at launch, off the main thread (Storage emits it).
    public static let tabSessionLoad: StaticString = "tab.sessionLoad"
    /// Interval: one batched tab write, off the main thread (Storage emits it).
    public static let tabSave: StaticString = "tab.save"
    /// Interval: a swipe along the expanded address bar, from the finger starting to move until the
    /// page settles. Exclusive and without an end message, so XCTOSSignpostMetric measures it.
    public static let tabSwipe: StaticString = "tab.swipe"
    /// Interval: a bar swipe from the finger lifting until the page settles (visibly at rest,
    /// `visualSettle`) and the new tab has taken over. The part Plain owns: it leaves out the
    /// finger's own travel, which in UI tests is the test's scripted drag.
    public static let tabSwipeSettle: StaticString = "tab.swipeSettle"
    /// Interval inside `tab.swipeSettle`: the page at rest on the neighbour, its web view moving
    /// into the page container (`completeTabSwipe`). A live neighbour takes touches when it ends; a
    /// restored one keeps its picture over the page until it has loaded (up to 1.5 s).
    public static let tabSwipeHandoff: StaticString = "tab.swipeHandoff"
    /// Event right after `tab.swipe` ends: where it landed, "switched" (the neighbour tab),
    /// "stayed", "newTab" (past the last tab) or "cancelled".
    public static let tabSwipeEnd: StaticString = "tab.swipeEnd"
    /// Event: Previous Tab or Next Tab picked from the tabs menu ("previous" or "next").
    public static let tabsMenuSwitch: StaticString = "tab.menuSwitch"
    /// Event: Previous Tab or Next Tab run from the pill's accessibility actions ("previous" or "next").
    public static let pillAccessibilitySwitch: StaticString = "tab.pillAccessibilitySwitch"
    /// Event: the tab gallery opened from the tabs button ("button") or a swipe up from the address
    /// bar ("swipe"); the page then zooms into its card under `gallery.show`.
    public static let galleryOpen: StaticString = "gallery.open"
    /// Event: the archive screen opened from the gallery.
    public static let archiveShow: StaticString = "archive.show"
    /// Event: the switcher said "N tabs archived · Show" after an archive pass (the count).
    public static let archiveNotice: StaticString = "archive.notice"
    /// Interval: the Archive screen reads its tabs and puts them in their sections (open, search).
    public static let archiveLoad: StaticString = "archive.load"
    /// Interval inside `search.suggestions`: the open tabs matched against the typed text (in
    /// memory, on the keystroke). The message holds how many matched.
    public static let tabSearchMatch: StaticString = "tabSearch.match"
    /// Event: a "Switch to Tab" row picked in the address bar ("here", or "window" for a tab of
    /// another window), or refused ("gone": the tab closed or moved meanwhile).
    public static let tabSearchSwitch: StaticString = "tabSearch.switch"
    /// Event: the Search Tabs sheet opened over the switcher (More → Search Tabs, or ⌘F).
    public static let tabSearchOpen: StaticString = "tabSearch.open"
    /// Interval: the Search Tabs sheet's results for one query (open tabs and the archive).
    public static let tabSearchLoad: StaticString = "tabSearch.load"
    /// Event: a Search Tabs result picked ("open" or "archived").
    public static let tabSearchPick: StaticString = "tabSearch.pick"
    /// Event: private browsing turned on or off (the gallery, the wide tab list's switch, a split ended by it).
    public static let privateMode: StaticString = "tab.privateMode"
    /// Interval: the screen changing mode ("in": to private, "out": to regular), from the change
    /// to the end of its ink (`InkFill`) or crossfade (`Motion.modeChangeDuration`).
    public static let privateModeSwitch: StaticString = "tab.privateModeSwitch"
    /// Event: the private tabs locked ("left app", "left private"), or an unlock ended
    /// ("unlocked", "cancelled", "failed"); "leave" is Leave Private from the locked screen.
    public static let privateLock: StaticString = "tab.privateLock"
    /// Event: the gallery switched to another profile's tabs from its profile switcher.
    public static let profileShow: StaticString = "profile.show"
    /// Event: a way to another profile's tab that is not an explicit pick was refused, and the
    /// window kept its profile (F14 of the tab model).
    public static let profileKept: StaticString = "profile.kept"
    /// Event: a profile was made, from the gallery's More menu or the switcher.
    public static let profileCreate: StaticString = "profile.create"
    /// Event: a profile was renamed.
    public static let profileRename: StaticString = "profile.rename"
    /// Event: a profile and everything in it were deleted.
    public static let profileDelete: StaticString = "profile.delete"
    /// Interval: a profile's history database opening, off the main thread, the first time the
    /// window shows one of its tabs in a launch.
    public static let profileDataOpen: StaticString = "profile.dataOpen"
    /// Interval: the open databases (the main one and every open profile's) freeing SQLite's
    /// memory and their statement caches, on a memory warning or on entering the background.
    public static let databaseMemoryRelease: StaticString = "storage.releaseMemory"
    /// Event: a short toast over the chrome (Reopen Tab after a close, a finished download).
    public static let toast: StaticString = "toast.show"
    /// Event: a one-time tip showed (message: which, "tabsMenu" for the tabs button's long press).
    public static let tipShow: StaticString = "tip.show"
    /// Event: a tip retired for good (message: which, then why: "used" when its gesture ran,
    /// "dismissed" when it closed or TipKit stopped offering it).
    public static let tipRetire: StaticString = "tip.retire"
    /// Event: a line saying a feature is off for Plain (a site's camera, microphone or location
    /// request, Save Image, cellular data). The message says which.
    public static let systemAccessNotice: StaticString = "systemAccess.notice"
    /// Event: Settings from such a line, or a Site Settings row that is off in Settings: Plain's page
    /// in the Settings app opens.
    public static let openSettings: StaticString = "systemAccess.openSettings"
    /// Event: Site Settings changed a site's camera, microphone, location or motion answer.
    public static let sitePermissionChange: StaticString = "site.permission"

    // MARK: Tab gallery (TabGalleryUI emits these)

    /// Interval: opening the gallery, from the tabs button or the swipe up (the shell getting the
    /// gallery ready and the page's snapshot, since 2026-11-27) until the page visibly rests on
    /// its card (`visualSettle`; Core Animation finishes the spring's tail a few hundred ms later).
    public static let galleryShow: StaticString = "gallery.show"
    /// Where `gallery.show` counts the page as at rest, in points: within this distance of its card
    /// on every edge, and moving less than this in a frame (so a page still crossing the card's
    /// frame at speed doesn't count). Half a point is below what the eye can see move.
    public static let visualSettle: Double = 0.5
    /// Interval: a card zooming into its page, until the page visibly rests there (`visualSettle`,
    /// the same rule as `gallery.show`, since 2026-11-27); the live page takes over then.
    public static let galleryOpenTab: StaticString = "gallery.openTab"
    /// Interval: the dead time before the page moves into its card, from where `gallery.show`
    /// starts (the tabs button's action, or the swipe up's pan starting) to the first frame whose
    /// page has moved at least a quarter point. A late start reads as lag however quick the spring
    /// is (docs/research/motion-audit.md); the gallery perf test reports it, unbudgeted. Not under
    /// Reduce Motion (nothing moves).
    public static let galleryShowFirstFrame: StaticString = "gallery.showFirstFrame"
    /// Interval: the same for `gallery.openTab`, from the card's tap to its first moved frame.
    public static let galleryOpenTabFirstFrame: StaticString = "gallery.openTabFirstFrame"
    /// Interval: a picked card's face over its page, from the zoom's rest until the page takes over
    /// (message: `LaunchHoldRules.Reason`, or "dropped" when another tab took the screen).
    public static let galleryFaceHold: StaticString = "gallery.faceHold"
    /// Interval: a card flicked away (or closed from its button or menu), until the card has left
    /// and the cards reflow.
    public static let galleryCardClose: StaticString = "gallery.cardClose"
    /// Interval: one scroll of the gallery, from the finger down until it stops moving.
    public static let galleryScroll: StaticString = "gallery.scroll"
    /// Interval: applying a new tab list to the gallery (diff and layout).
    public static let galleryReload: StaticString = "gallery.reload"
    /// Events: gallery actions with no motion of their own.
    public static let galleryNewTab: StaticString = "gallery.newTab"
    public static let galleryReopen: StaticString = "gallery.reopen"
    public static let galleryCloseAll: StaticString = "gallery.closeAll"
    public static let galleryReorder: StaticString = "gallery.reorder"
    /// A tab list read its tabs again: "strip" when it showed a change, "strip.skip" when nothing it
    /// shows had changed (items, focus, mode), so it applied nothing.
    public static let tabListReload: StaticString = "tabList.reload"
    public static let galleryMenu: StaticString = "gallery.menu"
    public static let galleryCopyLink: StaticString = "gallery.copyLink"
    public static let galleryShare: StaticString = "gallery.share"
    public static let galleryOtherPane: StaticString = "gallery.otherPane"
    /// Event: a swipe on a gallery card that let go before closing it.
    public static let galleryCardKept: StaticString = "gallery.cardKept"
    /// Event: tap or swipe up on the gallery's empty space, back to the tab on screen.
    public static let galleryBack: StaticString = "gallery.back"
    /// Event: a finger spun the mark on the start screen.
    public static let startMarkSpin: StaticString = "start.markSpin"

    /// Interval: putting a tab's page on screen (tab switch). Restoring a discarded tab starts here
    /// too; its page coming back is `tab.restore`.
    public static let tabAttach: StaticString = "tab.attach"
    /// Interval from a discarded tab's restore starting to its page committing.
    public static let tabRestore: StaticString = "tab.restore"
    /// Interval: checking that WebKit still has a store's session cookies (launch, return from the
    /// background) and putting the saved ones back when it lost them. Page loads in that store
    /// wait for it (`SessionCookieKeeper`).
    public static let sessionCookiesCheck: StaticString = "sessionCookies.check"
    /// Interval from a tab's discard starting (reading its state) to its web view being released.
    public static let tabDiscard: StaticString = "tab.discard"
    /// Interval of a tab thumbnail snapshot, until WebKit returns the image.
    public static let tabSnapshot: StaticString = "tab.snapshot"
    /// Interval: drawing an empty tab's card, its mode's resting start screen, off screen (the
    /// first card of a look: a mode, appearance, text size, profile name or shortcuts). The
    /// message is the mode ("regular", "private").
    public static let startPictureDraw: StaticString = "startPicture.draw"
    /// Interval: fetching a site's icon, from the page's answer to the icon stored (or none
    /// found). Off the main thread but for the page's answer. The message is "stored" or "none".
    public static let faviconFetch: StaticString = "favicon.fetch"
    /// Interval: decoding a stored icon at a view's size, off the main thread.
    public static let faviconDecode: StaticString = "favicon.decode"
    /// Interval from the engine asking the shell (dialog, sign-in, certificate warning, permission,
    /// external app, universal link) to the answer. The kind is the interval's message.
    public static let enginePrompt: StaticString = "engine.prompt"
    /// Event: a download started or ended; the message says which and how.
    public static let download: StaticString = "download"
    /// Interval: a long press on a link or image, from WebKit asking for the menu until the menu
    /// is built (it includes one round trip to the page to find a pressed image).
    public static let linkMenu: StaticString = "linkMenu.build"
    /// Event: a link menu action; the message names it.
    public static let linkMenuAction: StaticString = "linkMenu.action"
    /// Interval: a link preview's web view being made and its load started.
    public static let linkPreview: StaticString = "linkMenu.preview"
    /// Event: page zoom changed from the page menu; the message is the new percentage.
    public static let pageZoom: StaticString = "page.zoom"
    /// Event: the page's file (a PDF) was handed to Downloads.
    public static let savePage: StaticString = "page.save"
    /// Event: the Downloads list opened.
    public static let downloadsShow: StaticString = "downloads.show"
    /// Event: Show in Files from the Downloads list.
    public static let downloadShowInFiles: StaticString = "download.showInFiles"
    /// Event: a finished download opened in Quick Look.
    public static let downloadPreview: StaticString = "download.preview"
    /// Event: Retry on a failed or cancelled download.
    public static let downloadRetry: StaticString = "download.retry"
    /// Event: Delete File on a finished download (the file and its row go).
    public static let downloadDelete: StaticString = "download.delete"
    /// Event: Clear List in the Downloads sheet (the rows go, the files stay).
    public static let downloadsClear: StaticString = "downloads.clear"
    /// Interval: PassKit loaded, off the main thread, the first time a page serves a Wallet pass
    /// (once per process; it is never loaded at launch); the message is "loaded" or "missing".
    public static let walletLoad: StaticString = "wallet.load"
    /// Interval: a downloaded Wallet pass (or bundle) read off the main thread, from the finished
    /// download to the passes PassKit read; the message is "read" or "unreadable".
    public static let walletRead: StaticString = "wallet.read"
    /// Event: the system's Add to Wallet sheet shown for a pass a page sent.
    public static let walletShow: StaticString = "wallet.show"
    /// Interval: EventKit or Contacts (with their UI frameworks) loaded, off the main thread, the
    /// first time a page sends a calendar file or a contact card (once per process each); the
    /// message is the kind and "loaded" or "missing".
    public static let systemFileLoad: StaticString = "systemFile.load"
    /// Interval: a downloaded calendar file, contact card or 3D model read off the main thread;
    /// the message is the kind and "read" or "unreadable".
    public static let systemFileRead: StaticString = "systemFile.read"
    /// Event: the system's sheet shown for a file a page sent (Add to Calendar, New Contact, AR
    /// Quick Look); the message is the kind.
    public static let systemFileShow: StaticString = "systemFile.show"
    /// Event: tracking parameters removed from a link; the message is where ("copy", "share",
    /// "open": a link from another app or the address field).
    public static let linkTrackingRemoved: StaticString = "linkTracking.removed"
    /// Event: a tab's web content process terminated.
    public static let tabCrash: StaticString = "tab.crash"
    /// Event: a page's passkey request failed because Plain can't use passkeys yet (no
    /// web-browser entitlement); the message says whether the shell was told.
    public static let passkeyUnavailable: StaticString = "signIn.passkeyUnavailable"
    /// Event: another app opened a web link in Plain (as the default browser); its tab's open is
    /// the `tab.open` interval that follows.
    public static let linkFromOtherApp: StaticString = "link.fromOtherApp"
    /// Interval: Plain asked iOS to open a link in the app that claims it (universal links only),
    /// from the call to the answer. Message: `<source> opened|web|late` (source: otherApp,
    /// redirect, chat, comments, card, frameExit; late: the answer came after the arrival wait).
    public static let appLinkCheck: StaticString = "appLink.check"
    /// Event: a link came back from an app within the return window and loaded in Plain.
    public static let appLinkReturn: StaticString = "appLink.return"
    /// Event: an app took a redirect hop and the tab Plain made for the link closed.
    public static let appLinkTabClosed: StaticString = "appLink.tabClosed"
    /// Event: a deferred side-pane change finished after a newer pane request and was dropped (message: the door).
    public static let staleIntentDropped: StaticString = "Stale intent dropped"
    /// Event: Shortcuts, Siri, a widget, a control or a Spotlight action asked for a command
    /// (search, a tab, the tab switcher); the message names it. Its tab or gallery interval follows.
    public static let systemCommand: StaticString = "system.command"

    // MARK: First-run intro (FeatureUI emits these)

    /// Animation interval: the Stem mark assembling on the splash (ring draws, dawn rises, fold
    /// folds), until it lands or a tap skips it. Instruments shows its frame rate and hitches.
    public static let introSplash: StaticString = "intro.splash"
    /// Animation interval: one step of the intro handing over to the next (blur dissolve, staggered
    /// entrance). The message names the step it goes to.
    public static let introStep: StaticString = "intro.step"
    /// Animation interval: the blocking demo's page going clean or cluttered (the toggle).
    public static let introBlockingDemo: StaticString = "intro.blockingDemo"
    /// Animation interval: the Browse for Me demo playing (a question, its sources, the cited
    /// points), by itself on arrival or again from a tap on its row.
    public static let introBrowseDemo: StaticString = "intro.browseDemo"
    /// Animation interval: the default-browser step's demo (a link opening in Plain), by itself
    /// on arrival or again from a tap on its message.
    public static let introLinkDemo: StaticString = "intro.linkDemo"
    /// Interval: back from Settings on the default-browser step, from the scene's activation to the
    /// turn that changes the page (on screen with the next frame); the message is the answer.
    public static let introDefaultAnswer: StaticString = "intro.defaultAnswer"
    /// Event: Turn On Apple Intelligence was tapped on the intro's Browse for Me step.
    public static let introAISettings: StaticString = "intro.aiSettings"
    /// Event: the intro's Browse for Me step re-read the model's availability; the message names
    /// the answer.
    public static let introAIAvailability: StaticString = "intro.aiAvailability"
    /// Animation interval: the intro dissolving into the search field, until it is gone.
    public static let introFinish: StaticString = "intro.finish"
    /// Event: the intro was skipped; the message names the step it was skipped from.
    public static let introSkip: StaticString = "intro.skip"
    /// Interval (off the main thread): the intro soundtrack starting, from the decision to the
    /// players started; the message says "audio" or "clock" (no sound: VoiceOver, a failure).
    public static let soundtrackStart: StaticString = "soundtrack.start"
    /// Event: the soundtrack moved to a slide's scene; the message names the scene and how long
    /// after the tap its figure lands, in ms ("none" when tapping fast skipped it).
    public static let soundtrackScene: StaticString = "soundtrack.scene"
    /// Interval: the soundtrack ending (the fade, or the ending chord ringing out) until its
    /// engine is released; the message names the ending.
    public static let soundtrackEnd: StaticString = "soundtrack.end"
    /// Interval (off the main thread): the intro's haptic engine starting.
    public static let introHapticsStart: StaticString = "introHaptics.start"
    /// Event: a haptic pattern was scheduled; the message names its kind (scene, ending), the
    /// scene, its touches and its lead in ms.
    public static let introHapticsSegment: StaticString = "introHaptics.segment"
    /// Event: a UI haptic quieted the haptic music; the message is how long the message took to
    /// reach the companion, in ms.
    public static let introHapticsDuck: StaticString = "introHaptics.duck"
    /// Event: touches were dropped because their moment had passed; the message is how many.
    public static let introHapticsDrop: StaticString = "introHaptics.drop"
    /// Interval: the haptic engine stopping, until it is released.
    public static let introHapticsStop: StaticString = "introHaptics.stop"
    /// Event: the music glyph was tapped (the music and the haptic music); the message is the
    /// new choice ("on" or "off").
    public static let introMusicToggle: StaticString = "introMusic.toggle"
    /// Interval: an app icon change, from the pick until the system confirms it.
    public static let appIconChange: StaticString = "appIcon.change"
    /// Event: Set as Default Browser was tapped (intro step or the empty-tab card).
    public static let defaultBrowserPrompt: StaticString = "defaultBrowser.open"
    /// The start screen's default-browser card was closed.
    public static let defaultBrowserCardClose: StaticString = "defaultBrowser.cardClose"
    /// Interval (off the main thread): asking the system whether Plain is the default browser;
    /// the end's message is the answer.
    public static let defaultBrowserCheck: StaticString = "defaultBrowser.check"

    // MARK: Duo layouts (M3)

    /// Interval: a split opening (page menu, link menu, gallery, sidebar), until both panes show.
    public static let splitOpen: StaticString = "split.open"
    /// Interval: a pane closing, until the remaining page fills the window.
    public static let splitClose: StaticString = "split.close"
    /// Event: the panes traded places.
    public static let splitSwap: StaticString = "split.swap"
    /// Event: Separate Tabs on a split's entry (the strip, the sidebar): its two tabs are tabs of
    /// their own again.
    public static let splitSeparate: StaticString = "split.separate"
    /// Event: a tab dragged in the sidebar armed to combine with the row it is onto (message:
    /// "arm", or "refused" for a row it can't pair with).
    public static let sidebarCombine: StaticString = "sidebar.combine"
    /// Interval: a pinch apart on a split's row in the sidebar, from its start until it lifts
    /// (message: "separate" or "cancelled").
    public static let sidebarSeparatePinch: StaticString = "sidebar.separatePinch"
    /// Event: a tab dragged in the strip armed to combine with the tab it is onto (message: "arm",
    /// or "refused" for an entry it can't pair with).
    public static let stripCombine: StaticString = "strip.combine"
    /// Interval: a pinch apart on a split's entry in the strip, from its start until it lifts
    /// (message: "separate" or "cancelled").
    public static let stripSeparatePinch: StaticString = "strip.separatePinch"
    /// Event: the focused pane changed (a touch on the other pane, or a tab chosen in it).
    public static let paneFocus: StaticString = "pane.focus"
    /// Interval: the side pane opening (More, the edge swipe, History, Find on Page), from the
    /// request until its spring settles. The message says what it shows.
    public static let sidePaneOpen: StaticString = "sidePane.open"
    /// Interval: the side pane closing, until the page has its width back.
    public static let sidePaneClose: StaticString = "sidePane.close"
    /// Event: the side pane switched what it shows (Reader, Find, History).
    public static let sidePaneSection: StaticString = "sidePane.section"
    /// Interval: the side pane's picker moving to a new section, from the tap to the spring at
    /// rest (or the Reduce Motion crossfade's end).
    public static let sidePanePicker: StaticString = "sidePane.picker"
    /// Interval: Find in the side pane, from a query to its list of matches.
    public static let sidePaneFind: StaticString = "sidePane.find"
    /// Interval: a finger on the side pane's divider, from the drag's start until it lifts. The
    /// message says where it settles ("narrow", "half", "wide", "full", "close", "cancelled").
    public static let sidePaneDrag: StaticString = "sidePane.drag"
    /// Interval: the divider settling (after a drag, a double tap, the menu, a key, VoiceOver or
    /// the expand button) until it rests and the page and the pane have their new frames.
    public static let sidePaneSettle: StaticString = "sidePane.settle"
    /// Interval: one commit of a new width to the page's web views or the pane's content: the
    /// layout pass that gives them their new frames (one per side per settle).
    public static let sidePaneCommit: StaticString = "sidePane.commit"
    /// Event: the divider came to rest at a new width ("narrow", "half", "wide", "full").
    public static let sidePaneWidth: StaticString = "sidePane.width"
    /// Event: a new window was asked for (Open in New Window, New Window).
    public static let windowOpen: StaticString = "window.open"
    /// Event: a command from the keyboard or the menu bar (message: which, never a page).
    public static let command: StaticString = "command"
    /// Event: a tab dragged out of the strip or the sidebar (message: whether it carries its link).
    public static let tabDragOut: StaticString = "tab.dragOut"
    /// Event: links dropped on the strip or the sidebar (message: how many), each opening a tab.
    public static let linkDrop: StaticString = "tab.linkDrop"
    /// Event: another window was brought forward from the tabs menu.
    public static let windowSwitch: StaticString = "window.switch"
    /// Interval: a size change of the window (fold, unfold, rotation), from
    /// `viewWillTransition(to:with:)` to its completion. The page insets apply with each pane's
    /// new frame within it. The message is the target size.
    public static let foldTransition: StaticString = "fold.transition"
    /// Event: a page back at the size it was read at after a turn went back to exactly that place
    /// (`PageTurnAnchor`).
    public static let pageTurnKept: StaticString = "page.turnKept"
    /// Interval: the page on screen changing to desktop or mobile after its pane changed size,
    /// from the reload to the crossfade onto the new page. The message is the new mode.
    public static let contentModeSwitch: StaticString = "contentMode.switch"
    /// Event: a page kept its mode after its pane changed size, and why (`typedInput`, `media`,
    /// ...); its next navigation gets the new mode.
    public static let contentModeKept: StaticString = "contentMode.kept"
    /// Event: a pane starts to change size (a fold, a split, the side pane), at its first notice:
    /// "may" (the safe area or the layout changed) or "will" (a window resize, a divider drag).
    public static let contentModePaneChange: StaticString = "contentMode.paneChange"
    /// Event: the reader's place being read when a pane starts to change size, before the page
    /// reflows ("request", then "reply" when the page answered).
    public static let contentModePlace: StaticString = "contentMode.place"
    /// Event: the reloaded page was scrolled back to the reader's place. The message is the
    /// scroll position it ended at.
    public static let contentModeRestore: StaticString = "contentMode.restore"
    /// Interval: the sidebar moving between Hidden, Rail and Expanded, until it rests. The message
    /// is the state it rests in.
    public static let sidebarState: StaticString = "sidebar.state"
    /// Event: a control of the sidebar's footer or its edge swipe was used ("all tabs", "more",
    /// "edge swipe"); the Private switch is `privateMode` ("sidebar in", "sidebar out").
    public static let sidebarFooter: StaticString = "sidebar.footer"
    /// The tab list (the strip or the sidebar) came in with the second tab, or left with the
    /// last but one ("shown" or "hidden").
    public static let tabListPresence: StaticString = "tabList.presence"

    /// Event: a hardware keyboard shortcut acted (message: which one, `KeyShortcut.identifier`).
    public static let keyShortcut: StaticString = "key.shortcut"
    /// Event: a long press on Back or Forward listed the tab's history (message: back or forward).
    public static let historyMenu: StaticString = "nav.historyMenu"
    /// Event: a page picked from that list (message: the offset, negative is back).
    public static let historyJump: StaticString = "nav.historyJump"
    /// Event: a pinch in on a page at its smallest zoom, lifted past the line, summarizes it.
    public static let summaryPinch: StaticString = "summary.pinch"
    /// Event: the system's undo (shake, three-finger swipe, ⌘Z) reopened the last closed tab.
    public static let undoCloseTab: StaticString = "tab.undoClose"
    /// Interval: the refresh arrow spinning after a pull, until the page's load ends.
    public static let pullRefreshing: StaticString = "ptr.refreshing"

    /// Interval: one fetch of iCloud changes, from the sync engine's will-fetch to did-fetch.
    public static let syncFetch: StaticString = "sync.fetch"
    /// Interval: one send of local changes to iCloud.
    public static let syncSend: StaticString = "sync.send"
    /// Interval: fetched records written into the databases (message: count).
    public static let syncApply: StaticString = "sync.apply"
    /// Interval: a first sync queued every entity of the databases (message: count).
    public static let syncInitialUpload: StaticString = "sync.initialUpload"
    /// Event: the iCloud account changed (message: "signIn", "signOut", "switch", "unavailable").
    public static let syncAccount: StaticString = "sync.account"
    /// Event: a tab from another device was opened here.
    public static let syncOpenRemoteTab: StaticString = "sync.openRemoteTab"
    /// `StaticString` names as `String`, for `XCTOSSignpostMetric(subsystem:category:name:)`.
    public static func name(_ name: StaticString) -> String {
        name.description
    }
    /// Interval: reading the files picked for an import (unzip, parse) off the main thread, until
    /// the summary's contents are ready.
    public static let importRead: StaticString = "import.read"
    /// Interval: an import writing into the profile's database, from Import to its result.
    public static let importWrite: StaticString = "import.write"
    /// Event: an import ended (message: how much it added).
    public static let importDone: StaticString = "import.done"
    /// Event: the import screen asked for files or the system's import sheet (message: which).
    public static let importChoose: StaticString = "import.choose"

    #if DEBUG
    // MARK: Messages phase 0 proofs (Debug only; docs/research/messages-proofs.md)

    // The post zoom's intervals (`messages.openPost`, `messages.backToConversation`) are Messages'
    // own now: `Signposts+MessagesUI.swift`.
    /// Event: a proof screen opened (message: which).
    public static let proofOpen: StaticString = "proof.open"
    // The card build's intervals (`proof.card*`) are in `Signposts+MessagesUI.swift`: the
    // builder is Messages' own now.
    /// Interval: an embed's host page shown, until the embed's iframe fired `load` (message: platform).
    public static let proofEmbedLoad: StaticString = "proof.embedLoad"
    /// Event: the first real tap on an embed.
    public static let proofEmbedTap: StaticString = "proof.embedTap"
    /// Interval: the first tap on an embed, until WebKit reports media playing.
    public static let proofEmbedPlay: StaticString = "proof.embedPlay"
    /// Event: the lead's verdict on a link (message: the verdict).
    public static let proofVerdict: StaticString = "proof.verdict"
    /// Event: an embed's web content process was killed on purpose (memory proof).
    public static let proofEmbedKill: StaticString = "proof.embedKill"
    /// Interval: "Tap to reload" tapped on a crashed embed, until its iframe loaded again.
    public static let proofEmbedRecover: StaticString = "proof.embedRecover"
    /// Event: a message deleted in the mock conversation.
    public static let proofDeleteMessage: StaticString = "proof.deleteMessage"
    #endif
}
