import Foundation
@testable import BrowserCore
import Testing

/// docs/state-rules.md §8, row by row: each test builds one state of the matrix and checks every
/// control the row names.
@Suite struct IntroRulesTests {
    @Test func unfoldRowOnlyWhereTheWindowCanBeAFoldables() {
        // A regular iPhone, portrait and landscape (a Pro Max is regular width in landscape).
        #expect(!IntroRules.showsUnfoldRow(isPhone: true, hasVerticalBarEdge: false, widthRegular: false, heightRegular: true))
        #expect(!IntroRules.showsUnfoldRow(isPhone: true, hasVerticalBarEdge: false, widthRegular: true, heightRegular: false))
        #expect(!IntroRules.showsUnfoldRow(isPhone: true, hasVerticalBarEdge: false, widthRegular: false, heightRegular: false))
        // The Duo's outer screen (vertical bar) and its inner screen (regular both ways).
        #expect(IntroRules.showsUnfoldRow(isPhone: true, hasVerticalBarEdge: true, widthRegular: false, heightRegular: true))
        #expect(IntroRules.showsUnfoldRow(isPhone: true, hasVerticalBarEdge: false, widthRegular: true, heightRegular: true))
        // A hinge says it whatever the window's shape (a Duo folded in landscape, say).
        #expect(IntroRules.showsUnfoldRow(isPhone: true, hasHinge: true, hasVerticalBarEdge: false, widthRegular: false, heightRegular: false))
        // An iPad never, full screen (regular both ways) or in a window.
        #expect(!IntroRules.showsUnfoldRow(isPhone: false, hasVerticalBarEdge: false, widthRegular: true, heightRegular: true))
        #expect(!IntroRules.showsUnfoldRow(isPhone: false, hasVerticalBarEdge: false, widthRegular: false, heightRegular: true))
    }

    @Test func twoColumnsOnlyWhereTwoPhoneColumnsFit() {
        // Phones in either orientation (a Pro Max in landscape is regular width, compact height).
        #expect(IntroRules.columns(safe: 0...402, widthRegular: false, heightRegular: true) == nil)
        #expect(IntroRules.columns(safe: 62...894, widthRegular: true, heightRegular: false) == nil)
        // Regular both ways but upright: the Duo's inner screen (668) and an iPad mini (744).
        #expect(IntroRules.columns(safe: 0...668, widthRegular: true, heightRegular: true) == nil)
        #expect(IntroRules.columns(safe: 0...744, widthRegular: true, heightRegular: true) == nil)
        // At the threshold: 749 is one column, 750 two.
        #expect(IntroRules.columns(safe: 0...749, widthRegular: true, heightRegular: true) == nil)
        #expect(IntroRules.columns(safe: 0...750, widthRegular: true, heightRegular: true) != nil)
        // Wide enough but taller than wide: an upright iPad mini (756) and iPad Pro (1032).
        #expect(IntroRules.columns(safe: 0...756, widthRegular: true, heightRegular: true, safeHeight: 1114) == nil)
        #expect(IntroRules.columns(safe: 0...1032, widthRegular: true, heightRegular: true, safeHeight: 1352) == nil)
        #expect(IntroRules.columns(safe: 0...1133, widthRegular: true, heightRegular: true, safeHeight: 700) != nil)
        // An accessibility text size keeps one column.
        #expect(IntroRules.columns(safe: 0...1133, widthRegular: true, heightRegular: true, accessibilityText: true) == nil)
        // An iPad mini in landscape: 1000 pt in the middle, halves with the gutter between.
        let pad = IntroRules.columns(safe: 0...1133, widthRegular: true, heightRegular: true)
        #expect(pad?.words == 66.5...542.5)
        #expect(pad?.picture == 590.5...1066.5)
    }

    @Test func columnsMeetOnTheCrease() {
        // The Duo's inner screen in landscape: the crease at 455.5-495.5, off the safe area's middle.
        let duo = IntroRules.columns(safe: 0...951, widthRegular: true, heightRegular: true, fold: 455.5...495.5)
        #expect(duo?.words == 0...443.5)
        #expect(duo?.picture == 507.5...951)
        // A crease that would leave a column under a phone's width: the middle instead.
        let off = IntroRules.columns(safe: 0...951, widthRegular: true, heightRegular: true, fold: 300...340)
        #expect(off?.words == 0...451.5)
        #expect(off?.picture == 499.5...951)
        // Folded partway, the crease splits whatever the sides: never a gutter across it.
        let book = IntroRules.columns(safe: 0...951, widthRegular: true, heightRegular: true, fold: 300...340, foldActive: true)
        #expect(book?.words == 0...288)
        #expect(book?.picture == 352...951)
    }
}

@Suite struct ControlRulesTests {
    // MARK: States

    /// First run: no tab at all.
    static var firstRun: ChromeState { ChromeState() }

    /// An empty tab on screen.
    static func emptyTab(others: Int = 0, isPrivate: Bool = false) -> ChromeState {
        var state = ChromeState()
        state.hasTab = true
        state.isPrivate = isPrivate
        state.others = others
        state.listCount = 1 + (isPrivate ? 0 : others)
        state.hasPrevious = others > 0 && !isPrivate
        return state
    }

    /// A loaded page.
    static func page(
        others: Int = 0, condition: PageCondition = .loaded, isPrivate: Bool = false,
        canGoBack: Bool = false, canGoForward: Bool = false, hasNext: Bool = false
    ) -> ChromeState {
        var state = ChromeState()
        state.hasTab = true
        state.hasPage = true
        state.condition = condition
        state.isPrivate = isPrivate
        state.canGoBack = canGoBack
        state.canGoForward = canGoForward
        state.others = others
        state.listCount = 1 + others
        state.hasPrevious = others > 0 && !hasNext
        state.hasNext = hasNext
        state.isWebPage = true
        state.isRecordable = true
        return state
    }

    // MARK: §8 rows

    @Test func firstRunShowsMoreWithNewTabAndBumpsEveryGesture() {
        let rules = ControlRules(Self.firstRun)
        #expect(rules.back == .hidden)
        #expect(rules.forward == .hidden)
        #expect(rules.newTab == .hidden && rules.moreNewTab)
        #expect(rules.more == .shown)
        #expect(rules.tabsSlot == .hidden)
        #expect(!rules.swipeUpOpensGallery)
        #expect(!rules.barSwipeSwitchesTabs)
        #expect(!rules.offersNewTabCard)
        #expect(!rules.pullToRefresh)
        #expect(rules.reload == .hidden)
    }

    /// With nothing open the Tabs slot hides, and the start screen's shortcuts are the visible
    /// way to the closed and archived tabs (the page sheet no longer carries them).
    @Test func noTabsButClosedOrArchivedOffersThemOnTheStartScreen() {
        var state = Self.firstRun
        state.hasClosed = true
        state.hasArchived = true
        let rules = ControlRules(state)
        #expect(rules.tabsSlot == .hidden)
        #expect(rules.moreNewTabOpensPrivate)
        #expect(rules.startShortcuts == [.privateTab, .reopenClosedTab, .archivedTabs])
        // Without them, only the private tab.
        let bare = ControlRules(Self.firstRun)
        #expect(bare.startShortcuts == [.privateTab])
    }

    /// Import from Another Browser on the start screen while the profile keeps nothing yet, last
    /// of the shortcuts; never on a private start screen.
    @Test func aNewProfilesStartScreenOffersImport() {
        var state = Self.firstRun
        state.offersImport = true
        #expect(ControlRules(state).startShortcuts == [.privateTab, .importData])
        state.hasArchived = true
        #expect(ControlRules(state).startShortcuts == [.privateTab, .archivedTabs, .importData])
        state.isPrivate = true
        #expect(ControlRules(state).startShortcuts == [.regularTab, .archivedTabs])
    }

    /// An empty split pane beside a private page is in the window's private mode: its start
    /// screen and More offer Leave Private, as an empty private tab's do.
    @Test func anEmptyPaneInAPrivateWindowOffersLeavePrivate() {
        var state = Self.firstRun
        state.isPrivate = true
        let rules = ControlRules(state)
        #expect(!rules.moreNewTabOpensPrivate)
        #expect(rules.startShortcuts == [.regularTab])
    }

    /// On a page the tabs items are the tabs menu's (and the switcher's), never the start
    /// screen's shortcuts.
    @Test func aPageKeepsTheTabItemsInTheTabsMenu() {
        var state = Self.page(others: 3)
        state.hasClosed = true
        let rules = ControlRules(state)
        #expect(rules.moreNewTabOpensPrivate)
        #expect(rules.menuReopenClosedTab)
        #expect(!rules.menuArchivedTabs)
        #expect(rules.startShortcuts.isEmpty, "shortcuts are for the start screen only")
    }

    /// An empty tab is a tab (owner, 2026-11-29): New Tab adds another from it, it closes like any
    /// tab, and the card past the last tab is there.
    @Test func emptyTabWithOthersIsATabLikeAnyOther() {
        let rules = ControlRules(Self.emptyTab(others: 2))
        #expect(rules.tabsSlot == .tabs)
        #expect(rules.swipeUpOpensGallery)
        #expect(rules.menuShowAllTabs)
        #expect(rules.back == .hidden)
        #expect(rules.forward == .hidden)
        #expect(rules.newTab == .hidden && rules.moreNewTab, "the phone bar has no +; the sheet's chip is it, on Start too")
        #expect(rules.offersNewTabCard, "New Tab always adds a tab, past an empty one too")
        #expect(rules.startShortcuts == [.privateTab])
        #expect(rules.menuNewTab, "a second empty tab, as many as the user wants")
        #expect(rules.menuNewPrivateTab)
        #expect(rules.menuCloseTab, "an empty tab closes like any tab")
        #expect(rules.menuPreviousTab == .shown)
        #expect(rules.menuNextTab == .dimmed)
    }

    /// One empty tab alone is one tab: the switcher shows its New Tab card, as one page tab's card
    /// (owner, 2026-11-27 and 2026-11-29).
    @Test func emptyTabAloneHasItsCard() {
        let rules = ControlRules(Self.emptyTab())
        #expect(rules.tabsSlot == .tabs)
        #expect(rules.galleryHasCards)
        #expect(rules.swipeUpOpensGallery, "its one card")
        #expect(rules.menuShowAllTabs)
        #expect(rules.barSwipeSwitchesTabs)
        #expect(rules.offersNewTabCard)
        #expect(rules.menuPreviousTab == .hidden)
        #expect(rules.startShortcuts == [.privateTab])
        #expect(rules.barBesidePill, "Start keeps its own bar shape")
    }

    @Test func emptyPrivateTabOffersLeavePrivateAndNewPrivateTab() {
        let rules = ControlRules(Self.emptyTab(isPrivate: true))
        #expect(!rules.moreNewTabOpensPrivate, "Leave Private: the way out from its start screen")
        #expect(rules.startShortcuts == [.regularTab])
        #expect(rules.menuNewTab)
        #expect(rules.menuNewPrivateTab, "another private tab is a new tab like any")
        #expect(rules.moreNewTab, "the sheet's New Tab chip opens the kind on screen: private")
    }

    @Test func onePageNoOthersTapsAndSwipesToTheSwitcher() {
        let rules = ControlRules(Self.page())
        #expect(rules.tabsSlot == .tabs, "the tap opens the switcher, as the swipe up does")
        #expect(rules.galleryHasCards)
        #expect(rules.swipeUpOpensGallery, "its one card")
        #expect(rules.menuShowAllTabs, "same predicate as the swipe up")
        #expect(rules.back == .dimmed)
        #expect(rules.forward == .hidden)
        #expect(rules.newTab == .hidden && rules.moreNewTab, "the phone bar has no +; the sheet's chip is it")
        #expect(rules.offersNewTabCard)
        #expect(rules.pullToRefresh)
        #expect(rules.menuPreviousTab == .hidden)
        #expect(rules.menuNextTab == .hidden)
        #expect(rules.menuCloseTab)
        #expect(rules.menuNewTab && rules.menuNewPrivateTab)
        #expect(rules.startShortcuts.isEmpty)
    }

    @Test func theTabsTapAndTheSwipeUpShareOnePredicate() {
        let states = [Self.firstRun, Self.emptyTab(), Self.emptyTab(others: 2), Self.page(),
                      Self.page(isPrivate: true), Self.page(others: 2)]
        for state in states {
            let rules = ControlRules(state)
            #expect((rules.tabsSlot == .tabs) == rules.swipeUpOpensGallery)
        }
    }

    @Test func backDimsAndForwardHides() {
        #expect(ControlRules(Self.page(canGoBack: true)).back == .shown)
        #expect(ControlRules(Self.page(canGoForward: true)).forward == .shown)
        #expect(ControlRules(Self.page()).forward == .hidden)
    }

    @Test func theDuoVerticalBarDimsInsteadOfHidingInsideAMode() {
        var state = Self.page()
        state.usesVerticalBar = true
        let rules = ControlRules(state)
        #expect(rules.back == .dimmed)
        #expect(rules.forward == .dimmed)
        // Between modes it still changes shape: Start hides them.
        var start = Self.emptyTab()
        start.usesVerticalBar = true
        #expect(ControlRules(start).forward == .hidden)
        #expect(ControlRules(start).back == .hidden)
    }

    /// The wide top bar (the Duo's inner screen, iPad): Back and Forward are always in the row,
    /// dimmed when they have nothing to do, on the start screen and in the reader too.
    @Test func theTopBarAlwaysShowsBackAndForward() {
        var state = Self.page()
        state.usesTopBar = true
        #expect(ControlRules(state).back == .dimmed)
        #expect(ControlRules(state).forward == .dimmed)
        state.canGoBack = true
        state.canGoForward = true
        #expect(ControlRules(state).back == .shown)
        #expect(ControlRules(state).forward == .shown)
        state.isReaderOpen = true
        #expect(ControlRules(state).forward == .dimmed)
        state.canGoForward = false
        #expect(ControlRules(state).forward == .dimmed)
        var start = Self.emptyTab()
        start.usesTopBar = true
        #expect(ControlRules(start).back == .dimmed)
        #expect(ControlRules(start).forward == .dimmed)
        #expect(ControlRules(Self.emptyTab()).back == .hidden, "elsewhere Start still hides them")
    }

    @Test func severalTabs() {
        let middle = ControlRules(Self.page(others: 2, hasNext: true))
        #expect(middle.tabsSlot == .tabs)
        #expect(middle.swipeUpOpensGallery)
        #expect(!middle.offersNewTabCard, "the card shows only past the last tab")
        #expect(middle.menuNextTab == .shown)
        let last = ControlRules(Self.page(others: 2))
        #expect(last.offersNewTabCard)
        #expect(last.menuNextTab == .dimmed)
        #expect(last.menuPreviousTab == .shown)
    }

    @Test func privateOnlyIsLikeOnePage() {
        let rules = ControlRules(Self.page(isPrivate: true))
        #expect(rules.tabsSlot == .tabs)
        #expect(rules.swipeUpOpensGallery)
        #expect(rules.menuShowAllTabs)
        #expect(rules.blockingToggle, "kept for the private session only")
        #expect(rules.desktopSite)
    }

    @Test func privatePlusRegularShowsTabs() {
        var state = Self.page(isPrivate: true)
        state.others = 1
        let rules = ControlRules(state)
        #expect(rules.tabsSlot == .tabs)
        #expect(rules.swipeUpOpensGallery)
        #expect(rules.menuPreviousTab == .hidden, "this list has one tab")
    }

    @Test func loadingSwapsReloadForStop() {
        let rules = ControlRules(Self.page(condition: .loading))
        #expect(rules.reload == .stop)
        #expect(rules.findOnPage)
        #expect(rules.zoom)
        #expect(rules.pullToRefresh)
        #expect(rules.reader == .hidden)
        #expect(!rules.favorite, "a page that never loaded is not a favorite")
    }

    @Test func thePillReloadFollowsPullToRefresh() {
        // A loaded page: Reload, and its long press Reload Without Cache; private the same.
        for isPrivate in [false, true] {
            let rules = ControlRules(Self.page(isPrivate: isPrivate))
            #expect(rules.pillReload == .reload)
            #expect(rules.reloadFromOrigin)
        }
        // Loading: Stop in the same place, and no hard reload behind it.
        let loading = ControlRules(Self.page(condition: .loading))
        #expect(loading.pillReload == .stop)
        #expect(!loading.reloadFromOrigin)
        // Start, error pages (their own button), the reader, the field: nothing.
        #expect(ControlRules(Self.emptyTab()).pillReload == .hidden)
        #expect(ControlRules(Self.firstRun).pillReload == .hidden)
        for condition in [PageCondition.failed, .crashed, .awaitingResubmit] {
            let rules = ControlRules(Self.page(condition: condition))
            #expect(rules.pillReload == .hidden, "\(condition): its page's button reloads")
            #expect(!rules.reloadFromOrigin)
        }
        var reader = Self.page()
        reader.isReaderOpen = true
        #expect(ControlRules(reader).pillReload == .hidden)
        var editing = Self.page()
        editing.isEditing = true
        #expect(ControlRules(editing).pillReload == .hidden)
        // One predicate with the gesture (principle 3), in every condition.
        for condition in [PageCondition.loaded, .loading, .failed, .crashed, .awaitingResubmit] {
            for readerOpen in [false, true] {
                var state = Self.page(condition: condition)
                state.isReaderOpen = readerOpen
                let rules = ControlRules(state)
                #expect((rules.pillReload != .hidden) == rules.pullToRefresh, "\(condition) reader \(readerOpen)")
            }
        }
        // The vertical bar and the top bar change nothing: the glyph is in the pill.
        var duo = Self.page()
        duo.usesVerticalBar = true
        #expect(ControlRules(duo).pillReload == .reload)
    }

    @Test func failedPageKeepsWhatCanBeTheCause() {
        let rules = ControlRules(Self.page(condition: .failed))
        #expect(rules.reload == .reload)
        #expect(!rules.findOnPage)
        #expect(!rules.zoom)
        #expect(rules.reader == .hidden)
        #expect(!rules.favorite)
        #expect(rules.shareAndCopy)
        #expect(rules.desktopSite)
        #expect(rules.blockingToggle)
        #expect(!rules.pullToRefresh, "Try Again owns it")
        #expect(rules.back == .dimmed && rules.moreNewTab)
    }

    @Test func readLaterFollowsFavoritesAndTheCopyOpensOnlyForNetworkFailures() {
        for condition in [PageCondition.loaded, .loading, .failed, .crashed] {
            let rules = ControlRules(Self.page(condition: condition))
            #expect(rules.readLater == rules.favorite, "\(condition)")
        }
        var reader = Self.page(condition: .failed)
        reader.isReaderOpen = true
        #expect(ControlRules(reader).readLater, "the saved copy over a failed load can be removed")
        for code in [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost] {
            #expect(ControlRules.opensSavedCopy(errorDomain: NSURLErrorDomain, code: code))
        }
        #expect(!ControlRules.opensSavedCopy(errorDomain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted))
        #expect(!ControlRules.opensSavedCopy(errorDomain: NSURLErrorDomain, code: NSURLErrorCancelled))
        #expect(!ControlRules.opensSavedCopy(errorDomain: "WebKitErrorDomain", code: NSURLErrorTimedOut))
    }

    @Test func pageAppearanceMenuOnEveryWebPage() {
        var state = Self.page()
        #expect(ControlRules(state).pageAppearanceMenu, "in any colors of Plain's")
        state.isPrivate = true
        #expect(ControlRules(state).pageAppearanceMenu, "private tabs keep it for the session")
        for condition in [PageCondition.failed, .crashed, .awaitingResubmit] {
            state.condition = condition
            #expect(!ControlRules(state).pageAppearanceMenu, "\(condition)")
        }
        state.condition = .loaded
        state.isReaderOpen = true
        #expect(!ControlRules(state).pageAppearanceMenu, "under the reader it acts out of sight")
    }

    @Test func pageAppearanceIndicatorOnlyWhilePlainChangesThePage() {
        var state = Self.page()
        #expect(ControlRules(state).pageAppearanceIndicator == .hidden, "as the site made it, by default")
        state.pageAppearance = .dark
        #expect(ControlRules(state).pageAppearanceIndicator == .shown(.dark))
        state.pageAppearance = .light
        #expect(ControlRules(state).pageAppearanceIndicator == .shown(.light), "on any site: a dark-only one is lightened")
        state.pageAppearance = .off
        #expect(ControlRules(state).pageAppearanceIndicator == .hidden)
        state.pageAppearanceIsOwn = true
        #expect(ControlRules(state).pageAppearanceIndicator == .shown(.off), "the way back stays where it was chosen")
        state.isEditing = true
        #expect(ControlRules(state).pageAppearanceIndicator == .hidden, "the field takes the pill")
        state.isEditing = false
        state.isReaderOpen = true
        #expect(ControlRules(state).pageAppearanceIndicator == .hidden)
        state.isReaderOpen = false
        state.condition = .failed
        #expect(ControlRules(state).pageAppearanceIndicator == .hidden)
    }

    @Test func crashedAndResendPagesAreReduced() {
        for condition in [PageCondition.crashed, .awaitingResubmit] {
            let rules = ControlRules(Self.page(condition: condition))
            #expect(rules.reload == .reload)
            #expect(!rules.findOnPage)
            #expect(!rules.zoom)
            #expect(!rules.desktopSite)
            #expect(!rules.blockingToggle)
            #expect(!rules.favorite)
            #expect(rules.shareAndCopy)
            #expect(!rules.pullToRefresh)
        }
    }

    @Test func readerHidesWhatActsOnTheHiddenPage() {
        var state = Self.page(canGoBack: true, canGoForward: true)
        state.isReaderOpen = true
        let rules = ControlRules(state)
        #expect(rules.reload == .hidden)
        #expect(rules.findOnPage)
        #expect(rules.reader == .hide)
        #expect(!rules.zoom)
        #expect(!rules.desktopSite)
        #expect(!rules.blockingToggle)
        #expect(rules.favorite)
        #expect(!rules.pullToRefresh)
        #expect(rules.forward == .dimmed)
        #expect(!rules.savePDF)
    }

    @Test func readerAndPDFItemsOnlyWhereTheyApply() {
        var state = Self.page()
        #expect(ControlRules(state).reader == .hidden)
        state.isReaderAvailable = true
        #expect(ControlRules(state).reader == .show)
        state.isPDF = true
        #expect(ControlRules(state).savePDF)
        state.condition = .loading
        #expect(!ControlRules(state).savePDF)
    }

    @Test func translateOnlyOnAForeignPageThatShows() {
        var state = Self.page()
        #expect(ControlRules(state).translate == .hidden, "a page in a language the user reads")
        state.isForeignLanguage = true
        #expect(ControlRules(state).translate == .translate)
        state.condition = .loading
        #expect(ControlRules(state).translate == .hidden, "wait for the page before offering")
        state.isTranslated = true
        #expect(ControlRules(state).translate == .showOriginal, "a translated page loading more keeps the way back")
        state.condition = .loaded
        #expect(ControlRules(state).translate == .showOriginal)
        for condition in [PageCondition.failed, .crashed, .awaitingResubmit] {
            state.condition = condition
            #expect(ControlRules(state).translate == .hidden, "\(condition)")
        }
        state.isWebPage = false
        #expect(ControlRules(state).translate == .hidden)
    }

    @Test func translateFollowsThePageUnderTheReader() {
        var state = Self.page()
        state.isReaderOpen = true
        #expect(ControlRules(state).translate == .hidden, "an article in a language the user reads")
        state.isForeignLanguage = true
        #expect(ControlRules(state).translate == .translate, "a foreign page, reader open")
        state.condition = .loading
        #expect(ControlRules(state).translate == .translate, "the article has finished; the page's load state does not gate it")
        state.condition = .loaded
        state.isTranslated = true
        #expect(ControlRules(state).translate == .showOriginal, "translated page, reader open")
        state.isForeignLanguage = false
        #expect(ControlRules(state).translate == .showOriginal, "the way back stays")
        for condition in [PageCondition.failed, .crashed, .awaitingResubmit] {
            state.condition = condition
            #expect(ControlRules(state).translate == .showOriginal, "the reader stays over \(condition)")
        }
        state.condition = .loaded
        state.isWebPage = false
        #expect(ControlRules(state).translate == .hidden)
    }

    @Test func printAndPDFOnlyOnWhatFinishedLoading() {
        var state = Self.page()
        #expect(ControlRules(state).print)
        #expect(ControlRules(state).saveAsPDF)
        for condition in [PageCondition.loading, .failed, .crashed, .awaitingResubmit] {
            state.condition = condition
            #expect(!ControlRules(state).print, "\(condition)")
            #expect(!ControlRules(state).saveAsPDF, "\(condition)")
        }
        state.condition = .loaded
        state.isPDF = true
        state.isWebPage = false
        #expect(ControlRules(state).print, "a PDF prints")
        #expect(!ControlRules(state).saveAsPDF, "a PDF is saved with Save PDF to Files")
        state = Self.page(condition: .loading)
        state.isReaderOpen = true
        #expect(ControlRules(state).print, "the reader prints its article")
        #expect(ControlRules(state).saveAsPDF)
        #expect(!ControlRules(Self.emptyTab()).print)
    }

    @Test func fullPageOnAFinishedWebPageOrTheReader() {
        var state = Self.page()
        state.isWebPage = true
        #expect(ControlRules(state).fullPage)
        for condition in [PageCondition.loading, .failed, .crashed, .awaitingResubmit] {
            state.condition = condition
            #expect(!ControlRules(state).fullPage, "\(condition)")
        }
        state.condition = .loaded
        state.isPDF = true
        #expect(!ControlRules(state).fullPage, "an https PDF is already the document")
        state.isWebPage = false
        #expect(!ControlRules(state).fullPage, "a PDF is already the document")
        state = Self.page(condition: .loading)
        state.isReaderOpen = true
        #expect(ControlRules(state).fullPage, "the reader's article")
        state = Self.page()
        state.isWebPage = true
        state.isHidingItems = true
        #expect(!ControlRules(state).fullPage, "not mid-pick")
        #expect(!ControlRules(Self.emptyTab()).fullPage)
    }

    @Test func hideItemsOnALoadedWebPageItself() {
        var state = Self.page()
        state.isWebPage = true
        #expect(ControlRules(state).hideItems)
        #expect(!ControlRules(state).showHiddenItems, "nothing hidden yet")
        state.hiddenItemCount = 2
        #expect(ControlRules(state).showHiddenItems)
        for condition in [PageCondition.loading, .failed, .crashed, .awaitingResubmit] {
            state.condition = condition
            #expect(!ControlRules(state).hideItems, "\(condition)")
            #expect(!ControlRules(state).showHiddenItems, "\(condition)")
        }
        state.condition = .loaded
        state.isReaderOpen = true
        #expect(!ControlRules(state).hideItems, "not under the reader")
        state.isReaderOpen = false
        state.isEditing = true
        #expect(!ControlRules(state).hideItems, "not while editing")
        state.isEditing = false
        state.isWebPage = false
        state.isPDF = true
        #expect(!ControlRules(state).hideItems, "not on a PDF")
        #expect(!ControlRules(Self.emptyTab()).hideItems)
    }

    @Test func pickingItemsTakesTheBarAsFindDoes() {
        var state = Self.page()
        state.isWebPage = true
        #expect(ControlRules(state).barShown)
        state.isHidingItems = true
        #expect(!ControlRules(state).barShown)
        #expect(!ControlRules(state).acceptsBarGestures)
    }

    @Test func cookieBannerSwitchOnThePageItself() {
        var state = Self.page()
        #expect(ControlRules(state).cookieBanners == .turnOff)
        state.isCookieBannersOff = true
        #expect(ControlRules(state).cookieBanners == .turnOn)
        state.isPrivate = true
        #expect(ControlRules(state).cookieBanners == .turnOn, "private tabs keep it for the session")
        for condition in [PageCondition.failed, .crashed, .awaitingResubmit] {
            state.condition = condition
            #expect(ControlRules(state).cookieBanners == .hidden, "\(condition)")
        }
        state.condition = .loaded
        state.isReaderOpen = true
        #expect(ControlRules(state).cookieBanners == .hidden)
        #expect(ControlRules(Self.emptyTab()).cookieBanners == .hidden)
    }

    @Test func editingHidesTheBarAndItsGestures() {
        var state = Self.page(others: 2)
        state.isEditing = true
        let rules = ControlRules(state)
        #expect(!rules.barShown)
        #expect(!rules.acceptsBarGestures)
        #expect(ControlRules(Self.firstRun).barShown)
        var finding = Self.page()
        finding.isFindOpen = true
        #expect(!ControlRules(finding).barShown, "the find bar replaces the page's bar")
    }

    @Test func theStartBarSitsBesideThePill() {
        #expect(ControlRules(Self.firstRun).barBesidePill)
        #expect(ControlRules(Self.emptyTab(others: 2)).barBesidePill)
        var editing = Self.emptyTab()
        editing.isEditing = true
        #expect(!ControlRules(editing).barBesidePill, "the field takes the whole width")
        var duo = Self.emptyTab()
        duo.usesVerticalBar = true
        #expect(!ControlRules(duo).barBesidePill, "the vertical bar packs its own items")
        #expect(!ControlRules(Self.page()).barBesidePill, "a page has the full bar")
    }

    @Test func theStartScreenRecedesWhileTyping() {
        var state = Self.emptyTab()
        state.isEditing = true
        #expect(!ControlRules(state).startScreenRecedes, "an empty field keeps the mark")
        state.hasQuery = true
        #expect(ControlRules(state).startScreenRecedes)
        state.isEditing = false
        #expect(!ControlRules(state).startScreenRecedes, "the field closed: the mark comes back")
        var page = Self.page()
        page.isEditing = true
        page.hasQuery = true
        #expect(!ControlRules(page).startScreenRecedes, "no start screen on a page")
    }

    @Test func theStartScreenRecedesForTheFieldsOwnRows() {
        var state = Self.emptyTab()
        state.isEditing = true
        state.showsFocusRows = true
        #expect(ControlRules(state).startScreenRecedes, "recent pages take the paper the mark kept company")
        state.showsFocusRows = false
        #expect(!ControlRules(state).startScreenRecedes, "first run: the mark keeps the empty field company")
    }

    @Test func downloadsOnlyAfterOneRan() {
        var state = Self.page()
        #expect(!ControlRules(state).downloads)
        state.hasDownloads = true
        #expect(ControlRules(state).downloads)
    }

    @Test func findOpenStopsTheBarGestures() {
        var state = Self.page(others: 2)
        #expect(ControlRules(state).acceptsBarGestures)
        state.isFindOpen = true
        #expect(!ControlRules(state).acceptsBarGestures)
    }

    @Test func openInOtherPaneNeedsASplit() {
        var state = Self.page()
        #expect(!ControlRules(state).openInOtherPane)
        state.canSplit = true
        #expect(ControlRules(state).openInOtherPane)
        #expect(!ControlRules(state).paneItems)
        state.condition = .failed
        #expect(!ControlRules(state).openInOtherPane)
    }

    @Test func duoSplitActsOnTheFocusedPane() {
        var state = Self.page(others: 1)
        state.canSplit = true
        state.isSplit = true
        let rules = ControlRules(state)
        #expect(!rules.openInOtherPane, "the other pane already shows")
        #expect(rules.paneItems)
        #expect(rules.tabsSlot == .tabs, "the other pane's tab counts")
        var empty = Self.emptyTab(others: 1)
        empty.canSplit = true
        empty.isSplit = true
        #expect(ControlRules(empty).paneItems, "an empty pane can still be swapped or closed")
    }

    @Test func sidePaneShowsWhereItFitsAndTakesHistoryAndFind() {
        var state = Self.page()
        #expect(ControlRules(state).sidePane == .hidden, "phones and the outer screen have no side pane")
        #expect(!ControlRules(state).historyInSidePane)
        #expect(!ControlRules(state).findInSidePane)
        state.canShowSidePane = true
        #expect(ControlRules(state).sidePane == .show)
        #expect(ControlRules(state).historyInSidePane)
        #expect(ControlRules(state).findInSidePane)
        state.isSidePaneOpen = true
        #expect(ControlRules(state).sidePane == .hide)
        state.isReaderOpen = true
        #expect(!ControlRules(state).findInSidePane, "the reader on the page keeps the find bar")
        var start = Self.emptyTab()
        start.canShowSidePane = true
        #expect(ControlRules(start).sidePane == .show, "History is useful on the start screen too")
    }

    @Test func aSidePaneOverASplitHidesThePaneItems() {
        var state = Self.page(others: 1)
        state.canSplit = true
        state.isSplit = true
        state.canShowSidePane = true
        state.isSidePaneOpen = true
        #expect(!ControlRules(state).paneItems, "the side pane has the second pane's place")
        state.isSplit = false
        #expect(!ControlRules(state).openInOtherPane, "a split would have nowhere to show")
    }

    @Test func sideTabsMakeTheSidebarTheSwitcher() {
        var state = Self.page()
        state.sideTabs = true
        let rules = ControlRules(state)
        #expect(rules.tabsSlot == .tabs, "the slot shows and hides the sidebar")
        #expect(!rules.swipeUpOpensGallery, "the sidebar is the switcher")
        #expect(!rules.menuShowAllTabs, "nothing else to show")
        state.others = 2
        #expect(ControlRules(state).menuShowAllTabs)
        #expect(!ControlRules(state).swipeUpOpensGallery)
    }

    /// The skinny bar (owner, 2026-12-01): beside the sidebar the top bar keeps Back, Forward, the
    /// pill and the sidebar's toggle (the tabs slot); New Tab and More move to the sidebar.
    @Test func theSkinnyBarKeepsNavigationOnly() {
        for start in [false, true] {
            var state = start ? Self.emptyTab(others: 2) : Self.page(others: 2)
            state.usesTopBar = true
            #expect(!ControlRules(state).usesSkinnyBar, "no sidebar, the full top bar")
            #expect(ControlRules(state).more == .shown)
            #expect(ControlRules(state).newTab == .shown)
            state.sideTabs = true
            let rules = ControlRules(state)
            #expect(rules.usesSkinnyBar)
            #expect(rules.newTab == .hidden, "the sidebar's New Tab")
            #expect(rules.more == .hidden, "the sidebar's More")
            #expect(rules.tabsSlot == .tabs, "the sidebar's toggle")
            #expect(rules.back.isVisible && rules.forward.isVisible, "Back and Forward stay, dim when inert")
            #expect(!rules.moreNewTab, "the sidebar's New Tab, not a chip")
        }
        // The bottom bars never lose them.
        var phone = Self.page(others: 2)
        phone.sideTabs = true
        #expect(!ControlRules(phone).usesSkinnyBar)
        #expect(ControlRules(phone).more == .shown)
    }

    @Test func reopenAndArchiveFollowTheirStores() {
        var state = Self.page(others: 1)
        #expect(!ControlRules(state).menuReopenClosedTab)
        #expect(!ControlRules(state).menuArchivedTabs)
        state.hasClosed = true
        state.hasArchived = true
        #expect(ControlRules(state).menuReopenClosedTab)
        #expect(ControlRules(state).menuArchivedTabs)
    }

    /// Tab undo is off in private (docs/state-rules.md, "Closing a tab"): it would leave private
    /// to bring back a regular tab.
    @Test func tabUndoIsOffInPrivate() {
        var state = Self.page(others: 1)
        state.hasClosed = true
        state.isPrivate = true
        let rules = ControlRules(state)
        #expect(!rules.offersTabUndo)
        #expect(!rules.menuReopenClosedTab)
        #expect(!rules.allows(.reopenClosedTab))
        #expect(!rules.allows(.undoCloseTab))
        #expect(!rules.allows(.redoTabChange))
        var start = Self.firstRun
        start.hasTab = true
        start.isPrivate = true
        start.hasClosed = true
        #expect(!ControlRules(start).startShortcuts.contains(.reopenClosedTab))
        state.isPrivate = false
        #expect(ControlRules(state).allows(.undoCloseTab))
        #expect(ControlRules(state).allows(.redoTabChange))
        #expect(ControlRules(state).allows(.reopenClosedTab))
    }

    /// Leave Private is in the page sheet on every private tab, a page too (owner D2 = B).
    @Test func leavePrivateOnEveryPrivateTab() {
        var state = Self.page(others: 1)
        state.isPrivate = true
        #expect(!ControlRules(state).moreNewTabOpensPrivate)
        state.isPrivate = false
        #expect(ControlRules(state).moreNewTabOpensPrivate)
    }

    /// Close All asks with the same words in both modes, everywhere (owner D8 = A).
    @Test func closeAllWordsAreTheSameEverywhere() {
        #expect(CloseAllWording.title(count: 5, isPrivate: false) == "Close All 5 Tabs")
        #expect(CloseAllWording.title(count: 3, isPrivate: true) == "Close All 3 Private Tabs")
        #expect(CloseAllWording.title(count: 1, isPrivate: false) == "Close 1 Tab")
        #expect(CloseAllWording.title(count: 1, isPrivate: true) == "Close 1 Private Tab")
    }

    /// A lone fallback tab is the start screen with nothing open (principle 1 of the tab model):
    /// no Tabs slot, no New Tab card, no Close Tab. New Tab stays (owner, 2026-12-22).
    @Test func aLoneFallbackStandsForNoTab() {
        var state = Self.firstRun
        state.hasTab = true
        state.isFallback = true
        state.listCount = 1
        state.usesVerticalBar = true
        let rules = ControlRules(state)
        #expect(rules.standsForNoTab)
        #expect(rules.tabsSlot == .hidden)
        #expect(rules.newTab == .shown)
        #expect(!rules.offersNewTabCard)
        #expect(!rules.menuCloseTab)
    }

    /// With nothing open, regular or private, Tabs keeps its place in the wide top bar and opens the
    /// empty switcher; the phone bar and the Duo's outer bar hide it (2026-12-22).
    @Test func tabsStaysInTheTopBarWithNothingOpen() {
        for isPrivate in [false, true] {
            var state = Self.firstRun
            state.hasTab = true
            state.isFallback = true
            state.isPrivate = isPrivate
            state.listCount = 1
            let bars = Self.bars(state)
            #expect(ControlRules(bars.top).tabsButton == .shown && ControlRules(bars.top).opensGallery)
            #expect(ControlRules(bars.vertical).tabsButton == .hidden && !ControlRules(bars.vertical).opensGallery)
            #expect(ControlRules(bars.phone).tabsSlot == .hidden && !ControlRules(bars.phone).swipeUpOpensGallery)
        }
    }

    /// Closing the last tab of a list leaves that list with no tabs, regular or private, whatever
    /// the other list holds (owner, 2026-12-07): the fallback alone in its list still stands for
    /// "no tab" (no New Tab card, no Close Tab); only the Tabs slot stays, as the way to
    /// the other list's tabs. Until then a tab in the other list made it a tab like any other,
    /// so closing the last private tab looked like a New Private Tab.
    @Test func aFallbackAloneInItsListStandsForNoTabBesideTheOtherList() {
        var state = Self.firstRun
        state.hasTab = true
        state.isFallback = true
        state.isPrivate = true
        state.listCount = 1
        state.others = 3
        state.usesVerticalBar = true
        let rules = ControlRules(state)
        #expect(rules.standsForNoTab)
        #expect(rules.newTab == .shown)
        #expect(!rules.offersNewTabCard)
        #expect(!rules.menuCloseTab)
        #expect(!rules.menuCloseOtherTabs)
        #expect(!rules.barSwipeSwitchesTabs)
        #expect(rules.tabsSlot == .tabs, "the other list's tabs are one tap away")
        #expect(rules.galleryHasCards)
        // Another tab in its own list: the fallback is a tab like any other.
        state.listCount = 2
        let withTabs = ControlRules(state)
        #expect(!withTabs.standsForNoTab)
        #expect(withTabs.menuCloseTab)
        #expect(withTabs.newTab == .shown)
    }

    // MARK: Gallery (§6)

    static func gallery(count: Int, isPrivate: Bool = false, selection: Bool = true) -> GalleryState {
        var state = GalleryState()
        state.listCount = count
        state.closableCount = count
        state.isPrivateList = isPrivate
        state.selectionInList = selection && count > 0
        return state
    }

    @Test func galleryEmptyListHasOneNewTabButton() {
        let rules = GalleryRules(Self.gallery(count: 0))
        #expect(!rules.newTabButton)
        #expect(!rules.done)
        #expect(!rules.more)
        #expect(GalleryRules(Self.gallery(count: 1)).newTabButton)
    }

    @Test func galleryDoneOnlyWithTheScreenTabInTheList() {
        #expect(GalleryRules(Self.gallery(count: 2)).done)
        #expect(!GalleryRules(Self.gallery(count: 2, selection: false)).done)
    }

    @Test func galleryMoreHidesWhenItsMenuIsEmpty() {
        var state = Self.gallery(count: 1)
        #expect(!GalleryRules(state).more, "one card, nothing closed, empty archive")
        state.hasClosed = true
        #expect(GalleryRules(state).more)
        #expect(GalleryRules(state).reopenClosedTab)
        state = Self.gallery(count: 2)
        #expect(GalleryRules(state).closeAllTabs)
        state.closableCount = 1
        #expect(!GalleryRules(state).closeAllTabs, "Close All counts only the tabs it closes")
        state = Self.gallery(count: 1)
        state.hasArchived = true
        #expect(GalleryRules(state).archivedTabs)
    }

    /// Search Tabs once there is something to look through: a second card, or an archived tab
    /// of the regular list; never where the data source can't search.
    @Test func gallerySearchTabsNeedsSomethingToFind() {
        var state = Self.gallery(count: 1)
        state.canSearch = true
        #expect(!GalleryRules(state).searchTabs, "one card, no archive")
        state.hasArchived = true
        #expect(GalleryRules(state).searchTabs)
        #expect(GalleryRules(state).more)
        state = Self.gallery(count: 2)
        state.canSearch = true
        #expect(GalleryRules(state).searchTabs)
        state.canSearch = false
        #expect(!GalleryRules(state).searchTabs, "previews can't search")
        state = Self.gallery(count: 1, isPrivate: true)
        state.canSearch = true
        state.hasArchived = true
        #expect(!GalleryRules(state).searchTabs, "private tabs are never archived")
        state.listCount = 2
        #expect(GalleryRules(state).searchTabs)
    }

    @Test func galleryPrivateListOffersNoReopenOrArchive() {
        var state = Self.gallery(count: 3, isPrivate: true)
        state.hasClosed = true
        state.hasArchived = true
        let rules = GalleryRules(state)
        #expect(!rules.reopenClosedTab)
        #expect(!rules.archivedTabs)
        #expect(!rules.reopenToastAfterClose(cardHasPage: true), "private tabs never come back")
        #expect(GalleryRules(Self.gallery(count: 3)).reopenToastAfterClose(cardHasPage: true))
        // An empty tab's card has nothing to bring back.
        #expect(!GalleryRules(Self.gallery(count: 3)).reopenToastAfterClose(cardHasPage: false))
    }

    /// Close All Private Tabs is where people expect to end private browsing, even with one card;
    /// the regular list keeps its two-card rule.
    @Test func galleryPrivateListOffersCloseAllWithOneCard() {
        let rules = GalleryRules(Self.gallery(count: 1, isPrivate: true))
        #expect(rules.closeAllTabs)
        #expect(rules.more)
        #expect(!GalleryRules(Self.gallery(count: 1)).closeAllTabs)
        #expect(!GalleryRules(Self.gallery(count: 0, isPrivate: true)).closeAllTabs)
    }

    /// The tabs menu ends private browsing in one step once two private pages are open.
    @Test func tabsMenuClosesAllPrivateTabsWithTwo() {
        var state = Self.page()
        state.isPrivate = true
        state.listCount = 1
        #expect(!ControlRules(state).menuCloseAllPrivateTabs, "Close Tab already ends it")
        state.listCount = 2
        #expect(ControlRules(state).menuCloseAllPrivateTabs)
        state.isPrivate = false
        #expect(!ControlRules(state).menuCloseAllPrivateTabs)
    }

    @Test func galleryOpensOnTheListOfTheModeOnScreen() {
        #expect(GalleryRules.listToOpen(screenTabIsPrivate: false, regularCount: 2, privateCount: 1) == false)
        #expect(GalleryRules.listToOpen(screenTabIsPrivate: true, regularCount: 2, privateCount: 1) == true)
        // Opening the switcher never changes the mode (owner, 2026-11-29): an empty private tab
        // with regular pages open opens the empty private list, and the reverse.
        #expect(GalleryRules.listToOpen(screenTabIsPrivate: true, regularCount: 2, privateCount: 0) == true)
        #expect(GalleryRules.listToOpen(screenTabIsPrivate: false, regularCount: 0, privateCount: 1) == false)
        // No tab on screen: regular first.
        #expect(GalleryRules.listToOpen(screenTabIsPrivate: nil, regularCount: 0, privateCount: 2) == true)
        #expect(GalleryRules.listToOpen(screenTabIsPrivate: nil, regularCount: 1, privateCount: 2) == false)
        // Nothing to switch to: never an empty gallery.
        #expect(GalleryRules.listToOpen(screenTabIsPrivate: false, regularCount: 0, privateCount: 0) == nil)
    }

    @Test func galleryLastCardNeverLeavesAnEmptyGallery() {
        #expect(GalleryRules.afterLastCard(screenTabStillOpen: true, otherListCount: 0) == .openScreenTab)
        #expect(GalleryRules.afterLastCard(screenTabStillOpen: false, otherListCount: 2) == .switchList)
        #expect(GalleryRules.afterLastCard(screenTabStillOpen: false, otherListCount: 0) == .search)
    }

    // MARK: New Tab: "+" in the Duo's bars, the sheet's chip on a phone (docs/research/new-tab.md,
    // docs/research/phone-bar.md)

    /// The three places the buttons can sit.
    static func bars(_ state: ChromeState) -> (phone: ChromeState, vertical: ChromeState, top: ChromeState) {
        var vertical = state
        vertical.usesVerticalBar = true
        var top = state
        top.usesTopBar = true
        return (state, vertical, top)
    }

    @Test func thePhoneBarIsTheBarWithoutTheDuosBars() {
        let bars = Self.bars(Self.page())
        #expect(ControlRules(bars.phone).usesPhoneBar)
        #expect(!ControlRules(bars.vertical).usesPhoneBar)
        #expect(!ControlRules(bars.top).usesPhoneBar)
    }

    @Test func newTabButtonShowsInEveryStateInTheDuosBarsOnStartToo() {
        // Every page condition, regular or private, first tab or last, side tabs or not.
        for condition: PageCondition in [.loading, .loaded, .failed, .crashed, .awaitingResubmit] {
            for isPrivate in [false, true] {
                for hasNext in [false, true] {
                    let page = Self.page(others: 1, condition: condition, isPrivate: isPrivate, hasNext: hasNext)
                    let bars = Self.bars(page)
                    for var state in [bars.vertical, bars.top] {
                        #expect(ControlRules(state).newTab == .shown, "\(condition), private \(isPrivate), next \(hasNext)")
                        #expect(!ControlRules(state).moreNewTab, "one New Tab on screen (principle 8)")
                        state.sideTabs = true
                        // The skinny bar beside the sidebar has no "+": the sidebar's New Tab is it.
                        #expect(ControlRules(state).newTab == (state.usesTopBar ? .hidden : .shown))
                    }
                }
            }
        }
        var reader = Self.page()
        reader.isReaderOpen = true
        #expect(ControlRules(Self.bars(reader).vertical).newTab == .shown)
        // Start: New Tab adds a tab there too (owner, 2026-11-29), where it shows on a page: the
        // Duo's bars' "+", the phone's sheet chip. Still one New Tab on screen (principle 8).
        for start in [Self.emptyTab(), Self.emptyTab(others: 3), Self.emptyTab(isPrivate: true)] {
            let bars = Self.bars(start)
            for state in [bars.vertical, bars.top] {
                #expect(ControlRules(state).newTab == .shown)
                #expect(!ControlRules(state).moreNewTab)
            }
            #expect(ControlRules(bars.phone).newTab == .hidden)
            #expect(ControlRules(bars.phone).moreNewTab)
        }
        // With no tabs too, in both modes: there is always one to add (owner, 2026-12-22).
        for isPrivate in [false, true] {
            var fallback = Self.firstRun
            fallback.hasTab = true
            fallback.isFallback = true
            fallback.listCount = 1
            fallback.isPrivate = isPrivate
            for state in [Self.firstRun, fallback] {
                let none = Self.bars(state)
                #expect(ControlRules(none.phone).newTab == .hidden && ControlRules(none.phone).moreNewTab)
                for bar in [none.vertical, none.top] {
                    #expect(ControlRules(bar).newTab == .shown && !ControlRules(bar).moreNewTab)
                }
            }
        }
    }

    @Test func thePhoneBarHasNoPlusAndThePageSheetHasNewTab() {
        for condition: PageCondition in [.loading, .loaded, .failed, .crashed, .awaitingResubmit] {
            for isPrivate in [false, true] {
                for hasNext in [false, true] {
                    let rules = ControlRules(Self.page(others: 1, condition: condition, isPrivate: isPrivate, hasNext: hasNext))
                    #expect(rules.newTab == .hidden, "\(condition), private \(isPrivate), next \(hasNext)")
                    #expect(rules.moreNewTab)
                    // The other ways in stay: the tabs menu's items and, on the last tab, the card.
                    #expect(rules.menuNewTab && rules.menuNewPrivateTab)
                    #expect(rules.offersNewTabCard == !hasNext)
                }
            }
        }
        var reader = Self.page()
        reader.isReaderOpen = true
        #expect(ControlRules(reader).newTab == .hidden && ControlRules(reader).moreNewTab)
        // The phone bar keeps the rest: Back, the tabs slot (as the grabber) and More on every page.
        let rules = ControlRules(Self.page())
        #expect(rules.back == .dimmed && rules.tabsSlot == .tabs && rules.more == .shown)
        #expect(rules.tabsSlotIsGrabber && rules.barGrabber == .shown && rules.tabsButton == .hidden)
    }

    // MARK: The phone bar's grabber (owner, 2026-12-11)

    @Test func thePhoneBarDrawsTheTabsSlotAsTheGrabberOnEveryPage() {
        for condition: PageCondition in [.loading, .loaded, .failed, .crashed, .awaitingResubmit] {
            for isPrivate in [false, true] {
                for others in [0, 3] {
                    var page = Self.page(others: others, condition: condition, isPrivate: isPrivate)
                    let rules = ControlRules(page)
                    let label = "\(condition), private \(isPrivate), others \(others)"
                    #expect(rules.tabsSlotIsGrabber, "\(label)")
                    #expect(rules.tabsButton == .hidden, "no Tabs button in the row: \(label)")
                    #expect(rules.barGrabber == .shown, "\(label)")
                    // The swipe up and the grabber share the slot's predicate (principle 3).
                    #expect(rules.swipeUpOpensGallery == (rules.barGrabber == .shown), "\(label)")
                    page.isReaderOpen = true
                    #expect(ControlRules(page).barGrabber == .shown, "the reader: \(label)")
                }
            }
        }
    }

    @Test func theGrabberStepsAsideWithTheBar() {
        var editing = Self.page(others: 2)
        editing.isEditing = true
        #expect(ControlRules(editing).barGrabber == .hidden)
        var find = Self.page(others: 2)
        find.isFindOpen = true
        #expect(ControlRules(find).barGrabber == .hidden)
        var picking = Self.page(others: 2)
        picking.isHidingItems = true
        #expect(ControlRules(picking).barGrabber == .hidden)
    }

    @Test func startOnThePhoneHasTheGrabberWhereItHadTabs() {
        // Start, the phone: the slot's predicate as before (a card to show), drawn as the grabber.
        for start in [Self.emptyTab(), Self.emptyTab(others: 3), Self.emptyTab(isPrivate: true)] {
            let rules = ControlRules(start)
            #expect(rules.usesPhoneBar && rules.barBesidePill)
            #expect(rules.tabsSlotIsGrabber && rules.tabsButton == .hidden)
            #expect(rules.barGrabber == (rules.tabsSlot == .tabs ? .shown : .hidden))
            #expect(rules.swipeUpOpensGallery == (rules.barGrabber == .shown))
        }
    }

    @Test func theDuosBarsAndTheTopBarKeepTheTabsButton() {
        // The Duo's vertical bar, the top bar and the skinny bar, on a page and on Start.
        for state in [Self.page(others: 2), Self.emptyTab(others: 2)] {
            let bars = Self.bars(state)
            for var other in [bars.vertical, bars.top] {
                #expect(!ControlRules(other).tabsSlotIsGrabber && ControlRules(other).barGrabber == .hidden)
                #expect(ControlRules(other).tabsButton == .shown)
                other.sideTabs = true
                #expect(ControlRules(other).barGrabber == .hidden)
                #expect(ControlRules(other).tabsButton == .shown, "the sidebar's toggle")
            }
        }
    }

    @Test func nothingOpenHasNeitherTheButtonNorTheGrabber() {
        let none = ControlRules(Self.firstRun)
        #expect(none.tabsButton == .hidden && none.barGrabber == .hidden)
        #expect(!none.moreShowAllTabs)
    }

    @Test func thePageSheetShowsAllTabsWhereTheGrabberStandsForTabs() {
        // The phone: on every page and on Start with a card, the swipe up's predicate.
        for state in [Self.page(), Self.page(others: 3), Self.emptyTab(), Self.emptyTab(others: 2)] {
            let rules = ControlRules(state)
            #expect(rules.moreShowAllTabs == rules.swipeUpOpensGallery)
            #expect(rules.moreShowAllTabs)
        }
        // The Duo's bars and the top bar keep Tabs in the bar: no sheet item.
        let bars = Self.bars(Self.page(others: 2))
        #expect(!ControlRules(bars.vertical).moreShowAllTabs && !ControlRules(bars.top).moreShowAllTabs)
    }

    @Test func newTabButtonAndTheSwipePastTheLastTabAgreeOnPages() {
        // The card is the same action as the button, offered only where the swipe can reach it.
        for hasNext in [false, true] {
            let page = Self.page(others: 2, hasNext: hasNext)
            let bars = Self.bars(page)
            #expect(ControlRules(bars.vertical).newTab == .shown && ControlRules(bars.top).newTab == .shown)
            #expect(ControlRules(bars.phone).moreNewTab)
            for state in [bars.phone, bars.vertical, bars.top] {
                #expect(ControlRules(state).offersNewTabCard == !hasNext)
            }
        }
        // On an empty tab both add another (owner, 2026-11-29: as many new tabs as wanted).
        let empty = Self.bars(Self.emptyTab(others: 2))
        #expect(ControlRules(empty.vertical).newTab == .shown && ControlRules(empty.phone).moreNewTab)
        #expect(ControlRules(empty.phone).offersNewTabCard, "the empty tab is last: the card is past it")
    }

    // MARK: Forward in the phone bar (docs/research/phone-bar.md)

    @Test func forwardJoinsThePhoneBarOnlyWithSomewhereForward() {
        var state = Self.bars(Self.page()).phone
        #expect(ControlRules(state).forward == .hidden, "it gives its slot to the pill")
        state.canGoForward = true
        #expect(ControlRules(state).forward == .shown)
        state.isReaderOpen = true
        #expect(ControlRules(state).forward == .dimmed, "does nothing in the reader, but keeps its place")
        // The wide top bar always has it, dimmed with nowhere forward (owner, 2026-11-29).
        var top = Self.bars(Self.page()).top
        #expect(ControlRules(top).forward == .dimmed)
        top.canGoForward = true
        #expect(ControlRules(top).forward == .shown)
    }

    @Test func forwardKeepsItsPlaceWhileAFingerIsOnTheBar() {
        for rule: ControlVisibility in [.shown, .dimmed, .hidden] {
            for isPlaced in [false, true] {
                // No finger: the rule, whatever is on screen.
                #expect(ControlRules.forwardHeld(rule, isPlaced: isPlaced, fingerOnBar: false) == rule)
                let held = ControlRules.forwardHeld(rule, isPlaced: isPlaced, fingerOnBar: true)
                #expect(held.isVisible == isPlaced, "the bar's width never changes under a touch: \(rule), placed \(isPlaced)")
            }
        }
        // Nothing to hold when the place already agrees.
        #expect(ControlRules.forwardHeld(.shown, isPlaced: true, fingerOnBar: true) == .shown)
        #expect(ControlRules.forwardHeld(.dimmed, isPlaced: true, fingerOnBar: true) == .dimmed)
        #expect(ControlRules.forwardHeld(.hidden, isPlaced: false, fingerOnBar: true) == .hidden)
        // A Forward that must leave stays but cannot act; one that would arrive waits.
        #expect(ControlRules.forwardHeld(.hidden, isPlaced: true, fingerOnBar: true) == .dimmed)
        #expect(ControlRules.forwardHeld(.shown, isPlaced: false, fingerOnBar: true) == .hidden)
    }
}

@Suite struct ChromeMayHideTests {
    private func page(_ condition: PageCondition = .loaded) -> ChromeState {
        var state = ChromeState()
        state.hasTab = true
        state.hasPage = true
        state.condition = condition
        return state
    }

    @Test func onlyALoadedPageLetsTheBarHide() {
        #expect(ControlRules(page()).chromeMayHide)
        for condition in [PageCondition.loading, .failed, .crashed, .awaitingResubmit] {
            #expect(!ControlRules(page(condition)).chromeMayHide)
        }
        var start = ChromeState()
        start.hasTab = true
        #expect(!ControlRules(start).chromeMayHide)
    }

    @Test func editingFindAndAssistiveTechKeepTheBar() {
        var editing = page()
        editing.isEditing = true
        #expect(!ControlRules(editing).chromeMayHide)
        var finding = page()
        finding.isFindOpen = true
        #expect(!ControlRules(finding).chromeMayHide)
        var voiceOver = page()
        voiceOver.usesAssistiveTech = true
        #expect(!ControlRules(voiceOver).chromeMayHide)
    }

    @Test func theReaderAndTheDuoBarCanHideThePill() {
        var reader = page()
        reader.isReaderOpen = true
        #expect(ControlRules(reader).chromeMayHide)
        var duo = page()
        duo.usesVerticalBar = true
        #expect(ControlRules(duo).chromeMayHide)
    }

    // MARK: On-device AI (§4 Summarize Page, §6 Browse for Me)

    @Test func summarizePageNeedsAnArticleAndTheModel() {
        var article = page()
        article.isReaderAvailable = true
        article.isAIAvailable = true
        #expect(ControlRules(article).summarizePage)
        var reader = article
        reader.isReaderOpen = true
        reader.isReaderAvailable = false
        #expect(ControlRules(reader).summarizePage)
        var noModel = article
        noModel.isAIAvailable = false
        #expect(!ControlRules(noModel).summarizePage)
        var notReadable = article
        notReadable.isReaderAvailable = false
        #expect(!ControlRules(notReadable).summarizePage)
        for condition in [PageCondition.loading, .failed, .crashed, .awaitingResubmit] {
            var other = article
            other.condition = condition
            #expect(!ControlRules(other).summarizePage, "\(condition)")
        }
        var pdf = article
        pdf.isPDF = true
        #expect(!ControlRules(pdf).summarizePage)
        var foreign = article
        foreign.isUnreadLanguage = true
        #expect(!ControlRules(foreign).summarizePage, "a summary would be in a language the user doesn't read")
        var translatable = article
        translatable.isForeignLanguage = true
        translatable.isUnreadLanguage = true
        #expect(!ControlRules(translatable).summarizePage, "Translate Page helps there")
        var unsupported = article
        unsupported.isSummaryLanguage = false
        #expect(!ControlRules(unsupported).summarizePage, "the model can't write in the page's language: it could only fail")
        var start = ChromeState()
        start.hasTab = true
        start.isAIAvailable = true
        #expect(!ControlRules(start).summarizePage)
    }

    @Test func browseForMeOnlyForASearchWithTheModel() {
        var editing = ChromeState()
        editing.isEditing = true
        editing.hasQuery = true
        editing.queryIsSearch = true
        editing.isAIAvailable = true
        #expect(ControlRules(editing).browseForMe)
        var private_ = editing
        private_.isPrivate = true
        #expect(ControlRules(private_).browseForMe)
        var address = editing
        address.queryIsSearch = false
        #expect(!ControlRules(address).browseForMe)
        var noModel = editing
        noModel.isAIAvailable = false
        #expect(!ControlRules(noModel).browseForMe)
        var closed = editing
        closed.isEditing = false
        #expect(!ControlRules(closed).browseForMe)
    }
}
