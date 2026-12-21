import BrowserCore
import Foundation
import MessagesCore

/// Who the suggestions above a group's composer offer, and when (docs/research/group-mentions-
/// design.md §3.1, §3.2). Pure: no views, so it is tested on macOS.
nonisolated enum MentionSuggestions {
    /// The `@query` the caret sits right after: where the `@` is and what was typed after it.
    struct Query: Equatable {
        /// From the `@` to the caret, in UTF-16 units of the text.
        var range: NSRange
        /// What follows the `@`.
        var text: String
    }

    /// The query ending at `caret`, if the caret sits in one: an `@` at the text's start or
    /// after a space, a line break or punctuation (never inside a word: `ana@mail.com` is an
    /// address), then at most `FixedChoices.messagesMentionQueryMax` characters with no line
    /// break and no `@`. Nil inside a mention already made (`taken`).
    static func query(in text: String, caret: Int, taken: [NSRange] = []) -> Query? {
        let ns = text as NSString
        guard caret >= 0, caret <= ns.length else { return nil }
        if taken.contains(where: { $0.location < caret && caret <= NSMaxRange($0) }) { return nil }
        var i = caret
        var count = 0
        while i > 0 {
            // A name already picked ends the look-back: what is before it is another sentence.
            if taken.contains(where: { NSLocationInRange(i - 1, $0) }) { return nil }
            let r = ns.rangeOfComposedCharacterSequence(at: i - 1)
            let piece = ns.substring(with: r)
            if piece == "@" {
                let at = r.location
                if at > 0 {
                    let before = ns.substring(with: ns.rangeOfComposedCharacterSequence(at: at - 1))
                    guard before.unicodeScalars.allSatisfy({ !CharacterSet.alphanumerics.contains($0) && $0 != "_" }) else { return nil }
                }
                if taken.contains(where: { NSLocationInRange(at, $0) }) { return nil }
                let typed = ns.substring(with: NSRange(location: at + 1, length: caret - at - 1))
                // Two spaces in a row, or a space first, ends it: that is a sentence, not a name.
                guard !typed.hasPrefix(" "), !typed.contains("  ") else { return nil }
                return Query(range: NSRange(location: at, length: caret - at), text: typed)
            }
            if piece.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) }) { return nil }
            count += 1
            if count > FixedChoices.messagesMentionQueryMax { return nil }
            i = r.location
        }
        return nil
    }

    /// The people `query` finds among `people` (already in the order to offer them: most
    /// recent writers first): each word of the name and the username by prefix, the whole name
    /// by prefix (a query with a space), without case or accents. An empty query finds everyone.
    static func filter(_ people: [ChatPerson], query: String) -> [ChatPerson] {
        let q = fold(query.hasPrefix("@") ? String(query.dropFirst()) : query)
        guard !q.isEmpty else { return people }
        return people.filter { person in
            let name = fold(person.name)
            if name.hasPrefix(q) { return true }
            if !q.contains(" "), name.split(whereSeparator: { $0 == " " || $0 == "-" }).contains(where: { $0.hasPrefix(q) }) { return true }
            let handle = fold(ShownName.bare(person.handle))
            return !handle.isEmpty && (handle.hasPrefix(q) || fold(person.handle).hasPrefix(q))
        }
    }

    /// The order to offer members in: those who wrote last first (in the history loaded), then
    /// the rest by name. Never the user, never someone blocked (not in `people`).
    static func ordered(_ people: [ChatPerson], recentWriters: [UUID]) -> [ChatPerson] {
        let rank = Dictionary(recentWriters.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return people.sorted { a, b in
            switch (rank[a.id], rank[b.id]) {
            case let (x?, y?): x < y
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    /// The words a pick puts in the text: the person's name as mentions draw it.
    static func insertion(for person: ChatPerson) -> String {
        MentionDisplay.mentionName(name: person.name, handle: person.handle) ?? person.handle
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
