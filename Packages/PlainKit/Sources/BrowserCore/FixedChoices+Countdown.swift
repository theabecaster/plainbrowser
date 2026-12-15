import Foundation

// Countdowns on messages (docs/research/chat-timer-plan.md §4, §14): the values Plain decides,
// each with its reason. The protocol's own bounds (60 s to 4 h, +5 min three times, 4 an hour per
// chat) are `MessagesRules` in MessagesCore. The 4-per-hour cap stays even with one running
// countdown per chat (owner, 2026-12-14): without it, Cancel then start again would push a new
// Live Activity card to every member each time.
extension FixedChoices {
    /// The times offered when Send is held or under + › Countdown (§4.1): game nights are minutes
    /// away; no custom time, no date picker (owner, 2026-12-09: opinionated and simple).
    public static let messagesCountdownPresets: [Int] = [300, 600, 1200, 1800, 3600]
    /// "Now" becomes the quiet record 15 minutes after zero (§4.1), long enough to see who came.
    public static let messagesCountdownSettle = 15 * 60
    /// The sender's own daily cap across chats (§14.8 R20): a friend who sends a dozen a day is
    /// already more than any game night needs.
    public static let messagesCountdownsPerDay = 12
    /// The ring's line, as a share of its side: thin, the bubble's text leads (§4.1).
    public static let messagesCountdownRingLine = 0.14
    /// The most characters of a countdown's message the Live Activity shows (owner, 2026-12-14:
    /// "put the message; if it's too long use the on-device model to shorten it"). 32 fits one
    /// line of the expanded Dynamic Island's title on the narrowest iPhone at the default size;
    /// a longer message is shortened on the device, or cut at a word.
    public static let messagesCountdownCardLabelMax = 32
    /// The on-device model's answer cap for that short text: 32 characters are about 8 to 12
    /// tokens in the languages Plain ships; 24 leaves room without letting it ramble.
    public static let messagesCountdownShortenTokens = 24
}
