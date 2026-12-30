import Foundation

/// Messages' place in the shell.
extension ControlRules {
    /// Messages shows beside the page where the side pane can (the Duo's inner screen, iPad),
    /// and as a full-screen paper surface elsewhere.
    public var messagesInSidePane: Bool { state.canShowSidePane }

    /// Send in Plain: on a regular page that can be shared. Never in a private tab: a private
    /// page's address leaves only through the system's Share. The shell adds what the rules cannot
    /// see: signed in, with someone to send to.
    public var sendInPlain: Bool { shareAndCopy && !state.isPrivate }

    /// The Messages glyph inside the resting pill: always hidden, because the bar's Messages button
    /// (`messagesButton`) is the way in everywhere.
    public func pillMessages(_ unread: MessagesUnread) -> PillMessagesFace { .hidden }

    /// More carries no Messages dot: the bar's Messages button carries the unread itself.
    public func moreShowsUnread(_ unread: MessagesUnread) -> Bool { false }

    /// The bar's Messages button: in every bar Plain draws, on pages and the start screen, wherever
    /// the app has Messages. In private tabs too: Messages is a place, not a page, and nothing of
    /// the tab reaches it. It steps away with the bar while editing, finding and picking.
    public var messagesButton: ControlVisibility { state.offersMessages ? .shown : .hidden }

    /// The button's face: selected while Messages is on screen (the side pane's section, or its
    /// full-screen surface beside the Duo's vertical bar). A tap then goes back to the page.
    public var messagesButtonSelected: Bool { state.isMessagesInPane || state.isMessagesSurfaceOpen }

    /// Messages fills the window beside the Duo's vertical bar (the outer screen): the page's
    /// buttons there have nothing on screen to act on, so they rest, and the Messages button,
    /// selected, is the way back. Never under a top bar: a chat at Full Width there keeps its page.
    public var barRestsForMessages: Bool { state.isMessagesSurfaceOpen && state.usesVerticalBar }

    /// What a page button of the bar shows, given its own rule: at rest, dim in its place. A
    /// hidden one stays hidden, so the bar keeps its shape.
    public func resting(_ rule: ControlVisibility) -> ControlVisibility {
        barRestsForMessages && rule.isVisible ? .dimmed : rule
    }
}

/// The Messages glyph in the pill (`ControlRules.pillMessages`).
public enum PillMessagesFace: Sendable, Equatable {
    case shown
    /// Messages is the side pane's section: the glyph is filled, in the accent.
    case selected
    case hidden
}

/// Unread messages as the entry points show them: a red dot on the pill's glyph and on More, a
/// count on the start screen's shortcut, and the words VoiceOver reads ("Messages, 3 unread").
/// The count is the app icon's: muted conversations don't raise it (`MessagesService.unreadCount`).
public struct MessagesUnread: Sendable, Equatable {
    public var count: Int

    public init(_ count: Int) { self.count = max(0, count) }

    public static let none = MessagesUnread(0)

    /// A red dot shows: anything unread.
    public var showsDot: Bool { count > 0 }

    /// The start screen's badge: the count, "99+" past `FixedChoices.messagesBadgeCap`.
    public var badge: String? {
        guard count > 0 else { return nil }
        return count > FixedChoices.messagesBadgeCap ? "\(FixedChoices.messagesBadgeCap)+" : "\(count)"
    }

    /// VoiceOver's value after the name: "3 unread". Nil with nothing unread.
    public var spoken: String? {
        count > 0 ? String(localized: "\(count) unread") : nil
    }

    /// More's value: "3 unread messages" (More alone does not say what is unread).
    public var spokenOnMore: String? {
        count > 0 ? String(localized: "\(count) unread messages") : nil
    }
}
