import Foundation
@testable import BrowserCore
import Testing

/// Messages, easy to find (owner, 2026-12-07; docs/state-rules.md, "Messages button"): the bar's
/// own Messages button, and the unread count it shows.
@Suite struct MessagesEntryRulesTests {
    static func page(private isPrivate: Bool = false) -> ChromeState {
        var state = ControlRulesTests.page(isPrivate: isPrivate)
        state.offersMessages = true
        return state
    }

    static func start(private isPrivate: Bool = false) -> ChromeState {
        var state = ControlRulesTests.emptyTab(isPrivate: isPrivate)
        state.offersMessages = true
        return state
    }

    static let three = MessagesUnread(3)

    /// The bar's Messages button (owner, 2026-12-07: "add the messages button to the side bar and
    /// equivalent in other screens"): wherever the app has Messages, in every bar and resting
    /// state, private tabs too.
    @Test func theBarHasMessagesEverywhere() {
        #expect(ControlRules(Self.page()).messagesButton == .shown)
        #expect(ControlRules(Self.start()).messagesButton == .shown, "the start screen too")
        #expect(ControlRules(Self.page(private: true)).messagesButton == .shown, "a place, not a page: private too")
        var reader = Self.page()
        reader.isReaderOpen = true
        #expect(ControlRules(reader).messagesButton == .shown)
        var failed = Self.page()
        failed.condition = .failed
        #expect(ControlRules(failed).messagesButton == .shown)
        var top = Self.page()
        top.usesTopBar = true
        #expect(ControlRules(top).messagesButton == .shown)
        var skinny = top
        skinny.sideTabs = true
        #expect(ControlRules(skinny).messagesButton == .shown, "the skinny bar keeps it")
        var vertical = Self.page()
        vertical.usesVerticalBar = true
        #expect(ControlRules(vertical).messagesButton == .shown)
    }

    /// The other ways in are gone: the pill's glyph, More's dot, the page sheet's chip (the
    /// shell), the start screen's shortcut.
    @Test func theOtherWaysInAreGone() {
        #expect(ControlRules(Self.page()).pillMessages(Self.three) == .hidden)
        #expect(!ControlRules(Self.page()).moreShowsUnread(Self.three))
        #expect(!ControlRules(Self.start()).startShortcuts.contains(.messages))
    }

    @Test func withoutMessagesNothingShows() {
        var state = Self.page()
        state.offersMessages = false
        #expect(ControlRules(state).messagesButton == .hidden)
    }

    /// Selected while Messages is on screen: the side pane's section, or its full-screen surface.
    @Test func theButtonIsSelectedWhileMessagesIsOnScreen() {
        var pane = Self.page()
        pane.usesTopBar = true
        pane.canShowSidePane = true
        pane.isSidePaneOpen = true
        pane.isMessagesInPane = true
        #expect(ControlRules(pane).messagesButtonSelected)
        var surface = Self.page()
        surface.usesVerticalBar = true
        surface.isMessagesSurfaceOpen = true
        #expect(ControlRules(surface).messagesButtonSelected)
        #expect(!ControlRules(Self.page()).messagesButtonSelected)
    }

    /// Messages filling the window beside the Duo's vertical bar rests the page's buttons: one that
    /// works is dim in its place, a dim one stays dim, a hidden one hidden. Messages stays on.
    @Test func thePagesButtonsRestBesideMessages() {
        var state = Self.page()
        state.usesVerticalBar = true
        state.canGoBack = true
        let page = ControlRules(state)
        #expect(!page.barRestsForMessages)
        #expect(page.resting(page.back) == .shown)
        #expect(page.resting(page.forward) == .dimmed)

        state.isMessagesSurfaceOpen = true
        let rules = ControlRules(state)
        #expect(rules.barRestsForMessages)
        for rule in [rules.back, rules.tabsButton, rules.newTab, rules.more] {
            #expect(rule == .shown, "its own rule is as on the page")
            #expect(rules.resting(rule) == .dimmed)
        }
        #expect(rules.resting(rules.forward) == .dimmed)
        #expect(rules.resting(.hidden) == .hidden, "nothing comes in: the bar keeps its shape")
        #expect(rules.messagesButton == .shown)
        #expect(rules.messagesButtonSelected)
    }

    /// Unfolded, Messages is the side pane's, at Full Width too: the top bar's buttons work. On a
    /// phone the surface hides the bar, so nothing rests there either.
    @Test func onlyTheVerticalBarRestsForMessages() {
        var open = Self.page()
        open.usesTopBar = true
        open.canShowSidePane = true
        open.isSidePaneOpen = true
        open.isMessagesInPane = true
        #expect(!ControlRules(open).barRestsForMessages)
        #expect(ControlRules(open).resting(.shown) == .shown)
        var phone = Self.page()
        phone.isMessagesSurfaceOpen = true
        #expect(!ControlRules(phone).barRestsForMessages)
    }

    /// The start screen's shortcuts, without Messages: the bar's button is there.
    @Test func theStartScreenHasNoMessagesShortcut() {
        var state = Self.start()
        #expect(ControlRules(state).startShortcuts == [.privateTab])
        state.hasClosed = true
        state.hasArchived = true
        state.offersImport = true
        #expect(ControlRules(state).startShortcuts == [.privateTab, .reopenClosedTab, .archivedTabs, .importData])
        #expect(ControlRules(Self.start(private: true)).startShortcuts == [.regularTab])
    }

    /// A narrow phone's bar (the SE, the mini) has no Forward: Back, the pill, Messages, Tabs and
    /// More fill it. Elsewhere Forward keeps its place.
    @Test func forwardLeavesANarrowPhonesBar() {
        var narrow = Self.page()
        narrow.isNarrowWindow = true
        narrow.canGoBack = true
        narrow.canGoForward = true
        #expect(!ControlRules(narrow).forwardInPhoneBar, "Back has the place; Forward is in its long press")
        #expect(ControlRules(narrow).forward == .shown, "still somewhere forward: the page sheet's row has it")
        // Nowhere back: Forward takes Back's place.
        var first = narrow
        first.canGoBack = false
        #expect(ControlRules(first).forwardInPhoneBar)
        #expect(ControlRules(first).back == .hidden)
        var wide = narrow
        wide.isNarrowWindow = false
        #expect(ControlRules(wide).forwardInPhoneBar)
        var top = narrow
        top.usesTopBar = true
        #expect(ControlRules(top).forwardInPhoneBar, "only the phone bar")
    }

    @Test func theUnreadCountReadsAsTheBadgeAndTheWords() {
        #expect(!MessagesUnread.none.showsDot)
        #expect(MessagesUnread.none.badge == nil)
        #expect(MessagesUnread.none.spoken == nil)
        #expect(MessagesUnread(-2) == .none, "never below zero")
        let three = MessagesUnread(3)
        #expect(three.showsDot)
        #expect(three.badge == "3")
        #expect(three.spoken == "3 unread")
        #expect(three.spokenOnMore == "3 unread messages")
        #expect(MessagesUnread(99).badge == "99")
        #expect(MessagesUnread(100).badge == "99+")
        #expect(MessagesUnread(100).spoken == "100 unread", "VoiceOver hears the real count")
    }
}
