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

    /// Whether one grapheme is an emoji, by the shape of emoji sequences (UTS #51): a keycap
    /// (0-9, # or *, an optional U+FE0F, U+20E3), a flag (two regional indicators), a tag flag
    /// (U+1F3F4, tags, U+E007F), or emoji joined by U+200D, each with an optional U+FE0F or a skin
    /// tone after a base that takes one. Scalars from a newer Unicode than this phone knows are
    /// taken where emoji live (U+1F000 to U+1FAFF, unassigned here), so an emoji from a newer iOS
    /// still counts on an older one, as the 32-byte cap already bounds it.
    public static func isEmoji(_ c: Character) -> Bool {
        let s = Array(c.unicodeScalars)
        guard let first = s.first else { return false }
        // A keycap.
        if s.last?.value == 0x20E3 {
            guard "0123456789#*".unicodeScalars.contains(first) else { return false }
            return s.count == 2 || (s.count == 3 && s[1].value == 0xFE0F)
        }
        // A flag.
        if isRegional(first) { return s.count == 2 && isRegional(s[1]) }
        // A tag flag (England, Scotland, Wales): the black flag, tags, the cancel tag.
        if s.count > 2, s.dropFirst().contains(where: isTag) {
            guard first.value == 0x1F3F4, s.last?.value == 0xE007F else { return false }
            return s.dropFirst().dropLast().allSatisfy { isTag($0) && $0.value != 0xE007F }
        }
        // Emoji joined by U+200D: never a joiner first, last or twice in a row.
        var i = 0
        while true {
            guard i < s.count, isBase(s[i]) else { return false }
            let base = s[i]
            i += 1
            if i < s.count, s[i].value == 0xFE0F {
                i += 1
            } else if i < s.count, s[i].properties.isEmojiModifier {
                guard base.properties.isEmojiModifierBase || isFuture(base) else { return false }
                i += 1
            }
            if i == s.count { return true }
            guard s[i].value == 0x200D else { return false }
            i += 1
        }
    }

    /// An emoji that can start an element: never ASCII (the digits, # and * are emoji only as
    /// keycaps), a tone, a regional indicator, a tag or a joiner.
    private static func isBase(_ s: Unicode.Scalar) -> Bool {
        if s.isASCII || isRegional(s) || isTag(s) { return false }
        if isFuture(s) { return true }
        return s.properties.isEmoji && !s.properties.isEmojiModifier && s.value != 0x20E3
    }

    private static func isRegional(_ s: Unicode.Scalar) -> Bool { (0x1F1E6...0x1F1FF).contains(s.value) }

    private static func isTag(_ s: Unicode.Scalar) -> Bool { (0xE0020...0xE007F).contains(s.value) }

    private static func isFuture(_ s: Unicode.Scalar) -> Bool {
        (0x1F000...0x1FAFF).contains(s.value) && s.properties.generalCategory == .unassigned
    }
}
