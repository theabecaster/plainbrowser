import Foundation

/// Messages' place in the shell.
extension ControlRules {
    /// A full-screen paper surface elsewhere.
    public var messagesInSidePane: Bool { state.canShowSidePane }

    /// Never in a private tab: a private page's address leaves only through the system's Share. The
    /// shell adds what the rules cannot see: signed in, with someone to send to.
    public var sendInPlain: Bool { shareAndCopy && !state.isPrivate }

    /// Always hidden: the bar's Messages button (`messagesButton`) is the way in everywhere.
    public func pillMessages(_ unread: MessagesUnread) -> PillMessagesFace { .hidden }

    /// More carries no Messages dot: the bar's Messages button carries the unread itself.
    public func moreShowsUnread(_ unread: MessagesUnread) -> Bool { false }

    /// In private tabs too: Messages is a place, not a page, and nothing of the tab reaches it.
    public var messagesButton: ControlVisibility { state.offersMessages ? .shown : .hidden }

    /// A tap then goes back to the page.
    public var messagesButtonSelected: Bool { state.isMessagesInPane || state.isMessagesSurfaceOpen }

    /// Messages fills the window beside the Duo's vertical bar: the page's buttons there have
    /// nothing on screen to act on, so they rest. Never under a top bar: a chat at Full Width there
    /// keeps its page.
    public var barRestsForMessages: Bool { state.isMessagesSurfaceOpen && state.usesVerticalBar }

    /// At rest a page button dims in its place. A hidden one stays hidden, so the bar keeps its
    /// shape.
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
