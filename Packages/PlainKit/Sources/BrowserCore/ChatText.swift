import Foundation

/// The contract's rule for a message body (docs/research/site-chat-api.md, "Objects"): 1 to 500
/// Unicode scalar values after trimming Unicode White_Space from both ends. Counted in scalars
/// (`unicodeScalars.count`, JavaScript's `[...body].length`), not characters, so the app and the
/// server always agree on the length. The read path checks bodies with it; the write path trims
/// and counts with it before sending.
public enum ChatText {
    /// `text` without Unicode White_Space scalars at either end.
    public static func trimmed(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: { !$0.properties.isWhitespace }),
              let last = scalars.lastIndex(where: { !$0.properties.isWhitespace })
        else { return "" }
        return String(scalars[first...last])
    }

    /// The length the contract counts: scalars after trimming.
    public static func length(_ text: String) -> Int {
        trimmed(text).unicodeScalars.count
    }

    /// Whether `text` is a body the contract allows.
    public static func isAllowedBody(_ text: String) -> Bool {
        (1...FixedChoices.chatMaxBodyScalars).contains(length(text))
    }
}
