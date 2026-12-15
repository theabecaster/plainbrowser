import BrowserCore
import Foundation

/// The countdown Live Activity's words (owner, 2026-12-14: "put the message; if it's too long use
/// the on-device model to shorten it"). The app makes the short text when a countdown starts or
/// arrives, never the widget or the notification extension; the record carries it.
public enum CountdownCardLabel {
    /// The most characters the card shows (`FixedChoices.messagesCountdownCardLabelMax`).
    public static var max: Int { FixedChoices.messagesCountdownCardLabelMax }

    /// Whether `label` is too long for the card.
    public static func needsShortening(_ label: String, max: Int = max) -> Bool { label.count > max }

    /// Plain truncation: the longest run of whole words that fits `max - 1` characters, then
    /// "…". Without a space in that run (one long word, or a language without spaces) it cuts at
    /// `max - 1` characters. Counts characters (grapheme clusters), so an emoji or an accented
    /// letter is never split. Text that fits comes back as it is.
    public static func truncate(_ label: String, max: Int = max) -> String {
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > max, max > 1 else { return text }
        let room = text.prefix(max - 1)
        // Cut at the last space only when it keeps at least half the room: a cut that leaves two
        // words of a long line reads worse than a cut mid-word.
        if let space = room.lastIndex(where: { $0.isWhitespace }), room.distance(from: room.startIndex, to: space) >= (max - 1) / 2 {
            return String(room[..<space]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return String(room).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// The model's answer, kept only when it is usable: trimmed of whitespace and quotes, not
    /// empty, at most `max` characters, and not the same text as the long label. `nil` means use
    /// `truncate`. The model stops at its token cap without saying so, so the length is checked
    /// here, every time.
    public static func validated(_ answer: String?, for label: String, max: Int = max) -> String? {
        guard var text = answer?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let quotes: Set<Character> = ["\"", "'", "“", "”", "‘", "’", "«", "»"]
        while let first = text.first, quotes.contains(first) { text.removeFirst() }
        while let last = text.last, quotes.contains(last) { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= max, !text.contains("\n"), text != label else { return nil }
        return text
    }
}

/// Shortens a countdown's message for its Live Activity on this device. The app gives the engine
/// one backed by Apple's on-device model (`FoundationCountdownShortener` in Intelligence); with
/// none, or when it answers nil, the card uses `CountdownCardLabel.truncate`.
public protocol CountdownLabelShortening: Sendable {
    func shorten(_ text: String, maxCharacters: Int) async -> String?
}
