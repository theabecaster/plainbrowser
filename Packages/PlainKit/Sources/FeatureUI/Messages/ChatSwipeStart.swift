import Foundation

/// What a one-finger sideways swipe in a conversation is, from where it came down.
///
/// - Toward the trailing edge on the message itself (bubble, card, photos, quote): a reply.
/// - Toward the trailing edge anywhere else: nothing here; the navigation's full-width swipe goes
///   back.
/// - Toward the leading edge, anywhere: the times.
/// - On a pile of photos, either way: through the pile.
/// - Mostly up or down: nothing here; the conversation scrolls.
///
/// The screen-edge swipe back is not decided here: the conversation's pan waits for it to fail.
enum ChatSwipeStart: Equatable {
    case reply, times, stack

    struct Touch: Equatable {
        /// On a message a reply may start from (`ChatMessageCell.isOnMessage`, not a failed one).
        var onMessage: Bool
        /// On a pile of photos not spread out yet.
        var onPile: Bool
        var at: IndexPath?
    }

    /// How much more sideways than up or down a swipe must start to be one (else it scrolls).
    static let sidewaysRatio: CGFloat = 1.4

    /// Nil when the swipe does not begin. `towardTrailing` is the sideways velocity in reading order,
    /// `vertical` the other.
    static func decide(towardTrailing: CGFloat, vertical: CGFloat, at touch: Touch) -> ChatSwipeStart? {
        guard abs(towardTrailing) > abs(vertical) * sidewaysRatio else { return nil }
        if touch.onPile { return .stack }
        if towardTrailing > 0 { return touch.onMessage ? .reply : nil }
        return .times
    }

    /// On a message or a pile the touch is kept from the navigation's swipe back. Anywhere else Back
    /// begins as soon as the finger moves.
    static func keepsFromBack(_ touch: Touch) -> Bool {
        touch.onMessage || touch.onPile
    }
}
