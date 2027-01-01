import BrowserCore
import Foundation

/// The countdown Live Activity's words. The app makes the short text when a countdown starts or
/// arrives, never the widget or the notification extension; the record carries it.
public enum CountdownCardLabel {
    public static var max: Int { FixedChoices.messagesCountdownCardLabelMax }

    public static func needsShortening(_ label: String, max: Int = max) -> Bool { label.count > max }

    /// The longest run of whole words that fits `max - 1` characters, then "…". Without a usable
    /// space (one long word, a language without spaces) it cuts at `max - 1` characters (grapheme
    /// clusters).
    public static func truncate(_ label: String, max: Int = max) -> String {
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > max, max > 1 else { return text }
        let room = text.prefix(max - 1)
        // Only when the cut keeps at least half the room: two words of a long line read worse than
        // a cut mid-word.
        if let space = room.lastIndex(where: { $0.isWhitespace }), room.distance(from: room.startIndex, to: space) >= (max - 1) / 2 {
            return String(room[..<space]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return String(room).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// The model's answer, or nil when `truncate` should be used. The model stops at its token cap
    /// without saying so, so the length is checked every time.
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

/// Shortens a countdown's message on this device. With none, or when it answers nil, the card uses
/// `CountdownCardLabel.truncate`.
public protocol CountdownLabelShortening: Sendable {
    func shorten(_ text: String, maxCharacters: Int) async -> String?
}
