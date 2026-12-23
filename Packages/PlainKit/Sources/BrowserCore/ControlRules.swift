import Foundation

// docs/state-rules.md as plain values. The shell describes the state it is in (`ChromeState`,
// `GalleryState`); these rules say which control shows, hides or dims. The view code only applies
// the answer, so every "is this control on screen?" decision lives here and is tested over the
// state matrix on macOS (BrowserCoreTests/ControlRulesTests).

/// How a control appears in the current state.
public enum ControlVisibility: Sendable, Equatable {
    /// Shown and working.
    case shown
    /// Shown but disabled: it applies, but cannot act right now.
    case dimmed
    /// Not on screen. Under the top bar's and the phone bar's capsules it gives up its slot (the
    /// capsule holds what shows); the anchored buttons (Back, Tabs, More) never move for it.
    case hidden

    public var isVisible: Bool { self != .hidden }
    public var isEnabled: Bool { self == .shown }

    /// Hidden in place becomes dimmed: the Duo's system vertical bar packs its items itself, so
    /// inside a mode nothing hides there (principle 5).
    public func dimmingInsteadOfHiding(_ dims: Bool) -> ControlVisibility {
        dims && self == .hidden ? .dimmed : self
    }
}

/// The bar's third slot (§3). Its long press is always the tabs menu.
public enum TabsSlotFace: Sendable, Equatable {
    /// The switcher has a card to show: a tap opens the gallery, as the swipe up does.
    case tabs
    /// On the start screen with nothing else open: you are already in a new tab.
    case hidden
}

/// What the page in the tab on screen is doing, first match wins (§7, item 7).
public enum PageCondition: Sendable, Equatable {
    case loading, loaded, failed, crashed, awaitingResubmit
}

/// What the page menu's first item is (§4).
public enum ReloadItem: Sendable, Equatable {
    case reload, stop, hidden
}

/// The reload control inside the resting pill (§3): Reload, Stop while the page loads, or
/// nothing. Its long press offers Reload Without Cache.
public enum PillReloadFace: Sendable, Equatable {
    case reload, stop, hidden
}

/// The reader item in the page menu (§4).
public enum ReaderItem: Sendable, Equatable {
    case show, hide, hidden
}

/// The side pane item in the page menu (§4): Show Side Pane, Hide Side Pane, or nothing where the
/// pane can't show (the Duo's outer screen, phones).
public enum SidePaneItem: Sendable, Equatable {
    case show, hide, hidden
}

/// The page appearance control inside the resting pill (§3): the glyph of what the page shows
/// (Dark, Light, or Off by the user's choice), or absent while Plain changes nothing.
public enum PageAppearanceIndicator: Sendable, Equatable {
    case shown(PageAppearance)
    case hidden
}

/// What page appearance is doing on the page on screen, toward the colors it shows in (dark in
/// dark colors, light in light). docs/research/dark-pages-optin.md, the state table.
public enum DarkPagesPage: Sendable, Equatable {
    /// A page that already shows that way by its own design, or not checked yet.
    case none
    /// The page could be converted, and nothing is chosen (Off by default).
    case available
    /// Plain converts the page (darkens a light one, lightens a dark one).
    case converted
    /// The page could be converted, and the user chose Off for this site.
    case off
}

/// The translate item in the page menu (§4).
public enum TranslateItem: Sendable, Equatable {
    case translate, showOriginal, hidden
}

/// The cookie banner item in Site Settings (§4).
public enum CookieBannersItem: Sendable, Equatable {
    /// Plain answers the site's cookie banner (rejecting where it can): offer to stop.
    case turnOff
    /// The user stopped it for this site: offer to start again.
    case turnOn
    case hidden
}

/// The state of the browser screen, in the terms of docs/state-rules.md §2.
public struct ChromeState: Sendable, Equatable {
    /// A tab is on screen. An empty tab counts; no tab at all (first run) does not.
    public var hasTab = false
    /// The tab on screen is its list's fallback (`TabStore.fallbackTabIDs`): the empty tab Plain
    /// made where the last tab closed, or at launch with none. Alone, it stands where "no tab"
    /// stood, and the bar looks as it did then (`standsForNoTab`).
    public var isFallback = false
    /// The tab on screen has an address: loaded, loading, failed or crashed. False is Start.
    public var hasPage = false
    public var condition = PageCondition.loaded
    public var isPrivate = false
    /// Back has something to do: history, the reader to close, or an opener to return to.
    public var canGoBack = false
    public var canGoForward = false
    public var isReaderOpen = false
    public var isFindOpen = false
    /// The search field is open (Editing mode).
    public var isEditing = false
    /// The Downloads list has a row: one running, or one kept (this launch's, or an earlier
    /// launch's whose file is still there).
    public var hasDownloads = false
    /// The search field holds a query (not only spaces).
    public var hasQuery = false
    /// The empty field shows rows of its own (recent pages, closed tabs, a copied link).
    public var showsFocusRows = false
    /// Open tabs besides the one on screen, regular and private together. An empty tab is a tab
    /// and counts (owner, 2026-11-29; docs/state-rules.md, principle 7).
    public var others = 0
    /// Tabs in the on-screen tab's own list (regular or private), itself included.
    public var listCount = 0
    /// Tabs of that list Close All Tabs would close: pinned tabs stay (`closeAllKeepsPinnedTabs`).
    public var closableInList = 0
    /// Tabs of that list Close Other Tabs would close (`TabStore.otherTabs(closedByCloseOthersOn:)`):
    /// besides the tab on screen, its split partner and pinned tabs.
    public var closableOthers = 0
    /// The bar swipe has a neighbour on that side in `list`.
    public var hasPrevious = false
    public var hasNext = false
    /// A tab switch is running or presses are waiting behind it: Next/Previous Tab still reach the
    /// queue and resolve against the tab on screen when their turn comes.
    public var isSwitchingTabs = false
    /// The recently closed stack holds a batch.
    public var hasClosed = false
    /// The archive holds at least one tab.
    public var hasArchived = false
    /// The window's profile keeps nothing yet (no favorites, recent pages or unread reading list)
    /// and the import offer was never retired: the start screen offers Import from Another
    /// Browser (docs/research/import.md).
    public var offersImport = false
    /// The buttons sit in the system's vertical bar (iPhone Duo): it dims instead of hiding.
    public var usesVerticalBar = false
    /// The buttons sit in the top bar of a wide screen (the Duo's inner screen, iPad): Back and
    /// Forward are always in its row, dimmed when they have nothing to do.
    public var usesTopBar = false
    // Facts about the page, for the page menu.
    public var isWebPage = false
    /// The tab shows a shared post in Plain's post frame (docs/research/messages.md §4): never a
    /// web page (`isWebPage` is false), and the page's own tools have nothing to act on.
    public var isPostFrame = false
    public var isReaderAvailable = false
    public var isPDF = false
    /// What page appearance is doing on the page.
    public var darkPages = DarkPagesPage.none
    /// The page appearance the page's site gets (its own choice, else the default), and whether
    /// it is the site's own (`PageAppearanceChoices`).
    public var pageAppearance = PageAppearance.off
    public var pageAppearanceIsOwn = false
    /// The page's language is known, can be translated on the device, and is not one the user
    /// reads (their preferred languages).
    public var isForeignLanguage = false
    /// The page's language is known and is not one the user reads, whether or not the device can
    /// translate it (Summarize Page would write in that language).
    public var isUnreadLanguage = false
    /// The on-device model writes in the page's language, or the language isn't known yet (the
    /// run then says so if it can't). False only for a known language the model doesn't support.
    public var isSummaryLanguage = true
    /// The page shows translated text, or a translation is on its way.
    public var isTranslated = false
    /// The user turned cookie banner handling off for this site.
    public var isCookieBannersOff = false
    /// Items the user hid on this site (Hide Distracting Items), for the kind of tab on screen.
    public var hiddenItemCount = 0
    /// Hide Distracting Items is picking on the page: the bar stands aside, as for Find.
    public var isHidingItems = false
    /// Messages exists in this app (the pill's glyph, the start screen's shortcut, More's dot).
    public var offersMessages = false
    /// Messages is the side pane's section, on screen.
    public var isMessagesInPane = false
    /// The window is narrower than `FixedChoices.phoneBarForwardMinWidth` (the SE, the mini).
    public var isNarrowWindow = false
    /// Messages fills the window (its full-screen surface), the page under it.
    public var isMessagesSurfaceOpen = false
    /// The page's address has a Site Comments thread (`CommentHost.key`: the web's schemes, a
    /// public host). False in a private tab, where there is none.
    public var hasCommentThread = false
    /// The page can be a favorite (history-recordable address).
    public var isRecordable = false
    /// A Duo split can show (width and height both regular).
    public var canSplit = false
    /// Two panes show; the rules describe the focused one.
    public var isSplit = false
    /// The side pane can show here (the top bar's screens: the Duo's inner screen).
    public var canShowSidePane = false
    /// The side pane is open in this window.
    public var isSidePaneOpen = false
    /// The sidebar (Tab Layout Left or Right) is in effect: it is the tab list.
    public var sideTabs = false
    /// VoiceOver or Switch Control runs: the bar stays reachable, never hidden.
    public var usesAssistiveTech = false
    /// Apple's on-device model can run now (`AIAvailability.available`): eligible phone, Apple
    /// Intelligence on, model ready, language supported.
    public var isAIAvailable = false
    /// The search field holds text that would search, not an address (`AddressBarInput.search`).
    public var queryIsSearch = false

    public init() {}
}

/// Which controls show in `ChromeState` (docs/state-rules.md §3 to §5, §8).
public struct ControlRules: Sendable, Equatable {
    public let state: ChromeState

    public init(_ state: ChromeState) {
        self.state = state
    }

    /// Start mode: no page in the tab on screen.
    public var isStart: Bool { !state.hasPage }

    /// The page shows and can be read, scrolled and zoomed (loading or loaded).
    private var isPageShowing: Bool {
        state.hasPage && (state.condition == .loading || state.condition == .loaded)
    }

    // MARK: The bar (§3)

    /// Editing hides the button bar (the keyboard and the field take the bottom), in the glass bar
    /// and in the Duo's vertical bar alike (§6). So does Find on Page: the find bar replaces the
    /// page's bar (§7).
    public var barShown: Bool { !state.isEditing && !state.isFindOpen && !state.isHidingItems }

    /// Start mode with the field closed, in the glass bar: the bar holds at most Tabs and More, so
    /// it shrinks to a round glass button beside the pill (a capsule with both) instead of a
    /// full-width bar with one button at its end. Start is its own mode, so the bar may change
    /// shape (§1, principle 5). The Duo's vertical bar packs its own items.
    public var barBesidePill: Bool { isStart && !state.isEditing && !state.usesVerticalBar }

    /// The phone's own bottom bar holds the buttons (every iPhone but the Duo, in portrait and on
    /// its side): one row, Back, the pill, then Tabs and More (owner, 2026-11-29;
    /// docs/research/phone-bar.md, option A). The Duo's vertical bar and the top bar are not it.
    public var usesPhoneBar: Bool { !state.usesVerticalBar && !state.usesTopBar }

    /// The bar may leave the screen while the user reads (state rules, "Chrome while reading"):
    /// only on a loaded page. Not while it loads (the pill carries the progress and the page may
    /// not have painted), not on a failed, crashed or resend page (its button is the next step),
    /// not while editing or finding, and never for VoiceOver or Switch Control, which need the
    /// bar in reach. The pill stays allowed in all of these, as it is today. The page must also
    /// be long enough, which the shell checks from the scroll view.
    public var chromeMayHide: Bool {
        isPageShowing && state.condition == .loaded && !state.isEditing && !state.isFindOpen
            && !state.usesAssistiveTech
    }


    /// Leftmost; dim inside Page so its place stays muscle memory. Hidden on Start, except in
    /// the wide top bar, where Back and Forward are always in the row (owner, 2026-11-29: "both
    /// forward and back should always exist, just dim when not available"), so the row never
    /// changes shape.
    public var back: ControlVisibility {
        guard !isStart else { return state.usesTopBar ? .dimmed : .hidden }
        // A narrow phone's bar has one place for history: with nowhere back, Forward has it.
        if narrowPhoneBar, !state.canGoBack, forward.isVisible, state.canGoForward { return .hidden }
        return state.canGoBack ? .shown : .dimmed
    }

    /// The phone bar of a window narrower than `FixedChoices.phoneBarForwardMinWidth` (the SE, the
    /// mini): one place for Back or Forward, the pill keeping the rest of the row.
    public var narrowPhoneBar: Bool { usesPhoneBar && state.isNarrowWindow }

    /// Hidden until there is somewhere forward; dim in the vertical bar and in the wide top bar,
    /// which always shows it (as `back`). In the reader it does nothing, so a Forward already
    /// showing dims. In the phone bar a hidden Forward gives its slot to the pill: it joins Back's
    /// capsule only while it can act, Back never moves, and the change waits while a finger is on
    /// the bar (`forwardHeld`).
    public var forward: ControlVisibility {
        guard !isStart else { return state.usesTopBar ? .dimmed : .hidden }
        let base: ControlVisibility
        if state.isReaderOpen {
            base = state.canGoForward ? .dimmed : .hidden
        } else {
            base = state.canGoForward ? .shown : .hidden
        }
        return base.dimmingInsteadOfHiding(state.usesVerticalBar || state.usesTopBar)
    }

    /// Forward in the phone bar's row: always, except on a narrow phone (`narrowPhoneBar`) while
    /// Back can act. There it is in Back's long press and the page sheet's address row; with
    /// nowhere back it takes Back's place, so the history place is never empty and never two
    /// wide (`forward` still says whether there is somewhere forward).
    public var forwardInPhoneBar: Bool { !narrowPhoneBar || !state.canGoBack }

    /// What the phone bar's Forward shows while a finger rests on the bar: its place (in the bar or
    /// out of it) is kept until the finger lifts, so nothing changes width under a touch. A Forward
    /// that stays but can no longer act dims; one that would arrive waits, hidden.
    public static func forwardHeld(_ rule: ControlVisibility, isPlaced: Bool, fingerOnBar: Bool) -> ControlVisibility {
        guard fingerOnBar, rule.isVisible != isPlaced else { return rule }
        return isPlaced ? .dimmed : .hidden
    }

    /// New Tab in the Duo's bars (docs/research/new-tab.md): in every state with the bar, regular
    /// or private, loaded or not, and on Start too: New Tab always adds a tab, so there is always
    /// one to add (owner, 2026-11-29: "we should be able to open many new tabs as we want"). Never
    /// in the phone bar (owner, 2026-11-29): there New Tab is the tabs menu's first item, the page
    /// sheet's chip (`moreNewTab`), the swipe past the last tab, the switcher's "+" and Command-T
    /// (the pill searches in the tab on screen since 2026-11-30, owner: "Same tab"). With no tabs
    /// too, in both modes (owner, 2026-12-22: "when I close all tabs in regular mode, there's no way
    /// to add more empty tabs if I wanted to"): the first tap makes the empty tab on screen the
    /// user's, the next adds one.
    public var newTab: ControlVisibility { usesPhoneBar || usesSkinnyBar ? .hidden : .shown }

    /// No tab of the user's on screen: none at all (before the saved tabs are in), or a fallback
    /// tab alone in its list (docs/state-rules.md, principle 1). The window always shows a tab,
    /// but a fallback alone in its list is the start screen "with no tabs" of that list, regular
    /// or private, whatever the other list holds (owner, 2026-12-07: "I should be able to go to
    /// the no tabs state by closing the last tab in both regular and private mode"): no New Tab
    /// card and no Close Tab, which would each only make another one like it. New Tab stays
    /// (`newTab`, `moreNewTab`). The Tabs
    /// slot stays while the other list has tabs (`galleryHasCards`): the switcher is the way to
    /// them.
    public var standsForNoTab: Bool { !state.hasTab || (state.isFallback && state.listCount <= 1) }

    /// The wide top bar beside the sidebar (Tab Layout Left or Right): Back, Forward, the pill and
    /// the sidebar's toggle only (owner, 2026-12-01: "leave back and forward and reload on the
    /// address bar but settings (dots), new tab and tab switcher can be removed"). New Tab lives in
    /// the sidebar's header; the mode, All Tabs and More (the page sheet) in its footer; the pill's
    /// long press still opens the page sheet.
    public var usesSkinnyBar: Bool { state.usesTopBar && state.sideTabs }

    /// History, Settings and Edit Favorites apply everywhere: in the bar's More, or in the
    /// sidebar's More beside the skinny bar.
    public var more: ControlVisibility { usesSkinnyBar ? .hidden : .shown }

    /// Tabs whenever the switcher has a card, the swipe up's predicate: with one page tab the tap
    /// opens its card, as dragging the bar up does (owner, 2026-11-27). With
    /// side tabs the slot shows and hides the sidebar, which is always there to toggle (M3).
    public var tabsSlot: TabsSlotFace {
        state.sideTabs || opensGallery ? .tabs : .hidden
    }

    /// The switcher can open: it has a card, or the wide top bar shows, whose buttons each keep a
    /// place of their own. With nothing open Tabs stays there and opens the empty switcher (its
    /// New Tab, its Private side), so the bar has no hole (lead, 2026-12-22; it narrows the owner's
    /// rule of 2026-11-26 to the phone and the Duo's outer screen).
    public var opensGallery: Bool { state.usesTopBar || galleryHasCards }

    /// The phone bar draws the tabs slot as the grabber inside the pill (lead, variant B), not as
    /// a button in the trailing capsule (owner, 2026-12-11: "the bottom bar seems too
    /// overloaded ... maybe the tab switcher toggle since you can already go by swiping up the
    /// bar, but that also needs to somehow be designed to be intuitive"). On a page the row is
    /// Back, the pill, Messages and More; on Start the pill with Messages and More beside it (one
    /// bar language on a phone; lead, 2026-12-11). The grabber says the bar pulls up and takes no
    /// touch: the bar's swipe up opens the switcher, More's hold the tabs menu. The Duo's bars and
    /// the top bar keep their Tabs.
    public var tabsSlotIsGrabber: Bool { usesPhoneBar && !state.sideTabs }

    /// The Tabs button in the bar: wherever the slot shows, except where the grabber is its face.
    public var tabsButton: ControlVisibility {
        tabsSlot == .hidden || tabsSlotIsGrabber ? .hidden : .shown
    }

    /// The grabber inside the phone bar's pill: the tabs slot's face on a page, while the bar shows
    /// (it steps aside with the bar for editing, Find and Hide Items).
    public var barGrabber: ControlVisibility {
        tabsSlotIsGrabber && tabsSlot == .tabs && barShown ? .shown : .hidden
    }

    /// The gallery has a card to show: another tab, or the tab on screen, an empty one too (one
    /// tab shows its card alone, with New Tab in the bar under it). An empty tab is a tab with a
    /// New Tab card (owner, 2026-11-29), as one page tab has its card (owner, 2026-11-27). Only
    /// with no tab at all (first run, everything closed) is there nothing to show.
    public var galleryHasCards: Bool { state.others >= 1 || !standsForNoTab }

    /// The swipe up from the bar opens the gallery whenever it has a card, so the gesture always
    /// means the switcher; otherwise it bumps ("nothing there"). Off with side tabs: the sidebar
    /// is the switcher.
    public var swipeUpOpensGallery: Bool { !state.sideTabs && galleryHasCards }

    /// The bar's gestures run; Find on Page owns the bottom while it is open (§7).
    public var acceptsBarGestures: Bool { !state.isFindOpen && !state.isHidingItems && barShown }

    /// A sideways bar swipe moves between tabs. With no tab at all it only bumps.
    public var barSwipeSwitchesTabs: Bool { !standsForNoTab }

    /// The New Tab card past the last tab: from any tab, an empty one too (New Tab always adds).
    public var offersNewTabCard: Bool { !standsForNoTab && !state.hasNext }

    /// Off on Start, in the reader, and on failed, crashed or resend pages (their button owns it).
    public var pullToRefresh: Bool { isPageShowing && !state.isReaderOpen }

    /// The reload glyph at the resting pill's trailing end (owner, 2026-11-28: "easy access to
    /// refresh"), with pull to refresh's predicate, so the button and the gesture never disagree
    /// (principle 3): on a page that shows, Reload, or Stop while it loads. Not on Start (nothing
    /// to reload), not in the reader (the article is already what the page has; Back leaves it),
    /// not on a failed, crashed or resend page (its one button, Try Again or Reload, is the next
    /// step; a second would repeat it), not while editing (the pill is the field). Private tabs
    /// keep it. The collapsed pill and the inner screen's slim band leave it out on their own:
    /// they take a tap that brings the bar back, nothing else.
    public var pillReload: PillReloadFace {
        guard pullToRefresh, !state.isEditing else { return .hidden }
        return state.condition == .loading ? .stop : .reload
    }

    /// Reload Without Cache, the pill reload's long press: wherever Reload itself shows.
    public var reloadFromOrigin: Bool { pillReload == .reload }

    // MARK: The tabs menu (§5)

    /// Always: New Tab adds a tab, on an empty tab too (owner, 2026-11-29).
    public var menuNewTab: Bool { true }

    /// Always, as New Tab.
    public var menuNewPrivateTab: Bool { true }

    /// A pair shown with 2 or more tabs in the list; each dims at its end unless a tab switch is
    /// running or queued (keys and the menu agree: presses queue and resolve against the tab on
    /// screen when their turn comes).
    public var menuPreviousTab: ControlVisibility {
        guard state.listCount >= 2 else { return .hidden }
        return state.hasPrevious || state.isSwitchingTabs ? .shown : .dimmed
    }

    public var menuNextTab: ControlVisibility {
        guard state.listCount >= 2 else { return .hidden }
        return state.hasNext || state.isSwitchingTabs ? .shown : .dimmed
    }

    /// The gallery from the menu, with the swipe up's predicate. With side tabs too, as the button
    /// there toggles the sidebar; there the sidebar already lists a lone tab, so it needs another.
    public var menuShowAllTabs: Bool { state.sideTabs ? state.others >= 1 : galleryHasCards }
    /// Tab undo (Reopen Closed Tab, ⌘Z, shake, the start screen's Reopen) is off in private
    /// (docs/state-rules.md, "Closing a tab"): it would leave private to bring back a regular
    /// tab, and a private close keeps nothing to bring back.
    public var offersTabUndo: Bool { state.hasClosed && !state.isPrivate }
    public var menuReopenClosedTab: Bool { offersTabUndo }
    public var menuArchivedTabs: Bool { state.hasArchived }
    /// Any tab on screen, an empty one too: it is a tab (its close offers no Reopen).
    public var menuCloseTab: Bool { !standsForNoTab }
    /// Close All N Private Tabs, on a private tab with another private tab open: every private tab
    /// of the window goes and the private session ends, in one step, as Safari's and Chrome's
    /// Close All; the window stays private on a fresh empty private tab (owner D3, D10). Confirmed
    /// first, as in regular (D8). With one, Close Tab does the same.
    public var menuCloseAllPrivateTabs: Bool { state.isPrivate && state.listCount >= 2 }
    /// Close All Tabs under Close Tab, as Safari's tabs button offers it: on a regular tab, with two
    /// or more tabs it would close (one is Close Tab's job). Confirmed first, as in the gallery's
    /// More (`CloseAllWording`, the same question in both modes).
    public var menuCloseAllTabs: Bool { !state.isPrivate && state.closableInList >= 2 }
    /// Close Other Tabs, between Close Tab and Close All, as in Safari's tab menus: while the
    /// tab's own list (its mode and profile) has another tab it would close (its split partner
    /// and pinned tabs stay). The count is the other tabs it would close (`closableOthers`).
    public var menuCloseOtherTabs: Bool { !standsForNoTab && state.closableOthers >= 1 }

    // MARK: The page menu (§4)

    /// Stop in Reload's place while loading; nothing to reload on Start or in the reader.
    public var reload: ReloadItem {
        guard state.hasPage, !state.isReaderOpen else { return .hidden }
        return state.condition == .loading ? .stop : .reload
    }

    /// Nothing to find on an error; in the reader it finds in the article.
    public var findOnPage: Bool { (isPageShowing && !state.isPostFrame) || (state.hasPage && state.isReaderOpen) }

    public var reader: ReaderItem {
        if state.isReaderOpen { return .hide }
        return state.hasPage && state.condition == .loaded && state.isReaderAvailable ? .show : .hidden
    }

    public var savePDF: Bool {
        state.hasPage && state.condition == .loaded && state.isPDF && !state.isReaderOpen
    }

    /// Share and Copy Link: any page, the failed one's address included.
    public var shareAndCopy: Bool { state.hasPage }

    /// Zoom acts on the page, which is hidden under the reader.
    public var zoom: Bool { isPageShowing && !state.isReaderOpen && !state.isPostFrame }

    /// Stays on a failed page: a remembered Desktop Site choice can be why it failed.
    public var desktopSite: Bool {
        guard state.hasPage, state.isWebPage, !state.isReaderOpen else { return false }
        return isPageShowing || state.condition == .failed
    }

    /// Like Desktop Site. In a private tab the choice is kept for the private session only, as
    /// Cookie Banner Blocking's is (`ContentBlocker`'s private choices are never saved).
    public var blockingToggle: Bool { desktopSite }

    /// Site Settings' "Page Appearance" (Dark, Light, Off) on every web page itself (not under the
    /// reader, not on an error page): how the site looks is the user's to choose in any colors of
    /// Plain's, as it is separate from Plain's own Appearance.
    public var pageAppearanceMenu: Bool {
        isPageShowing && state.isWebPage && !state.isReaderOpen
    }

    /// The control in the resting pill, while Plain chooses how the page looks: Dark (the site's
    /// dark design, or darkened), Light (its light design, or lightened), or Off when the user
    /// chose it for this site against a default (so the way back is where it was left). Absent
    /// when nothing is applied (the page as the site made it, by default), while editing (the
    /// field takes the pill), under the reader and on error pages.
    public var pageAppearanceIndicator: PageAppearanceIndicator {
        guard isPageShowing, state.isWebPage, !state.isReaderOpen, !state.isEditing else { return .hidden }
        switch state.pageAppearance {
        case .dark: return .shown(.dark)
        case .light: return .shown(.light)
        case .off: return state.pageAppearanceIsOwn ? .shown(.off) : .hidden
        }
    }

    /// Translate Page on a loaded page in a language the user doesn't read; Show Original while it
    /// is translated (also while loading: a translated page keeps translating what it adds).
    /// Under the reader too: the reader follows the page's translation, so the item acts on the
    /// article and the page; the article has finished, so the page's load state doesn't gate it
    /// (nor does an error under it). Never on an error page without the reader.
    public var translate: TranslateItem {
        guard state.isWebPage, state.isReaderOpen ? state.hasPage : isPageShowing else { return .hidden }
        if state.isTranslated { return .showOriginal }
        return (state.condition == .loaded || state.isReaderOpen) && state.isForeignLanguage ? .translate : .hidden
    }

    /// Print and Save as PDF, Plain's actions in the share sheet, act on what finished loading: the
    /// page, a PDF, or the reader's article (which prints instead of the page under it). Not on
    /// Start, while loading (half a page), or on an error or crashed page (Plain's own message,
    /// nothing of the site's).
    public var print: Bool {
        if state.isReaderOpen { return state.hasPage }
        return state.hasPage && state.condition == .loaded && (state.isWebPage || state.isPDF)
    }

    /// As Print, except on a PDF, which is already one: "Save PDF to Files" keeps the original.
    public var saveAsPDF: Bool { print && (state.isReaderOpen || !state.isPDF) }

    /// The screenshot editor's Full Page (`UIScreenshotService`), as Safari offers it: the whole
    /// page that finished loading, or the reader's article. Not on Start, while loading, on an
    /// error or crashed page (Plain's own message), or on a PDF (iOS shows the document itself).
    public var fullPage: Bool {
        print && (state.isReaderOpen || (state.isWebPage && !state.isPDF)) && !state.isHidingItems
    }

    /// Hide Distracting Items: on a web page that finished loading, itself (not under the reader,
    /// whose article has no distractions, not on an error page, not while editing).
    public var hideItems: Bool {
        isPageShowing && state.isWebPage && state.condition == .loaded && !state.isReaderOpen && !state.isEditing
            && !state.isPDF
    }

    /// Show Hidden Items: where Hide Distracting Items is, once the site has hidden items.
    public var showHiddenItems: Bool { hideItems && state.hiddenItemCount > 0 }

    /// Cookie banners are answered on every web page (`FixedChoices.cookieBannersHandled`); the
    /// switch for the site sits with the other per-site choices, on the page itself only.
    /// Private tabs: shown, kept for the private session only.
    public var cookieBanners: CookieBannersItem {
        guard isPageShowing, state.isWebPage, !state.isReaderOpen else { return .hidden }
        return state.isCookieBannersOff ? .turnOn : .turnOff
    }

    /// A page that never loaded is not a favorite; the reader's page is.
    public var favorite: Bool {
        guard state.hasPage, state.isRecordable else { return false }
        return state.isReaderOpen || state.condition == .loaded
    }

    /// Read Later follows Add to Favorites: a page that loaded, or the reader's page. A failed
    /// page is not saved (there is nothing to read later, and it may never load).
    public var readLater: Bool { favorite }

    /// A saved page whose load failed for want of the network (offline, the site gone or slow to
    /// answer) opens its saved copy in the reader (`FixedChoices.readingListOpensCopyWhenOffline`).
    /// Not on a certificate error: the site answered, and its warning must stay in front.
    public static func opensSavedCopy(errorDomain: String, code: Int) -> Bool {
        guard FixedChoices.readingListOpensCopyWhenOffline, errorDomain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed,
            NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorTimedOut, NSURLErrorCannotConnectToHost,
            NSURLErrorInternationalRoamingOff, NSURLErrorCallIsActive,
        ].contains(code)
    }

    /// Summarize Page: an article (the reader's own, or a loaded page Reader can read), where the
    /// on-device model can run. A page Reader can't read has no article to summarize; without
    /// the model the item is left out, never dimmed (§4). Not on a page in a language the user
    /// doesn't read: the summary is written in the page's language, so Translate Page is the
    /// item that helps there (and the menu keeps fitting the Duo's outer screen). Nor on a page in
    /// a language the model doesn't write in: it could only fail there (2026-12-02).
    public var summarizePage: Bool {
        guard state.isAIAvailable, state.hasPage, !state.isUnreadLanguage, state.isSummaryLanguage else { return false }
        return state.isReaderOpen || (state.condition == .loaded && state.isReaderAvailable && !state.isPDF)
    }

    /// Downloads: while the list isn't empty.
    public var downloads: Bool { state.hasDownloads }

    /// Open in Other Pane: a page that shows, where a split can show and none does yet.
    public var openInOtherPane: Bool {
        state.canSplit && !state.isSplit && !state.isSidePaneOpen && isPageShowing && !state.isReaderOpen
    }

    /// Swap Panes and Close Pane while a split shows, whatever the focused pane holds. The side
    /// pane takes the second pane's place while it is open, so neither applies then.
    public var paneItems: Bool { state.canSplit && state.isSplit && !state.isSidePaneOpen }

    /// Show or Hide Side Pane wherever the pane can show, page or start screen: History is useful on
    /// either, and the item is how the pane closes from the bar.
    public var sidePane: SidePaneItem {
        guard state.canShowSidePane, !state.isEditing else { return .hidden }
        return state.isSidePaneOpen ? .hide : .show
    }

    /// History and Find on Page open in the side pane where it can show (next to the page), and
    /// as a sheet and the find bar elsewhere.
    public var historyInSidePane: Bool { state.canShowSidePane }
    public var findInSidePane: Bool { state.canShowSidePane && !state.isReaderOpen }

    // The tabs menu's other items sit in More's top section in every state where they apply, one
    // visible tap away; the long press on the tabs slot is a shortcut, never the only way (owner,
    // 2026-11-26).

    /// Whether the start screen's first shortcut opens a private tab (Private Tab) rather than
    /// leaving private (Leave Private). In private (any private tab, a page too, or an empty pane
    /// in a private window) the page sheet has Leave Private too: the way out where every private
    /// tab can reach it, the strip and the sidebar having none (owner D2 = B, 2026-11-30).
    public var moreNewTabOpensPrivate: Bool { !state.isPrivate }

    /// New Tab, first among the page sheet's places: where the bar has no "+" (the phone bar),
    /// on a page and on Start alike (New Tab always adds a tab). Not where the bar holds "+"
    /// (principle 8). With no tabs too, as the "+" (`newTab`).
    public var moreNewTab: Bool { usesPhoneBar }

    /// Show All Tabs in the page sheet, beside New Tab, where the tabs slot is the phone bar's
    /// grabber: the one way to the switcher that is neither a gesture nor a small target (lead,
    /// 2026-12-11). The swipe up's predicate (principle 3).
    public var moreShowAllTabs: Bool { tabsSlotIsGrabber && swipeUpOpensGallery }

    // MARK: The search field (§6)

    /// Browse for Me beside the field: while the text would search (an address opens, there is
    /// nothing to browse), where the on-device model can run. Private tabs too: it leaves nothing
    /// behind (`FixedChoices.summariesLeaveNoTrace`).
    public var browseForMe: Bool { state.isEditing && state.queryIsSearch && state.isAIAvailable }

    // MARK: The start screen (§3)

    /// While a query is typed on the start screen, the mark, sentence and shortcuts recede (fade,
    /// shrink a little, drift up) so suggestion rows never draw over them; they come back when the
    /// query is cleared or the field closes (owner, 2026-11-26). The same while the empty field
    /// shows rows of its own (recent pages, closed tabs, a copied link): they take the paper the
    /// mark kept company.
    public var startScreenRecedes: Bool { isStart && state.isEditing && (state.hasQuery || state.showsFocusRows) }
    /// Small shortcuts under the mark on the start screen, only the ones that apply: a private tab
    /// always (a regular one from an empty private tab), Reopen Closed Tab with `closed`, Archived
    /// Tabs with `archived`, and Import while a regular profile keeps nothing yet (`offersImport`):
    /// where someone new looks first, gone for good once they keep anything.
    public var startShortcuts: [StartShortcut] {
        guard isStart else { return [] }
        var shortcuts: [StartShortcut] = [moreNewTabOpensPrivate ? .privateTab : .regularTab]
        // No Messages shortcut: the bar's Messages button is on the start screen too, one tap
        // away in the same place as on a page (owner, 2026-12-07: "that other navigation will
        // be pointless at that point").
        if offersTabUndo { shortcuts.append(.reopenClosedTab) }
        if state.hasArchived { shortcuts.append(.archivedTabs) }
        if state.offersImport, !state.isPrivate { shortcuts.append(.importData) }
        return shortcuts
    }
}

/// Close All's words (docs/research/tab-model-2026-11-30.md, D8): one question in both modes, the
/// same on every surface (the tabs menu, the switcher's More), naming what it closes.
public enum CloseAllWording {
    /// The menu item and the confirmation's button: "Close All 5 Tabs", "Close All 3 Private
    /// Tabs"; with one, "Close 1 Tab", "Close 1 Private Tab".
    public static func title(count: Int, isPrivate: Bool) -> String {
        switch (count == 1, isPrivate) {
        case (true, false): String(localized: "Close 1 Tab")
        case (true, true): String(localized: "Close 1 Private Tab")
        case (false, false): String(localized: "Close All \(count) Tabs")
        case (false, true): String(localized: "Close All \(count) Private Tabs")
        }
    }
}

/// Close Other Tabs' words, in Close All's style (`CloseAllWording`): they name what goes, the
/// same on every surface (the tabs menu, a card's, a strip tab's and a sidebar row's menu, ⌥⌘W).
public enum CloseOthersWording {
    /// The menu item and the confirmation's button: "Close 7 Other Tabs", "Close 3 Other Private
    /// Tabs"; with one, "Close 1 Other Tab", "Close 1 Other Private Tab".
    public static func title(count: Int, isPrivate: Bool) -> String {
        switch (count == 1, isPrivate) {
        case (true, false): String(localized: "Close 1 Other Tab")
        case (true, true): String(localized: "Close 1 Other Private Tab")
        case (false, false): String(localized: "Close \(count) Other Tabs")
        case (false, true): String(localized: "Close \(count) Other Private Tabs")
        }
    }

    /// The Reopen offer for a batch of `count` tabs: "Reopen Tab", "Reopen 7 Tabs".
    public static func reopen(count: Int) -> String {
        count == 1 ? String(localized: "Reopen Tab") : String(localized: "Reopen \(count) Tabs")
    }

    /// Whether Close Other Tabs asks first: when it would close more than one tab (a single close
    /// never asks, ui-reference "Confirmations").
    public static func asks(count: Int) -> Bool { count >= FixedChoices.closeOthersAsksFrom }
}

/// A shortcut under the start screen's mark.
public enum StartShortcut: Sendable, Equatable {
    case privateTab, regularTab, reopenClosedTab, archivedTabs, importData, messages
}

// MARK: - Tab gallery (§6)

/// The gallery's list and what it can do, in the terms of docs/state-rules.md §6.
public struct GalleryState: Sendable, Equatable {
    /// Cards in the shown list, empty tabs included.
    public var listCount = 0
    /// Cards Close All Tabs would close (pinned tabs stay).
    public var closableCount = 0
    public var isPrivateList = false
    /// The tab on screen is a card in the shown list.
    public var selectionInList = false
    public var hasClosed = false
    public var hasArchived = false
    /// Profiles there are; 0 where the data source has none (previews, tests).
    public var profileCount = 0
    /// The data source can search its tabs (the shell's can; previews can't).
    public var canSearch = false
    /// Another device sent open tabs of the shown list's profile (iCloud sync), as last read off
    /// the main thread: More's On Other Devices section has something to list.
    public var hasOtherDevices = false

    public init() {}
}

/// Where the gallery goes after its last card in the shown list closes (§6).
public enum GalleryAfterLastCard: Sendable, Equatable {
    /// The tab on screen still exists (it is in the other list): the gallery opens it.
    case openScreenTab
    /// The other list has tabs: the gallery switches to it.
    case switchList
    /// Nothing left: the search field.
    case search
}

public struct GalleryRules: Sendable, Equatable {
    public let state: GalleryState

    public init(_ state: GalleryState) {
        self.state = state
    }

    /// In an empty list, the empty state's button is the one New Tab (principle 8).
    public var newTabButton: Bool { state.listCount > 0 }

    /// Done returns to the tab on screen, so it shows only when that tab is in the list.
    public var done: Bool { state.selectionInList }

    public var reopenClosedTab: Bool { state.hasClosed && !state.isPrivateList }
    public var archivedTabs: Bool { state.hasArchived && !state.isPrivateList }

    /// With one card, its swipe or menu closes it. The private list offers Close All Private Tabs
    /// with any card: it is how people expect to end private browsing (Safari, Chrome).
    public var closeAllTabs: Bool { state.closableCount >= (state.isPrivateList ? 1 : 2) }

    /// The profile switcher above the cards: only with a second profile to switch to, and never
    /// over private tabs, which belong to no profile's data.
    public var profileSwitcher: Bool { state.profileCount >= 2 && !state.isPrivateList }

    /// New Profile in the More menu while Personal is the only profile; from the second one on it
    /// lives in the switcher's menu with the profiles.
    public var newProfile: Bool { state.profileCount == 1 && !state.isPrivateList }

    /// Search Tabs (More, ⌘F) once there is something to look through: a second card in the
    /// list, or (the regular list) an archived tab. With one card and no archive there is nothing
    /// to find (docs/decisions.md, "Find an open tab").
    public var searchTabs: Bool { state.canSearch && (state.listCount >= 2 || archivedTabs) }

    /// On Other Devices in More: the window's own regular list only (never private; the data
    /// source says nothing for another profile's list).
    public var otherDevices: Bool { state.hasOtherDevices && !state.isPrivateList }

    /// A menu button with an empty menu is a dead end; one with an item always shows.
    public var more: Bool { searchTabs || reopenClosedTab || archivedTabs || otherDevices || closeAllTabs || newProfile }

    /// Whether a card's close offers Reopen: private tabs never come back, and an empty tab has
    /// nothing to bring back (its close adds no batch).
    public func reopenToastAfterClose(cardHasPage: Bool) -> Bool { !state.isPrivateList && cardHasPage }

    /// The list the gallery opens on (true: private), or nil when it must not open (no tab to
    /// switch to). Opening the switcher never changes the mode: with a tab on screen, its list,
    /// even when that list is empty once an empty tab is dropped (owner, 2026-11-29: "it should
    /// stay in private if I'm in private regardless of the amount of actual tabs open on
    /// private"). With no tab on screen, the regular list while it has tabs, else the private one.
    public static func listToOpen(screenTabIsPrivate: Bool?, regularCount: Int, privateCount: Int) -> Bool? {
        guard regularCount + privateCount > 0 else { return nil }
        if let screenTabIsPrivate { return screenTabIsPrivate }
        return regularCount == 0
    }

    /// The last card of the shown list just closed. Never an empty gallery (Arc).
    public static func afterLastCard(screenTabStillOpen: Bool, otherListCount: Int) -> GalleryAfterLastCard {
        if screenTabStillOpen { return .openScreenTab }
        return otherListCount > 0 ? .switchList : .search
    }
}

// MARK: - First-run intro

/// What the intro may promise on this screen.
public enum IntroRules {
    /// "Made for iPhone Duo — Unfold for two pages side by side" shows only on a phone that folds.
    /// UIKit says so directly: a `UIHingeInteraction` gets a hinge only in a hierarchy that has
    /// one (iOS 27.1). The traits back it up until that first answer: the outer screen (the system
    /// gives it a vertical bar edge) or the inner one (both size classes regular). Only on the
    /// phone idiom: a full-screen iPad is regular both ways too. Other iPhones can't unfold, and
    /// the row would promise something they can't do. Never the device model (AGENTS.md).
    public static func showsUnfoldRow(
        isPhone: Bool, hasHinge: Bool = false, hasVerticalBarEdge: Bool, widthRegular: Bool, heightRegular: Bool
    ) -> Bool {
        isPhone && (hasHinge || hasVerticalBarEdge || (widthRegular && heightRegular))
    }

    /// The intro's two columns on a wide screen: the words and the picture side by side.
    public struct Columns: Equatable, Sendable {
        /// The leading column (the words), as a horizontal span in the view's coordinates.
        public var words: ClosedRange<Double>
        /// The trailing column (the picture: the dawn window, the mark and the step's demo).
        public var picture: ClosedRange<Double>
    }

    /// Two columns where the window is regular both ways, wider than it is tall and wide enough
    /// for two phone-width columns (`FixedChoices.splitMinimumPaneWidth` each, DuoLayout's test
    /// for a split), at a text size below the accessibility sizes: the Duo's inner screen in
    /// landscape and iPads in landscape. Elsewhere nil: one column (the phone's layout; the inner
    /// screen upright, iPads upright and the accessibility sizes keep it). An upright iPad mini
    /// (756 pt) or iPad Pro (1032 pt) is wide enough for two columns but taller still: two
    /// narrow columns on a tall page leave the headline, the picture and the buttons far apart.
    ///
    /// The columns meet at the fold when the window has a vertical one: always while it is folded
    /// partway (book pose: one column per half, never a gutter across the crease), and flat when
    /// both sides keep the minimum to its middle (DuoLayout's split rule), else at the middle. The
    /// gutter is centered on the split and at least as wide as the crease plus
    /// `chromeCreaseClearance` on each side. Without a fold the two keep to a centered
    /// `FixedChoices.introWideMaxWidth`, so a large iPad shows one composition, not two islands.
    /// - Parameters:
    ///   - safe: the safe area's horizontal span.
    ///   - safeHeight: the safe area's height (0: not known, the width alone decides).
    ///   - fold: the division's horizontal span when it is a vertical crease, else nil.
    ///   - foldActive: the screen is folded partway (the division is active).
    public static func columns(
        safe: ClosedRange<Double>, widthRegular: Bool, heightRegular: Bool, accessibilityText: Bool = false,
        safeHeight: Double = 0, fold: ClosedRange<Double>? = nil, foldActive: Bool = false
    ) -> Columns? {
        let minimum = FixedChoices.splitMinimumPaneWidth
        let width = safe.upperBound - safe.lowerBound
        guard widthRegular, heightRegular, !accessibilityText, width >= 2 * minimum, width > safeHeight else { return nil }
        var span = safe
        var split = (safe.lowerBound + safe.upperBound) / 2
        var gutter = FixedChoices.introColumnGutter
        let middle = fold.map { ($0.lowerBound + $0.upperBound) / 2 }
        if let fold, let middle,
           foldActive || (middle - safe.lowerBound >= minimum && safe.upperBound - middle >= minimum) {
            split = middle
            gutter = max(gutter, fold.upperBound - fold.lowerBound + 2 * FixedChoices.chromeCreaseClearance)
        } else {
            let width = min(safe.upperBound - safe.lowerBound, FixedChoices.introWideMaxWidth)
            span = (split - width / 2)...(split + width / 2)
        }
        return Columns(words: span.lowerBound...(split - gutter / 2), picture: (split + gutter / 2)...span.upperBound)
    }
}
