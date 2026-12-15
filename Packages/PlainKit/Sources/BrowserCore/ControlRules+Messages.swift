import Foundation

/// Messages' place in the shell (lane `msg-ui`; `messages-placement.md`, "Option A rules", and
/// "Easy to find", owner 2026-12-07).
extension ControlRules {
    /// Messages shows beside the page where the side pane can (the Duo's inner screen, iPad),
    /// and as a full-screen paper surface elsewhere.
    public var messagesInSidePane: Bool { state.canShowSidePane }

    /// Send in Plain: on a regular page that can be shared. Never in a private tab: a private
    /// page's address leaves only through the system's Share, by the user's own hand. The shell
    /// adds what the rules cannot see: signed in, with someone to send to.
    public var sendInPlain: Bool { shareAndCopy && !state.isPrivate }

    /// The Messages glyph inside the resting pill, at the end opposite Reload, only while something
    /// is unread (owner, 2026-12-07, build 2612070846: "only show the message bubble there when
    /// there's unread messages"). Always there, it read as part of the page; now it is a
    /// notice that comes and goes. With unread, for everyone wherever Messages exists: on a page,
    /// on the start screen, in private tabs and the reader (a place, not a page). Gone while the
    /// field is open (the field takes the pill) and while Hide Items picks (the bar stands aside).
    /// The bar's collapse fades it with Reload, so the compact pill and the slim band stay the host
    /// alone. Selected while Messages is the side pane's section: a tap there hides the pane, as
    /// Safari's sidebar button does. Nothing unread: the start screen's shortcut, More's dot and
    /// the page sheet's chip are the ways in.
    ///
    /// Since 2026-12-07 (later, owner: "add the messages button to the side bar and equivalent in
    /// other screens and take messages out from in the three dots menu"): the bar's own Messages
    /// button (`messagesButton`) is the way in everywhere, so the pill's glyph is gone.
    public func pillMessages(_ unread: MessagesUnread) -> PillMessagesFace { .hidden }

    /// More carries no Messages dot: the page sheet no longer holds Messages; the bar's Messages
    /// button carries the unread itself.
    public func moreShowsUnread(_ unread: MessagesUnread) -> Bool { false }

    /// The bar's Messages button (owner, 2026-12-07): in every bar Plain draws (the phone's bottom
    /// row, the top bar, the skinny bar, the Duo's vertical bar), on pages and the start screen,
    /// in private tabs too (Messages is a place, not a page: nothing of the tab reaches it),
    /// wherever the app has Messages. The bar steps away while editing, finding and picking, and
    /// the button with it.
    public var messagesButton: ControlVisibility { state.offersMessages ? .shown : .hidden }

    /// The search sheet's Messages button (owner, 2026-12-13: the keyboard covers the bar on an
    /// empty tab, so Messages would be unreachable): sits at the open field's trailing end while
    /// editing on an empty tab, wherever the app has Messages.
    public var messagesInSearch: ControlVisibility {
        state.offersMessages && state.isEditing && state.hasTab && !state.hasPage ? .shown : .hidden
    }

    /// The button's face: selected while Messages is on screen (the side pane's section, or its
    /// full-screen surface beside the Duo's vertical bar). A tap then goes back to the page.
    public var messagesButtonSelected: Bool { state.isMessagesInPane || state.isMessagesSurfaceOpen }

    /// Messages fills the window beside the Duo's vertical bar (the outer screen): the bar's page
    /// buttons rest, dim in their places (they act on a page that is not on screen, and the bar
    /// keeps its shape), and the Messages button, selected,
    /// is the way back (owner, 2026-12-07: "the side button in the duo outer screen should change
    /// when in messages").
    public var barRestsForMessages: Bool { state.isMessagesSurfaceOpen && state.usesVerticalBar }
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
