import Foundation

/// What a reaction may be: one emoji (protocol §9 `reaction`, any-emoji-reactions 2026-12-19).
/// Any emoji the system keyboard offers: a single one, a skin tone, a ZWJ sequence (a family, a
/// profession), a flag (two regional indicators, or a tag sequence) or a keycap. Never letters,
/// digits, punctuation or a run of emoji, so the field cannot carry words.
public enum ReactionEmoji {
    /// The one emoji `text` is, sanitized (§9 text rules), else nil.
    public static func single(_ text: String) -> String? {
        let clean = MessageText.sanitized(text)
        guard clean.count == 1, let c = clean.first, clean.utf8.count <= 32, isEmoji(c) else { return nil }
        return clean
    }

    /// Whether one grapheme is an emoji. Scalars from a newer Unicode than this phone knows are
    /// taken where emoji live (U+1F000 to U+1FAFF, unassigned here), so an emoji from a newer
    /// iOS still counts on an older one, as the 32-byte cap already bounds it.
    public static func isEmoji(_ c: Character) -> Bool {
        let scalars = Array(c.unicodeScalars)
        guard let first = scalars.first, scalars.allSatisfy(isPart) else { return false }
        // A keycap: 0-9, # or *, then (optionally) U+FE0F, then U+20E3.
        if scalars.contains(where: { $0.value == 0x20E3 }) {
            return "0123456789#*".unicodeScalars.contains(first) && scalars.last?.value == 0x20E3
        }
        // A flag: exactly two regional indicators.
        if isRegional(first) { return scalars.count == 2 && isRegional(scalars[1]) }
        // ASCII alone is text (the digits, # and * are emoji only as keycaps).
        if first.isASCII { return false }
        // A sequence starts with an emoji (a joiner, a selector or a tone never stands first).
        return first.properties.isEmoji && !first.properties.isEmojiModifier || isFuture(first)
    }

    private static func isPart(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x200D, 0xFE0F, 0x20E3, 0xE0020...0xE007F: return true
        default: return s.properties.isEmoji || isFuture(s)
        }
    }

    private static func isRegional(_ s: Unicode.Scalar) -> Bool { (0x1F1E6...0x1F1FF).contains(s.value) }

    private static func isFuture(_ s: Unicode.Scalar) -> Bool {
        (0x1F000...0x1FAFF).contains(s.value) && s.properties.generalCategory == .unassigned
    }
}
