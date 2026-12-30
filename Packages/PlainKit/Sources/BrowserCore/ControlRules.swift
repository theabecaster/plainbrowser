import Foundation

// docs/state-rules.md as plain values: these rules say which control shows, hides or dims, and the
// view code only applies the answer.

/// How a control appears in the current state.
public enum ControlVisibility: Sendable, Equatable {
    /// Shown and working.
    case shown
    /// Shown but disabled: it applies, but cannot act right now.
    case dimmed
    /// Under the top bar's and the phone bar's capsules it gives up its slot; the anchored buttons
    /// (Back, Tabs, More) never move for it.
    case hidden

    public var isVisible: Bool { self != .hidden }
    public var isEnabled: Bool { self == .shown }

    /// The Duo's system vertical bar packs its items itself, so inside a mode nothing hides there
    /// (principle 5).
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

public enum PillReloadFace: Sendable, Equatable {
    case reload, stop, hidden
}

/// The reader item in the page menu (§4).
public enum ReaderItem: Sendable, Equatable {
    case show, hide, hidden
}

/// Nothing where the pane can't show (the Duo's outer screen, phones).
public enum SidePaneItem: Sendable, Equatable {
    case show, hide, hidden
}

/// The glyph of what the page shows, or absent while Plain changes nothing.
public enum PageAppearanceIndicator: Sendable, Equatable {
    case shown(PageAppearance)
    case hidden
}

/// Toward the colors the page shows in: dark in dark colors, light in light.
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

/// In the terms of docs/state-rules.md §2.
public struct ChromeState: Sendable, Equatable {
    /// A tab is on screen. An empty tab counts; no tab at all (first run) does not.
    public var hasTab = false
    /// The tab on screen is the empty one Plain made where the last tab closed, or at launch with
    /// none (`TabStore.fallbackTabIDs`). Alone, it stands for "no tab" (`standsForNoTab`).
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
    /// A download running, or one kept (an earlier launch's too, while its file is there).
    public var hasDownloads = false
    /// The search field holds a query (not only spaces).
    public var hasQuery = false
    /// The empty field shows rows of its own (recent pages, closed tabs, a copied link).
    public var showsFocusRows = false
    /// Besides the one on screen, regular and private together. An empty tab counts (principle 7).
    public var others = 0
    /// Tabs in the on-screen tab's own list (regular or private), itself included.
    public var listCount = 0
    /// Without pinned tabs, which stay (`closeAllKeepsPinnedTabs`).
    public var closableInList = 0
    /// Without the tab on screen, its split partner and pinned tabs.
    public var closableOthers = 0
    /// The bar swipe has a neighbour on that side in `list`.
    public var hasPrevious = false
    public var hasNext = false
    /// Running, or presses are waiting behind it: they resolve against the tab on screen when their
    /// turn comes.
    public var isSwitchingTabs = false
    /// The recently closed stack holds a batch.
    public var hasClosed = false
    /// The archive holds at least one tab.
    public var hasArchived = false
    /// The window's profile keeps nothing yet and the import offer was never retired.
    public var offersImport = false
    /// The buttons sit in the system's vertical bar (iPhone Duo): it dims instead of hiding.
    public var usesVerticalBar = false
    /// The Duo's inner screen, iPad.
    public var usesTopBar = false
    // Facts about the page, for the page menu.
    public var isWebPage = false
    /// A shared post in Plain's post frame is never a web page (`isWebPage` is false).
    public var isPostFrame = false
    public var isReaderAvailable = false
    public var isPDF = false
    /// What page appearance is doing on the page.
    public var darkPages = DarkPagesPage.none
    /// The page appearance the page's site gets (its own choice, else the default), and whether
    /// it is the site's own (`PageAppearanceChoices`).
    public var pageAppearance = PageAppearance.off
    public var pageAppearanceIsOwn = false
    /// And it can be translated on the device.
    public var isForeignLanguage = false
    /// Whether or not the device can translate it (Summarize Page would write in that language).
    public var isUnreadLanguage = false
    /// False only for a known language the model doesn't support; an unknown one is left to the
    /// run.
    public var isSummaryLanguage = true
    /// The page shows translated text, or a translation is on its way.
    public var isTranslated = false
    /// The user turned cookie banner handling off for this site.
    public var isCookieBannersOff = false
    /// With Hide Distracting Items, for the kind of tab on screen.
    public var hiddenItemCount = 0
    /// Hide Distracting Items is picking on the page: the bar stands aside, as for Find.
    public var isHidingItems = false
    public var offersMessages = false
    /// Messages is the side pane's section, on screen.
    public var isMessagesInPane = false
    /// The window is narrower than `FixedChoices.phoneBarForwardMinWidth` (the SE, the mini).
    public var isNarrowWindow = false
    /// Messages fills the window (its full-screen surface), the page under it.
    public var isMessagesSurfaceOpen = false
    /// False in a private tab, where there is none.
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
    /// `AIAvailability.available`: eligible phone, Apple Intelligence on, model ready, language
    /// supported.
    public var isAIAvailable = false
    public var queryIsSearch = false

    public init() {}
}

/// See docs/state-rules.md §3 to §5, §8.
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

    /// Editing hides the button bar (the keyboard and the field take the bottom). So does Find on
    /// Page: the find bar replaces the page's bar (§7).
    public var barShown: Bool { !state.isEditing && !state.isFindOpen && !state.isHidingItems }

    /// On Start the bar holds at most Tabs and More, so it shrinks to a round glass button beside
    /// the pill. The Duo's vertical bar packs its own items.
    public var barBesidePill: Bool { isStart && !state.isEditing && !state.usesVerticalBar }

    /// Every iPhone but the Duo, in portrait and on its side.
    public var usesPhoneBar: Bool { !state.usesVerticalBar && !state.usesTopBar }

    /// Only on a loaded page: while it loads the pill carries the progress, and a failed, crashed
    /// or resend page's button is the next step. Never for VoiceOver or Switch Control, which need
    /// the bar in reach. The shell also checks that the page is long enough.
    public var chromeMayHide: Bool {
        isPageShowing && state.condition == .loaded && !state.isEditing && !state.isFindOpen
            && !state.usesAssistiveTech
    }


    /// Dim inside Page so its place stays muscle memory. Hidden on Start, except in the wide top
    /// bar, whose row never changes shape.
    public var back: ControlVisibility {
        guard !isStart else { return state.usesTopBar ? .dimmed : .hidden }
        // A narrow phone's bar has one place for history: with nowhere back, Forward has it.
        if narrowPhoneBar, !state.canGoBack, forward.isVisible, state.canGoForward { return .hidden }
        return state.canGoBack ? .shown : .dimmed
    }

    /// The SE, the mini: one place for Back or Forward, the pill keeping the rest of the row.
    public var narrowPhoneBar: Bool { usesPhoneBar && state.isNarrowWindow }

    /// Hidden until there is somewhere forward; dim in the vertical bar and in the wide top bar,
    /// which always shows it. In the reader it does nothing, so a Forward already showing dims.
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

    /// Except on a narrow phone while Back can act (then it is in Back's long press and the page
    /// sheet's address row). With nowhere back it takes Back's place, so the history place is never
    /// empty and never two wide.
    public var forwardInPhoneBar: Bool { !narrowPhoneBar || !state.canGoBack }

    /// While a finger rests on the bar, Forward's place is kept, so nothing changes width under a
    /// touch: one that can no longer act dims, one that would arrive waits, hidden.
    public static func forwardHeld(_ rule: ControlVisibility, isPlaced: Bool, fingerOnBar: Bool) -> ControlVisibility {
        guard fingerOnBar, rule.isVisible != isPlaced else { return rule }
        return isPlaced ? .dimmed : .hidden
    }

    /// Never in the phone bar: there it is the tabs menu's first item, the page sheet's chip
    /// (`moreNewTab`), the swipe past the last tab, the switcher's "+" and Command-T. With no tabs
    /// too: the first tap makes the empty tab on screen the user's, the next adds one.
    public var newTab: ControlVisibility { usesPhoneBar || usesSkinnyBar ? .hidden : .shown }

    /// No tab at all (before the saved tabs are in), or a fallback tab alone in its list
    /// (docs/state-rules.md, principle 1). Then there is no New Tab card and no Close Tab, which
    /// would each only make another one like it.
    public var standsForNoTab: Bool { !state.hasTab || (state.isFallback && state.listCount <= 1) }

    /// With Tab Layout Left or Right the bar holds Back, Forward, the pill and the sidebar's toggle
    /// only: New Tab, the mode, All Tabs and More live in the sidebar.
    public var usesSkinnyBar: Bool { state.usesTopBar && state.sideTabs }

    /// The skinny bar's More is in the sidebar.
    public var more: ControlVisibility { usesSkinnyBar ? .hidden : .shown }

    /// With side tabs the slot shows and hides the sidebar, which is always there to toggle.
    public var tabsSlot: TabsSlotFace {
        state.sideTabs || opensGallery ? .tabs : .hidden
    }

    /// In the wide top bar each button keeps its place: with nothing open Tabs stays there and
    /// opens the empty switcher, so the bar has no hole.
    public var opensGallery: Bool { state.usesTopBar || galleryHasCards }

    /// The phone bar draws the tabs slot as the grabber inside the pill, so the bar isn't
    /// overloaded. It takes no touch: the bar's swipe up opens the switcher, More's hold the tabs
    /// menu.
    public var tabsSlotIsGrabber: Bool { usesPhoneBar && !state.sideTabs }

    public var tabsButton: ControlVisibility {
        tabsSlot == .hidden || tabsSlotIsGrabber ? .hidden : .shown
    }

    public var barGrabber: ControlVisibility {
        tabsSlotIsGrabber && tabsSlot == .tabs && barShown ? .shown : .hidden
    }

    /// An empty tab on screen counts; only with no tab at all is there nothing to show.
    public var galleryHasCards: Bool { state.others >= 1 || !standsForNoTab }

    /// Otherwise it bumps ("nothing there"). Off with side tabs: the sidebar is the switcher.
    public var swipeUpOpensGallery: Bool { !state.sideTabs && galleryHasCards }

    /// The bar's gestures run; Find on Page owns the bottom while it is open (§7).
    public var acceptsBarGestures: Bool { !state.isFindOpen && !state.isHidingItems && barShown }

    /// A sideways bar swipe moves between tabs. With no tab at all it only bumps.
    public var barSwipeSwitchesTabs: Bool { !standsForNoTab }

    /// From any tab, an empty one too (New Tab always adds).
    public var offersNewTabCard: Bool { !standsForNoTab && !state.hasNext }

    /// Off on failed, crashed or resend pages: their button owns it.
    public var pullToRefresh: Bool { isPageShowing && !state.isReaderOpen }

    /// Pull to refresh's predicate, so the button and the gesture never disagree (principle 3).
    public var pillReload: PillReloadFace {
        guard pullToRefresh, !state.isEditing else { return .hidden }
        return state.condition == .loading ? .stop : .reload
    }

    /// Reload Without Cache, the pill reload's long press: wherever Reload itself shows.
    public var reloadFromOrigin: Bool { pillReload == .reload }

    // MARK: The tabs menu (§5)

    /// Always: New Tab adds a tab, on an empty tab too.
    public var menuNewTab: Bool { true }

    /// Always, as New Tab.
    public var menuNewPrivateTab: Bool { true }

    /// Shown with 2 or more tabs in the list; each dims at its end unless a tab switch is running
    /// or queued, since presses resolve against the tab on screen when their turn comes.
    public var menuPreviousTab: ControlVisibility {
        guard state.listCount >= 2 else { return .hidden }
        return state.hasPrevious || state.isSwitchingTabs ? .shown : .dimmed
    }

    public var menuNextTab: ControlVisibility {
        guard state.listCount >= 2 else { return .hidden }
        return state.hasNext || state.isSwitchingTabs ? .shown : .dimmed
    }

    /// With side tabs the sidebar already lists a lone tab, so it needs another.
    public var menuShowAllTabs: Bool { state.sideTabs ? state.others >= 1 : galleryHasCards }
    /// Off in private (docs/state-rules.md, "Closing a tab"): it would leave private to bring back
    /// a regular tab.
    public var offersTabUndo: Bool { state.hasClosed && !state.isPrivate }
    public var menuReopenClosedTab: Bool { offersTabUndo }
    public var menuArchivedTabs: Bool { state.hasArchived }
    /// Any tab on screen, an empty one too: it is a tab (its close offers no Reopen).
    public var menuCloseTab: Bool { !standsForNoTab }
    /// Every private tab of the window goes and the private session ends; the window stays private
    /// on a fresh empty private tab. With one, Close Tab does the same.
    public var menuCloseAllPrivateTabs: Bool { state.isPrivate && state.listCount >= 2 }
    /// One is Close Tab's job.
    public var menuCloseAllTabs: Bool { !state.isPrivate && state.closableInList >= 2 }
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

    /// In a private tab the choice is kept for the private session only.
    public var blockingToggle: Bool { desktopSite }

    /// On the web page itself, separate from Plain's own Appearance.
    public var pageAppearanceMenu: Bool {
        isPageShowing && state.isWebPage && !state.isReaderOpen
    }

    /// Off shows only when the user chose it for this site against a default, so the way back is
    /// where it was left. Absent when nothing is applied.
    public var pageAppearanceIndicator: PageAppearanceIndicator {
        guard isPageShowing, state.isWebPage, !state.isReaderOpen, !state.isEditing else { return .hidden }
        switch state.pageAppearance {
        case .dark: return .shown(.dark)
        case .light: return .shown(.light)
        case .off: return state.pageAppearanceIsOwn ? .shown(.off) : .hidden
        }
    }

    /// Show Original while the page is translated (also while loading: it keeps translating what it
    /// adds). Under the reader too, whatever the page's load state: the reader follows the page's
    /// translation.
    public var translate: TranslateItem {
        guard state.isWebPage, state.isReaderOpen ? state.hasPage : isPageShowing else { return .hidden }
        if state.isTranslated { return .showOriginal }
        return (state.condition == .loaded || state.isReaderOpen) && state.isForeignLanguage ? .translate : .hidden
    }

    /// On what finished loading: the page, a PDF, or the reader's article (which prints instead of
    /// the page under it). While loading it would be half a page; an error page is Plain's own
    /// message.
    public var print: Bool {
        if state.isReaderOpen { return state.hasPage }
        return state.hasPage && state.condition == .loaded && (state.isWebPage || state.isPDF)
    }

    /// A PDF is already one: "Save PDF to Files" keeps the original.
    public var saveAsPDF: Bool { print && (state.isReaderOpen || !state.isPDF) }

    /// The screenshot editor's Full Page (`UIScreenshotService`), as Print. Not on a PDF: iOS shows
    /// the document itself.
    public var fullPage: Bool {
        print && (state.isReaderOpen || (state.isWebPage && !state.isPDF)) && !state.isHidingItems
    }

    /// On the web page itself: the reader's article has no distractions.
    public var hideItems: Bool {
        isPageShowing && state.isWebPage && state.condition == .loaded && !state.isReaderOpen && !state.isEditing
            && !state.isPDF
    }

    /// Show Hidden Items: where Hide Distracting Items is, once the site has hidden items.
    public var showHiddenItems: Bool { hideItems && state.hiddenItemCount > 0 }

    /// On the page itself only. Private tabs: shown, kept for the private session only.
    public var cookieBanners: CookieBannersItem {
        guard isPageShowing, state.isWebPage, !state.isReaderOpen else { return .hidden }
        return state.isCookieBannersOff ? .turnOn : .turnOff
    }

    /// A page that never loaded is not a favorite; the reader's page is.
    public var favorite: Bool {
        guard state.hasPage, state.isRecordable else { return false }
        return state.isReaderOpen || state.condition == .loaded
    }

    /// A failed page is not saved: there is nothing to read later, and it may never load.
    public var readLater: Bool { favorite }

    /// A saved page whose load failed for want of the network opens its saved copy in the reader.
    /// Not on a certificate error: the site answered, and its warning must stay in front.
    public static func opensSavedCopy(errorDomain: String, code: Int) -> Bool {
        guard FixedChoices.readingListOpensCopyWhenOffline, errorDomain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed,
            NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorTimedOut, NSURLErrorCannotConnectToHost,
            NSURLErrorInternationalRoamingOff, NSURLErrorCallIsActive,
        ].contains(code)
    }

    /// Left out where it can't run, never dimmed (§4). Not on a page in a language the user doesn't
    /// read: the summary is written in the page's language, so Translate Page is the item that
    /// helps there. Nor in a language the model doesn't write in.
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

    /// The side pane takes the second pane's place while it is open, so neither applies then.
    public var paneItems: Bool { state.canSplit && state.isSplit && !state.isSidePaneOpen }

    /// On the start screen too: History is useful there, and the item is how the pane closes from
    /// the bar.
    public var sidePane: SidePaneItem {
        guard state.canShowSidePane, !state.isEditing else { return .hidden }
        return state.isSidePaneOpen ? .hide : .show
    }

    /// A sheet and the find bar elsewhere.
    public var historyInSidePane: Bool { state.canShowSidePane }
    public var findInSidePane: Bool { state.canShowSidePane && !state.isReaderOpen }

    // The tabs menu's other items are in More's top section too: the long press on the tabs slot is
    // a shortcut, never the only way.

    /// Whether the start screen's first shortcut opens a private tab rather than leaving private.
    public var moreNewTabOpensPrivate: Bool { !state.isPrivate }

    /// Not where the bar holds "+" (principle 8).
    public var moreNewTab: Bool { usesPhoneBar }

    /// Where the tabs slot is the phone bar's grabber: the one way to the switcher that is neither
    /// a gesture nor a small target.
    public var moreShowAllTabs: Bool { tabsSlotIsGrabber && swipeUpOpensGallery }

    // MARK: The search field (§6)

    /// An address opens, so there is nothing to browse. Private tabs too: it leaves nothing behind
    /// (`FixedChoices.summariesLeaveNoTrace`).
    public var browseForMe: Bool { state.isEditing && state.queryIsSearch && state.isAIAvailable }

    // MARK: The start screen (§3)

    /// The mark, sentence and shortcuts recede so suggestion rows (or the empty field's own rows)
    /// never draw over them.
    public var startScreenRecedes: Bool { isStart && state.isEditing && (state.hasQuery || state.showsFocusRows) }
    /// Only the ones that apply. Import while a regular profile keeps nothing yet.
    public var startShortcuts: [StartShortcut] {
        guard isStart else { return [] }
        var shortcuts: [StartShortcut] = [moreNewTabOpensPrivate ? .privateTab : .regularTab]
        // No Messages shortcut: the bar's Messages button is on the start screen too.
        if offersTabUndo { shortcuts.append(.reopenClosedTab) }
        if state.hasArchived { shortcuts.append(.archivedTabs) }
        if state.offersImport, !state.isPrivate { shortcuts.append(.importData) }
        return shortcuts
    }
}

/// The same words on every surface, naming what it closes.
public enum CloseAllWording {
    /// "Close All 5 Tabs", "Close All 3 Private Tabs"; with one, "Close 1 Tab", "Close 1 Private
    /// Tab".
    public static func title(count: Int, isPrivate: Bool) -> String {
        switch (count == 1, isPrivate) {
        case (true, false): String(localized: "Close 1 Tab")
        case (true, true): String(localized: "Close 1 Private Tab")
        case (false, false): String(localized: "Close All \(count) Tabs")
        case (false, true): String(localized: "Close All \(count) Private Tabs")
        }
    }
}

/// In Close All's style: they name what goes, the same on every surface.
public enum CloseOthersWording {
    /// "Close 7 Other Tabs", "Close 3 Other Private Tabs"; with one, "Close 1 Other Tab", "Close 1
    /// Other Private Tab".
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

    /// A single close never asks (docs/ui-reference.md, "Confirmations").
    public static func asks(count: Int) -> Bool { count >= FixedChoices.closeOthersAsksFrom }
}

/// A shortcut under the start screen's mark.
public enum StartShortcut: Sendable, Equatable {
    case privateTab, regularTab, reopenClosedTab, archivedTabs, importData, messages
}

// MARK: - Tab gallery (§6)

/// In the terms of docs/state-rules.md §6.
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
    /// 0 where the data source has none (previews, tests).
    public var profileCount = 0
    public var canSearch = false
    /// As last read off the main thread, for the shown list's profile.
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

    /// The private list offers it with any card: it is how people expect to end private browsing
    /// (Safari, Chrome).
    public var closeAllTabs: Bool { state.closableCount >= (state.isPrivateList ? 1 : 2) }

    /// Never over private tabs, which belong to no profile's data.
    public var profileSwitcher: Bool { state.profileCount >= 2 && !state.isPrivateList }

    /// From the second profile on it lives in the switcher's menu with the profiles.
    public var newProfile: Bool { state.profileCount == 1 && !state.isPrivateList }

    /// With one card and no archive there is nothing to find (docs/decisions.md, "Find an open
    /// tab").
    public var searchTabs: Bool { state.canSearch && (state.listCount >= 2 || archivedTabs) }

    public var otherDevices: Bool { state.hasOtherDevices && !state.isPrivateList }

    /// A menu button with an empty menu is a dead end; one with an item always shows.
    public var more: Bool { searchTabs || reopenClosedTab || archivedTabs || otherDevices || closeAllTabs || newProfile }

    /// Private tabs never come back, and an empty tab has nothing to bring back.
    public func reopenToastAfterClose(cardHasPage: Bool) -> Bool { !state.isPrivateList && cardHasPage }

    /// True: private; nil when it must not open. Opening the switcher never changes the mode: with
    /// a tab on screen, its list, even when that list is empty once an empty tab is dropped. With
    /// none, the regular list while it has tabs, else the private one.
    public static func listToOpen(screenTabIsPrivate: Bool?, regularCount: Int, privateCount: Int) -> Bool? {
        guard regularCount + privateCount > 0 else { return nil }
        if let screenTabIsPrivate { return screenTabIsPrivate }
        return regularCount == 0
    }

    /// The last card of the shown list just closed. Never an empty gallery.
    public static func afterLastCard(screenTabStillOpen: Bool, otherListCount: Int) -> GalleryAfterLastCard {
        if screenTabStillOpen { return .openScreenTab }
        return otherListCount > 0 ? .switchList : .search
    }
}

// MARK: - First-run intro

/// What the intro may promise on this screen.
public enum IntroRules {
    /// Only on a phone that folds: a `UIHingeInteraction` gets a hinge only in a hierarchy that has
    /// one (iOS 27.1). Until that first answer the traits decide: the outer screen (a vertical bar
    /// edge) or the inner one (both size classes regular). Only on the phone idiom: a full-screen
    /// iPad is regular both ways too.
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

    /// Two columns where the window is regular both ways, wider than tall, and wide enough for two
    /// phone-width columns (`FixedChoices.splitMinimumPaneWidth`), below the accessibility text
    /// sizes; else nil. On an upright iPad two narrow columns leave the headline, the picture and
    /// the buttons far apart.
    ///
    /// The columns meet at a vertical fold: always while it is folded partway (never a gutter
    /// across the crease), and flat when both sides keep the minimum to its middle. Without a fold
    /// they keep to a centered `FixedChoices.introWideMaxWidth`.
    /// - Parameters:
    ///   - safe: the safe area's horizontal span.
    ///   - safeHeight: 0 when not known; the width alone then decides.
    ///   - fold: the division's horizontal span when it is a vertical crease, else nil.
    ///   - foldActive: the screen is folded partway.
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
