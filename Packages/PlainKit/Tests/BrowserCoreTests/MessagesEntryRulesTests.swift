import Foundation
@testable import BrowserCore
import Testing

/// Messages, easy to find (owner, 2026-12-07; docs/state-rules.md, "Messages glyph"): the pill's
/// glyph, the start screen's shortcut, More's dot, and the unread count they show.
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

    /// Only while something is unread (owner, 2026-12-07, build 2612070846), then for everyone, in
    /// every resting state: a page, the start screen, private, the reader, an error page, the Duo's
    /// top bar and vertical bar.
    @Test func theGlyphShowsOnlyWhileSomethingIsUnread() {
        #expect(ControlRules(Self.page()).pillMessages(.none) == .hidden, "nothing unread: not in the pill")
        #expect(ControlRules(Self.start()).pillMessages(.none) == .hidden)
        #expect(ControlRules(Self.page(private: true)).pillMessages(.none) == .hidden)
        #expect(ControlRules(Self.page()).pillMessages(Self.three) == .shown)
        #expect(ControlRules(Self.start()).pillMessages(Self.three) == .shown, "the start screen too")
        #expect(ControlRules(Self.page(private: true)).pillMessages(Self.three) == .shown, "a place, not a page: private too")
        #expect(ControlRules(Self.start(private: true)).pillMessages(Self.three) == .shown)
        var reader = Self.page()
        reader.isReaderOpen = true
        #expect(ControlRules(reader).pillMessages(Self.three) == .shown)
        var failed = Self.page()
        failed.condition = .failed
        #expect(ControlRules(failed).pillMessages(Self.three) == .shown)
        var loading = Self.page()
        loading.condition = .loading
        #expect(ControlRules(loading).pillMessages(Self.three) == .shown)
        var top = Self.page()
        top.usesTopBar = true
        #expect(ControlRules(top).pillMessages(Self.three) == .shown)
        var vertical = Self.page()
        vertical.usesVerticalBar = true
        #expect(ControlRules(vertical).pillMessages(Self.three) == .shown)
    }

    @Test func theGlyphStepsAsideWhileTypingAndPicking() {
        var editing = Self.page()
        editing.isEditing = true
        #expect(ControlRules(editing).pillMessages(Self.three) == .hidden, "the field takes the pill")
        var picking = Self.page()
        picking.isHidingItems = true
        #expect(ControlRules(picking).pillMessages(Self.three) == .hidden, "the bar stands aside for Hide Items")
    }

    @Test func withoutMessagesNothingShows() {
        var state = Self.page()
        state.offersMessages = false
        let rules = ControlRules(state)
        #expect(rules.pillMessages(Self.three) == .hidden)
        #expect(!rules.moreShowsUnread(MessagesUnread(3)))
        var start = Self.start()
        start.offersMessages = false
        #expect(!ControlRules(start).startShortcuts.contains(.messages))
    }

    /// Messages as the side pane's section with something unread: the glyph is selected (its tap
    /// hides the pane).
    @Test func theGlyphIsSelectedWhileMessagesIsThePanesSection() {
        var state = Self.page()
        state.usesTopBar = true
        state.canShowSidePane = true
        state.isSidePaneOpen = true
        state.isMessagesInPane = true
        #expect(ControlRules(state).pillMessages(Self.three) == .selected)
        #expect(ControlRules(state).pillMessages(.none) == .hidden)
        state.isEditing = true
        #expect(ControlRules(state).pillMessages(Self.three) == .hidden)
    }

    /// Second under the mark, in every mode, before the shortcuts that come and go.
    @Test func theStartScreenOffersMessagesSecond() {
        var state = Self.start()
        #expect(ControlRules(state).startShortcuts == [.privateTab, .messages])
        state.hasClosed = true
        state.hasArchived = true
        state.offersImport = true
        #expect(ControlRules(state).startShortcuts == [.privateTab, .messages, .reopenClosedTab, .archivedTabs, .importData])
        #expect(ControlRules(Self.start(private: true)).startShortcuts == [.regularTab, .messages])
        #expect(ControlRules(Self.page()).startShortcuts.isEmpty, "a page has no shortcuts")
    }

    /// More's dot: something unread, wherever More shows.
    @Test func moreShowsTheDotOnlyWithUnreadWhereMoreShows() {
        let rules = ControlRules(Self.page())
        #expect(!rules.moreShowsUnread(.none))
        #expect(rules.moreShowsUnread(MessagesUnread(1)))
        var skinny = Self.page()
        skinny.usesTopBar = true
        skinny.sideTabs = true
        #expect(!ControlRules(skinny).moreShowsUnread(MessagesUnread(2)), "the skinny bar has no More")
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
