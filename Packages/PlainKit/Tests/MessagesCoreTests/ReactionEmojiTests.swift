import BrowserCore
import Foundation
@testable import MessagesCore
import Testing

/// A reaction is one emoji, whichever the keyboard offers, and never text (any-emoji-reactions).
@Suite struct ReactionEmojiTests {
    @Test func everyKindOfEmojiIsOne() {
        let ok = [
            "❤️", "👍", "👎", "😂", "‼️", "❓", "⏳", // the defaults and the countdown's answers
            "🔥", "🫠", "🥹", // single scalars, new and old
            "👍🏽", "🧑🏿", // skin tones
            "👩‍👩‍👧‍👦", "🧑‍💻", "👩🏽‍🚀", "❤️‍🔥", "🏳️‍🌈", // ZWJ sequences
            "🇲🇽", "🇯🇵", "🏴󠁧󠁢󠁳󠁣󠁴󠁿", // flags: regional indicators, a tag sequence
            "1️⃣", "#️⃣", "*️⃣", // keycaps
            "❤", "©️", // text-default emoji
            "🏴‍☠️", "👁️‍🗨️", "🧑🏽‍🤝‍🧑🏻", "🫱🏼‍🫲🏿", "1⃣", // more joins, tones both sides, a keycap without its selector
        ]
        for emoji in ok {
            #expect(ReactionEmoji.single(emoji) == emoji, "\(emoji) \(emoji.unicodeScalars.map { String($0.value, radix: 16) })")
        }
        // NFC and stripped controls first, as every string (§9).
        #expect(ReactionEmoji.single("\u{200E}🔥") == "🔥")
    }

    @Test func textIsNever() {
        let refused = [
            "", "a", "A", "1", "#", "*", "é", "ß", "字", "?", "!", " ", "\n",
            "ok", "👍👍", "🔥a", "a🔥", "👍 ", // more than one grapheme
            "\u{1F3FD}", // a skin tone alone
            "\u{200D}", "\u{FE0F}", "\u{20E3}", // a joiner, a selector, a keycap mark alone
            "🇲", // one regional indicator
            "a\u{20E3}", // a keycap on a letter
            "‼︎", // text presentation selector
            // Malformed sequences (Codex review 1): a tone on a non-base, joiners dangling or
            // doubled, a tag run on a non-flag or unterminated, a doubled keycap mark.
            "🔥\u{1F3FD}", "🔥\u{200D}", "🔥\u{200D}\u{200D}🔥", "🔥\u{E0067}\u{E007F}",
            "\u{1F3F4}\u{E0067}\u{E0062}", "1\u{20E3}\u{20E3}", "1\u{FE0F}\u{FE0F}\u{20E3}",
        ]
        for text in refused {
            #expect(ReactionEmoji.single(text) == nil, "\(text.debugDescription)")
        }
    }

    /// An emoji from a newer Unicode than this phone knows still counts (its scalar is in the
    /// emoji planes, unassigned here), so a reaction from a newer iOS is not dropped.
    @Test func aFutureEmojiCounts() {
        // Find a scalar still unassigned in this OS's tables, in the emoji block.
        let future = (0x1FAF9...0x1FAFF).compactMap(Unicode.Scalar.init).first { $0.properties.generalCategory == .unassigned }
        guard let future else { return }
        #expect(ReactionEmoji.single(String(Character(future))) != nil)
    }

    /// The defaults are what older builds sent: every one is still a reaction.
    @Test func theDefaultsAreEmoji() {
        for emoji in FixedChoices.messagesQuickReactions { #expect(ReactionEmoji.single(emoji) == emoji) }
    }

    /// A body whose emoji is not one is malformed (protocol §9 `reaction`); any emoji is taken.
    @Test func bodiesTakeAnyEmojiAndRefuseText() {
        let id = "01a23e59-d788-77ed-85e7-19a7d552df44"
        func parse(_ emoji: String) -> Body? {
            let json = #"{"t":"reaction","target":"\#(id)","target_author":"\#(id)","emoji":"\#(emoji)","remove":false}"#
            return try? Body.parse(Data(json.utf8))
        }
        #expect(parse("👩🏽‍🚀") == .reaction(target: ID16(uuidString: id)!, targetAuthor: ID16(uuidString: id)!, emoji: "👩🏽‍🚀", remove: false))
        #expect(parse("🇲🇽") != nil)
        #expect(parse("x") == nil)
        #expect(parse("lol") == nil)
        // More than one emoji: the first, as before.
        #expect(parse("🔥😂") == .reaction(target: ID16(uuidString: id)!, targetAuthor: ID16(uuidString: id)!, emoji: "🔥", remove: false))
    }
}
