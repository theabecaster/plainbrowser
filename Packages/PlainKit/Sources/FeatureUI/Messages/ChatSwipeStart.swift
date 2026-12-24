import Foundation

/// What a one-finger sideways swipe in a conversation is, from where it came down (iMessage's
/// rule, owner 2026-12-07: "it should only happen if I swipe the bubble of that message").
///
/// - Toward the trailing edge on the message itself (bubble, card, photos, quote): a reply.
/// - Toward the trailing edge anywhere else (the empty row beside a bubble, between messages, a
///   name, an avatar, a time, a day line): nothing here. The navigation's full-width swipe goes
///   back; only touches on a message are kept from it (`keepsFromBack`).
/// - Toward the leading edge, anywhere: the times.
/// - On a pile of photos, either way: through the pile.
/// - Mostly up or down: nothing here; the conversation scrolls.
///
/// The screen-edge swipe back is not decided here: the conversation's pan waits for it to fail.
enum ChatSwipeStart: Equatable {
    case reply, times, stack

    /// What lay under the finger as it came down.
    struct Touch: Equatable {
        /// On a message a reply may start from (`ChatMessageCell.isOnMessage`, not a failed one).
        var onMessage: Bool
        /// On a pile of photos not spread out yet.
        var onPile: Bool
        /// The row it came down on, if any.
        var at: IndexPath?
    }

    /// How much more sideways than up or down a swipe must start to be one (else it scrolls).
    static let sidewaysRatio: CGFloat = 1.4

    /// The swipe's kind, or nil when it does not begin. `towardTrailing` is the sideways
    /// velocity in reading order (positive toward the trailing edge), `vertical` the other.
    static func decide(towardTrailing: CGFloat, vertical: CGFloat, at touch: Touch) -> ChatSwipeStart? {
        guard abs(towardTrailing) > abs(vertical) * sidewaysRatio else { return nil }
        if touch.onPile { return .stack }
        if towardTrailing > 0 { return touch.onMessage ? .reply : nil }
        return .times
    }

    /// Whether the touch is kept from the navigation's full-width swipe back: only where the
    /// conversation takes a swipe toward the trailing edge (a message, a pile). Anywhere else Back
    /// gets the touch and begins as soon as the finger moves, with nothing to wait for.
    static func keepsFromBack(_ touch: Touch) -> Bool {
        touch.onMessage || touch.onPile
    }
}
